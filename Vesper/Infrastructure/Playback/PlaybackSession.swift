import AVFoundation
import AudioToolbox
@preconcurrency import Photos
@preconcurrency import AVKit
import MediaPlayer
import Combine
import SwiftUI
import UIKit
import Observation
import Speech
import NaturalLanguage
import Translation

/// High-frequency values are observed only by the timeline, speed label and danmaku.
/// They must not broadcast through the app-wide PlaybackSession publisher.
@MainActor @Observable
final class PlaybackTimelineState {
    var currentTime: TimeInterval = 0
    var bufferedTime: TimeInterval = 0
    var bufferedRanges: [ClosedRange<Double>] = []
    var downloadBytesPerSecond: Double?
}

/// A single app-owned session. Tabs and player presentation never own or reset
/// the decoder. PlaybackCore owns engine scheduling behind the existing UI API.
@MainActor
final class PlaybackSession: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate {
    private let playbackStatusService: any PlaybackStatusService
    private let mediaCatalogService: any SeriesMediaCatalogService
    private let mediaIdentityService: any MediaSourceIdentityService
    private let mediaReadRecordService: any MediaSourcePlaybackRecordReadService
    let timeline = PlaybackTimelineState()
    var diagnosticMetrics: [EngineDiagnosticMetric] {
        [.init("下载速度", downloadSpeedText)] + (core.driver?.diagnosticMetrics ?? [])
    }
    private(set) var downloadBytesPerSecond: Double? {
        get { timeline.downloadBytesPerSecond }
        set { if timeline.downloadBytesPerSecond != newValue { timeline.downloadBytesPerSecond = newValue } }
    }
    private var downloadSpeedSampler = DownloadSpeedSampler()
    var downloadSpeedText: String {
        if downloadBytesPerSecond == nil || downloadBytesPerSecond == 0 { return "0B/s" }
        return DownloadSpeedSampler.megabytesPerSecond(downloadBytesPerSecond)
    }

