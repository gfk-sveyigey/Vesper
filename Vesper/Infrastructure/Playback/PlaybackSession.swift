import AVFoundation
import AudioToolbox
import CryptoKit
@preconcurrency import Photos
@preconcurrency import AVKit
import MediaPlayer
import Combine
import SwiftUI
import UIKit
import Observation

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

    enum SleepTimer: Equatable {
        static let minuteRange = 1...180
        case off
        case countdown(minutes: Int, deadline: ContinuousClock.Instant)
        case endOfVideo

        var remainingSeconds: TimeInterval? {
            guard case let .countdown(_, deadline) = self else { return nil }
            let remaining = ContinuousClock.now.duration(to: deadline).components
            return max(0, Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18)
        }
    }

    @Published private(set) var sleepTimer: SleepTimer = .off
    private var sleepTimerTask: Task<Void, Never>?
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
    private var episodeMetadataTask: Task<EmbyDetailMetadata?, Never>?
    private var playbackSubtitleTask: Task<Void, Never>?
    @Published private(set) var history: [PlaybackHistoryEntry] = []
    private var recordStoreObservation: AnyCancellable?
    private typealias PlayedEdit = PlaybackRecordStore.PlayedEdit
    private var manuallyUnplayedCurrentItem: MediaID?
    private var lastHistorySave = Date.distantPast
    @Published private(set) var currentItem: MediaItem? {
        didSet {
            if oldValue?.id != currentItem?.id {
                danmaku.retire()
                danmaku = PlayerDanmaku()
            }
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
    @Published private(set) var temporaryRate: Float?
    var effectiveRate: Float { temporaryRate ?? playbackRate }
    @Published private(set) var aspectMode: VideoAspectMode = .automatic
    var inlineAspectMode: VideoAspectMode { isPictureInPictureActive ? .automatic : aspectMode }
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
    @Published private(set) var importingSubtitle = false
    @Published private(set) var isMuted = false
    enum HoldEffect { case mute, pause }
    @Published private(set) var holdEffect: HoldEffect?
    @Published private(set) var isPictureInPicturePossible = false
    @Published private(set) var isPictureInPictureActive = false
    @Published var playbackNotice: String?
    @Published private(set) var subtitleStyle = VesperSubtitleStyle.saved()
    var subtitleVideoSize: CGSize { core.driver?.subtitleVideoSize ?? videoSize ?? .zero }
    @Published private(set) var subtitleDelay = 0.0

    func setSubtitleStyle(_ value: VesperSubtitleStyle) {
        guard value != subtitleStyle else { return }
        subtitleStyle = value
        if let bytes = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(bytes, forKey: VesperSubtitleStyle.key)
        }
        core.updateSubtitles(style: value, delay: subtitleDelay)
    }

    func setSubtitleSize(_ value: Double) {
        guard value.isFinite else { return }
        var style = subtitleStyle
        style.size = min(48, max(12, value))
        setSubtitleStyle(style)
    }

    private func subtitleDelayKey(_ id: MediaID) -> String {
        "player.subtitle.delay.\(id.sourceID.uuidString).\(id.localID)"
    }

    func setSubtitleDelay(_ seconds: Double) {
        guard seconds.isFinite, let item = currentItem else { return }
        let value = (min(60, max(-60, seconds)) * 10).rounded() / 10
        guard value != subtitleDelay else { return }
        subtitleDelay = value
        let key = subtitleDelayKey(item.id)
        if value == 0 { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(value, forKey: key) }
        core.updateSubtitles(style: subtitleStyle, delay: value)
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
    private var returnFromBackgroundPiP = false
    // AVKit can ask before the app scene necessarily becomes active.
    var requiresSourceAuthenticationForPiPRestoration: ((UUID) -> Bool)?
    @Published private(set) var awaitingSourceAuthentication = false
    @Published private(set) var hasDeferredProtectedPlayerRestoration = false
    private var replacingPictureInPictureItem = false
    private var pendingSeek: (time: TimeInterval, resume: Bool, fast: Bool)?
    private var seekResumeIntent: Bool?
    // Seek completion can precede the first playing snapshot, including for fast seeks.
    private var seekResumeDeadline: ContinuousClock.Instant?
    private var awaitingSeekPlayback: Bool {
        guard let seekResumeDeadline else { return false }
        return core.requestedAutoplay && ContinuousClock.now < seekResumeDeadline
    }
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
    private let recordCoordinator = PlaybackRecordCoordinator()
    private let recordStore: PlaybackRecordStore
    private let traktReporter = TraktPlaybackReporter()
    private var nextPreparation: Task<Void, Never>?
    private var nextPreparationID: MediaID?
    private var attemptedNextForGeneration: UUID?
    private var lastNextPolicyAttempt = Date.distantPast
    private var preparedNext: (item: MediaItem, sourceID: UUID, activationID: UUID?, resource: ResolvedPlaybackResource,
                              progressPriority: [EmbyProgressSource], resumePosition: Double,
                              skipIdentity: String, skipMarkers: EmbySkipMarkers, driver: AetherDriver?,
                              version: EmbyMediaVersionDetails?)?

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
    @Published private var cancelledEpisodeAdvance = false
    @Published private(set) var queue: [MediaItem] = []
    private var source: MediaSource?
    private var externalFile: IncomingVideo?

    var queueSource: MediaSource? { source }
    var legacyHistory: [PlaybackHistoryEntry] { recordStore.legacyHistory }
    var legacyProtected: Set<UUID> { recordStore.legacyProtected }
    var legacyPrivacyUnknown: Bool { recordStore.legacyPrivacyUnknown }
    var legacyRecordCount: Int { recordStore.legacyCount }
    var recordsNeedRecovery: Bool { recordStore.recoveryRequired }
    private var identityContinuation: SourcePlaybackCheckpoint?

    func checkpointIdentityChange(from old: MediaSource?, to next: MediaSource) throws {
        identityContinuation = nil
        guard let old, source?.id == old.id, let item = currentItem else { return }
        try old.requireCurrent()
        if old.permitsPersonalRecord(item.id), duration.isFinite, duration > 0, currentTime.isFinite {
            guard recordStore.persistence.saveProgress(for: item.id, position: currentTime, duration: duration,
                                                       context: old.operationContext) else { throw SourceIdentityFailure.storage }
            recordPlaybackHistory()
            guard !recordStore.persistence.lastWriteFailed else { throw SourceIdentityFailure.storage }
        }
        if old.recordNamespace == next.recordNamespace, old.hasPersonalIdentity {
            identityContinuation = try SourcePlaybackCheckpoint(source: old, item: item, queue: queue,
                position: max(0, currentTime.isFinite ? currentTime : 0), rate: playbackRate, playing: isPlaying)
        }
    }

    func commitIdentityChange(from old: MediaSource?, to next: MediaSource?) {
        guard let old else { return }
        if let context = old.operationContext { recordStore.retire(context) }
        favoriteStates = favoriteStates.filter { $0.key.sourceID != old.id }
        confirmedFavorites = confirmedFavorites.filter { $0.key.sourceID != old.id }
        favoriteRevisions = favoriteRevisions.filter { $0.key.sourceID != old.id }
        guard source?.id == old.id else { identityContinuation = nil; return }
        let continuation = identityContinuation
        identityContinuation = nil
        stop(savePlaybackRecord: false)
        queue = []
        if let next, let continuation, continuation.canResume(with: next) {
            source = next
            startQueue(continuation.queue, current: continuation.item)
            load(continuation.item, source: next, position: continuation.position, resume: continuation.playing, rate: continuation.rate)
        }
    }

    @Published private(set) var playbackMode: PlaybackMode = .sequential
    private var originalQueue: [MediaItem] = []
    private var playbackModeKey: String { "player.mode." + (source?.id.uuidString ?? "external") }

    private func startQueue(_ items: [MediaItem], current: MediaItem) {
        var seen = Set<MediaID>()
        originalQueue = items.filter {
            $0.id.sourceID == current.id.sourceID && $0.id.recordNamespace == current.id.recordNamespace
                && !$0.isContainer && seen.insert($0.id).inserted
        }
        if !seen.contains(current.id) { originalQueue.insert(current, at: 0) }
        playbackMode = PlaybackMode(rawValue: UserDefaults.standard.string(forKey: playbackModeKey) ?? "") ?? .sequential
        queue = playbackMode.orderedQueue(originalQueue, startingAt: current.id)
    }

    func setPlaybackMode(_ mode: PlaybackMode) {
        guard let currentItem, mode != playbackMode else { return }
        cancelNextPreparation()
        attemptedNextForGeneration = nil
        lastNextPolicyAttempt = .distantPast
        playbackMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: playbackModeKey)
        queue = mode.orderedQueue(originalQueue, startingAt: currentItem.id)
        updateNowPlaying(force: true)
    }

    private var nextQueueItem: MediaItem? { adjacentItem(forward: true) }
    private var previousQueueItem: MediaItem? { adjacentItem(forward: false) }
    private func adjacentItem(forward: Bool) -> MediaItem? {
        guard !awaitingSourceAuthentication, !hasDeferredProtectedPlayerRestoration,
              let currentItem, let index = queue.firstIndex(where: { $0.id == currentItem.id }),
              let target = playbackMode.adjacentIndex(to: index, count: queue.count, forward: forward) else { return nil }
        return queue[target]
    }

    private var automaticNextItem: MediaItem? {
        guard playbackMode.advancesToAnotherItem, let source, let currentItem,
              currentItem.id.sourceID == source.id, let nextQueueItem,
              nextQueueItem.id.sourceID == source.id else { return nil }
        if source.kind == .emby, currentItem.embyItemType == "Episode" {
            guard nextQueueItem.embyItemType == "Episode" else { return nil }
        }
        return nextQueueItem
    }
    var hasPrevious: Bool { previousQueueItem != nil }
    var hasNext: Bool { nextQueueItem != nil }
    var canControl: Bool {
        core.driver != nil && !core.isTransitioning && !core.snapshot.requiresForegroundReload && errorMessage == nil
    }
    var canSeek: Bool { canControl && duration > 0 && core.snapshot.seekable }

    func play(_ item: MediaItem, in source: MediaSource, queue: [MediaItem],
              audio: EmbyMediaStreamDetails? = nil, subtitle: EmbyMediaStreamDetails? = nil,
              streams: [EmbyMediaStreamDetails] = [], explicitSubtitleSelection: Bool = false) {
        guard source.matches(item.id) else { return }
        saveProgress()
        recordPlaybackHistory(finalizing: true)
        externalFile = nil
        self.source = source
        startQueue(queue, current: item)
        isPresented = true
        load(item, source: source, initialAudio: trackPreference(audio, streams: streams),
             initialSubtitle: trackPreference(subtitle, streams: streams),
             initialSubtitlesOff: subtitle == nil && streams.contains { $0.type == "Subtitle" },
             hasDetailSelection: !streams.isEmpty, explicitSubtitleSelection: explicitSubtitleSelection)
    }

    private func trackPreference(_ stream: EmbyMediaStreamDetails?, streams: [EmbyMediaStreamDetails]) -> EngineTrack? {
        guard let stream else { return nil }
        let siblings = streams.filter { $0.type == stream.type }
        let ordinal = siblings.firstIndex(where: { $0.id == stream.id }) ?? 0
        // This is a preference hint, never an engine-local track ID.
        return EngineTrack(id: "emby-preference:\(ordinal)", name: stream.title ?? stream.displayTitle ?? "",
                           language: stream.language, codec: stream.codec, channels: stream.channels)
    }

    private func seriesTrackIntents(_ choices: SeriesPlaybackPreferences.Choices,
                                    version: EmbyMediaVersionDetails?) -> (audio: PlaybackTrackIntent, subtitle: PlaybackTrackIntent) {
        let streams = version?.streams ?? []
        func hint(_ type: String) -> EngineTrack? {
            let index = choices.selection(streams, type: type)
            let stream = streams.first { $0.type == type && $0.id == index }
            return trackPreference(stream, streams: streams)
        }
        var audio: PlaybackTrackIntent = .automatic
        var subtitle: PlaybackTrackIntent = .automatic
        if choices.audio != nil, let track = hint("Audio") { audio = .track(track) }
        if choices.subtitlesOff { subtitle = .off }
        else if choices.subtitle != nil, !streams.isEmpty {
            subtitle = hint("Subtitle").map(PlaybackTrackIntent.track) ?? .off
        }
        return (audio, subtitle)
    }

    func playExternal(_ file: IncomingVideo) {
        saveProgress()
        recordPlaybackHistory(finalizing: true)
        externalFile = file
        source = nil
        let item = MediaItem(id: MediaID(sourceID: file.id, localID: file.name),
                             title: file.name, resource: nil)
        startQueue([], current: item)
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
                if self.source?.isAccessCurrent != false, self.generation == token { self.decoderChange = nil; self.requestedDecoder = nil }
            }
            do {
                let actual = try await self.core.switchDecoder(to: decoder == .software ? .software : .hardware)
                guard !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { return }
                self.currentDecoder = actual.map { $0 == .software ? .software : .hardware } ?? decoder
                self.playbackTransitionNotice = .init(message: actual == nil
                    ? "已应用\(decoder.title)设置" : "已切换至\(decoder.title)")
            } catch {
                guard !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { return }
                self.playbackTransitionNotice = .init(message: "切换至\(decoder.title)失败，继续使用原解码")
                self.log("后台切换解码失败：\(error.localizedDescription)")
            }
        }
    }

    private func load(_ item: MediaItem, source: MediaSource?, decoder: PlaybackDecoder? = nil,
                      position: Double? = nil, resume: Bool = true, rate: Float? = nil,
                      initialAudio: EngineTrack? = nil, initialSubtitle: EngineTrack? = nil,
                      initialSubtitlesOff: Bool = false, hasDetailSelection: Bool = false,
                      explicitSubtitleSelection: Bool = false,
                      automaticAdvance: Bool = false,
                      advancingQueue: Bool = false) {
        guard source?.isAccessCurrent != false, source.map({ $0.matches(item.id) }) != false else { return }
        endEpisodeHandoff()
        let warmed = preparedNext.flatMap { prepared in
            prepared.item.id == item.id && (!hasDetailSelection || item.embyMediaSourceID == nil || prepared.item.embyMediaSourceID == item.embyMediaSourceID)
                && prepared.sourceID == source?.id && prepared.activationID == source?.embyBinding?.activationID && position == nil ? prepared : nil
        }
        if warmed != nil { preparedNext = nil }
        cancelNextPreparation(discardBytes: warmed == nil)
        let item = warmed?.item ?? item
        cancelSubtitleRestore()
        subtitleRestoreEnabled = false
        subtitleCheckedDriver = nil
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
                    guard let self, self.source?.isAccessCurrent != false, self.generation == token else { return }
                    self.endEpisodeHandoff()
                }
            }
        }
        let previousState = core.snapshot
        let carriesSelection = currentItem?.id == item.id && position != nil
        if !carriesSelection || previousState.phase == .ended {
            cancelledEpisodeAdvance = false
            traktReporter.finish()
        }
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
        // Transfer ownership before retirement: repeating a Photos item must not export it again.
        let repeatedPhoto = automaticAdvance && carriesSelection && source?.kind == .photos ? resource : nil
        if repeatedPhoto != nil { resource = nil }
        let outgoingResource = replacesInPictureInPicture ? resource : nil
        let outgoingEmbySession = replacesInPictureInPicture ? embySession : nil
        if hadPictureInPicture && !replacesInPictureInPicture { isPresented = true }
        tearDownPlayer(keepingPictureInPicture: replacesInPictureInPicture)
        replacingPictureInPictureItem = replacesInPictureInPicture
        audioRestoreStatus = trackIntents.audio.initialRestoreStatus
        subtitleRestoreStatus = trackIntents.subtitle.initialRestoreStatus
        subtitlesExplicitlyOff = trackIntents.subtitle.isOff
        lastHistorySave = .distantPast
        if !carriesSelection { manuallyUnplayedCurrentItem = nil }
        progressRestored = position != nil
        currentDecoder = decoder ?? PlaybackPreferences.preferredDecoder
        suppressedProgressID = nil
        if sleepTimer == .endOfVideo, currentItem?.id != item.id { cancelSleepTimer() }
        currentItem = item
        if explicitSubtitleSelection { rememberSubtitle(nil) }
        subtitleDelay = UserDefaults.standard.double(forKey: subtitleDelayKey(item.id))
        videoSize = nil
        hasLoadedMedia = false
        refreshPlaybackSubtitle(for: item, source: source, token: token)
        let metadataTask = episodeMetadataTask
        danmaku.prepare(item: item, source: source, details: metadataTask)
        let preferences = SeriesPlaybackPreferences(source: source, episode: item)?.choices
        currentTime = 0
        duration = 0
        errorMessage = nil
        isLoading = true
        let savedRate = preferences?.rate ?? UserDefaults.standard.float(forKey: "player.playbackRate")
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
                if let self, self.source?.isAccessCurrent != false, self.generation == token { self.endEpisodeHandoff() }
            }
            do {
                var item = item
                var trackIntents = trackIntents
                if !carriesTracks, !hasDetailSelection, item.embyItemType == "Episode" {
                    // Reuse the title request on cold starts. Prepared episodes already have stream metadata.
                    var choices = preferences
                    var version = warmed?.version
                    if warmed == nil, item.embySeriesID == nil || choices?.needsStreamMetadata == true {
                        let details = await metadataTask?.value
                        guard let self, !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { return }
                        if item.embySeriesID == nil {
                            item.embySeriesID = details?.item.embySeriesID ?? details?.series?.id.localID
                            choices = SeriesPlaybackPreferences(source: source, episode: item)?.choices
                            if rate == nil, let saved = choices?.rate { self.playbackRate = saved }
                        }
                        let versions = details?.mediaVersions ?? []
                        version = choices?.version(in: versions)
                            ?? versions.first(where: { $0.id == item.embyMediaSourceID }) ?? versions.first
                        if let version {
                            item.embyMediaSourceID = version.id
                            item.duration = version.duration ?? item.duration
                        }
                        self.currentItem = item
                    }
                    if let choices, let self {
                        trackIntents = self.seriesTrackIntents(choices, version: version)
                    }
                }
                let resolved: ResolvedPlaybackResource
                if let warmed {
                    resolved = warmed.resource
                } else if let repeatedPhoto {
                    resolved = repeatedPhoto
                } else if let external {
                    resolved = ResolvedPlaybackResource(url: external.url, externalAccess: external.access)
                } else if let source {
                    resolved = try await PlaybackResourceResolver().resolve(item, source: source, position: position ?? 0,
                                                                           discoverLocalSubtitles: true)
                } else {
                    throw PlaybackFailure.missingFile
                }
                guard let self, !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else {
                    resolved.release()
                    return
                }
                let startPosition: Double
                if let position { startPosition = position }
                else if automaticAdvance || !PlaybackPreferences.remembersProgress {
                    startPosition = 0
                } else if source?.kind == .local {
                    // A watched local file can have a newer, unfinished viewing.
                    startPosition = self.savedProgress(for: item)
                } else if self.effectivePlayed(for: item) {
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
                guard !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { resolved.release(); return }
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
                if automaticAdvance && self.appIsInBackground && !PlaybackPreferences.backgroundEnabled {
                    configuration.autoplay = false
                }
                configuration.requestHeaders = resolved.headers
                configuration.externalSubtitles = resolved.externalSubtitles
                var subtitleIntent = trackIntents.subtitle
                if source?.kind == .local, case .automatic = subtitleIntent {
                    let files = resolved.externalSubtitles
                    let stem = resolved.url.deletingPathExtension().lastPathComponent
                    let exact = files.filter {
                        $0.url.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(stem) == .orderedSame
                    }
                    // Never guess between languages or override an explicit off/track choice.
                    if let file = exact.count == 1 ? exact.first : (files.count == 1 ? files.first : nil) {
                        subtitleIntent = .track(EngineTrack(id: "local-sidecar", name: file.name, codec: file.format))
                    }
                }
                if let preparedDriver {
                    try await self.core.adoptPreparedDriver(preparedDriver, url: resolved.url,
                                                           configuration: configuration,
                                                           audio: trackIntents.audio, subtitle: subtitleIntent,
                                                           server: self.embySession)
                } else {
                    try await self.core.load(resolved.url,
                                             configuration: configuration, audio: trackIntents.audio, subtitle: subtitleIntent,
                                             server: self.embySession, replacingInPictureInPicture: replacesInPictureInPicture)
                }
                guard !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { return }
                self.subtitleRestoreEnabled = source != nil
                self.syncCoreState()
                guard self.source?.isAccessCurrent != false, self.generation == token else { return }
            } catch {
                guard let self, !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { return }
                if replacesInPictureInPicture && !self.awaitingSourceAuthentication { self.isPresented = true }
                self.tearDownPlayer()
                self.isLoading = false
                self.errorMessage = error.localizedDescription
                self.resetNowPlaying(releaseSession: true)
                self.log("加载失败：\(error.localizedDescription)")
            }
        }
    }

    // Session-owned: a timed countdown survives sheet dismissal, PiP and queue changes.
    func startSleepTimer(minutes: Int) {
        guard currentItem != nil, SleepTimer.minuteRange.contains(minutes) else { return }
        cancelSleepTimer()
        let deadline = ContinuousClock.now.advanced(by: .seconds(minutes * 60))
        sleepTimer = .countdown(minutes: minutes, deadline: deadline)
        sleepTimerTask = Task { @MainActor [weak self] in
            do { try await ContinuousClock().sleep(until: deadline, tolerance: nil) } catch { return }
            guard !Task.isCancelled else { return }
            self?.stopIfSleepTimerExpired()
        }
    }

    func stopAtEndOfVideo() {
        guard currentItem != nil else { return }
        cancelSleepTimer()
        sleepTimer = .endOfVideo
        cancelNextPreparation()
        attemptedNextForGeneration = nil
        if core.snapshot.phase == .ended { stop() }
    }

    func cancelSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        if sleepTimer != .off { sleepTimer = .off }
    }

    @discardableResult
    private func stopIfSleepTimerExpired() -> Bool {
        guard case let .countdown(_, deadline) = sleepTimer, ContinuousClock.now >= deadline else { return false }
        stop()
        return true
    }

    func beginHold(_ effect: HoldEffect) {
        guard holdEffect == nil, canControl, !isLoading, !isSeeking, !isPictureInPictureActive else { return }
        switch effect {
        case .mute:
            holdEffect = .mute
            core.configure(engineConfiguration)
        case .pause:
            guard isPlaying else { return }
            holdEffect = .pause
            core.pause()
            pipController?.invalidatePlaybackState()
        }
    }

    func endHold(resume: Bool = true) {
        setTemporaryRate(nil)
        guard let effect = holdEffect else { return }
        holdEffect = nil
        switch effect {
        case .mute:
            core.configure(engineConfiguration)
        case .pause:
            guard resume, canControl, errorMessage == nil,
                  !appIsInBackground || PlaybackPreferences.backgroundEnabled else { return }
            core.play()
            pipController?.invalidatePlaybackState()
        }
    }

    func togglePlayback() {
        if holdEffect == .pause { holdEffect = nil }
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
        if holdEffect == .pause { holdEffect = nil }
        core.pause()
        pipController?.invalidatePlaybackState()
        recordPlaybackHistory()
    }

    func pauseForScrubbing() {
        if holdEffect == .pause { holdEffect = nil }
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
            seekResumeIntent = isPlaying || awaitingSeekPlayback
        }
        seekResumeDeadline = nil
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
                guard let self, self.source?.isAccessCurrent != false, self.generation == token else { return }
                self.seekInFlight = false
                if self.pendingSeek != nil { self.performPendingSeek() }
                else {
                    self.seekResumeDeadline = next.resume && self.core.requestedAutoplay
                        ? ContinuousClock.now.advanced(by: .seconds(2)) : nil
                    self.seekResumeIntent = nil
                    self.currentTime = finished ? next.time : max(0, self.core.snapshot.time)
                    self.seekLanding = finished && !next.fast ? (next.time, Date().addingTimeInterval(2)) : nil
                    self.isSeeking = false
                    self.updateNowPlaying(force: true)
                    if finished {
                        self.embySession?.didSeek(to: next.time, paused: !next.resume)
                        if self.didSeekToEpisodeEnd(next.time) || (next.resume && self.duration > 0 && next.time >= self.duration) {
                            self.recordPlaybackHistory(finalizing: true)
                            if self.advanceAfterPlaybackEnd() { return }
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
        if !appIsInBackground { returnFromBackgroundPiP = false }
        // Audio mode has no pre-mounted Aether PiP source. Manual opening
        // creates one now; AVKit may need a moment to publish its readiness.
        core.preparePiP()
        configurePictureInPicture()
        let token = generation
        pipStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.source?.isAccessCurrent != false, self.generation == token { self.pipStartTask = nil } }
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token {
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
            guard !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { return }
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
        endHold()
        isPictureInPictureActive = true
        core.setPiPActive(true)
        // AVKit can finish starting after the scene has already become active again.
        if restoreInlinePlaybackAfterBackground() { return }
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

    @discardableResult
    private func restoreInlinePlaybackAfterBackground() -> Bool {
        guard returnFromBackgroundPiP, !appIsInBackground, !appIsInactive,
              !awaitingSourceAuthentication, !miniPlayerEnabled, isPictureInPictureActive else { return false }
        returnFromBackgroundPiP = false
        if isPresented {
            core.stopPiP()
        } else {
            // playerDidAppear stops PiP once the restored player is on screen.
            restorePictureInPictureInterface { _ in }
        }
        return true
    }

    private func finishPictureInPicture() {
        returnFromBackgroundPiP = false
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
        guard source?.isAccessCurrent != false, let currentItem else { completion(false); return }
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
        guard source?.isAccessCurrent != false else { stop(savePlaybackRecord: false); return }
        let openPlayer = hasDeferredProtectedPlayerRestoration
        hasDeferredProtectedPlayerRestoration = false
        awaitingSourceAuthentication = false
        if openPlayer, currentItem != nil { isPresented = true }
        restoreInlinePlaybackAfterBackground()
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
            endHold()
        case .background:
            appIsInBackground = true
            endHold()
            returnFromBackgroundPiP = true
            saveProgress()
            recordPlaybackHistory()
            if !PlaybackPreferences.backgroundEnabled || PlaybackPreferences.backgroundMode != "pip" { core.stopPiP() }
            guard isPlaying || core.requestedAutoplay else { return }
            guard PlaybackPreferences.backgroundEnabled else {
                core.stopPiP()
                pause()
                return
            }
            // Native PiP policy is configured on the driver before inactivity.
        case .active:
            appIsInBackground = false
            appIsInactive = false
            // A paused app may have been suspended through the deadline.
            if stopIfSleepTimerExpired() { return }
            pruneUnavailableHistory()
            guard !awaitingSourceAuthentication else { return }
            if restoreReleasedAetherSession(resume: false) { return }
            if isPictureInPictureActive {
                if miniPlayerEnabled { isPresented = false }
                else { restoreInlinePlaybackAfterBackground() }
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
        guard source?.isAccessCurrent != false else { return false }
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
        guard let item = currentItem, let source, source.permitsPersonalRecord(item.id), externalFile == nil,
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
        recordStore.replaceHistory(updatedHistory, context: source.operationContext)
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
              duration > 0, currentTime.isFinite, let source, source.permitsPersonalRecord(item.id) else { return }
        recordStore.saveProgress(for: item.id, position: currentTime, duration: duration, context: source.operationContext)
        savedProgressRevision += 1
        lastProgressSave = Date()
    }

    func clearSavedProgress() {
        recordStore.clearAllProgress()
        if let currentItem { suppressedProgressID = currentItem.id }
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
        guard source.permitsPersonalRecord(series.id) else { return }
        let episodeIDs = Set(episodes.map(\.id))
        guard source.kind == .emby, playbackStatusService.isConnected else {
            recordStore.applyTraktStates([:], replacing: episodeIDs, context: source.operationContext)
            savedProgressRevision += 1
            return
        }
        let remote = await playbackStatusService.seriesState(for: series, source: source)
        guard !Task.isCancelled, source.permitsPersonalRecord(series.id), playbackStatusService.isConnected else { return }

        var mapped = [MediaID: TraktEpisodePlaybackState]()
        for episode in episodes {
            guard let number = episode.number,
                  let state = remote[TraktEpisodeKey(season: episode.season, episode: number)] else { continue }
            mapped[episode.id] = state
        }
        recordStore.applyTraktStates(mapped, replacing: episodeIDs, context: source.operationContext)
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
                candidate = recordStore.storedProgress(for: item.id)
            }
            if candidate != nil {
                return EmbyProgressPriority.validPosition(candidate, duration: item.duration) ?? 0
            }
        }
        return 0
    }

    /// History removal hides the row while retaining watched-state metadata used by other pages.
    func clearSavedProgress(for item: MediaItem, removeFromHistory: Bool = false, context: EmbyOperationContext? = nil) {
        guard PlaybackRecordArchive.permits(item.id, context: context) else { return }
        recordStore.clearProgress(for: item.id, context: context)
        if currentItem?.id == item.id { suppressedProgressID = item.id }
        recordStore.removeHistoryEntry(for: item.id, removing: removeFromHistory, context: context)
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
        guard source.permitsPersonalRecord(item.id) else { return }
        let previousEntry = history.first { $0.mediaID == item.id }
        let previousEdit = recordStore.edit(for: item.id)
        let previousPlayed = effectivePlayed(for: item)
        recordPlayed(played, for: item, source: source)
        submitPlayed(played, for: item, source: source, onFailure: { [weak self] message in
            guard let self, source.permitsPersonalRecord(item.id) else { return }
            self.recordStore.restore(entry: previousEntry, edit: previousEdit, for: item.id, context: source.operationContext)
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
        recordStore.setEdit(PlayedEdit(id: editID, played: played), for: item.id, context: source.operationContext)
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
            guard source.permitsPersonalRecord(item.id) else { return }
            if writesTrakt {
                do {
                    try await recordCoordinator.setTraktPlayed(played, for: item, source: source)
                    succeeded = true
                } catch {
                    log("Trakt 观看标记同步失败：\(error.localizedDescription)")
                    failures.append(error.localizedDescription)
                }
            }
            guard source.permitsPersonalRecord(item.id), recordStore.edit(for: item.id)?.id == editID else { return }
            guard succeeded else {
                onFailure?(failures.joined(separator: "\n"))
                return
            }
            recordStore.markEditSynced(item.id, editID: editID, context: source.operationContext)
            onSuccess?()
        }
    }

    /// Clear resume records and keep the local watched marker independent.
    func clearProgress(for item: MediaItem, source: MediaSource) async throws {
        guard source.permitsPersonalRecord(item.id) else { throw SourceIdentityFailure.stale }
        if source.kind == .emby, source.emby?.userID != nil {
            let previousEntry = history.first { $0.mediaID == item.id }
            let previousEdit = recordStore.edit(for: item.id)
            let previousPlayed = effectivePlayed(for: item)
            let editID = UUID()
            recordStore.setEdit(PlayedEdit(id: editID, played: false), for: item.id, context: source.operationContext)
            recordPlayed(false, for: item, source: source)
            do {
                try await enqueueEmbyRecordWrite(.clearProgress, for: item, source: source).value
                try source.requireCurrent()
                recordStore.markEditSynced(item.id, editID: editID, context: source.operationContext)
            } catch {
                if source.permitsPersonalRecord(item.id), recordStore.edit(for: item.id)?.id == editID {
                    recordStore.restore(entry: previousEntry, edit: previousEdit, for: item.id, context: source.operationContext)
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
        try source.requireCurrent()
        try await recordCoordinator.clearTraktProgress(for: item, source: source)
        try source.requireCurrent()
        recordStore.updateTraktState(for: item.id, context: source.operationContext) { $0.progress = nil }
        clearSavedProgress(for: item, removeFromHistory: true, context: source.operationContext)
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
        guard source.permitsPersonalRecord(item.id), source.kind == .emby else {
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
                guard source.permitsPersonalRecord(item.id) else { return }
                confirmedFavorites[item.id] = favorite
                completion(nil)
            } catch {
                guard source.permitsPersonalRecord(item.id) else { return }
                if favoriteRevisions[item.id] == revision {
                    favoriteStates[item.id] = confirmedFavorites[item.id] ?? item.isFavorite ?? false
                }
                completion(error.localizedDescription)
            }
        }
    }

    /// Favorites use the same per-item queue as watched/progress writes.
    func setFavorite(_ favorite: Bool, for item: MediaItem, source: MediaSource) async throws {
        guard source.permitsPersonalRecord(item.id), source.kind == .emby else { throw EmbyError.invalidResponse }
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
        guard source.permitsPersonalRecord(item.id) else { return }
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
            guard !Task.isCancelled, source.isAccessCurrent else { return 0 }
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
                value = recordStore.storedProgress(for: item.id)
            }
            guard source.isAccessCurrent else { return 0 }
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

    func setTemporaryRate(_ rate: Float?) {
        if let rate {
            guard isPlaying, !isLoading, !isSeeking, canControl, !isPictureInPictureActive,
                  rate.isFinite, let driver = core.driver else { return }
            let limited = min(driver.maximumPlaybackRate, max(0.5, rate))
            guard limited != temporaryRate else { return }
            temporaryRate = limited
        } else {
            guard temporaryRate != nil else { return }
            temporaryRate = nil
        }
        core.driver?.setTemporaryRate(temporaryRate)
        updateNowPlaying(force: true)
    }

    private var seriesPreferences: SeriesPlaybackPreferences? {
        SeriesPlaybackPreferences(source: source, episode: currentItem)
    }

    func setPlaybackRate(_ rate: Float) {
        guard [Float(0.5), 0.75, 1, 1.25, 1.5, 2].contains(rate) else { return }
        playbackRate = rate
        seriesPreferences?.update { $0.rate = rate }
        core.configure(engineConfiguration)
    }

    func setAspectMode(_ mode: VideoAspectMode) {
        guard mode != aspectMode else { return }
        aspectMode = mode
        restoreVideoContentMode()
    }

    func playQueued(_ item: MediaItem) {
        guard !awaitingSourceAuthentication, !hasDeferredProtectedPlayerRestoration,
              let queued = queue.first(where: { $0.id == item.id }) else { return }
        if source == nil, externalFile != nil {
            load(queued, source: nil, decoder: currentDecoder, position: 0, rate: playbackRate)
        } else if let source {
            load(queued, source: source, decoder: currentDecoder)
        }
    }

    func selectAudio(_ id: Int32) {
        guard let key = trackIDs.first(where: { $0.value == id })?.key else { return }
        if let track = core.driver?.snapshot.audio.first(where: { $0.id == key }) {
            seriesPreferences?.update { $0.audio = SeriesPlaybackPreferences.Track(track) }
        }
        core.selectAudio(key)
        refreshTracks()
    }

    private var subtitleRestoreTask: Task<Void, Never>?
    private var subtitleWriteTask: Task<Void, Never>?
    private var subtitleRestoreEnabled = false
    private weak var subtitleCheckedDriver: AetherDriver?

    // Directly opened files have no stable source identity. Never match them by display name.
    private var subtitleMemoryKey: String? {
        guard let source, let id = currentItem?.id, source.permitsPersonalRecord(id) else { return nil }
        return "attachment-v1|\(AppCacheStore.scope(for: source))|\(id.localID)"
    }

    private func cancelSubtitleRestore() {
        subtitleCheckedDriver = core.driver
        subtitleRestoreTask?.cancel()
        subtitleRestoreTask = nil
    }

    private func rememberSubtitle(_ id: String?, data: Data? = nil) {
        guard let key = subtitleMemoryKey else { return }
        let file = id.flatMap { core.driver?.subtitleAttachment(for: $0) }
        let previous = subtitleWriteTask
        let context = source?.operationContext
        // Preserve the user's order even if the same video is reopened immediately.
        subtitleWriteTask = Task {
            await previous?.value
            await AppCacheStore.shared.rememberSubtitle(file?.0, for: key, data: data, temporaryURL: file?.1, context: context)
        }
    }

    // Wait for a controllable driver, including a replacement after a decoder switch.
    private func restoreSubtitleIfNeeded() {
        guard subtitleRestoreEnabled, let driver = core.driver, driver !== subtitleCheckedDriver,
              canControl, let key = subtitleMemoryKey else { return }
        cancelSubtitleRestore()
        let token = generation
        let pending = subtitleWriteTask
        subtitleRestoreTask = Task { [weak self] in
            await pending?.value
            guard !Task.isCancelled, let (file, data) = await AppCacheStore.shared.subtitle(for: key),
                  let self, !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token, self.core.driver === driver,
                  self.canControl else { return }
            do {
                let id = try await driver.installSubtitle(data, key: file.key, name: file.name,
                                                          language: file.language, format: file.format, created: file.created)
                guard !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token, self.core.driver === driver,
                      self.canControl else { return }
                self.core.selectSubtitle(id)
                self.refreshTracks()
            } catch is CancellationError {
                return
            } catch {
                // A failed attachment must not interrupt playback or replace the default track.
                guard !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token, self.core.driver === driver else { return }
                self.rememberSubtitle(nil)
            }
        }
    }

    func importLocalSubtitle(_ url: URL, for itemID: MediaID) async throws {
        guard !importingSubtitle, currentItem?.id == itemID, canControl, let driver = core.driver else {
            throw CancellationError()
        }
        cancelSubtitleRestore()
        importingSubtitle = true
        defer { importingSubtitle = false }
        let token = generation
        let file = try await LocalSubtitle.read(url)
        try Task.checkCancellation()
        guard generation == token, core.driver === driver, canControl else { throw CancellationError() }
        let id = try await driver.installSubtitle(file.data, key: file.key, name: file.name,
                                                  language: nil, format: file.format)
        guard generation == token, core.driver === driver else { throw CancellationError() }
        core.selectSubtitle(id)
        rememberSubtitle(id, data: file.data)
        refreshTracks()
    }

    var selectedImportedSubtitleKey: String? {
        guard let selectedSubtitleID, let id = trackIDs.first(where: { $0.value == selectedSubtitleID })?.key else { return nil }
        return core.driver?.importedSubtitleKey(for: id)
    }

    func removeImportedSubtitle(key: String) {
        guard canControl, selectedImportedSubtitleKey == key else { return }
        core.selectSubtitle(nil)
        cancelSubtitleRestore()
        rememberSubtitle(nil)
        core.driver?.removeImportedSubtitle(key: key)
        refreshTracks()
    }

    func installSubtitle(_ data: Data, result: OnlineSubtitle, for itemID: MediaID) async throws {
        guard currentItem?.id == itemID, canControl, let driver = core.driver else { throw CancellationError() }
        cancelSubtitleRestore()
        let token = generation
        // Provider IDs may contain signed URLs. Only persist a digest.
        let key = "online:" + Data(SHA256.hash(data: Data(result.id.utf8))).base64EncodedString()
        let name = "[\(result.language)] \(result.title)"
        let id = try await driver.installSubtitle(data, key: key, name: name, language: result.language,
                                                  format: result.format ?? "SRT")
        guard generation == token, currentItem?.id == itemID, core.driver === driver else { throw CancellationError() }
        core.selectSubtitle(id)
        rememberSubtitle(id, data: data)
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
        if let key, let driver = core.driver, !driver.isDownloadedSubtitle(key),
           let track = driver.snapshot.subtitles.first(where: { $0.id == key }) {
            seriesPreferences?.update { $0.subtitle = SeriesPlaybackPreferences.Track(track); $0.subtitlesOff = false }
        } else if key == nil {
            seriesPreferences?.update { $0.subtitle = nil; $0.subtitlesOff = true }
        }
        cancelSubtitleRestore()
        core.selectSubtitle(key)
        rememberSubtitle(key)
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
            guard !Task.isCancelled, let self, self.source?.isAccessCurrent != false, self.generation == token, self.skipLookupIdentity == identity else { return }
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

    struct EpisodePreview {
        let item: MediaItem
        let seconds: Int

        // Follow the existing handoff point, not a second timer that could fire after a seek.
        static func countdown(position: Double, duration: Double, credits: Double?, rate: Double,
                              timerRemaining: Double? = nil) -> Int? {
            guard duration.isFinite, duration > 0, position.isFinite, position >= 0,
                  rate.isFinite, rate > 0 else { return nil }
            let boundary = credits.flatMap { $0 > 0 && $0 < duration ? $0 : nil } ?? duration
            let remaining = (boundary - position) / rate
            guard remaining > 0, remaining <= 5, remaining < (timerRemaining ?? .infinity) else { return nil }
            return Int(remaining.rounded(.up))
        }
    }

    var nextEpisodePreview: EpisodePreview? {
        guard isPresented, isPlaying, !isSeeking, !isLoading, !isPictureInPictureActive,
              !cancelledEpisodeAdvance, sleepTimer != .endOfVideo,
              let source, source.kind == .emby, let currentItem, currentItem.id.sourceID == source.id,
              currentItem.embyItemType == "Episode" else { return nil }
        let credits = !skippedCredits && EmbySkipSettings.outroEnabled ? skipMarkers.creditsStart : nil
        guard let seconds = EpisodePreview.countdown(position: currentTime, duration: duration,
                                                     credits: credits, rate: Double(effectiveRate),
                                                     timerRemaining: sleepTimer.remainingSeconds),
              let item = automaticNextItem, item.id.sourceID == source.id, item.id != currentItem.id,
              item.embyItemType == "Episode" else { return nil }
        return EpisodePreview(item: item, seconds: seconds)
    }

    func cancelEpisodeAdvance(to id: MediaID) {
        guard nextEpisodePreview?.item.id == id else { return }
        cancelledEpisodeAdvance = true
        cancelNextPreparation()
    }

    func playPreviewedEpisode(_ id: MediaID) {
        guard let preview = nextEpisodePreview, preview.item.id == id, let source else { return }
        playNext(preview.item, source: source, automaticAdvance: true)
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
        if EmbySkipSettings.outroEnabled, !skippedCredits, sleepTimer != .endOfVideo, !cancelledEpisodeAdvance,
           playbackMode != .stopAfterCurrent,
           let start = skipMarkers.creditsStart, start < duration, currentTime >= start,
           canSeek || automaticNextItem != nil {
            skippedCredits = true
            recordPlaybackHistory(skippingCredits: true)
            if let source, let nextQueueItem = automaticNextItem {
                log("[IntroOutro] 自动跳过片尾，当前位置=\(currentTime)，片尾起点=\(start)，切换下一集")
                playNext(nextQueueItem, source: source, automaticAdvance: true)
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
        guard sleepTimer != .endOfVideo else { return }
        guard !cancelledEpisodeAdvance else { return }
        if UserDefaults.standard.bool(forKey: EmbySkipSettings.bodyPreloadKey), skipLookupTask != nil { return }
        guard !awaitingSourceAuthentication, isPlaying, !isLoading, !isSeeking,
              duration > 0, currentTime >= nextEpisodePreloadPosition,
              let source, source.kind == .emby, let item = currentItem, item.embyItemType == "Episode",
              let target = automaticNextItem, target.embyItemType == "Episode",
              attemptedNextForGeneration != generation,
              Date().timeIntervalSince(lastNextPolicyAttempt) >= 5 else { return }
        lastNextPolicyAttempt = Date()
        attemptedNextForGeneration = generation
        let token = generation
        nextPreparationID = target.id
        nextPreparation = Task { [weak self] in
            guard let self else { return }
            guard await EmbyPreloadCacheSettings.allowsNextEpisode(), !Task.isCancelled,
                  self.source?.isAccessCurrent != false, self.generation == token else {
                if !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token { self.attemptedNextForGeneration = nil }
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
                try source.requireCurrent()
                let metadata = try await mediaCatalogService.detailMetadata(for: target, source: source)
                try source.requireCurrent()
                let currentVersion = current?.mediaVersions.first(where: { $0.id == currentSourceID })
                    ?? current?.mediaVersions.first
                var selected = target
                selected.embySeriesID = target.embySeriesID ?? metadata.item.embySeriesID ?? metadata.series?.id.localID
                let preferences = SeriesPlaybackPreferences(source: source, episode: selected)
                let best = preferences?.choices.version(in: metadata.mediaVersions)
                    ?? EmbyVersionMatcher.closest(to: currentVersion, in: metadata.mediaVersions)
                selected.duration = best?.duration ?? selected.duration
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
                try source.requireCurrent()
                let budget = min(8 * 1024 * 1024, sessionCacheLimit)
                if resource.url.pathExtension.lowercased() != "m3u8" {
                    _ = await AetherSourcePrewarm.prepare(url: resource.url, headers: resource.headers,
                                                          byteBudget: budget)
                    try Task.checkCancellation()
                    try source.requireCurrent()
                }
                let policy = Task { @MainActor in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        let allowed = await EmbyPreloadCacheSettings.allowsNextEpisode()
                        guard !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { return }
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
                    try source.requireCurrent()
                    try await driver.load(url: resource.url, configuration: configuration)
                    try source.requireCurrent()
                    driver.pause()
                    preparedDriver = driver
                } catch {
                    await driver.shutdown()
                    self.log("下一集播放器预载失败，将在切集时正常打开：\(error.localizedDescription)")
                }
                try Task.checkCancellation()
                guard self.source?.isAccessCurrent != false, self.generation == token, self.nextPreparationID == target.id else { return }
                guard let skipMarkersTask else { return }
                let preparedMarkers = await skipMarkersTask.value
                try Task.checkCancellation()
                guard let resumePositionTask else { return }
                let preparedResumePosition = await resumePositionTask.value
                try Task.checkCancellation()
                guard self.source?.isAccessCurrent != false, self.generation == token, self.nextPreparationID == target.id else { return }
                self.preparedNext = (selected, source.id, source.embyBinding?.activationID, resource,
                                     progressPriority: progressPriority, resumePosition: preparedResumePosition,
                                     skipIdentity: markerIdentity, skipMarkers: preparedMarkers,
                                     driver: preparedDriver, version: best)
                retained = true
                // Keep the warm until consumed, stopped, replaced, or disallowed by network policy.
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1))
                    guard self.source?.isAccessCurrent != false, self.generation == token else { return }
                    let allowed = await EmbyPreloadCacheSettings.allowsNextEpisode()
                    guard !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { return }
                    guard allowed else { self.cancelNextPreparation(); return }
                }
            } catch {
                // Preloading is best-effort; playback errors belong only to the active video.
                if !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token { self.cancelNextPreparation() }
            }
        }
    }

    func previous() {
        guard let source, let previousQueueItem else { return }
        playNext(previousQueueItem, source: source)
    }

    func next() {
        guard let source, let nextQueueItem else { return }
        playNext(nextQueueItem, source: source)
    }

    private func playNext(_ item: MediaItem, source: MediaSource, automaticAdvance: Bool = false) {
        load(item, source: source, decoder: currentDecoder,
             automaticAdvance: automaticAdvance, advancingQueue: true)
    }

    private func advanceAfterPlaybackEnd() -> Bool {
        // Natural completion and seeking to the end use the same playback mode.
        if sleepTimer == .endOfVideo || cancelledEpisodeAdvance {
            stop()
            return true
        }
        if stopIfSleepTimerExpired() { return true }
        guard hasLoadedMedia, !isLoading, !isSeeking, !awaitingSourceAuthentication,
              !hasDeferredProtectedPlayerRestoration,
              !appIsInBackground || PlaybackPreferences.backgroundEnabled,
              let currentItem else { return false }
        if playbackMode == .stopAfterCurrent {
            stop()
            return true
        }
        if playbackMode.repeatsCurrent(queueCount: queue.count) {
            load(currentItem, source: source, decoder: currentDecoder, position: 0, rate: playbackRate,
                 automaticAdvance: true, advancingQueue: true)
            return true
        }
        guard let source, let nextQueueItem = automaticNextItem else { return false }
        log("播放结束，自动切换下一项，background=\(appIsInBackground)")
        playNext(nextQueueItem, source: source, automaticAdvance: true)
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
        episodeMetadataTask?.cancel()
        episodeMetadataTask = nil
        playbackSubtitleTask?.cancel()
        playbackSubtitleTask = nil
        // Emby version names are file labels, not the episode's display context.
        playbackSubtitle = item.embyItemType == "Movie" ? item.title : (item.embyItemType == nil ? item.subtitle : nil)
        guard item.embyItemType == "Episode", let source, source.kind == .emby else { return }
        let catalog = mediaCatalogService
        let details = Task { try? await catalog.detailMetadata(for: item, source: source) }
        episodeMetadataTask = details
        playbackSubtitleTask = Task { [weak self] in
            guard let metadata = await details.value, !Task.isCancelled else { return }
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
            guard let self, !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token else { return }
            self.playbackSubtitle = parts.isEmpty ? nil : parts.joined(separator: " · ")
            self.updateNowPlaying(force: true)
        }
    }

    func stop() {
        stop(savePlaybackRecord: true)
    }

    private func stop(savePlaybackRecord: Bool) {
        cancelSleepTimer()
        hasLoadedMedia = false
        episodeMetadataTask?.cancel()
        episodeMetadataTask = nil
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
        cancelSubtitleRestore()
        subtitleRestoreEnabled = false
        subtitleCheckedDriver = nil
        request?.cancel()
        request = nil
        generation = UUID()
        endEpisodeHandoff()
        tearDownPlayer(reportStop: savePlaybackRecord)
        currentItem = nil
        aspectMode = .automatic
        awaitingSourceAuthentication = false
        hasDeferredProtectedPlayerRestoration = false
        resetNowPlaying(releaseSession: true)
        source = nil
        externalFile = nil
        originalQueue = []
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

    private func tearDownPlayer(reportStop: Bool = true, keepingPictureInPicture: Bool = false) {
        holdEffect = nil
        if temporaryRate != nil {
            temporaryRate = nil
            core.driver?.setTemporaryRate(nil)
        }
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
            returnFromBackgroundPiP = appIsInBackground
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
        seekResumeDeadline = nil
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
        value.rate = playbackRate; value.muted = isMuted || holdEffect == .mute; value.aspectMode = aspectMode
        value.headphoneSpatialAudio = PlaybackPreferences.headphoneSpatialAudio
        value.backgroundEnabled = PlaybackPreferences.backgroundEnabled
        value.automaticPiP = automaticallyStartsPictureInPicture
        value.subtitleStyle = subtitleStyle
        value.subtitleDelay = subtitleDelay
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
        // Aether reports seeking as loading. Publish the intended transport state instead.
        let playingForSystem = seekResumeIntent ?? (awaitingSeekPlayback || (isPlaying && !isLoading))
        // A pending seek resume is not evidence that the media clock is advancing.
        let rate: Float = !core.snapshot.isWaitingForMedia && playingForSystem ? effectiveRate : 0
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
            guard let self, !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token,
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
        if playing || state.phase == .paused { restoreSubtitleIfNeeded() }
        if playing || state.phase == .ended || !awaitingSeekPlayback { seekResumeDeadline = nil }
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
        embySession?.update(position: currentTime, paused: !isPlaying, rate: effectiveRate,
                            remembersProgress: PlaybackPreferences.remembersProgress,
                            ready: !isLoading && (state.phase == .playing || state.phase == .paused || state.phase == .ended))
        traktReporter.update(item: currentItem, source: source, position: currentTime, duration: duration,
                             playing: isPlaying, ended: state.phase == .ended,
                             ready: !isLoading && !isSeeking && progressRestored &&
                                (state.phase == .playing || state.phase == .paused || state.phase == .ended))
        if state.phase == .ended {
            embySession?.finish()
            if advanceAfterPlaybackEnd() { return }
            if awaitingSourceAuthentication || (!isSeeking && currentItem?.embyItemType == "Episode" && !hasNext) {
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