    // Runs while PlayerScreen is mounted, including the initial async engine load.
    // SwiftUI cancels it on dismissal; no independent timer keeps the player alive.
    func monitorDownloadSpeed() async {
        defer {
            downloadSpeedSampler = DownloadSpeedSampler()
            downloadBytesPerSecond = nil
        }
        while !Task.isCancelled {
            downloadBytesPerSecond = downloadSpeedSampler.update(
                core.driver?.downloadSample, at: ProcessInfo.processInfo.systemUptime)
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }
    @Published private(set) var currentDecoder = PlaybackPreferences.preferredDecoder
    @Published private(set) var playbackSubtitle: String?
    private var playbackSubtitleTask: Task<Void, Never>?
    @Published private(set) var history: [PlaybackHistoryEntry] = []
    private var recordStoreObservation: AnyCancellable?
    private typealias PlayedEdit = PlaybackRecordStore.PlayedEdit
    private var manuallyUnplayedCurrentItem: MediaID?
    private var lastHistorySave = Date.distantPast
    @Published private(set) var currentItem: MediaItem? {
        didSet {
            if oldValue?.id != currentItem?.id { danmaku = PlayerDanmaku() }
        }
    }
    @Published private(set) var danmaku = PlayerDanmaku()
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var hasLoadedMedia = false
    var canShowMediaDetails: Bool {
        guard currentItem != nil, core.driver != nil, errorMessage == nil else { return false }
        return core.playbackURL?.isFileURL == true || hasLoadedMedia
    }
    private(set) var currentTime: TimeInterval {
        get { timeline.currentTime }
        set { if timeline.currentTime != newValue { timeline.currentTime = newValue } }
    }
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var videoView: UIView?
    @Published private(set) var videoSize: CGSize?
    @Published var isPresented = false
    @Published private(set) var playbackRate: Float = 1
    @Published private(set) var fillsScreen = false
    private(set) var bufferedTime: TimeInterval {
        get { timeline.bufferedTime }
        set { if timeline.bufferedTime != newValue { timeline.bufferedTime = newValue } }
    }
    private(set) var bufferedRanges: [ClosedRange<Double>] {
        get { timeline.bufferedRanges }
        set { if timeline.bufferedRanges != newValue { timeline.bufferedRanges = newValue } }
    }
    @Published private(set) var isSeeking = false
    @Published private(set) var audioTracks: [PlaybackTrack] = []
    @Published private(set) var subtitleTracks: [PlaybackTrack] = []
    @Published private(set) var selectedSubtitleID: Int32?
    @Published private(set) var isMuted = false
    @Published private(set) var isPictureInPicturePossible = false
    @Published private(set) var isPictureInPictureActive = false
    @Published var playbackNotice: String?
    @Published private(set) var subtitleSize: Double = 22

    func setSubtitleSize(_ value: Double) {
        guard value.isFinite else { return }
        subtitleSize = min(40, max(14, value))
        core.configure(engineConfiguration)
    }

    struct PlaybackTransitionNotice: Equatable {
        let id = UUID()
        let message: String
    }
    @Published private(set) var playbackTransitionNotice: PlaybackTransitionNotice?
    struct AutomaticSkipNotice: Equatable {
        enum Kind: Equatable { case intro, outro }
        let id = UUID()
        let kind: Kind
    }
    @Published private(set) var automaticSkipNotice: AutomaticSkipNotice?
    private var pipStartTask: Task<Void, Never>?
    private var pipController: AVPictureInPictureController?
    private var pipObservation: NSKeyValueObservation?
    private var pipConfigurationObservation: NSKeyValueObservation?
    private var preferencesObservation: AnyCancellable?
    private var appliedBackgroundPolicy = ""
    private var restorePiPCompletion: ((Bool) -> Void)?
    private var restoringPiP = false
    // AVKit can ask before the app scene necessarily becomes active.
    var requiresSourceAuthenticationForPiPRestoration: ((UUID) -> Bool)?
    @Published private(set) var awaitingSourceAuthentication = false
    @Published private(set) var hasDeferredProtectedPlayerRestoration = false
    private var replacingPictureInPictureItem = false
    private var pendingSeek: (time: TimeInterval, resume: Bool, fast: Bool)?
    private var seekResumeIntent: Bool?
    private var seekInFlight = false
    private var seekLanding: (time: Double, deadline: Date)?
    private var appIsInBackground = false
    private var appIsInactive = false
    private var progressRestored = false
    private var lastProgressSave = Date.distantPast
    @Published private(set) var savedProgressRevision = 0
    private var suppressedProgressID: MediaID?

    override init() {
        playbackStatusService = TraktPlaybackStatusService()
        mediaCatalogService = MediaSourceServices.seriesCatalog
        mediaIdentityService = MediaSourceServices.identity
        mediaReadRecordService = MediaSourceServices.recordRead
        let persistence = PlaybackRecordPersistence()
        recordStore = PlaybackRecordStore(persistence: persistence)
        super.init()
        history = recordStore.history
        recordStoreObservation = recordStore.$history.sink { [weak self] in self?.history = $0 }
        wireCore()
        refreshPlaybackPreferences()
        preferencesObservation = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshSkipMarkers()
                    self.updateNowPlaying()
                    if self.appliedBackgroundPolicy != self.backgroundPolicyID { self.refreshPlaybackPreferences() }
                }
            }
        let savedRate = UserDefaults.standard.float(forKey: "player.playbackRate")
        if [Float(0.5), 0.75, 1, 1.25, 1.5, 2].contains(savedRate) { playbackRate = savedRate }
    }

    private func wireCore() {
        core.onChange = { [weak self] in self?.syncCoreState() }
        core.log = { [weak self] in self?.log($0) }
    }

    private let core = PlaybackCore()
    let liveCaptions = PlaybackLiveCaptions()
    var captionDriver: AetherDriver? { core.driver }

    func enableLiveCaptions(locale: Locale) {
        guard liveCaptions.locale != locale else { return }
        selectSubtitle(nil)
        liveCaptions.enable(locale: locale)
    }
    private let recordCoordinator = PlaybackRecordCoordinator()
    private let recordStore: PlaybackRecordStore
    private let traktReporter = TraktPlaybackReporter()
    private var nextPreparation: Task<Void, Never>?
    private var nextPreparationID: MediaID?
    private var attemptedNextForGeneration: UUID?
    private var lastNextPolicyAttempt = Date.distantPast
    private var preparedNext: (item: MediaItem, sourceID: UUID, resource: ResolvedPlaybackResource,
                              progressPriority: [EmbyProgressSource], resumePosition: Double,
                              skipIdentity: String, skipMarkers: EmbySkipMarkers, driver: AetherDriver?)?

    private var trackIDs: [String: Int32] = [:]
    @Published private(set) var audioRestoreStatus: PlaybackTrackRestoreStatus = .none
    @Published private(set) var subtitleRestoreStatus: PlaybackTrackRestoreStatus = .none
    @Published private(set) var subtitlesExplicitlyOff = false
    private var nextTrackID: Int32 = 1
    private var requestedDecoder: PlaybackDecoder?
    private var decoderChange: Task<Void, Never>?
    private var resource: ResolvedPlaybackResource?
    private var embySession: EmbyPlaybackSession?
    private var request: Task<Void, Never>?
    private var generation = UUID()
    private var episodeHandoff = UIBackgroundTaskIdentifier.invalid
    private var skipMarkers = EmbySkipMarkers.empty
    private var skipLookupTask: Task<Void, Never>?
    private var skipLookupIdentity: String?
    private var skippedIntroEnds = Set<Double>()
    private var skippedCredits = false
    @Published private(set) var queue: [MediaItem] = []
    private var source: MediaSource?
    private var externalFile: IncomingVideo?

    var queueSource: MediaSource? { source }

    private var nextQueueItem: MediaItem? {
        guard !awaitingSourceAuthentication, !hasDeferredProtectedPlayerRestoration,
              let currentItem, let index = queue.firstIndex(where: { $0.id == currentItem.id }),
              index + 1 < queue.count else { return nil }
        return queue[index + 1]
    }
    var hasNext: Bool { nextQueueItem != nil }
    var canControl: Bool {
        core.driver != nil && !core.isTransitioning && !core.snapshot.requiresForegroundReload && errorMessage == nil
    }
    var canSeek: Bool { canControl && duration > 0 && core.snapshot.seekable }

    func play(_ item: MediaItem, in source: MediaSource, queue: [MediaItem],
              audio: EmbyMediaStreamDetails? = nil, subtitle: EmbyMediaStreamDetails? = nil,
              streams: [EmbyMediaStreamDetails] = []) {
        saveProgress()
        recordPlaybackHistory(finalizing: true)
        externalFile = nil
        self.queue = queue
        self.source = source
        isPresented = true
        load(item, source: source, initialAudio: trackPreference(audio, streams: streams),
             initialSubtitle: trackPreference(subtitle, streams: streams),
             initialSubtitlesOff: subtitle == nil && streams.contains { $0.type == "Subtitle" })
    }

    private func trackPreference(_ stream: EmbyMediaStreamDetails?, streams: [EmbyMediaStreamDetails]) -> EngineTrack? {
        guard let stream else { return nil }
        let siblings = streams.filter { $0.type == stream.type }
        let ordinal = siblings.firstIndex(where: { $0.id == stream.id }) ?? 0
        // This is a preference hint, never an engine-local track ID.
        return EngineTrack(id: "emby-preference:\(ordinal)", name: stream.title ?? stream.displayTitle ?? "",
                           language: stream.language, codec: stream.codec, channels: stream.channels)
    }

    func playExternal(_ file: IncomingVideo) {
        saveProgress()
        recordPlaybackHistory(finalizing: true)
        externalFile = file
        source = nil
        queue = []
        let item = MediaItem(id: MediaID(sourceID: file.id, localID: file.name),
                             title: file.name, resource: nil)
        isPresented = true
        load(item, source: nil)
    }

    func setCurrentDecoder(_ decoder: PlaybackDecoder) {
        guard decoder != currentDecoder, currentItem != nil, decoderChange == nil, canControl else { return }
        let token = generation
        requestedDecoder = decoder
        decoderChange = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == token { self.decoderChange = nil; self.requestedDecoder = nil }
            }
            do {
                let actual = try await self.core.switchDecoder(to: decoder == .software ? .software : .hardware)
                guard !Task.isCancelled, self.generation == token else { return }
                self.currentDecoder = actual.map { $0 == .software ? .software : .hardware } ?? decoder
                self.playbackTransitionNotice = .init(message: actual == nil
                    ? "已应用\(decoder.title)设置" : "已切换至\(decoder.title)")
            } catch {
                guard !Task.isCancelled, self.generation == token else { return }
                self.playbackTransitionNotice = .init(message: "切换至\(decoder.title)失败，继续使用原解码")
                self.log("后台切换解码失败：\(error.localizedDescription)")
            }
        }
    }

    private func load(_ item: MediaItem, source: MediaSource?, decoder: PlaybackDecoder? = nil,
                      position: Double? = nil, resume: Bool = true, rate: Float? = nil,
                      initialAudio: EngineTrack? = nil, initialSubtitle: EngineTrack? = nil,
                      initialSubtitlesOff: Bool = false,
                      automaticEpisodeAdvance: Bool = false,
                      advancingQueue: Bool = false) {
        let preserveLiveCaptions = currentItem?.id == item.id
        endEpisodeHandoff()
        let warmed = preparedNext.flatMap { prepared in
            prepared.item.id == item.id && (item.embyMediaSourceID == nil || prepared.item.embyMediaSourceID == item.embyMediaSourceID)
                && prepared.sourceID == source?.id && position == nil ? prepared : nil
        }
        if warmed != nil { preparedNext = nil }
        cancelNextPreparation(discardBytes: warmed == nil)
        let item = warmed?.item ?? item
        request?.cancel()
        resetNowPlaying()
        generation = UUID()
        skipLookupTask?.cancel()
        skipMarkers = .empty
        skipLookupIdentity = nil
        if let warmed,
           let warmedDuration = warmed.resource.duration ?? warmed.item.duration,
           warmedDuration.isFinite, warmedDuration > 0 {
            let identity = skipMarkerIdentity(for: warmed.item,
                                              mediaSourceID: warmed.resource.embyMediaSourceID,
                                              duration: warmedDuration)
            if identity == warmed.skipIdentity { skipLookupIdentity = identity }
        }
        skippedIntroEnds = []
        skippedCredits = false
        let token = generation
        if advancingQueue && PlaybackPreferences.backgroundEnabled {
            // Audio can stop while resolving the next stream and retiring the old driver.
            episodeHandoff = UIApplication.shared.beginBackgroundTask(withName: "Episode handoff") { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.endEpisodeHandoff()
                }
            }
        }
        let previousState = core.snapshot
        let carriesSelection = currentItem?.id == item.id && position != nil
        if !carriesSelection || previousState.phase == .ended { traktReporter.finish() }
        let carriesTracks = carriesSelection && currentItem?.embyMediaSourceID == item.embyMediaSourceID
        let trackIntents = carriesTracks
            ? core.carriedTrackIntents()
            : (audio: initialAudio.map(PlaybackTrackIntent.track) ?? .automatic,
               subtitle: initialSubtitle.map(PlaybackTrackIntent.track) ?? (initialSubtitlesOff ? .off : .automatic))
        saveProgress()
        recordPlaybackHistory(finalizing: currentItem?.id != item.id)
        let hadPictureInPicture = advancingQueue && (isPictureInPictureActive || previousState.pipActive)
        let replacesInPictureInPicture = hadPictureInPicture && core.beginPictureInPictureReplacement()
        let preparedDriver = replacesInPictureInPicture ? nil : warmed?.driver
        if replacesInPictureInPicture, let unusedDriver = warmed?.driver {
            Task { await unusedDriver.shutdown() }
        }
        let outgoingResource = replacesInPictureInPicture ? resource : nil
        let outgoingEmbySession = replacesInPictureInPicture ? embySession : nil
        if hadPictureInPicture && !replacesInPictureInPicture { isPresented = true }
        tearDownPlayer(keepingPictureInPicture: replacesInPictureInPicture, preserveLiveCaptions: preserveLiveCaptions)
        replacingPictureInPictureItem = replacesInPictureInPicture
        audioRestoreStatus = trackIntents.audio.initialRestoreStatus
        subtitleRestoreStatus = trackIntents.subtitle.initialRestoreStatus
        subtitlesExplicitlyOff = trackIntents.subtitle.isOff
        lastHistorySave = .distantPast
        if !carriesSelection { manuallyUnplayedCurrentItem = nil }
        progressRestored = position != nil
        currentDecoder = decoder ?? PlaybackPreferences.preferredDecoder
        suppressedProgressID = nil
        currentItem = item
        videoSize = nil
        hasLoadedMedia = false
        refreshPlaybackSubtitle(for: item, source: source, token: token)
        currentTime = 0
        duration = 0
        errorMessage = nil
        isLoading = true
        let savedRate = UserDefaults.standard.float(forKey: "player.playbackRate")
        playbackRate = [Float(0.5), 0.75, 1, 1.25, 1.5, 2].contains(savedRate) ? savedRate : 1
        if let rate { playbackRate = rate }
        let selectedDecoder = currentDecoder
        let external = externalFile
        request = Task { [weak self] in
            defer {
                if outgoingResource != nil || outgoingEmbySession != nil {
                    // Failed or interrupted swaps can still have native readers draining.
                    Task {
                        await self?.core.waitUntilRetired()
                        outgoingResource?.release()
                        if let ending = outgoingEmbySession?.finish() { await ending.value }
                    }
                }
                if let self, self.generation == token { self.endEpisodeHandoff() }
            }
            do {
                let resolved: ResolvedPlaybackResource
                if let warmed {
                    resolved = warmed.resource
                } else if let external {
                    resolved = ResolvedPlaybackResource(url: external.url, externalAccess: external.access)
                } else if let source {
                    resolved = try await PlaybackResourceResolver().resolve(item, source: source, position: position ?? 0)
                } else {
                    throw PlaybackFailure.missingFile
                }
                guard let self, !Task.isCancelled, self.generation == token else {
                    resolved.release()
                    return
                }
                let startPosition: Double
                if let position { startPosition = position }
                else if self.effectivePlayed(for: item) || automaticEpisodeAdvance {
                    startPosition = 0
                } else if !PlaybackPreferences.remembersProgress {
                    startPosition = 0
                } else if let source, source.kind == .emby {
                    if let warmed, warmed.progressPriority == EmbyProgressPriority.sources {
                        startPosition = warmed.resumePosition
                    } else {
                        startPosition = await self.embyResumePosition(for: item, source: source,
                                                                     serverPosition: resolved.resumePosition,
                                                                     duration: resolved.duration ?? item.duration)
                    }
                } else {
                    startPosition = self.savedProgress(for: item)
                }
                guard !Task.isCancelled, self.generation == token else { resolved.release(); return }
                self.resource = resolved
                self.downloadSpeedSampler = DownloadSpeedSampler()
                self.downloadBytesPerSecond = nil
                if let warmed, self.skipLookupIdentity == warmed.skipIdentity {
                    self.skipMarkers = warmed.skipMarkers
                }
                self.refreshSkipMarkers()
                self.progressRestored = true
                if let source, source.kind == .emby, let playSessionID = resolved.embyPlaySessionID {
                    let session = EmbyPlaybackSession(source: source, item: item, playSessionID: playSessionID,
                                                       mediaSourceID: resolved.embyMediaSourceID ?? item.embyMediaSourceID ?? "")
                    self.embySession = session
                }
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try AVAudioSession.sharedInstance().setActive(true)
                if !replacesInPictureInPicture { self.refreshPlaybackPreferences() }
                var configuration = self.engineConfiguration
                configuration.decoder = selectedDecoder == .software ? .software : .hardware
                configuration.position = startPosition
                configuration.autoplay = resume
                if automaticEpisodeAdvance && self.appIsInBackground && !PlaybackPreferences.backgroundEnabled {
                    configuration.autoplay = false
                }
                configuration.requestHeaders = resolved.headers
                configuration.externalSubtitles = resolved.externalSubtitles
                if let preparedDriver {
                    try await self.core.adoptPreparedDriver(preparedDriver, url: resolved.url,
                                                           configuration: configuration,
                                                           audio: trackIntents.audio, subtitle: trackIntents.subtitle,
                                                           server: self.embySession)
                } else {
                    try await self.core.load(resolved.url,
                                             configuration: configuration, audio: trackIntents.audio, subtitle: trackIntents.subtitle,
                                             server: self.embySession, replacingInPictureInPicture: replacesInPictureInPicture)
                }
                guard !Task.isCancelled, self.generation == token else { return }
                self.syncCoreState()
                guard self.generation == token else { return }
            } catch {
                guard let self, !Task.isCancelled, self.generation == token else { return }
                if replacesInPictureInPicture && !self.awaitingSourceAuthentication { self.isPresented = true }
                self.tearDownPlayer()
                self.isLoading = false
                self.errorMessage = error.localizedDescription
                self.resetNowPlaying(releaseSession: true)
                self.log("加载失败：\(error.localizedDescription)")
            }
        }
    }

    func togglePlayback() {
        if restoreReleasedAetherSession(resume: true) { return }
        guard canControl else { return }
        if core.snapshot.phase == .ended, let currentItem {
            load(currentItem, source: source, decoder: currentDecoder, position: 0)
            return
        }
        if isPlaying { core.pause() } else { core.play() }
        pipController?.invalidatePlaybackState()
    }

    func pause() {
        core.pause()
        pipController?.invalidatePlaybackState()
        recordPlaybackHistory()
    }

    func pauseForScrubbing() {
        core.pause()
        pipController?.invalidatePlaybackState()
    }

    func seekManually(to time: TimeInterval, resume: Bool? = nil) {
        seek(to: time, resume: resume, fast: !PlaybackPreferences.preciseSeeking)
    }

    func scrubPreview(at time: TimeInterval) async -> UIImage? {
        await core.scrubPreview(at: time)
    }

    var renderedFrameMarker: Double? { core.driver?.renderedFrameMarker }

    func resumeAfterCancelledScrub() {
        core.play()
        pipController?.invalidatePlaybackState()
    }

    func seek(to time: TimeInterval, resume: Bool? = nil, fast: Bool = false) {
        guard canSeek, time.isFinite else { return }
        let target = min(max(0, time), duration)
        if let resume {
            seekResumeIntent = resume
        } else if !seekInFlight && pendingSeek == nil {
            seekResumeIntent = isPlaying
        }
        pendingSeek = (target, resume ?? seekResumeIntent ?? isPlaying, fast)
        seekLanding = (target, Date().addingTimeInterval(3))
        currentTime = target
        isSeeking = true
        updateNowPlaying(force: true)
        performPendingSeek()
    }

    // Keep at most one seek in flight and coalesce additional requests.
    private func performPendingSeek() {
        guard !seekInFlight, let next = pendingSeek, core.driver != nil else { return }
        pendingSeek = nil
        seekInFlight = true
        let token = generation
        core.seek(to: next.time, resume: next.resume, fast: next.fast) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.seekInFlight = false
                if self.pendingSeek != nil { self.performPendingSeek() }
                else {
                    self.seekResumeIntent = nil
                    self.currentTime = finished ? next.time : max(0, self.core.snapshot.time)
                    self.seekLanding = finished && !next.fast ? (next.time, Date().addingTimeInterval(2)) : nil
                    self.isSeeking = false
                    self.updateNowPlaying(force: true)
                    if finished {
                        self.embySession?.didSeek(to: next.time, paused: !next.resume)
                        if self.didSeekToEpisodeEnd(next.time) {
                            self.recordPlaybackHistory(finalizing: true)
                            if self.advanceAfterEpisodeEnd() { return }
                        }
                    }
                }
            }
        }
    }

    private func didSeekToEpisodeEnd(_ position: TimeInterval) -> Bool {
        guard let currentItem, currentItem.embyItemType == "Episode",
              source?.kind == .emby, duration.isFinite, duration > 0,
              position.isFinite else { return false }
        return position >= duration - 0.5
    }

    func toggleMute() {
        isMuted.toggle()
        core.configure(engineConfiguration)
    }

    func unmute() {
        isMuted = false
        core.configure(engineConfiguration)
    }

    func startPictureInPicture() {
        guard pipStartTask == nil else { return }
        // Audio mode has no pre-mounted Aether PiP source. Manual opening
        // creates one now; AVKit may need a moment to publish its readiness.
        core.preparePiP()
        configurePictureInPicture()
        let token = generation
        pipStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.generation == token { self.pipStartTask = nil } }
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !Task.isCancelled, self.generation == token {
                guard !(self.appIsInBackground || self.appIsInactive) || self.automaticallyStartsPictureInPicture else {
                    self.core.setPiPActive(false)
                    self.configurePictureInPicture()
                    return
                }
                if self.pipController?.isPictureInPicturePossible == true {
                    self.core.startPiP()
                    return
                }
                if ContinuousClock.now >= deadline { break }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard !Task.isCancelled, self.generation == token else { return }
            self.core.setPiPActive(false)
            self.configurePictureInPicture()
            self.playbackNotice = VesperLocalization.string("当前视频暂不支持画中画。")
        }
    }

    private var automaticallyStartsPictureInPicture: Bool {
        PlaybackPreferences.backgroundEnabled && PlaybackPreferences.backgroundMode == "pip"
    }

    private var miniPlayerEnabled: Bool {
        UserDefaults.standard.object(forKey: "miniPlayer.enabled") as? Bool ?? true
    }

    private func configurePictureInPicture() {
        let candidate = AVPictureInPictureController.isPictureInPictureSupported() ? core.nativePiPController : nil
        if let candidate, candidate.canStartPictureInPictureAutomaticallyFromInline != automaticallyStartsPictureInPicture {
            candidate.canStartPictureInPictureAutomaticallyFromInline = automaticallyStartsPictureInPicture
        }
        guard candidate !== pipController else { return }
        pipController?.delegate = nil
        pipController?.stopPictureInPicture()
        pipObservation = nil
        pipConfigurationObservation = nil
        pipController = candidate
        // A detached controller no longer sends its stop callback to this session.
        if isPictureInPictureActive { finishPictureInPicture() }
        guard let candidate else { return }
        // The Aether driver owns its native/sample-buffer content source.
        candidate.delegate = self
        log("PlaybackCore 画中画配置：automatic=\(candidate.canStartPictureInPictureAutomaticallyFromInline) policy=\(backgroundPolicyID)")
        isPictureInPicturePossible = candidate.isPictureInPicturePossible
        pipConfigurationObservation = candidate.observe(\.canStartPictureInPictureAutomaticallyFromInline, options: [.new]) { [weak self] _, change in
            guard change.newValue == true else { return }
            Task { @MainActor in
                guard let self, !self.automaticallyStartsPictureInPicture else { return }
                self.pipController?.canStartPictureInPictureAutomaticallyFromInline = false
            }
        }
        let identity = ObjectIdentifier(candidate)
        pipObservation = candidate.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, change in
            let possible = change.newValue ?? false
            Task { @MainActor in
                guard let self, let current = self.pipController, ObjectIdentifier(current) == identity else { return }
                self.isPictureInPicturePossible = possible
            }
        }
    }

    func playerDidAppear() {
        restoringPiP = false
        if isPictureInPictureActive { core.stopPiP() }
        let completion = restorePiPCompletion
        restorePiPCompletion = nil
        completion?(true)
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pipController else { return }
        log("PlaybackCore 将进入画中画：automatic=\(controller.canStartPictureInPictureAutomaticallyFromInline) policy=\(backgroundPolicyID) inactive=\(appIsInactive) background=\(appIsInBackground)")
    }

    private func restoreVideoContentMode() {
        core.configure(engineConfiguration)
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pipController else { return }
        guard !(appIsInBackground || appIsInactive) || (PlaybackPreferences.backgroundEnabled && PlaybackPreferences.backgroundMode == "pip") else {
            controller.stopPictureInPicture()
            if !PlaybackPreferences.backgroundEnabled { pause() }
            return
        }
        isPictureInPictureActive = true
        core.setPiPActive(true)
        // An automatic background start must leave the presented player in
        // place. Minimize only after returning to the foreground. Manual PiP
        // started while already in the foreground can minimize immediately.
        if miniPlayerEnabled, !appIsInBackground, !appIsInactive {
            isPresented = false
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === pipController else { return }
        finishPictureInPicture()
    }

    private func finishPictureInPicture() {
        isPictureInPictureActive = false
        core.setPiPActive(false)
        defer { restoringPiP = false }
        if replacingPictureInPictureItem {
            // AVKit can close the old content source while the new item is opening.
            // Let the completed swap reconcile presentation and transport state.
            return
        }
        restoreVideoContentMode()
        if shouldPauseAfterPictureInPicture { pause() }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === pipController else { return }
        core.setPiPActive(false)
        playbackNotice = error.localizedDescription
        if appIsInBackground { pause() }
        restoreVideoContentMode()
        log("画中画启动失败：\(error.localizedDescription)")
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard controller === pipController else { completionHandler(false); return }
        restorePictureInPictureInterface(completionHandler)
    }

    private func restorePictureInPictureInterface(_ completion: @escaping (Bool) -> Void) {
        guard let currentItem else { completion(false); return }
        if awaitingSourceAuthentication || requiresSourceAuthenticationForPiPRestoration?(currentItem.id.sourceID) == true {
            hasDeferredProtectedPlayerRestoration = true
            // Do not hold AVKit's restoration callback for the duration of a password prompt.
            completion(false)
            return
        }
        restoringPiP = true
        if isPresented { completion(true) }
        else { restorePiPCompletion = completion; isPresented = true }
    }

    func beginSourceAuthentication() {
        awaitingSourceAuthentication = true
        isPresented = false
        cancelNextPreparation()
        updateNowPlaying()
    }

    func finishSourceAuthentication() {
        let openPlayer = hasDeferredProtectedPlayerRestoration
        hasDeferredProtectedPlayerRestoration = false
        awaitingSourceAuthentication = false
        if openPlayer, currentItem != nil { isPresented = true }
        updateNowPlaying()
    }

    private var shouldPauseAfterPictureInPicture: Bool {
        !awaitingSourceAuthentication && !hasDeferredProtectedPlayerRestoration && !restoringPiP && !isPresented
            && !(appIsInBackground && PlaybackPreferences.backgroundEnabled && PlaybackPreferences.backgroundMode == "audio")
    }

    private var backgroundPolicyID: String {
        "\(PlaybackPreferences.backgroundEnabled):\(PlaybackPreferences.backgroundMode)"
    }

    func setBackgroundPreferences(enabled: Bool, mode: String) {
        // Persist first, including changes made when no player exists yet.
        UserDefaults.standard.set(enabled, forKey: "player.background.enabled")
        UserDefaults.standard.set(mode, forKey: "player.background.mode")
        refreshPlaybackPreferences()
    }

    func refreshPlaybackPreferences() {
        core.configure(engineConfiguration)
        configurePictureInPicture()
        if appliedBackgroundPolicy != backgroundPolicyID {
            appliedBackgroundPolicy = backgroundPolicyID
            log("后台配置：enabled=\(PlaybackPreferences.backgroundEnabled) mode=\(PlaybackPreferences.backgroundMode) automaticPiP=\(automaticallyStartsPictureInPicture) player=\(core.driver != nil)")
        }
        if appIsInBackground {
            if !automaticallyStartsPictureInPicture { core.stopPiP() }
            if !PlaybackPreferences.backgroundEnabled { pause() }
        }
    }

    func handleScenePhase(_ phase: ScenePhase) {
        defer { updateNowPlaying() }
        core.setAppBackgrounded(phase == .background)
        switch phase {
        case .inactive:
            appIsInactive = true
            refreshPlaybackPreferences()
        case .background:
            appIsInBackground = true
            saveProgress()
            recordPlaybackHistory()
            if !PlaybackPreferences.backgroundEnabled || PlaybackPreferences.backgroundMode != "pip" { core.stopPiP() }
            guard isPlaying else { return }
            guard PlaybackPreferences.backgroundEnabled else {
                core.stopPiP()
                pause()
                return
            }
            // Native PiP policy is configured on the driver before inactivity.
        case .active:
            appIsInBackground = false
            appIsInactive = false
            pruneUnavailableHistory()
            guard !awaitingSourceAuthentication else { return }
            if restoreReleasedAetherSession(resume: false) { return }
            if isPictureInPictureActive {
                if miniPlayerEnabled { isPresented = false }
            } else if core.driver != nil {
                // Reattach the native rendering layer even when playback was
                // paused before backgrounding. Never resume audio implicitly.
                restoreVideoContentMode()
                if !isPlaying && canSeek { seek(to: currentTime, resume: false) }
                log("前台恢复画面：playing=\(isPlaying) position=\(currentTime)")
            }
        @unknown default: break
        }
    }

    /// Aether marks a background-released or invalidated pipeline. Re-resolve
    /// the current resource at its last position.
    @discardableResult
    private func restoreReleasedAetherSession(resume: Bool) -> Bool {
        guard !awaitingSourceAuthentication, !appIsInBackground, !appIsInactive, !core.isTransitioning, !isLoading,
              let item = currentItem,
              core.snapshot.requiresForegroundReload else { return false }
        let position = currentTime.isFinite ? max(0, currentTime) : 0
        log("后台 Aether 视频管线已失效，重新加载播放会话：position=\(position) resume=\(resume)")
        load(item, source: source, decoder: currentDecoder,
             position: position, resume: resume, rate: playbackRate)
        return true
    }

    private func recordPlaybackHistory(finalizing: Bool = false, skippingCredits: Bool = false) {
        guard let item = currentItem, let source, source.id == item.id.sourceID, externalFile == nil,
              suppressedProgressID != item.id, currentTime.isFinite, duration.isFinite, duration > 0 else { return }
        let reachedWatchedThreshold = currentTime >= duration * 0.9
        guard currentTime > 0.5 || reachedWatchedThreshold || skippingCredits else { return }
        if (skippingCredits || (finalizing && reachedWatchedThreshold)), manuallyUnplayedCurrentItem == item.id {
            manuallyUnplayedCurrentItem = nil
        }
        let keepHidden = manuallyUnplayedCurrentItem == item.id
        let priorPlayed = effectivePlayed(for: item)
        let played = !keepHidden && (priorPlayed || reachedWatchedThreshold || skippingCredits)
        let entry = PlaybackHistoryEntry(mediaID: item.id, title: item.title, source: source,
                                         watchedAt: Date(), position: currentTime, duration: duration,
                                         isPlayed: played, hiddenFromHistory: keepHidden)
        var updatedHistory = history.filter { $0.mediaID != item.id }
        updatedHistory.insert(entry, at: 0)
        recordStore.replaceHistory(updatedHistory)
        history = recordStore.history
        if source.kind != .emby { recordStore.setLocalPlayed(played, for: item.id) }
        lastHistorySave = Date()
        if !priorPlayed, played, source.kind == .emby {
            submitPlayed(played, for: item, source: source)
        }
    }

    private func saveProgress() {
        guard PlaybackPreferences.remembersProgress, progressRestored, suppressedProgressID != currentItem?.id,
              externalFile == nil, let item = currentItem,
              duration > 0, currentTime.isFinite else { return }
        recordStore.saveProgress(for: item.id, position: currentTime, duration: duration)
        savedProgressRevision += 1
        lastProgressSave = Date()
    }

    func clearSavedProgress() {
        recordStore.clearAllProgress()
        if let currentItem { suppressedProgressID = currentItem.id }
        recordStore.replaceHistory([])
        history = recordStore.history
        savedProgressRevision += 1
    }

    func savedProgress(for item: MediaItem) -> Double {
        guard PlaybackPreferences.remembersProgress else { return 0 }
        return recordStore.savedProgress(for: item.id)
    }

    func savedDuration(for item: MediaItem) -> Double {
        return recordStore.savedDuration(for: item.id)
    }

    /// Load Trakt state in one series request pair and cache it at the same
    /// playback-state boundary used by detail, history and player UI.
    func refreshTraktPlaybackState(for series: MediaItem, source: MediaSource,
                                   episodes: [EmbyEpisode]) async {
        let episodeIDs = Set(episodes.map(\.id))
        guard source.kind == .emby, playbackStatusService.isConnected else {
            recordStore.applyTraktStates([:], replacing: episodeIDs)
            savedProgressRevision += 1
            return
        }
        let remote = await playbackStatusService.seriesState(for: series, source: source)
        guard !Task.isCancelled, playbackStatusService.isConnected else { return }

        var mapped = [MediaID: TraktEpisodePlaybackState]()
        for episode in episodes {
            guard let number = episode.number,
                  let state = remote[TraktEpisodeKey(season: episode.season, episode: number)] else { continue }
            mapped[episode.id] = state
        }
        recordStore.applyTraktStates(mapped, replacing: episodeIDs)
        savedProgressRevision += 1
    }

    /// Effective resume position follows the configured Trakt/server/local
    /// priority; watched state is resolved separately and takes precedence in UI.
    func resumePosition(for item: MediaItem) -> Double {
        for priority in EmbyProgressPriority.sources {
            let candidate: Double?
            switch priority {
            case .trakt:
                candidate = TraktResumeProgress.seconds(
                    percent: recordStore.traktState(for: item.id)?.progress,
                    duration: item.duration ?? savedDuration(for: item)
                )
            case .server:
                candidate = item.resumePosition
            case .local:
                candidate = savedProgress(for: item)
            }
            if candidate != nil {
                return EmbyProgressPriority.validPosition(candidate, duration: item.duration) ?? 0
            }
        }
        return 0
    }

    /// History removal hides the row while retaining watched-state metadata used by other pages.
    func clearSavedProgress(for item: MediaItem, removeFromHistory: Bool = false) {
        recordStore.clearProgress(for: item.id)
        if currentItem?.id == item.id { suppressedProgressID = item.id }
        recordStore.removeHistoryEntry(for: item.id, removing: removeFromHistory)
        history = recordStore.history
        savedProgressRevision += 1
    }

    func effectivePlayed(for item: MediaItem) -> Bool {
        let server = item.isPlayed
        if let edit = recordStore.edit(for: item.id) {
            if let syncedAt = edit.syncedAt, let fetchedAt = item.embyPlayedFetchedAt,
               fetchedAt > syncedAt, let server {
                return server
            }
            return edit.played
        }
        return PlaybackHistoryEntry.resolvePlayed(
            trakt: recordStore.traktState(for: item.id)?.isPlayed,
            server: server,
            local: recordStore.localPlayed(for: item.id)
                ?? history.first(where: { $0.mediaID == item.id })?.isFullyWatched
        )
    }

    /// Emby playback markers can be changed through either the Emby account or
    /// the linked Trakt account. Local sources keep their local-only actions.
    func canSetPlayed(for source: MediaSource) -> Bool {
        playbackStatusService.canSetPlayed(for: source)
    }

    func setPlayed(_ played: Bool, for item: MediaItem, source: MediaSource,
                   onFailure: ((String) -> Void)? = nil) {
        guard source.id == item.id.sourceID else { return }
        let previousEntry = history.first { $0.mediaID == item.id }
        let previousEdit = recordStore.edit(for: item.id)
        let previousPlayed = effectivePlayed(for: item)
        recordPlayed(played, for: item, source: source)
        submitPlayed(played, for: item, source: source, onFailure: { [weak self] message in
            guard let self else { return }
            self.recordStore.restore(entry: previousEntry, edit: previousEdit, for: item.id)
            self.history = self.recordStore.history
            if self.currentItem?.id == item.id {
                self.currentItem?.isPlayed = previousPlayed
                self.manuallyUnplayedCurrentItem = previousPlayed ? nil : item.id
            }
            self.savedProgressRevision += 1
            onFailure?(message)
        })
    }

    private func submitPlayed(_ played: Bool, for item: MediaItem, source: MediaSource,
                              onSuccess: (() -> Void)? = nil,
                              onFailure: ((String) -> Void)? = nil) {
        let writesEmby = source.kind == .emby && source.emby?.userID != nil
        let writesTrakt = source.kind == .emby && playbackStatusService.isConnected
        guard writesEmby || writesTrakt else {
            onSuccess?()
            return
        }
        let editID = UUID()
        recordStore.setEdit(PlayedEdit(id: editID, played: played), for: item.id)
        let write = writesEmby ? enqueueEmbyRecordWrite(.setPlayed(played), for: item, source: source) : nil
        Task {
            var failures: [String] = []
            var succeeded = false
            do {
                if let write {
                    try await write.value
                    succeeded = true
                }
            } catch {
                log("Emby 观看标记同步失败：\(error.localizedDescription)")
                failures.append(error.localizedDescription)
            }
            if writesTrakt {
                do {
                    try await recordCoordinator.setTraktPlayed(played, for: item, source: source)
                    succeeded = true
                } catch {
                    log("Trakt 观看标记同步失败：\(error.localizedDescription)")
                    failures.append(error.localizedDescription)
                }
            }
            guard recordStore.edit(for: item.id)?.id == editID else { return }
            guard succeeded else {
                onFailure?(failures.joined(separator: "\n"))
                return
            }
            recordStore.markEditSynced(item.id, editID: editID)
            onSuccess?()
        }
    }

    /// Clear resume records and keep the local watched marker independent.
    func clearProgress(for item: MediaItem, source: MediaSource) async throws {
        if source.kind == .emby, source.emby?.userID != nil {
            let previousEntry = history.first { $0.mediaID == item.id }
            let previousEdit = recordStore.edit(for: item.id)
            let previousPlayed = effectivePlayed(for: item)
            let editID = UUID()
            recordStore.setEdit(PlayedEdit(id: editID, played: false), for: item.id)
            recordPlayed(false, for: item, source: source)
            do {
                try await enqueueEmbyRecordWrite(.clearProgress, for: item, source: source).value
                recordStore.markEditSynced(item.id, editID: editID)
            } catch {
                if recordStore.edit(for: item.id)?.id == editID {
                    recordStore.restore(entry: previousEntry, edit: previousEdit, for: item.id)
                    history = recordStore.history
                    if currentItem?.id == item.id {
                        currentItem?.isPlayed = previousPlayed
                        manuallyUnplayedCurrentItem = previousPlayed ? nil : item.id
                    }
                    savedProgressRevision += 1
                }
                throw error
            }
        }
        try await recordCoordinator.clearTraktProgress(for: item, source: source)
        recordStore.updateTraktState(for: item.id) { $0.progress = nil }
        clearSavedProgress(for: item, removeFromHistory: true)
    }

    @Published private var favoriteStates: [MediaID: Bool] = [:]
    private var favoriteRevisions: [MediaID: UUID] = [:]
    private var confirmedFavorites: [MediaID: Bool] = [:]

    func effectiveFavorite(for item: MediaItem) -> Bool {
        favoriteStates[item.id] ?? item.isFavorite ?? false
    }

    /// Optimistic UI, with server writes serialized by the shared item queue.
    func setFavorite(_ favorite: Bool, for item: MediaItem, source: MediaSource,
                     completion: @escaping (String?) -> Void) {
        guard source.id == item.id.sourceID, source.kind == .emby else {
            completion(EmbyError.invalidResponse.localizedDescription)
            return
        }
        if confirmedFavorites[item.id] == nil {
            confirmedFavorites[item.id] = item.isFavorite ?? false
        }
        let revision = UUID()
        favoriteRevisions[item.id] = revision
        favoriteStates[item.id] = favorite
        let write = enqueueEmbyRecordWrite(.setFavorite(favorite), for: item, source: source)
        Task {
            do {
                try await write.value
                confirmedFavorites[item.id] = favorite
                completion(nil)
            } catch {
                if favoriteRevisions[item.id] == revision {
                    favoriteStates[item.id] = confirmedFavorites[item.id] ?? item.isFavorite ?? false
                }
                completion(error.localizedDescription)
            }
        }
    }

    /// Favorites use the same per-item queue as watched/progress writes.
    func setFavorite(_ favorite: Bool, for item: MediaItem, source: MediaSource) async throws {
        guard source.id == item.id.sourceID, source.kind == .emby else { throw EmbyError.invalidResponse }
        try await enqueueEmbyRecordWrite(.setFavorite(favorite), for: item, source: source).value
    }

    // Serialize all user actions for one item without blocking its next UI action.
    func enqueueEmbyRecordWrite(_ change: EmbyPlaybackRecordChange, for item: MediaItem,
                                source: MediaSource) -> Task<Void, Error> {
        recordCoordinator.enqueue(change, for: item, source: source) { [weak self] message in
            self?.log(message)
        }
    }

    private func recordPlayed(_ played: Bool, for item: MediaItem, source: MediaSource) {
        guard source.id == item.id.sourceID else { return }
        let existing = history.first(where: { $0.mediaID == item.id })
        let duration = max(existing?.duration ?? item.duration ?? savedDuration(for: item), 0)
        let position = existing?.position ?? savedProgress(for: item)
        let entry = PlaybackHistoryEntry(
            mediaID: item.id,
            title: item.title,
            source: source,
            watchedAt: Date(),
            position: position,
            duration: duration,
            isPlayed: played,
            hiddenFromHistory: !played
        )
        recordStore.record(entry, played: played, persistLocalMarker: source.kind != .emby)
        history = recordStore.history
        if currentItem?.id == item.id {
            currentItem?.isPlayed = played
            manuallyUnplayedCurrentItem = played ? nil : item.id
        }
        savedProgressRevision += 1
    }

    func removeLocalPlaybackData(sourceID: UUID) {
        if currentItem?.id.sourceID == sourceID { stop(savePlaybackRecord: false) }
        removePlaybackData { $0.sourceID == sourceID }
    }

    /// Called after a successful file deletion; directory deletion also removes
    /// descendant entries. Suppress the active item so a later stop cannot save it again.
    func removePlaybackData(sourceID: UUID, path: String, includingDescendants: Bool) {
        removePlaybackData { id in
            id.sourceID == sourceID && (id.localID == path || (includingDescendants && id.localID.hasPrefix(path + "/")))
        }
    }

    private func removePlaybackData(matching matches: (MediaID) -> Bool) {
        if let currentItem, matches(currentItem.id) { suppressedProgressID = currentItem.id }
        recordStore.remove(matching: matches)
        history = recordStore.history
        savedProgressRevision += 1
    }

    /// Reconcile files deleted outside Vesper when returning to the app. A loss
    /// of permission alone is not evidence that a video was deleted.
    func pruneUnavailableHistory() {
        var missing = Set<MediaID>()
        let photoAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        for entry in history {
            switch entry.source.kind {
            case .local:
                guard let root = try? entry.source.localFolderURL() else { continue }
                let scoped = root.startAccessingSecurityScopedResource()
                defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                guard FileManager.default.isReadableFile(atPath: root.path) else { continue }
                let path = entry.mediaID.localID
                guard !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
                    missing.insert(entry.mediaID)
                    continue
                }
                do {
                    let values = try root.appendingPathComponent(path).resourceValues(forKeys: [.isRegularFileKey])
                    if values.isRegularFile != true { missing.insert(entry.mediaID) }
                } catch {
                    let failure = error as NSError
                    if failure.domain == NSCocoaErrorDomain,
                       [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(failure.code) {
                        missing.insert(entry.mediaID)
                    }
                }
            case .photos:
                if photoAccess == .authorized,
                   PHAsset.fetchAssets(withLocalIdentifiers: [entry.mediaID.localID], options: nil).count == 0 {
                    missing.insert(entry.mediaID)
                }
            case .emby: break
            }
        }
        if !missing.isEmpty { removePlaybackData { missing.contains($0) } }
    }

    private func embyResumePosition(for item: MediaItem, source: MediaSource,
                                    serverPosition: Double?, duration: Double?,
                                    priorities: [EmbyProgressSource] = EmbyProgressPriority.sources) async -> Double {
        for priority in priorities {
            guard !Task.isCancelled else { return 0 }
            let value: Double?
            switch priority {
            case .trakt:
                // Keep Trakt in the order even when disconnected, but make no request.
                guard playbackStatusService.isConnected else { continue }
                value = await playbackStatusService.resumePosition(for: item, source: source,
                                                                   duration: duration ?? 0)
            case .server:
                value = serverPosition
            case .local:
                value = recordStore.savedProgress(for: item.id)
            }
            if let position = EmbyProgressPriority.validPosition(value, duration: duration) { return position }
        }
        return 0
    }

    private func restoreProgressIfNeeded() {
        guard !progressRestored, canSeek else { return }
        progressRestored = true
        guard PlaybackPreferences.remembersProgress, externalFile == nil, let item = currentItem,
              duration > 0 else { return }
        let saved = recordStore.savedProgress(for: item.id)
        guard saved > 0, saved < duration - min(2, duration * 0.05) else { return }
        seek(to: saved, resume: isPlaying)
    }

    func mediaDetails(showsDetails: Bool = false) async -> PlaybackVideoDetails? {
        if showsDetails {
            guard canShowMediaDetails, let info = core.driver?.mediaInformation else { return nil }
            let url = core.playbackURL
            let bytes = url.flatMap { $0.isFileURL ? (try? $0.resourceValues(forKeys: [.fileSizeKey]))?.fileSize : nil }
            var technical = info.fields.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }
                .map { PlaybackDetailField(label: $0.key, value: $0.value) }
            if let container = info.container, !container.isEmpty {
                technical.append(.init(label: "容器格式", value: container))
            }
            return PlaybackVideoDetails(fileName: url?.isFileURL == true ? (externalFile?.name ?? url?.lastPathComponent ?? "") : "",
                                        dimensions: info.width > 0 && info.height > 0 ? "\(info.width) × \(info.height)" : nil,
                                        byteCount: bytes.flatMap { $0 > 0 ? $0 : nil }, synopsis: nil,
                                        sourceName: source?.name ?? VesperLocalization.string("外部视频"), technical: technical,
                                        duration: info.duration.isFinite && info.duration > 0 ? info.duration : nil)
        }
        if let source, source.kind == .emby, let item = currentItem {
            return try? await mediaCatalogService.details(for: item, source: source).video
        }
        guard let resource else { return nil }
        let token = generation
        let url = resource.url
        let asset = AVURLAsset(url: url)
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        var dimensions: String?
        if let track = tracks.first,
           let size = try? await track.load(.naturalSize),
           let transform = try? await track.load(.preferredTransform) {
            let transformed = size.applying(transform)
            dimensions = "\(Int(abs(transformed.width).rounded())) × \(Int(abs(transformed.height).rounded()))"
        }
        var technical: [PlaybackDetailField] = []
        technical.append(.init(label: "视频轨道数量", value: String(tracks.count)))
        if let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]) {
            if let date = values.creationDate { technical.append(.init(label: "创建时间", value: date.formatted())) }
            if let date = values.contentModificationDate { technical.append(.init(label: "修改时间", value: date.formatted())) }
        }
        for (index, track) in tracks.enumerated() {
            let prefix = "Video \(index + 1)"
            if let size = try? await track.load(.naturalSize), size.height != 0 {
                let transform = (try? await track.load(.preferredTransform)) ?? .identity
                let display = size.applying(transform)
                let w = Int(abs(display.width).rounded()), h = Int(abs(display.height).rounded())
                func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
                let divisor = max(1, gcd(w, h))
                technical.append(.init(label: "画面比例", value: "\(w / divisor):\(h / divisor)"))
            }
            if let rate = try? await track.load(.nominalFrameRate), rate > 0 { technical.append(.init(label: "帧率", value: String(format: "%.3f fps", rate))) }
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 { technical.append(.init(label: "视频码率", value: Self.bitRateLabel(Double(rate)))) }
            if let descriptions = try? await track.load(.formatDescriptions) {
                for format in descriptions {
                    technical.append(.init(label: "视频编码", value: "\(prefix) · \(Self.codecName(format))"))
                    technical += Self.videoColorDetails(format)
                    let size = CMVideoFormatDescriptionGetPresentationDimensions(format, usePixelAspectRatio: true, useCleanAperture: true)
                    if size.width > 0 && size.height > 0 { technical.append(.init(label: "显示尺寸", value: "\(Int(size.width)) × \(Int(size.height))")) }
                }
            }
        }
        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        technical.append(.init(label: "音轨数量", value: String(audioTracks.isEmpty ? core.snapshot.audio.count : audioTracks.count)))
        for (index, track) in audioTracks.enumerated() {
            let prefix = "Audio \(index + 1)"
            if let language = try? await track.load(.languageCode) { technical.append(.init(label: "音频语言", value: "\(prefix) · \(language)")) }
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 { technical.append(.init(label: "音频码率", value: Self.bitRateLabel(Double(rate)))) }
            if let descriptions = try? await track.load(.formatDescriptions) {
                for format in descriptions {
                    technical.append(.init(label: "音频编码", value: "\(prefix) · \(Self.codecName(format))"))
                    technical += Self.audioLayoutDetails(format)
                    if let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                        technical.append(.init(label: "采样率", value: String(format: "%.0f Hz", stream.mSampleRate)))
                        technical.append(.init(label: "声道数", value: String(stream.mChannelsPerFrame)))
                        if stream.mBitsPerChannel > 0 { technical.append(.init(label: "音频位深", value: "\(stream.mBitsPerChannel) bit")) }
                    }
                }
            }
        }
        if let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, duration > 0 {
            technical.append(.init(label: "总码率", value: Self.bitRateLabel(Double(bytes) * 8 / duration)))
        }
        technical.append(.init(label: "容器格式", value: Self.containerName(url)))
        // Probe the source through the Aether driver; AVAsset alone
        // omits tracks for TS/MKV and must not report those as zero streams.
        if let probe = try? await Task.detached(priority: .utility, operation: { try AetherMediaProbe.inspect(url) }).value {
            let labels = Set(probe.fields.keys)
            technical.removeAll { labels.contains($0.label) }
            technical += probe.fields.sorted { $0.key < $1.key }.map { .init(label: $0.key, value: $0.value) }
            if let container = probe.container {
                technical.removeAll { $0.label == "容器格式" }
                technical.append(.init(label: "容器格式", value: container))
            }
            if probe.width > 0 && probe.height > 0 { dimensions = "\(probe.width) × \(probe.height)" }
        }
        var synopsis: String?
        if let metadata = try? await asset.load(.commonMetadata) {
            for item in metadata where item.commonKey == .commonKeyDescription {
                if let text = try? await item.load(.stringValue), !text.isEmpty {
                    synopsis = text
                    break
                }
            }
        }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        let fileName = externalFile?.name ?? (source?.kind == .local ? URL(fileURLWithPath: currentItem?.id.localID ?? "").lastPathComponent : currentItem?.title)
        guard generation == token else { return nil }
        return PlaybackVideoDetails(fileName: fileName ?? "", dimensions: dimensions,
                                    byteCount: values?.fileSize, synopsis: synopsis,
                                    sourceName: source?.name ?? VesperLocalization.string("外部视频"), technical: technical)
    }

    private static func bitRateLabel(_ bitsPerSecond: Double) -> String {
        guard bitsPerSecond.isFinite, bitsPerSecond > 0 else { return "—" }
        if bitsPerSecond >= 1_000_000 { return String(format: "%.2f Mbit/s", bitsPerSecond / 1_000_000) }
        if bitsPerSecond >= 1_000 { return String(format: "%.1f kbit/s", bitsPerSecond / 1_000) }
        return String(format: "%.0f bit/s", bitsPerSecond)
    }

    private static func containerName(_ url: URL) -> String {
        if url.isFileURL, let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: 64) {
                let bytes = Array(data)
                if bytes.count >= 12, String(bytes: bytes[4..<8], encoding: .ascii) == "ftyp" {
                    return String(bytes: bytes[8..<12], encoding: .ascii) == "qt  " ? "QuickTime / MOV" : "ISO BMFF / MP4"
                }
                if bytes.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return "Matroska / WebM" }
                if bytes.starts(with: Array("FLV".utf8)) { return "FLV" }
                if bytes.starts(with: Array("OggS".utf8)) { return "Ogg" }
                if bytes.first == 0x47 { return "MPEG-TS" }
                if bytes.count >= 12, String(bytes: bytes[8..<12], encoding: .ascii) == "AVI " { return "AVI" }
            }
        }
        return url.pathExtension.isEmpty ? "—" : url.pathExtension.uppercased()
    }

    private static func videoColorDetails(_ format: CMFormatDescription) -> [PlaybackDetailField] {
        let extensions = (CMFormatDescriptionGetExtensions(format) as? [String: Any]) ?? [:]
        var fields: [PlaybackDetailField] = []
        let transfer = String(describing: extensions["TransferFunction"] ?? "")
        let codec = codecName(format)
        let range: String
        if ["dvhe", "dvh1", "dva1", "dvav"].contains(codec) { range = "Dolby Vision" }
        else if transfer.contains("2084") { range = "HDR (PQ / HDR10)" }
        else if transfer.contains("HLG") { range = "HDR (HLG)" }
        else { range = "SDR" }
        fields.append(.init(label: "动态范围", value: range))
        for (key, label) in [("ColorPrimaries", "色彩原色"), ("TransferFunction", "传递函数"), ("YCbCrMatrix", "色彩矩阵"), ("BitsPerComponent", "视频位深"), ("FullRangeVideo", "全范围色彩")] {
            if let value = extensions[key] { fields.append(.init(label: label, value: String(describing: value))) }
        }
        return fields
    }

    private static func audioLayoutDetails(_ format: CMFormatDescription) -> [PlaybackDetailField] {
        var layoutSize = 0
        guard let layout = CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &layoutSize) else { return [] }
        var name: CFString?
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutName, UInt32(layoutSize), layout, &size, &name)
        let value = status == noErr ? name.map { $0 as String } : nil
        return [.init(label: "声道布局", value: value ?? String(format: "0x%08X", layout.pointee.mChannelLayoutTag))]
    }

    private static func codecName(_ description: CMFormatDescription) -> String {
        let code = CMFormatDescriptionGetMediaSubType(description)
        let bytes: [UInt8] = [UInt8((code >> 24) & 255), UInt8((code >> 16) & 255), UInt8((code >> 8) & 255), UInt8(code & 255)]
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? String(code)
    }

    func progress(for item: MediaItem) -> Double {
        if item.id == currentItem?.id { return currentTime }
        return recordStore.savedProgress(for: item.id)
    }

    func queueInfo(for item: MediaItem) async -> PlaybackQueueInfo {
        guard let source, source.id == item.id.sourceID else { return .init() }
        if source.kind == .emby { return .init(duration: item.duration ?? 0) }
        if source.kind == .photos {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.id.localID], options: nil).firstObject else { return .init() }
            PlayerQueueDiagnostic.write("photos.metadata.begin id=\(item.id.localID) authorization=\(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue)")
            let bytes = await PhotoVideoFileSizeRequest().load(asset)
            PlayerQueueDiagnostic.write("photos.metadata.end id=\(item.id.localID) duration=\(asset.duration) bytes=\(bytes ?? -1)")
            return .init(duration: asset.duration.isFinite ? asset.duration : 0, dimensions: "\(asset.pixelWidth) × \(asset.pixelHeight)", byteCount: bytes)
        }
        guard source.kind == .local, let resource = try? await PlaybackResourceResolver().resolve(item, source: source) else { return .init() }
        defer { resource.release() }
        let asset = AVURLAsset(url: resource.url)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        var dimensions: String?
        if let track = tracks.first, let size = try? await track.load(.naturalSize) {
            let transform = (try? await track.load(.preferredTransform)) ?? .identity
            let size = size.applying(transform)
            dimensions = "\(Int(abs(size.width))) × \(Int(abs(size.height)))"
        }
        let bytes = try? resource.url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        return .init(duration: duration.isFinite ? duration : 0, dimensions: dimensions, byteCount: bytes)
    }

    func setPlaybackRate(_ rate: Float) {
        guard [Float(0.5), 0.75, 1, 1.25, 1.5, 2].contains(rate) else { return }
        playbackRate = rate
        core.configure(engineConfiguration)
    }

    func toggleFill() {
        fillsScreen.toggle()
        if !isPictureInPictureActive { restoreVideoContentMode() }
    }

    func playQueued(_ item: MediaItem) {
        guard let source, queue.contains(where: { $0.id == item.id }) else { return }
        load(item, source: source, decoder: currentDecoder)
    }

    func selectAudio(_ id: Int32) {
        guard let key = trackIDs.first(where: { $0.value == id })?.key else { return }
        core.selectAudio(key)
        refreshTracks()
    }
    func selectSubtitle(_ id: Int32?) {
        let key: String?
        if let id {
            guard let mapped = trackIDs.first(where: { $0.value == id })?.key else { return }
            key = mapped
        } else {
            key = nil
        }
        liveCaptions.disable()
        core.selectSubtitle(key)
        refreshTracks()
    }
    private func uiTrackID(_ id: String) -> Int32 {
        if let value = trackIDs[id] { return value }
        let value = nextTrackID; nextTrackID += 1; trackIDs[id] = value; return value
    }
    private func refreshTracks(using snapshot: EngineSnapshot? = nil) {
        let state = snapshot ?? core.driver?.snapshot ?? core.snapshot
        let audioTarget = core.restoringAudioID
        let subtitleTarget = core.restoringSubtitleID
        let audio = state.audio.map { track in
            PlaybackTrack(id: uiTrackID(track.id), name: track.name,
                          isSelected: audioTarget.map { $0 == track.id } ?? track.selected)
        }
        let subtitlesOff = core.subtitlesExplicitlyOff
        let subtitles = state.subtitles.map { track in
            PlaybackTrack(id: uiTrackID(track.id), name: track.name,
                          isSelected: !subtitlesOff && (subtitleTarget.map { $0 == track.id }
                              ?? (core.subtitleRestoreStatus == .none && track.selected)))
        }
        if audioTracks != audio { audioTracks = audio }
        if subtitleTracks != subtitles { subtitleTracks = subtitles }
        let selected = subtitles.first(where: { $0.isSelected })?.id
        if selectedSubtitleID != selected { selectedSubtitleID = selected }
        if subtitlesExplicitlyOff != subtitlesOff { subtitlesExplicitlyOff = subtitlesOff }
        if audioRestoreStatus != core.audioRestoreStatus { audioRestoreStatus = core.audioRestoreStatus }
        if subtitleRestoreStatus != core.subtitleRestoreStatus { subtitleRestoreStatus = core.subtitleRestoreStatus }
    }
    private func cancelNextPreparation(discardBytes: Bool = true) {
        nextPreparation?.cancel()
        nextPreparation = nil
        nextPreparationID = nil
        if let driver = preparedNext?.driver {
            Task { await driver.shutdown() }
        }
        preparedNext?.resource.release()
        preparedNext = nil
        if discardBytes { AetherSourcePrewarm.discard() }
    }

    private func refreshSkipMarkers() {
        guard let item = currentItem, let source, source.kind == .emby, resource != nil else { return }
        guard EmbySkipSettings.introEnabled || EmbySkipSettings.outroEnabled else {
            skipLookupTask?.cancel(); skipLookupTask = nil; skipLookupIdentity = nil; skipMarkers = .empty
            return
        }
        let resourceDuration = resource?.duration ?? 0
        let knownDuration = resourceDuration > 0 ? resourceDuration : duration
        guard knownDuration.isFinite, knownDuration > 0, knownDuration < Double(Int64.max) / 1000 else { return }
        let identity = skipMarkerIdentity(for: item, mediaSourceID: resource?.embyMediaSourceID,
                                          duration: knownDuration)
        guard identity != skipLookupIdentity else { return }
        skipLookupTask?.cancel()
        skipLookupIdentity = identity
        skipMarkers = .empty
        let token = generation
        var target = item
        target.embyMediaSourceID = resource?.embyMediaSourceID ?? item.embyMediaSourceID
        skipLookupTask = Task { [weak self] in
            let markers = await EmbySkipLookup.shared.markers(for: target, source: source, duration: knownDuration)
            guard !Task.isCancelled, let self, self.generation == token, self.skipLookupIdentity == identity else { return }
            self.skipMarkers = markers
            self.log("[IntroOutro] 播放器应用标记，片头段数=\(markers.intros.count)，片尾起点=\(markers.creditsStart.map { String($0) } ?? "无")，时长=\(knownDuration)")
            self.skipLookupTask = nil
        }
    }

    private func skipMarkerIdentity(for item: MediaItem, mediaSourceID: String?, duration: Double) -> String {
        let configuration = UserDefaults.standard.string(forKey: EmbySkipSettings.databasesKey) ?? ""
        return "\(item.id.localID)|\(mediaSourceID ?? "")|\(Int(duration))|\(EmbySkipSettings.introEnabled)|\(EmbySkipSettings.outroEnabled)|\(configuration)"
    }

    private var nextEpisodePreloadPosition: Double {
        let fraction = Double(EmbyPreloadCacheSettings.nextPercent) / 100
        guard UserDefaults.standard.bool(forKey: EmbySkipSettings.bodyPreloadKey) else { return duration * fraction }
        return skipMarkers.preloadPosition(duration: duration, fraction: fraction,
                                          introEnabled: EmbySkipSettings.introEnabled, outroEnabled: EmbySkipSettings.outroEnabled)
    }

    /// Automatic actions never run while scrubbing, paused, loading or on a non-Emby source.
    private func applySkipMarkers() -> Bool {
        guard !awaitingSourceAuthentication, source?.kind == .emby, isPlaying, !isLoading,
              !isSeeking, !seekInFlight, duration > 0 else { return false }
        if EmbySkipSettings.introEnabled, canSeek,
           let interval = skipMarkers.intros.first(where: { currentTime >= $0.start && currentTime < $0.end && !skippedIntroEnds.contains($0.end) }),
           interval.end < duration {
            skippedIntroEnds.insert(interval.end)
            log("[IntroOutro] 自动跳过片头，当前位置=\(currentTime)，区间=\(interval.start)-\(interval.end)，目标=\(interval.end)")
            seek(to: interval.end, resume: true)
            automaticSkipNotice = AutomaticSkipNotice(kind: .intro)
        }
        if EmbySkipSettings.outroEnabled, !skippedCredits,
           hasNext || canSeek,
           let start = skipMarkers.creditsStart, start < duration, currentTime >= start {
            skippedCredits = true
            recordPlaybackHistory(skippingCredits: true)
            if hasNext {
                log("[IntroOutro] 自动跳过片尾，当前位置=\(currentTime)，片尾起点=\(start)，切换下一集")
                if let source, let nextQueueItem {
                    playNext(nextQueueItem, source: source, automaticEpisodeAdvance: true)
                }
            } else {
                let target = max(0, duration - 1)
                log("[IntroOutro] 自动跳过片尾，当前位置=\(currentTime)，片尾起点=\(start)，无下一集，目标=\(target)")
                seek(to: target, resume: true)
            }
            automaticSkipNotice = AutomaticSkipNotice(kind: .outro)
            return true
        }
        return false
    }

    private func prepareNextEpisodeIfNeeded() {
        if UserDefaults.standard.bool(forKey: EmbySkipSettings.bodyPreloadKey), skipLookupTask != nil { return }
        guard !awaitingSourceAuthentication, isPlaying, !isLoading, !isSeeking,
              duration > 0, currentTime >= nextEpisodePreloadPosition,
              let source, source.kind == .emby, let item = currentItem, item.embyItemType == "Episode",
              let index = queue.firstIndex(where: { $0.id == item.id }), index + 1 < queue.count,
              queue[index + 1].embyItemType == "Episode",
              attemptedNextForGeneration != generation,
              Date().timeIntervalSince(lastNextPolicyAttempt) >= 5 else { return }
        lastNextPolicyAttempt = Date()
        attemptedNextForGeneration = generation
        let target = queue[index + 1]
        let token = generation
        nextPreparationID = target.id
        nextPreparation = Task { [weak self] in
            guard let self else { return }
            guard await EmbyPreloadCacheSettings.allowsNextEpisode(), !Task.isCancelled,
                  self.generation == token else {
                if self.generation == token { self.attemptedNextForGeneration = nil }
                return
            }
            var resolved: ResolvedPlaybackResource?
            var resumePositionTask: Task<Double, Never>?
            var skipMarkersTask: Task<EmbySkipMarkers, Never>?
            var preparedDriver: AetherDriver?
            var retained = false
            defer {
                if !retained {
                    resumePositionTask?.cancel()
                    skipMarkersTask?.cancel()
                    if let preparedDriver { Task { await preparedDriver.shutdown() } }
                    resolved?.release()
                }
            }
            do {
                let currentSourceID = self.resource?.embyMediaSourceID ?? item.embyMediaSourceID
                let current = try? await mediaCatalogService.detailMetadata(for: item, source: source)
                try Task.checkCancellation()
                let metadata = try await mediaCatalogService.detailMetadata(for: target, source: source)
                let currentVersion = current?.mediaVersions.first(where: { $0.id == currentSourceID })
                    ?? current?.mediaVersions.first
                let best = EmbyVersionMatcher.closest(to: currentVersion, in: metadata.mediaVersions)
                var selected = target
                selected.embyMediaSourceID = best?.id
                let resource = try await PlaybackResourceResolver().resolve(selected, source: source)
                resolved = resource
                selected.embyMediaSourceID = resource.embyMediaSourceID ?? selected.embyMediaSourceID
                try Task.checkCancellation()
                let progressPriority = EmbyProgressPriority.sources
                let resumeItem = selected
                let resumeResource = resource
                let markerDuration = resumeResource.duration ?? resumeItem.duration ?? 0
                let markerIdentity = markerDuration.isFinite && markerDuration > 0
                    ? self.skipMarkerIdentity(for: resumeItem, mediaSourceID: resumeResource.embyMediaSourceID,
                                              duration: markerDuration)
                    : ""
                resumePositionTask = Task { @MainActor in
                    await self.embyResumePosition(for: resumeItem, source: source,
                                                  serverPosition: resumeResource.resumePosition,
                                                  duration: resumeResource.duration ?? resumeItem.duration,
                                                  priorities: progressPriority)
                }
                skipMarkersTask = Task {
                    await EmbySkipLookup.shared.markers(for: resumeItem, source: source,
                                                        duration: markerDuration)
                }
                // Keep speculative reads small; this is separate from the playing session budget.
                let sessionCacheLimit = await EmbyPreloadCacheSettings.currentLimitBytes()
                let budget = min(8 * 1024 * 1024, sessionCacheLimit)
                if resource.url.pathExtension.lowercased() != "m3u8" {
                    _ = await AetherSourcePrewarm.prepare(url: resource.url, headers: resource.headers,
                                                          byteBudget: budget)
                    try Task.checkCancellation()
                }
                let policy = Task { @MainActor in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        let allowed = await EmbyPreloadCacheSettings.allowsNextEpisode()
                        guard !Task.isCancelled, self.generation == token else { return }
                        guard allowed else { self.cancelNextPreparation(); return }
                    }
                }
                defer { policy.cancel() }
                let driver = AetherDriver()
                do {
                    var configuration = self.engineConfiguration
                    configuration.decoder = self.currentDecoder == .software ? .software : .hardware
                    configuration.position = 0
                    configuration.autoplay = false
                    configuration.muted = true
                    configuration.automaticPiP = false
                    configuration.requestHeaders = resource.headers
                    configuration.externalSubtitles = resource.externalSubtitles
                    configuration.preloadCacheLimitBytes = sessionCacheLimit
                    try await driver.load(url: resource.url, configuration: configuration)
                    driver.pause()
                    preparedDriver = driver
                } catch {
                    await driver.shutdown()
                    self.log("下一集播放器预载失败，将在切集时正常打开：\(error.localizedDescription)")
                }
                try Task.checkCancellation()
                guard self.generation == token, self.nextPreparationID == target.id else { return }
                guard let skipMarkersTask else { return }
                let preparedMarkers = await skipMarkersTask.value
                try Task.checkCancellation()
                guard let resumePositionTask else { return }
                let preparedResumePosition = await resumePositionTask.value
                try Task.checkCancellation()
                guard self.generation == token, self.nextPreparationID == target.id else { return }
                self.preparedNext = (selected, source.id, resource,
                                     progressPriority: progressPriority, resumePosition: preparedResumePosition,
                                     skipIdentity: markerIdentity, skipMarkers: preparedMarkers,
                                     driver: preparedDriver)
                retained = true
                // Keep the warm until consumed, stopped, replaced, or disallowed by network policy.
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1))
                    guard self.generation == token else { return }
                    let allowed = await EmbyPreloadCacheSettings.allowsNextEpisode()
                    guard !Task.isCancelled, self.generation == token else { return }
                    guard allowed else { self.cancelNextPreparation(); return }
                }
            } catch {
                // Preloading is best-effort; playback errors belong only to the active video.
                if self.generation == token { self.cancelNextPreparation() }
            }
        }
    }

    func next() {
        guard let source, let nextQueueItem else { return }
        playNext(nextQueueItem, source: source)
    }

    private func playNext(_ item: MediaItem, source: MediaSource, automaticEpisodeAdvance: Bool = false) {
        load(item, source: source, decoder: currentDecoder,
             automaticEpisodeAdvance: automaticEpisodeAdvance, advancingQueue: true)
    }

    private func advanceAfterEpisodeEnd() -> Bool {
        guard hasLoadedMedia, !isLoading, !isSeeking,
              !appIsInBackground || PlaybackPreferences.backgroundEnabled,
              let source, source.kind == .emby,
              let currentItem, currentItem.id.sourceID == source.id, currentItem.embyItemType == "Episode",
              let nextQueueItem, nextQueueItem.id != currentItem.id,
              nextQueueItem.id.sourceID == source.id, nextQueueItem.embyItemType == "Episode" else { return false }
        log("单集播放结束，自动切换下一集，background=\(appIsInBackground)")
        playNext(nextQueueItem, source: source, automaticEpisodeAdvance: true)
        return true
    }

    private func endEpisodeHandoff() {
        guard episodeHandoff != .invalid else { return }
        UIApplication.shared.endBackgroundTask(episodeHandoff)
        episodeHandoff = .invalid
    }

    func retry() {
        guard let currentItem else { return }
        load(currentItem, source: source, decoder: currentDecoder)
    }

    private func refreshPlaybackSubtitle(for item: MediaItem, source: MediaSource?, token: UUID) {
        playbackSubtitleTask?.cancel()
        playbackSubtitleTask = nil
        // Emby version names are file labels, not the episode's display context.
        playbackSubtitle = item.embyItemType == "Movie" ? item.title : (item.embyItemType == nil ? item.subtitle : nil)
        guard item.embyItemType == "Episode", let source, source.kind == .emby else { return }
        let catalog = mediaCatalogService
        playbackSubtitleTask = Task { [weak self] in
            guard let metadata = try? await catalog.detailMetadata(for: item, source: source),
                  !Task.isCancelled else { return }
            var parts: [String] = []
            if let series = metadata.series {
                parts.append(series.title)
                var count = series.embyPresentation?.seasonCount
                if count == nil {
                    count = try? await catalog.seriesSeasonCount(for: series, source: source)
                }
                guard !Task.isCancelled else { return }
                if (count ?? 0) > 1 || (metadata.seasonNumber ?? 0) > 1,
                   let season = metadata.seasonNumber {
                    parts.append(season == 0 ? VesperLocalization.string("特别篇") : VesperLocalization.localized("第\(season)季"))
                }
            }
            if let episode = metadata.episodeNumber {
                parts.append(VesperLocalization.localized("第\(episode)集"))
            }
            guard let self, !Task.isCancelled, self.generation == token else { return }
            self.playbackSubtitle = parts.isEmpty ? nil : parts.joined(separator: " · ")
            self.updateNowPlaying(force: true)
        }
    }

    func stop() {
        stop(savePlaybackRecord: true)
    }

    private func stop(savePlaybackRecord: Bool) {
        hasLoadedMedia = false
        playbackSubtitleTask?.cancel()
        playbackSubtitleTask = nil
        playbackSubtitle = nil
        traktReporter.finish(reportStop: savePlaybackRecord)
        if savePlaybackRecord {
            saveProgress()
            recordPlaybackHistory(finalizing: true)
        }
        cancelNextPreparation()
        skipLookupTask?.cancel()
        skipLookupTask = nil
        request?.cancel()
        request = nil
        generation = UUID()
        endEpisodeHandoff()
        tearDownPlayer(reportStop: savePlaybackRecord)
        currentItem = nil
        awaitingSourceAuthentication = false
        hasDeferredProtectedPlayerRestoration = false
        resetNowPlaying(releaseSession: true)
        source = nil
        externalFile = nil
        queue = []
        currentTime = 0
        duration = 0
        isLoading = false
        errorMessage = nil
        isPresented = false
        let stoppedGeneration = generation
        Task { [weak self] in
            await self?.core.waitUntilRetired()
            guard let self, self.generation == stoppedGeneration, self.currentItem == nil else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func tearDownPlayer(reportStop: Bool = true, keepingPictureInPicture: Bool = false,
                                preserveLiveCaptions: Bool = false) {
        if preserveLiveCaptions { liveCaptions.suspend() } else { liveCaptions.disable() }
        downloadSpeedSampler = DownloadSpeedSampler()
        downloadBytesPerSecond = nil
        pipStartTask?.cancel(); pipStartTask = nil
        decoderChange?.cancel(); decoderChange = nil; requestedDecoder = nil
        if !keepingPictureInPicture {
            replacingPictureInPictureItem = false
            pipController?.delegate = nil
            core.stopPiP()
            pipObservation = nil
            pipConfigurationObservation = nil
            pipController = nil
            isPictureInPicturePossible = false
            isPictureInPictureActive = false
            restorePiPCompletion?(false)
            restorePiPCompletion = nil
            restoringPiP = false
            let retirement = core.shutdown()
            let retiringEmbySession = embySession
            let retiringResource = resource
            Task {
                await retirement.value
                if let ending = retiringEmbySession?.finish(reportStop: reportStop) { await ending.value }
                retiringResource?.release()
            }
            videoView?.removeFromSuperview()
            videoView = nil
        }
        pendingSeek = nil
        seekResumeIntent = nil
        seekInFlight = false
        seekLanding = nil
        embySession = nil
        videoSize = nil
        trackIDs = [:]
        resource = nil
        selectedSubtitleID = nil
        audioRestoreStatus = .none
        subtitleRestoreStatus = .none
        subtitlesExplicitlyOff = false
        audioTracks = []
        subtitleTracks = []
        bufferedTime = 0
        bufferedRanges = []
        isSeeking = false
        isPlaying = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private var engineConfiguration: EngineConfiguration {
        var value = EngineConfiguration()
        value.decoder = currentDecoder == .software ? .software : .hardware
        value.position = currentTime; value.autoplay = isPlaying
        value.rate = playbackRate; value.muted = isMuted; value.fillsScreen = fillsScreen
        value.headphoneSpatialAudio = PlaybackPreferences.headphoneSpatialAudio
        value.backgroundEnabled = PlaybackPreferences.backgroundEnabled
        value.automaticPiP = automaticallyStartsPictureInPicture
        value.subtitleFontSize = subtitleSize
        value.requestHeaders = resource?.headers ?? [:]
        value.externalSubtitles = resource?.externalSubtitles ?? []
        return value
    }
    private var nowPlayingArtworkTask: Task<Void, Never>?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var requestedNowPlayingArtwork = false
    private var nowPlayingProtectedSources: Set<UUID> = []
    private var nowPlayingIsPrivate = false
    private var nowPlayingSession: MPNowPlayingSession?
    private weak var nowPlayingAVPlayer: AVPlayer?
    private var nowPlayingCommandRegistration = UUID()
    private var nowPlayingInfoCenter: MPNowPlayingInfoCenter {
        nowPlayingSession?.nowPlayingInfoCenter ?? .default()
    }
    private var nowPlayingCommandTargets: [(command: MPRemoteCommand, target: Any)] = []
    private var lastNowPlayingCapabilities: String?
    private var lastNowPlayingUpdate = Date.distantPast
    private var lastNowPlayingRate: Float?
    private var lastNowPlayingDuration: TimeInterval = -1
    private var lastNowPlayingPosition: TimeInterval = -1

    func updateNowPlayingProtectedSources(_ sourceIDs: Set<UUID>) {
        nowPlayingProtectedSources = sourceIDs
        updateNowPlaying()
    }

    private func resetNowPlaying(releaseSession: Bool = false) {
        nowPlayingArtworkTask?.cancel()
        nowPlayingArtworkTask = nil
        nowPlayingArtwork = nil
        requestedNowPlayingArtwork = false
        clearNowPlayingPublication()
        if releaseSession {
            nowPlayingSession = nil
            nowPlayingAVPlayer = nil
        }
    }

    private func clearNowPlayingPublication() {
        nowPlayingCommandRegistration = UUID()
        for (command, target) in nowPlayingCommandTargets {
            command.isEnabled = false
            command.removeTarget(target)
        }
        nowPlayingCommandTargets.removeAll()
        if lastNowPlayingRate != nil { nowPlayingInfoCenter.nowPlayingInfo = nil }
        lastNowPlayingRate = nil
        lastNowPlayingCapabilities = nil
    }

    private func bindNowPlayingToCurrentPlayer() {
        let player = core.driver?.nowPlayingAVPlayer
        guard nowPlayingAVPlayer !== player || (player == nil && nowPlayingSession != nil) else { return }
        clearNowPlayingPublication()
        nowPlayingSession = nil
        nowPlayingAVPlayer = player
        if let player {
            let session = MPNowPlayingSession(players: [player])
            // Publish the app timeline, which can include an Emby transcoding offset.
            session.automaticallyPublishesNowPlayingInfo = false
            nowPlayingSession = session
        }
    }

    private func hidesNowPlayingDetails(for item: MediaItem) -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: AppLock.enabledKey) else { return false }
        return defaults.string(forKey: AppLock.scopeKey) != "source"
            || nowPlayingProtectedSources.contains(item.id.sourceID)
    }

    private func updateNowPlaying(force: Bool = false) {
        guard let item = currentItem else { return }
        if errorMessage != nil {
            if lastNowPlayingRate != nil || nowPlayingSession != nil {
                resetNowPlaying(releaseSession: true)
            }
            return
        }
        guard hasLoadedMedia else { return }
        if !core.isTransitioning { bindNowPlayingToCurrentPlayer() }
        let hidesDetails = hidesNowPlayingDetails(for: item)
        let privacyChanged = nowPlayingIsPrivate != hidesDetails
        if privacyChanged {
            nowPlayingIsPrivate = hidesDetails
            nowPlayingArtworkTask?.cancel()
            nowPlayingArtworkTask = nil
            nowPlayingArtwork = nil
            requestedNowPlayingArtwork = false
        }
        let available = !isLoading && canControl
        let canStartPlayback = !appIsInBackground || PlaybackPreferences.backgroundEnabled
        let seekable = available && canSeek
        if !hidesDetails && !requestedNowPlayingArtwork && !isLoading {
            loadNowPlayingArtwork(for: item)
        }
        updateNowPlayingCommands(available: available, canStartPlayback: canStartPlayback, seekable: seekable)

        let now = Date()
        let rate: Float = isPlaying && !isLoading && !isSeeking ? playbackRate : 0
        let position = currentTime.isFinite ? max(0, currentTime) : 0
        let total = duration.isFinite ? max(0, duration) : 0
        let route = nowPlayingSession == nil ? "shared" : "AVPlayer"
        let capabilities = "route=\(route) redacted=\(hidesDetails) durationKnown=\(total > 0) controls=\(available) resume=\(available && canStartPlayback) seek=\(seekable)"
        let capabilitiesChanged = lastNowPlayingCapabilities != capabilities
        if capabilitiesChanged {
            log("Now Playing \(capabilities)")
            lastNowPlayingCapabilities = capabilities
        }
        guard force || capabilitiesChanged || privacyChanged || lastNowPlayingRate != rate || lastNowPlayingDuration != total
                || abs(position - lastNowPlayingPosition) > 2
                || (rate != 0 && now.timeIntervalSince(lastNowPlayingUpdate) >= 1) else { return }

        let shouldActivateSession = lastNowPlayingRate == nil || (rate > 0 && lastNowPlayingRate == 0)
        lastNowPlayingUpdate = now
        lastNowPlayingRate = rate
        lastNowPlayingDuration = total
        lastNowPlayingPosition = position
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: hidesDetails ? "Vesper" : item.title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: playbackRate,
        ]
        if !hidesDetails {
            if let playbackSubtitle, playbackSubtitle != item.title {
                info[MPMediaItemPropertyArtist] = playbackSubtitle
            }
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }
        if total > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = total
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = min(position, total)
        }
        nowPlayingInfoCenter.nowPlayingInfo = info
        if shouldActivateSession, let session = nowPlayingSession, !session.isActive {
            let registration = nowPlayingCommandRegistration
            session.becomeActiveIfPossible { @Sendable [weak self] activated in
                Task { @MainActor in
                    guard let self, self.nowPlayingCommandRegistration == registration else { return }
                    self.log("Now Playing AVPlayer active=\(activated)")
                }
            }
        }
    }

    private func loadNowPlayingArtwork(for item: MediaItem) {
        requestedNowPlayingArtwork = true
        let token = generation
        let source = source
        let external = externalFile
        nowPlayingArtworkTask = Task { [weak self] in
            let data: Data?
            if let source {
                data = await MediaThumbnailLoader.shared.load(item, source: source)
            } else if let external {
                data = await VideoImporter.shared.thumbnail(for: external)
            } else {
                return
            }
            guard let self, !Task.isCancelled, self.generation == token,
                  !self.hidesNowPlayingDetails(for: item),
                  let data, let image = UIImage(data: data) else { return }
            self.nowPlayingArtwork = Self.makeNowPlayingArtwork(image, size: image.size)
            self.updateNowPlaying(force: true)
        }
    }

    // MediaPlayer can request the immutable image on a background queue.
    private nonisolated static func makeNowPlayingArtwork(_ image: UIImage, size: CGSize) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: size) { _ in image }
    }

    private enum NowPlayingAction: Sendable {
        case play, pause, toggle, seek, skipBackward, skipForward, next
    }

    private func updateNowPlayingCommands(available: Bool, canStartPlayback: Bool, seekable: Bool) {
        let commands = nowPlayingSession?.remoteCommandCenter ?? .shared()
        if nowPlayingCommandTargets.isEmpty {
            let handlers: [(MPRemoteCommand, NowPlayingAction)] = [
                (commands.playCommand, .play), (commands.pauseCommand, .pause),
                (commands.togglePlayPauseCommand, .toggle),
                (commands.changePlaybackPositionCommand, .seek),
                (commands.skipBackwardCommand, .skipBackward), (commands.skipForwardCommand, .skipForward),
                (commands.nextTrackCommand, .next),
            ]
            let registration = nowPlayingCommandRegistration
            for (command, action) in handlers {
                let target = command.addTarget { @Sendable [weak self] event in
                    let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
                    let interval = (event as? MPSkipIntervalCommandEvent)?.interval
                    Task { @MainActor in
                        guard let self, self.nowPlayingCommandRegistration == registration else { return }
                        self.handleNowPlayingAction(action, position: position, interval: interval)
                    }
                    return .success
                }
                nowPlayingCommandTargets.append((command, target))
            }
        }

        let intervals = [NSNumber(value: PlayerGesturePreferences.skipInterval)]
        if commands.skipBackwardCommand.preferredIntervals != intervals {
            commands.skipBackwardCommand.preferredIntervals = intervals
            commands.skipForwardCommand.preferredIntervals = intervals
        }
        setNowPlayingCommand(commands.playCommand, enabled: available && canStartPlayback)
        setNowPlayingCommand(commands.pauseCommand, enabled: available)
        setNowPlayingCommand(commands.togglePlayPauseCommand, enabled: available && (isPlaying || canStartPlayback))
        setNowPlayingCommand(commands.changePlaybackPositionCommand, enabled: seekable)
        setNowPlayingCommand(commands.skipBackwardCommand, enabled: seekable)
        setNowPlayingCommand(commands.skipForwardCommand, enabled: seekable)
        setNowPlayingCommand(commands.nextTrackCommand, enabled: available && canStartPlayback && hasNext)
    }

    private func setNowPlayingCommand(_ command: MPRemoteCommand, enabled: Bool) {
        if command.isEnabled != enabled { command.isEnabled = enabled }
    }

    private func handleNowPlayingAction(_ action: NowPlayingAction, position: TimeInterval?, interval: TimeInterval?) {
        guard currentItem != nil, !isLoading, canControl else { return }
        let canStartPlayback = !appIsInBackground || PlaybackPreferences.backgroundEnabled
        switch action {
        case .play:
            if !isPlaying && canStartPlayback { resumeFromNowPlaying() }
        case .pause:
            pause()
        case .toggle:
            if isPlaying { pause() }
            else if canStartPlayback { resumeFromNowPlaying() }
        case .seek:
            if let position { seekManually(to: position) }
        case .skipBackward, .skipForward:
            let seconds = interval ?? PlayerGesturePreferences.skipInterval
            seekManually(to: currentTime + (action == .skipForward ? seconds : -seconds))
        case .next:
            if canStartPlayback { next() }
        }
    }

    private func resumeFromNowPlaying() {
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            togglePlayback()
        } catch {
            log("Now Playing 恢复音频会话失败：\(error.localizedDescription)")
        }
    }

    private func syncCoreState() {
        let state = core.snapshot
        if !hasLoadedMedia && !core.isTransitioning {
            switch state.phase {
            case .playing, .paused, .ended: hasLoadedMedia = true
            default: break
            }
        }
        // Lifecycle notifications and engine teardown completion can arrive in
        // either order. Also check the first fresh snapshot after foreground.
        if state.requiresForegroundReload, restoreReleasedAetherSession(resume: core.requestedAutoplay) { return }
        let view = core.view
        if videoView !== view { videoView = view }
        if let info = core.driver?.mediaInformation,
           info.hasVideo, info.width > 0, info.height > 0 {
            let size = CGSize(width: CGFloat(info.width), height: CGFloat(info.height))
            if videoSize != size { videoSize = size }
        }
        if let actual = state.actualDecoder {
            let decoder: PlaybackDecoder = actual == .software ? .software : .hardware
            if decoder != currentDecoder, requestedDecoder == nil, !core.isTransitioning {
                playbackTransitionNotice = .init(message: "已自动切换至\(decoder.title)")
            }
            if currentDecoder != decoder { currentDecoder = decoder }
        }
        let loading = core.isTransitioning || state.phase == .loading
        if replacingPictureInPictureItem && !core.isTransitioning {
            replacingPictureInPictureItem = false
            if !state.pipActive {
                if !awaitingSourceAuthentication { isPresented = true }
                if isPictureInPictureActive { finishPictureInPicture() }
            }
        }
        if isLoading != loading { isLoading = loading }
        let playing = state.phase == .playing
        if isPlaying != playing { isPlaying = playing }
        if appIsInBackground && !PlaybackPreferences.backgroundEnabled && isPlaying { core.pause() }
        if !state.requiresForegroundReload && !isSeeking && !core.isTransitioning {
            if let landing = seekLanding {
                if abs(state.time - landing.time) < 1.5 || Date() >= landing.deadline { seekLanding = nil; currentTime = max(0, state.time) }
            } else {
                let nextTime = state.time.isFinite ? max(0, state.time) : 0
                if abs(currentTime - nextTime) > 0.01 { currentTime = nextTime }
            }
        }
        if !state.requiresForegroundReload && (!isLoading || state.duration > 0) {
            let total = [state.duration, resource?.duration ?? 0, currentItem?.duration ?? 0]
                .first { $0.isFinite && $0 > 0 } ?? 0
            if duration != total { duration = total }
        }
        let buffered = state.buffered.isFinite ? max(currentTime, state.buffered) : currentTime
        if bufferedTime != buffered { bufferedTime = buffered }
        if bufferedRanges != state.bufferedRanges { bufferedRanges = state.bufferedRanges }
        if case .failed(let message) = state.phase { errorMessage = message; isLoading = false }
        if state.phase == .ended {
            currentTime = duration; saveProgress(); recordPlaybackHistory()
        }
        embySession?.update(position: currentTime, paused: !isPlaying, rate: playbackRate,
                            remembersProgress: PlaybackPreferences.remembersProgress,
                            ready: !isLoading && (state.phase == .playing || state.phase == .paused || state.phase == .ended))
        traktReporter.update(item: currentItem, source: source, position: currentTime, duration: duration,
                             playing: isPlaying, ended: state.phase == .ended,
                             ready: !isLoading && !isSeeking && progressRestored &&
                                (state.phase == .playing || state.phase == .paused || state.phase == .ended))
        if state.phase == .ended {
            embySession?.finish()
            if advanceAfterEpisodeEnd() { return }
            if awaitingSourceAuthentication || (currentItem?.embyItemType == "Episode" && !hasNext) {
                stop()
                return
            }
        }
        refreshSkipMarkers()
        if applySkipMarkers() { return }
        prepareNextEpisodeIfNeeded()
        // Reuse this poll's snapshot instead of reading the engine a second time.
        refreshTracks(using: state)
        if !replacingPictureInPictureItem { configurePictureInPicture() }
        if isPictureInPicturePossible != state.pipPossible { isPictureInPicturePossible = state.pipPossible }
        restoreProgressIfNeeded()
        if Date().timeIntervalSince(lastProgressSave) >= 5 && !isSeeking { saveProgress() }
        if isPlaying && !isSeeking && Date().timeIntervalSince(lastHistorySave) >= 5 { recordPlaybackHistory() }
        if UIApplication.shared.isIdleTimerDisabled != isPlaying {
            UIApplication.shared.isIdleTimerDisabled = isPlaying
        }
        updateNowPlaying()
    }

    private func log(_ message: String) {
        AppLog.runtimeEntries.append("\(ISO8601DateFormatter().string(from: Date())) [Playback] \(EmbyAPIClient.redacted(message))")
    }
}

/// Photos invokes callbacks off the main actor. Resume a request exactly once,
/// including cancellation, without inheriting the session's actor isolation.
@MainActor
final class PhotoVideoFileSizeRequest {
    private var continuation: CheckedContinuation<Int?, Never>?
    private var requestID: PHImageRequestID?

    func load(_ asset: PHAsset, deliveryMode: PHVideoRequestOptionsDeliveryMode = .fastFormat,
              logsDiagnostics: Bool = true) async -> Int? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                self.continuation = continuation
                let options = PHVideoRequestOptions()
                options.isNetworkAccessAllowed = false
                options.deliveryMode = deliveryMode
                requestID = PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { @Sendable [weak self] avAsset, _, info in
                    let bytes = (avAsset as? AVURLAsset).flatMap { try? $0.url.resourceValues(forKeys: [.fileSizeKey]).fileSize }
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) == true
                    let error = (info?[PHImageErrorKey] as? NSError)?.code
                    let hasAsset = avAsset != nil
                    Task { @MainActor [weak self] in
                        if logsDiagnostics {
                            PlayerQueueDiagnostic.write("photos.metadata.callback asset=\(hasAsset) cancelled=\(cancelled) error=\(error.map(String.init) ?? "none")")
                        }
                        self?.finish(bytes)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let requestID = self.requestID { PHImageManager.default().cancelImageRequest(requestID) }
                self.finish(nil)
            }
        }
    }

    private func finish(_ bytes: Int?) {
        let pending = continuation
        continuation = nil
        requestID = nil
        pending?.resume(returning: bytes)
    }
}

/// Pick breaks only at real speech timestamps. A recognition run is not
/// necessarily a word: punctuation may have its own run, or no timing at all.
private enum CaptionPhrasing {
    struct Part {
        var text: String
        let start: CMTime
        var end: CMTime
    }

    static func width(_ text: String) -> Int {
        text.reduce(0) { $0 + (($1.unicodeScalars.first?.value ?? 0) >= 0x2e80 ? 2 : 1) }
    }

    static func split(_ parts: [Part]) -> [Part] {
        guard parts.count > 1 else { return parts }
        let widths = parts.map { width($0.text) }
        var wordBreaks = Set<Int>()
        // Most progressive updates fit on screen without a forced break.
        if widths.reduce(0, +) > 56 || (parts[parts.count - 1].end - parts[0].start).seconds > 5.0 {
            let text = parts.map(\.text).joined()
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = text
            let wordEnds = Set(tokenizer.tokens(for: text.startIndex..<text.endIndex).map(\.upperBound))
            var offset = text.startIndex
            for i in parts.indices {
                offset = text.utf8.index(offset, offsetBy: parts[i].text.utf8.count)
                if wordEnds.contains(offset) { wordBreaks.insert(i) }
            }
        }

        var output: [Part] = []
        var first = 0
        while first < parts.count {
            var cut = parts.count
            var size = 0
            var best: (index: Int, score: Int)?
            for i in first..<parts.count {
                size += widths[i]
                let duration = (parts[i].end - parts[first].start).seconds
                if i > first, size > 56 || duration > 5.0 {
                    cut = best?.index ?? i
                    break
                }
                guard i + 1 < parts.count else { break }
                let next = parts[i + 1]
                let gap = (next.start - parts[i].end).seconds
                let left = parts[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
                let right = next.text.drop(while: { $0.isWhitespace })
                guard let last = left.last(where: { !$0.isWhitespace && !"”’」』）)]\"".contains($0) }),
                      let head = right.first else { continue }
                let number = ".,，:：".contains(last) && left.dropLast().last?.isNumber == true && head.isNumber
                let abbreviation = last == "." && ["mr.", "mrs.", "dr.", "ms.", "e.g.", "i.e."].contains(left.lowercased())
                if gap >= 0.8 || ("。！？!?；;.".contains(last) && !number && !abbreviation) {
                    cut = i + 1
                    break
                }
                guard !number, !abbreviation else { continue }
                let clause = "，,：:、…—".contains(last)
                if size >= 22 && (gap >= 0.48 || (clause && duration >= 2.6)) {
                    cut = i + 1
                    break
                }
                // Prefer a clause or breath over a hard length cut. Leave room
                // for the trailing few words instead of orphaning them.
                let word = wordBreaks.contains(i) || next.text.first?.isWhitespace == true || parts[i].text.last?.isWhitespace == true
                let bonus = clause ? 48 : (gap >= 0.25 ? 32 : (word ? 16 : 0))
                let score = bonus - abs(size - 40) - (size < 14 && duration < 1.2 ? 48 : 0)
                if score > (best?.score ?? Int.min) { best = (i + 1, score) }
            }
            let line = parts[first..<cut].map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
            output.append(Part(text: line, start: parts[first].start, end: parts[cut - 1].end))
            first = cut
        }
        return output
    }
}

/// Owns recognition independently from the playback engine and its native subtitles.
@MainActor @Observable
final class PlaybackLiveCaptions {
    private(set) var requestID = UUID()
    private(set) var locale: Locale?
    private(set) var translationTarget: Locale.Language?
    private(set) var translationLanguages: [Locale.Language] = []

    private(set) var translationInventoryReady = false
    private var translationSources: [Locale.Language: Locale.Language] = [:]

    func refreshTranslationLanguages(for source: Locale) async {
        guard locale == source else { return }
        translationInventoryReady = false
        let pairs = await Self.installedTranslationPairs(from: source.language)
        guard !Task.isCancelled, locale == source else { return }
        let sourceChanged = translationTarget.map { translationSources[$0] != pairs[$0] } ?? false
        translationSources = pairs
        translationLanguages = pairs.keys.sorted {
            Self.translationName($0).localizedStandardCompare(Self.translationName($1)) == .orderedAscending
        }
        translationInventoryReady = true
        if let translationTarget, pairs[translationTarget] == nil {
            selectTranslation(nil)
        } else if sourceChanged {
            translationRevision = UUID()
            translatedCues.removeAll()
            startTranslationWorker(replaying: Array(cues.suffix(3)))
        }
    }

    @concurrent
    private static func installedTranslationPairs(from source: Locale.Language) async -> [Locale.Language: Locale.Language] {
        let availability = LanguageAvailability()
        let languages = await availability.supportedLanguages
        // Speech can return a region-specific locale while Translation advertises
        // a base language. Match the script too so Chinese variants stay distinct.
        var sources = [source]
        for candidate in languages where candidate != source
            && candidate.languageCode == source.languageCode && candidate.script == source.script {
            sources.append(candidate)
        }
        var installed: [Locale.Language: Locale.Language] = [:]
        for target in languages {
            guard !Task.isCancelled else { return [:] }
            for candidate in sources {
                if await availability.status(from: candidate, to: target) == .installed {
                    installed[target] = candidate
                    break
                }
            }
        }
        return installed
    }

    static func translationName(_ language: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
    }

    func selectTranslation(_ target: Locale.Language?) {
        guard translationTarget != target, target.map({ translationLanguages.contains($0) }) ?? true else { return }
        translationTarget = target
        translationRevision = UUID()
        translatedCues.removeAll()
        startTranslationWorker(replaying: Array(cues.suffix(3)))
    }
    private(set) var message: String?
    private var cues: [Cue] = []
    private var translatedCues: [Cue] = []
    private var timeOrigin: Double?
    @ObservationIgnored private var stage = "availability"
    @ObservationIgnored private var revision = UUID()
    @ObservationIgnored private var recognition: Task<Void, Never>?
    @ObservationIgnored private var translationWorker: Task<Void, Never>?
    @ObservationIgnored private var translationQueue: AsyncStream<Cue>.Continuation?
    @ObservationIgnored private var translationRevision = UUID()
    @ObservationIgnored private weak var driver: AetherDriver?

    private struct Cue {
        let range: CMTimeRange
        let text: String
    }

    private struct CaptionTimeAnchor {
        let analyzerTime: Double
        let mediaTime: Double
    }

    private var timeAnchors: [CaptionTimeAnchor] = []

    private static func segment(_ text: AttributedString, in range: CMTimeRange, isFinal: Bool) -> [Cue] {
        var parts: [CaptionPhrasing.Part] = []
        var prefix = ""
        for run in text.runs {
            let fragment = String(text[run.range].characters)
            let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
            if let timing = run.audioTimeRange, timing.start.isNumeric, timing.end.isNumeric,
               timing.end > timing.start, trimmed.contains(where: { !$0.isPunctuation }) {
                if let last = parts.last, timing.start < last.end {
                    parts[parts.count - 1].text += prefix + fragment
                    parts[parts.count - 1].end = max(last.end, timing.end)
                } else {
                    parts.append(.init(text: prefix + fragment, start: timing.start, end: timing.end))
                }
                prefix = ""
            } else if parts.isEmpty || !prefix.isEmpty || trimmed.isEmpty || trimmed.first.map({ "“‘「『（([".contains($0) }) == true {
                prefix += fragment
            } else {
                parts[parts.count - 1].text += fragment
            }
        }
        if parts.isEmpty {
            guard range.start.isNumeric, range.end.isNumeric, range.end > range.start,
                  prefix.contains(where: { !$0.isWhitespace && !$0.isPunctuation }) else { return [] }
            parts.append(.init(text: prefix, start: range.start, end: range.end))
        } else {
            parts[parts.count - 1].text += prefix
        }
        return CaptionPhrasing.split(parts).compactMap { part in
            let line = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // A coarse partial must not hide other, already timed sentences.
            guard !line.isEmpty, isFinal || CaptionPhrasing.width(line) <= 56 else { return nil }
            return Cue(range: CMTimeRange(start: part.start, end: part.end), text: line)
        }
    }

    func text(at seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, !timeAnchors.isEmpty else { return nil }
        guard let anchor = timeAnchors.last(where: { $0.mediaTime <= seconds }) ?? timeAnchors.first else { return nil }
        let analyzerTime = anchor.analyzerTime + seconds - anchor.mediaTime
        let time = CMTime(seconds: analyzerTime, preferredTimescale: 48_000)
        guard let cue = cues.last(where: { $0.range.containsTime(time) }) else { return nil }
        guard translationTarget != nil else { return cue.text }
        // Keep captions visible while the first translation is being prepared.
        return translatedCues.last { $0.range == cue.range }?.text ?? cue.text
    }

    func enable(locale: Locale) {
        suspend()
        translationLanguages = []
        translationSources = [:]
        translationInventoryReady = false
        self.locale = locale
        requestID = UUID()
        message = VesperLocalization.string("正在准备实时字幕…")
    }

    func disable() {
        suspend()
        locale = nil
        translationTarget = nil
        translationLanguages = []
        translationSources = [:]
        translationInventoryReady = false
        message = nil
    }

    func suspend() {
        revision = UUID()
        recognition?.cancel()
        recognition = nil
        translationRevision = UUID()
        translationWorker?.cancel()
        translationWorker = nil
        translationQueue?.finish()
        translationQueue = nil
        self.driver?.stopCaptionAudio()
        self.driver = nil
        cues.removeAll()
        translatedCues.removeAll()
        timeOrigin = nil
        timeAnchors.removeAll()
        message = nil
    }

    func run(on driver: AetherDriver) async {
        guard !Task.isCancelled, let locale else { return }
        suspend()
        message = VesperLocalization.string("正在准备实时字幕…")
        let token = revision
        self.driver = driver
        let task = Task { @MainActor in
            do {
                var attempt = 0
                repeat {
                    try Task.checkCancellation()
                    guard revision == token else { return }
                    let needsRecovery = try await recognize(locale: locale, on: driver, token: token)
                    guard needsRecovery, driver.snapshot.phase == .playing else { break }
                    attempt += 1
                    guard attempt < 3 else {
                        message = VesperLocalization.string("实时字幕暂不可用")
                        AppLog.runtimeEntries.append("[LiveCaptions] recovery exhausted locale=\(locale.identifier)")
                        break
                    }
                    try await Task.sleep(for: .milliseconds(350))
                } while true
            } catch {
                guard !Task.isCancelled, revision == token else { return }
                let detail = error as NSError
                AppLog.runtimeEntries.append("[LiveCaptions] stage=\(stage) locale=\(locale.identifier) domain=\(detail.domain) code=\(detail.code)")
                message = (error as? CaptionFailure)?.message ?? VesperLocalization.string("实时字幕暂不可用")
            }
        }
        recognition = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard revision == token else { return }
        recognition = nil
        self.driver?.stopCaptionAudio()
        self.driver = nil
    }

    private func startTranslationWorker(replaying backlog: [Cue] = []) {
        translationWorker?.cancel()
        translationQueue?.finish()
        translationQueue = nil
        guard let target = translationTarget, let source = translationSources[target] else { return }
        let recognitionToken = revision
        let workerToken = translationRevision
        let (stream, continuation) = AsyncStream<Cue>.makeStream(bufferingPolicy: .bufferingNewest(4))
        translationQueue = continuation
        translationWorker = Task { @MainActor [weak self] in
            guard let self else { return }
            let translator = TranslationSession(installedSource: source, target: target)
            for await cue in stream {
                guard !Task.isCancelled, self.revision == recognitionToken,
                      self.translationRevision == workerToken, self.translationTarget == target else { return }
                do {
                    let output = try await translator.translate(cue.text)
                    guard !Task.isCancelled, self.revision == recognitionToken,
                          self.translationRevision == workerToken, self.translationTarget == target,
                          self.cues.contains(where: { $0.range == cue.range && $0.text == cue.text }) else { continue }
                    self.translatedCues.removeAll { $0.range == cue.range }
                    self.translatedCues.append(Cue(range: cue.range, text: output.targetText))
                    if self.translatedCues.count > 64 { self.translatedCues.removeFirst() }
                } catch {
                    guard !Task.isCancelled, self.revision == recognitionToken,
                          self.translationRevision == workerToken else { return }
                    let detail = error as NSError
                    AppLog.runtimeEntries.append("[LiveCaptions] stage=translate domain=\(detail.domain) code=\(detail.code)")
                }
            }
        }
        for cue in backlog { continuation.yield(cue) }
    }

    @MainActor private final class CaptionInputState {
        var interrupted = false
    }

    private struct CaptionFailure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private func recognize(locale: Locale, on driver: AetherDriver, token: UUID) async throws -> Bool {
        stage = "availability"
        guard SpeechTranscriber.isAvailable else { throw CaptionFailure(VesperLocalization.string("此设备不支持实时字幕")) }
        let transcriber = LiveCaptionModels.transcriber(for: locale)
        if timeOrigin == nil { message = VesperLocalization.string("正在准备实时字幕…") }
        stage = "language-model"
        guard await LiveCaptionModels.isInstalled(transcriber) else {
            await LiveCaptionModels.shared.refresh()
            throw CaptionFailure(VesperLocalization.string("请先在字幕设置下载语言模型"))
        }
        try Task.checkCancellation()
        stage = "audio-format"
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw CaptionFailure(VesperLocalization.string("无法准备字幕音频格式"))
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        stage = "prepare-analyzer"
        try await analyzer.prepareToAnalyze(in: format)
        try Task.checkCancellation()
        let converter = CaptionPCMConverter(target: format)
        cues.removeAll()
        translatedCues.removeAll()
        timeOrigin = nil
        timeAnchors.removeAll()
        startTranslationWorker()
        stage = "install-audio-tap"
        guard let next = driver.startCaptionAudio() else {
            throw CaptionFailure(VesperLocalization.string("当前音轨无法提供实时字幕音频"))
        }
        defer {
            if revision == token { driver.stopCaptionAudio() }
        }
        let inputState = CaptionInputState()
        // Analyzer input is a continuous stream. Media timestamps can jump or
        // overlap at segment seams; those belong in the mapping anchors, not in
        // the analyzer's own input timeline (Speech rejects disordered audio).
        var convertedTimeline = 0.0
        let input = AsyncThrowingStream<AnalyzerInput, Error>(unfolding: { @MainActor in
            try Task.checkCancellation()
            guard self.revision == token else { throw CancellationError() }
            guard let sample = await next() else {
                inputState.interrupted = true
                return nil
            }
            try Task.checkCancellation()
            guard self.revision == token else { throw CancellationError() }
            if sample.discontinuity {
                // The analyzer clock remains continuous; the new source-time
                // anchor accounts for the gap without tearing down recognition.
                AppLog.runtimeEntries.append("[LiveCaptions] stage=input discontinuity mapped mediaTime=\(sample.time)")
            }
            guard sample.time.isFinite, let buffer = converter.convert(sample.buffer) else {
                AppLog.runtimeEntries.append("[LiveCaptions] stage=input reason=pcm-conversion")
                throw CaptionFailure(VesperLocalization.string("无法准备字幕音频格式"))
            }
            if self.timeOrigin == nil { self.timeOrigin = sample.time }
            self.timeAnchors.append(CaptionTimeAnchor(analyzerTime: convertedTimeline, mediaTime: sample.time))
            // Keep enough history for delayed/progressive results while bounding
            // memory. Anchoring every buffer also accounts for resampler rounding.
            if self.timeAnchors.count > 2_048 { self.timeAnchors.removeFirst(self.timeAnchors.count - 2_048) }
            convertedTimeline += Double(buffer.frameLength) / format.sampleRate
            return AnalyzerInput(buffer: buffer)
        })
        message = nil
        stage = "analyze-audio"
        let results = Task { @MainActor in
            for try await result in transcriber.results {
                guard !Task.isCancelled, self.revision == token else { return }
                let update = Self.segment(result.text, in: result.range, isFinal: result.isFinal)
                guard result.isFinal || !update.isEmpty else { continue }
                self.cues.removeAll { $0.range.intersection(result.range).duration.seconds > 0 }
                // A revised recognition result can reuse the same media-time range.
                // Drop its older translation before showing the replacement source cue.
                self.translatedCues.removeAll { $0.range.intersection(result.range).duration.seconds > 0 }
                self.cues.append(contentsOf: update)
                if !update.isEmpty {
                    // Start translating progressive cues too; the worker drops
                    // stale revisions and the bounded queue favors fresh speech.
                    for cue in update { self.translationQueue?.yield(cue) }
                }
                if self.cues.count > 64 { self.cues.removeFirst(self.cues.count - 64) }
            }
        }
        do {
            try await withTaskCancellationHandler {
                _ = try await analyzer.analyzeSequence(input)
            } onCancel: {
                results.cancel()
            }
            results.cancel()
            await analyzer.cancelAndFinishNow()
            try await results.value
        } catch {
            results.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
        try Task.checkCancellation()
        // Silence and normal end-of-input may produce no text. Neither is an error.
        AppLog.runtimeEntries.append("[LiveCaptions] stage=stream-ended locale=\(locale.identifier)")
        return inputState.interrupted
    }
}

/// Speech may request a different sample rate or PCM representation than the tap.
@MainActor
private final class CaptionPCMConverter {
    private let target: AVAudioFormat
    private var converter: AVAudioConverter?

    init(target: AVAudioFormat) { self.target = target }

    func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if input.format == target { return input }
        if converter?.inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: target)
        }
        guard let converter else { return nil }
        let count = ceil(Double(input.frameLength) * target.sampleRate / input.format.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(count)) else { return nil }
        var error: NSError?
        let feed = CaptionConverterInput(input)
        let status = converter.convert(to: output, error: &error) { _, state in
            guard let buffer = feed.take() else { state.pointee = .noDataNow; return nil }
            state.pointee = .haveData
            return buffer
        }
        return status != .error && output.frameLength > 0 ? output : nil
    }
}

// AVAudioConverter invokes this input block synchronously within convert().
private final class CaptionConverterInput: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}
