import Foundation
import UIKit
import SwiftUI
import AVKit
import PlaybackContracts
internal import SwiftVLC

@MainActor public final class VLCDriver: PlaybackDriver {
    public let id: EngineID = .vlc
    private var player: Player?
    private var localPreviewMedia: Media?
    private var hosting: UIHostingController<AnyView>?
    private let surface = UIView()
    private var pip: PiPController?
    private var configuration = EngineConfiguration()
    private var hasInstalledSurface = false
    private var timelineEvents: Task<Void, Never>?
    private var pendingSeekTime: Double?
    private var seekAudioFrameBaseline: UInt64?
    private var seekAudioClock: Double?
    private var isSeekRebuffering = false
    private var seekAudioTask: Task<Void, Never>?
    private var isOpeningMedia = false
    private var seekClockDeadline = Date.distantPast
    private var measuresNetworkInput = false
    private var downloadSessionID = UUID().uuidString
    private var previousDiagnosticSample: (date: Date, pictures: UInt64)?
    public var restoreUI: ((@escaping (Bool) -> Void) -> Void)?
    public var view: UIView { surface }
    // SwiftVLC owns the native AVKit delegate. Do not replace it from the App.
    public var nativePiPController: AVPictureInPictureController? { nil }
    private static var engineLogHandler: (@Sendable (String) -> Void)?
    private static var engineLogTask: Task<Void, Never>?
    // Font options are instance configuration, not safe per-media options.
    // Reuse one instance for playback and its log stream.
    private static let playbackInstance: Result<VLCInstance, Error> = Result {
        try VLCInstance(arguments: VLCInstance.defaultArguments + [
            "--freetype-font=PingFang SC",
            "--freetype-monofont=PingFang SC"
        ])
    }

    public static func setLogHandler(_ handler: @escaping @Sendable (String) -> Void) {
        engineLogHandler = handler
    }

    private static func startLoggingIfNeeded(instance: VLCInstance) {
        guard engineLogTask == nil, let handler = engineLogHandler else { return }
        // Subscribe before Player() opens any media. One consumer per shared VLC
        // instance survives driver retirement and decoder/engine switches.
        let stream = instance.logStream(minimumLevel: .notice)
        engineLogTask = Task.detached(priority: .utility) {
            for await entry in stream {
                guard !Task.isCancelled else { return }
                handler("[SwiftVLC][\(entry.level)][\(entry.module ?? "vlc")] \(entry.message)")
            }
        }
    }

    public init() {
        surface.backgroundColor = .black
    }
    public var snapshot: EngineSnapshot {
        var result = EngineSnapshot()
        guard let player else { return result }
        // Never leave the UI pinned indefinitely if native acknowledgement is
        // absent (paused inputs may legitimately publish none).
        if !isOpeningMedia, Date() >= seekClockDeadline { pendingSeekTime = nil }
        switch player.state {
        case .idle, .stopped, .stopping: result.phase = player.didReachEnd ? .ended : .idle
        case .opening, .buffering: result.phase = .loading
        case .playing: result.phase = player.isPlaying ? .playing : .paused
        case .paused: result.phase = .paused
        case .error: result.phase = .failed("SwiftVLC: 播放失败")
        }
        if isOpeningMedia, player.state != .error { result.phase = .loading }
        // SwiftVLC can keep its lifecycle state at .playing during rebuffering.
        if isSeekRebuffering, result.phase == .playing { result.phase = .loading }
        result.time = pendingSeekTime ?? seconds(player.currentTime)
        result.duration = player.duration.map(seconds) ?? 0
        // bufferFill is a cache percentage, NOT a position in the file.
        result.buffered = result.time
        result.seekable = player.isSeekable
        result.actualDecoder = configuration.decoder == .software ? .software : nil
        result.audio = player.audioTracks.map {
            .init(id: $0.id, name: $0.name, language: $0.language, codec: $0.codecString,
                  selected: $0.isSelected, sourceTitle: $0.trackDescription, channels: $0.channels)
        }
        result.subtitles = player.subtitleTracks.map {
            .init(id: $0.id, name: $0.name, language: $0.language, codec: $0.codecString,
                  selected: $0.isSelected, sourceTitle: $0.trackDescription)
        }
        result.pipPossible = pip?.isPossible ?? false
        result.pipActive = pip?.isActive ?? false
        return result
    }
    public var mediaInformation: MediaProbe? {
        guard let player else { return nil }
        var result = MediaProbe()
        result.duration = player.duration.map(seconds) ?? 0
        result.fields["视频轨道数量"] = String(player.videoTracks.count)
        result.fields["音轨数量"] = String(player.audioTracks.count)
        if let video = player.videoTracks.first(where: { $0.isSelected }) ?? player.videoTracks.first {
            result.width = video.width ?? 0
            result.height = video.height ?? 0
            result.hasVideo = true
            result.fields["视频编码"] = video.codecString
            if let fps = video.frameRate, fps.isFinite, fps > 0 { result.fields["帧率"] = String(format: "%.3f fps", fps) }
            if video.bitrate > 0 { result.fields["视频码率"] = String(format: "%.1f kbit/s", Double(video.bitrate) / 1000) }
        }
        if let audio = player.selectedAudioTrack ?? player.audioTracks.first {
            result.fields["音频编码"] = audio.codecString
            result.fields["音频语言"] = audio.language
            if let channels = audio.channels, channels > 0 { result.fields["声道数"] = String(channels) }
            if let sampleRate = audio.sampleRate, sampleRate > 0 { result.fields["采样率"] = "\(sampleRate) Hz" }
            if audio.bitrate > 0 { result.fields["音频码率"] = String(format: "%.1f kbit/s", Double(audio.bitrate) / 1000) }
        }
        return result
    }

    public var downloadSample: EngineDownloadSample? {
        guard measuresNetworkInput, let player, let bytes = player.statistics?.readBytes,
              let count = Int64(exactly: bytes) else { return nil }
        return .init(counterID: downloadSessionID, bytes: count)
    }

    public var diagnosticMetrics: [EngineDiagnosticMetric] {
        guard let statistics = player?.statistics else { return [] }
        var metrics: [EngineDiagnosticMetric] = [
            .init("输入码率", Self.rate(statistics.inputBitrate)),
            .init("读取字节", Self.byteCount(statistics.readBytes)),
            .init("解复用字节", Self.byteCount(statistics.demuxReadBytes)),
            .init("解码视频帧", "\(statistics.decodedVideo)"),
            .init("显示视频帧", "\(statistics.displayedPictures)"),
            .init("迟到视频帧", "\(statistics.latePictures)"),
            .init("丢失视频帧", "\(statistics.lostPictures)"),
            .init("损坏数据包", "\(statistics.demuxCorrupted)"),
            .init("时间戳不连续", "\(statistics.demuxDiscontinuity)"),
            .init("已播放音频缓冲", "\(statistics.playedAudioBuffers)"),
            .init("丢失音频缓冲", "\(statistics.lostAudioBuffers)")
        ]
        let now = Date()
        if let previousDiagnosticSample {
            let elapsed = now.timeIntervalSince(previousDiagnosticSample.date)
            if elapsed > 0, statistics.displayedPictures >= previousDiagnosticSample.pictures {
                let fps = Double(statistics.displayedPictures - previousDiagnosticSample.pictures) / elapsed
                metrics.insert(.init("显示帧率", String(format: "%.1f fps", fps)), at: 4)
            }
        }
        self.previousDiagnosticSample = (now, statistics.displayedPictures)
        return metrics
    }
    private static func rate(_ kilobits: Float) -> String {
        guard kilobits.isFinite, kilobits >= 0 else { return "-" }
        return String(format: "%.1f Mb/s", kilobits / 1_000)
    }
    private static func byteCount(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
    public func load(url: URL, configuration: EngineConfiguration) async throws {
        try await load(url: url, configuration: configuration, reusingPlayer: nil)
    }

    public var canReplaceMediaInPictureInPicture: Bool {
        player != nil && pip?.isActive == true
    }

    public func replaceMediaInPictureInPicture(url: URL, configuration: EngineConfiguration) async throws {
        guard let player else { throw PlaybackCoreError.failed("画中画播放器已关闭。") }
        try await load(url: url, configuration: configuration, reusingPlayer: player)
    }

    private func load(url: URL, configuration: EngineConfiguration, reusingPlayer: Player?) async throws {
        resetSeekAudio()
        isOpeningMedia = true
        defer { isOpeningMedia = false }
        measuresNetworkInput = ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        downloadSessionID = UUID().uuidString
        previousDiagnosticSample = nil
        let supportedHeaders = Set(["user-agent", "referer", "referrer", "cookie"])
        let unsupportedHeaders = configuration.requestHeaders.keys.filter { !supportedHeaders.contains($0.lowercased()) }
        guard unsupportedHeaders.isEmpty else {
            throw PlaybackCoreError.failed("SwiftVLC 当前无法附加自定义请求头：\(unsupportedHeaders.joined(separator: ", "))。正在尝试 AetherEngine。")
        }
        self.configuration = configuration
        let instance = try Self.playbackInstance.get()
        Self.startLoggingIfNeeded(instance: instance)
        let player = reusingPlayer ?? Player(instance: instance)
        player.mixMode = configuration.headphoneSpatialAudio ? .binaural : .unset
        self.player = player
        timelineEvents?.cancel()
        pendingSeekTime = nil
        let events = player.events
        timelineEvents = Task { @MainActor [weak self, weak player] in
            for await event in events {
                guard !Task.isCancelled, let self, let player, self.player === player else { return }
                switch event {
                case .timeChanged(let time):
                    let nativeTime = self.seconds(time)
                    if self.localPreviewMedia != nil, self.seekAudioFrameBaseline != nil {
                        self.seekAudioClock = nativeTime
                    }
                    if let target = self.pendingSeekTime, abs(nativeTime - target) < 1.5 {
                        self.pendingSeekTime = nil
                    }
                case .bufferingProgress(let fill) where self.localPreviewMedia != nil && self.seekAudioFrameBaseline != nil:
                    let isBuffering = fill < 0.999
                    if isBuffering && !self.isSeekRebuffering {
                        // Ignore pictures and clock updates from before the refill.
                        self.seekAudioFrameBaseline = player.statistics?.displayedPictures
                            ?? self.seekAudioFrameBaseline
                        self.seekAudioClock = nil
                    }
                    self.isSeekRebuffering = isBuffering
                default: break
                }
                if case .stateChanged(let state) = event, state == .error || state == .stopped {
                    self.pendingSeekTime = nil
                    self.resetSeekAudio()
                }
            }
        }
        if reusingPlayer == nil { installSurface(player) }
        let media = try Media(url: url)
        localPreviewMedia = url.isFileURL ? media : nil
        for subtitle in configuration.externalSubtitles {
            try media.addSlave(from: subtitle.url, type: .subtitle)
        }
        media.addOption(configuration.decoder == .software ? ":avcodec-hw=none" : ":avcodec-hw=any")
        for (name, value) in configuration.requestHeaders {
            guard !value.contains("\r"), !value.contains("\n") else { continue }
            switch name.lowercased() {
            case "user-agent": media.addOption(":http-user-agent=\(value)")
            case "referer", "referrer": media.addOption(":http-referrer=\(value)")
            case "cookie": media.addOption(":http-cookie=\(value)")
            default: break
            }
        }
        media.addOption(":no-video-title-show")
        if url.isFileURL {
            // A shorter file buffer reduces the preroll needed after local seeks.
            media.addOption(":file-caching=300")
        }
        let networkCachingMilliseconds: Int? = url.isFileURL ? nil : 5_000
        if let networkCachingMilliseconds {
            media.addOption(":network-caching=\(networkCachingMilliseconds)")
        }
        // Open the complete input timeline. VLC's start-time input option can
        // expose the remaining input length as duration on some demuxers.
        // Restore progress with a normal absolute seek after input readiness.
        if !configuration.autoplay || configuration.position > 0 { media.addOption(":start-paused") }
        if url.isFileURL { try await prepareLocalPlaybackSurface() }
        if reusingPlayer != nil {
            // Keep the native drawable attachment on the same player handle.
            player.load(media)
            try player.play()
        } else {
            try player.play(media)
        }
        // Readiness is asynchronous. Do not report success merely on play().
        // A large network buffer must be allowed to fill before the open timeout.
        let openTimeout = max(40.0, Double(networkCachingMilliseconds ?? 0) / 1_000 + 15)
        let deadline = ContinuousClock.now.advanced(by: .seconds(openTimeout))
        let verifyOnlineAutoplay = !url.isFileURL && configuration.autoplay
        var didRestorePosition = false
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            switch player.state {
            case .playing, .paused:
                if verifyOnlineAutoplay {
                    if configuration.position > 0, !didRestorePosition {
                        // Wait for :start-paused to take effect before issuing the seek.
                        // Resuming on a transient .playing event can miss that pause.
                        if player.isPausable, player.state != .paused {
                            try await Task.sleep(for: .milliseconds(50))
                            continue
                        }
                    } else {
                        if player.state == .playing, player.isPlaying, pendingSeekTime == nil {
                            configure(configuration)
                            return
                        }
                        if !player.isPlaying { player.resume() }
                        try await Task.sleep(for: .milliseconds(50))
                        continue
                    }
                }
                if didRestorePosition {
                    // Native timeChanged acknowledges the absolute seek. Do not
                    // expose VLC's temporary startup pause as a user pause.
                    if player.isPlaying && pendingSeekTime == nil { return }
                    try await Task.sleep(for: .milliseconds(50))
                    continue
                }
                if configuration.position > 0 {
                    // State readiness can precede seekability (especially HTTP).
                    // Keep waiting within the existing open timeout, rather than
                    // silently starting at zero or changing the input timeline.
                    guard player.isSeekable else {
                        try await Task.sleep(for: .milliseconds(50))
                        continue
                    }
                    try player.seek(to: .seconds(configuration.position), fast: false)
                    pendingSeekTime = configuration.position
                    seekClockDeadline = Date().addingTimeInterval(8)
                }
                configure(configuration)
                if !configuration.autoplay { player.pause() }
                else if configuration.position > 0 {
                    didRestorePosition = true
                    if verifyOnlineAutoplay { player.resume() }
                    else { try player.play() }
                    continue
                }
                return
            case .error: throw PlaybackCoreError.failed("SwiftVLC: 播放失败")
            default: break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw PlaybackCoreError.failed("SwiftVLC: 打开媒体超时")
    }
    private func prepareLocalPlaybackSurface() async throws {
        // SwiftUI mounts the published surface asynchronously. Give it a chance
        // to install and lay out the native drawable before the decoder starts.
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        while surface.window == nil || surface.bounds.isEmpty {
            if ContinuousClock.now >= deadline {
                Self.engineLogHandler?("[SwiftVLC] 本地视频起播前未等到渲染视图挂载。")
                return
            }
            try await Task.sleep(for: .milliseconds(16))
        }
        try Task.checkCancellation()
        surface.layoutIfNeeded()
    }

    private func installSurface(_ player: Player) {
        let binding = Binding<PiPController?>(get: { [weak self] in self?.pip }, set: { [weak self] pip in
            self?.pip = pip
            pip?.onRestoreUserInterface = { [weak self] completion in
                guard let restore = self?.restoreUI else { completion(false); return }
                restore { success in completion(success) }
            }
        })
        let root = AnyView(PiPVideoView(player, controller: binding,
                                      startsAutomaticallyFromInline: configuration.automaticPiP,
                                      managesAudioSession: false)
            .id(configuration.automaticPiP).ignoresSafeArea())
        if let hosting { hosting.rootView = root }
        else {
            let hosting = UIHostingController(rootView: root)
            self.hosting = hosting
            hosting.view.backgroundColor = .black
            hosting.view.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(hosting.view)
            NSLayoutConstraint.activate([
                hosting.view.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
                hosting.view.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
                hosting.view.topAnchor.constraint(equalTo: surface.topAnchor),
                hosting.view.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
            ])
        }
        hasInstalledSurface = true
    }
    public func configure(_ configuration: EngineConfiguration) {
        let previous = self.configuration
        self.configuration = configuration
        guard let player else { return }
        player.isMuted = configuration.muted || seekAudioFrameBaseline != nil
        player.mixMode = configuration.headphoneSpatialAudio ? .binaural : .unset
        try? player.setPlaybackRate(PlaybackRate(configuration.rate))
        player.aspectRatio = configuration.fillsScreen && pip?.isActive != true ? .fill : .default
        player.setSubtitleScale(SubtitleScale(Float(configuration.subtitleFontSize / 22)))
        try? player.setSubtitleDelay(.seconds(configuration.subtitleDelay))
        if hasInstalledSurface && previous.automaticPiP != configuration.automaticPiP {
            if !configuration.automaticPiP { pip?.stop() }
            installSurface(player)
        }
    }
    public func play() throws {
        guard let player else { return }
        do {
            switch player.state {
            case .paused, .playing, .opening, .buffering:
                player.resume()
            default:
                try player.play()
            }
            waitForSeekPicture(player)
        } catch {
            resetSeekAudio()
            throw error
        }
    }
    public func pause() {
        seekAudioTask?.cancel()
        seekAudioTask = nil
        player?.pause()
    }

    private func resetSeekAudio() {
        seekAudioTask?.cancel()
        seekAudioTask = nil
        let wasGated = seekAudioFrameBaseline != nil
        seekAudioFrameBaseline = nil
        seekAudioClock = nil
        isSeekRebuffering = false
        if wasGated { player?.isMuted = configuration.muted }
    }

    private func waitForSeekPicture(_ player: Player) {
        guard seekAudioFrameBaseline != nil, seekAudioTask == nil else { return }
        seekAudioTask = Task { @MainActor [weak self, weak player] in
            let isLocal = self?.localPreviewMedia != nil
            let deadline = ContinuousClock.now.advanced(by: .seconds(isLocal ? 4 : 2))
            while !Task.isCancelled, let self, let player, self.player === player,
                  let baseline = self.seekAudioFrameBaseline {
                // Fast seeks can land far from the requested time. An exact seek
                // still uses its native clock acknowledgement (pendingSeekTime).
                let hasNewPicture = (player.statistics?.displayedPictures ?? baseline) > baseline
                let clockAcknowledged = self.seekAudioClock?.isFinite == true && self.pendingSeekTime == nil
                let inputIsReady = !isLocal || (clockAcknowledged && !self.isSeekRebuffering)
                if hasNewPicture, inputIsReady, player.state == .playing {
                    self.resetSeekAudio()
                    return
                }
                if ContinuousClock.now >= deadline {
                    if isLocal {
                        Self.engineLogHandler?("[SwiftVLC] 本地视频跳转后等待画面超时，恢复音频。")
                    }
                    self.resetSeekAudio()
                    return
                }
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
            }
        }
    }

    public var renderedFrameMarker: Double? {
        player?.statistics.map { Double($0.displayedPictures) }
    }
    public func seek(to seconds: Double) async throws {
        try await seek(to: seconds, fast: false)
    }
    public func seek(to seconds: Double, fast: Bool) async throws {
        guard let player else { throw PlaybackCoreError.cancelled }
        let stream = player.events
        let wasPaused = !player.isPlaybackRequestedActive
        seekAudioTask?.cancel()
        seekAudioTask = nil
        let displayedPictures = player.statistics?.displayedPictures
        if player.hasVideoOutput || player.videoTracks.contains(where: { $0.isSelected }),
           let baseline = displayedPictures ?? (localPreviewMedia != nil ? 0 : nil) {
            // libVLC can acknowledge a seek and start audio before presenting video.
            seekAudioFrameBaseline = baseline
            seekAudioClock = nil
            isSeekRebuffering = false
            player.isMuted = true
        } else {
            resetSeekAudio()
        }
        do {
            try player.seek(to: .seconds(seconds), fast: fast)
        } catch {
            resetSeekAudio()
            throw error
        }
        if !wasPaused { waitForSeekPicture(player) }
        pendingSeekTime = fast ? nil : seconds
        seekClockDeadline = Date().addingTimeInterval(8)
        // SwiftVLC 1.0.0 explicitly permits no timeChanged callback while
        // paused. This is request acceptance, not proof of a decoded frame.
        // Waiting here deadlocks scrub previews behind an eight-second timeout
        // and prevents the final seek from reaching the resume command.
        if wasPaused || fast { try Task.checkCancellation(); return }
        // currentTime is optimistically assigned by SwiftVLC; require native
        // timeChanged acknowledgement instead of trusting that shadow value.
        let landed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await event in stream {
                    if Task.isCancelled { return false }
                    if case .timeChanged(let time) = event {
                        let value = Double(time.components.seconds) + Double(time.components.attoseconds) / 1e18
                        if abs(value - seconds) < 1.5 { return true }
                    }
                }
                return false
            }
            group.addTask { try? await Task.sleep(for: .seconds(8)); return false }
            let landed = await group.next() ?? false
            group.cancelAll()
            return landed
        }
        guard landed else { pendingSeekTime = nil; throw PlaybackCoreError.failed("SwiftVLC: 定位未完成") }
    }
    public func scrubPreview(at seconds: Double) async -> UIImage? {
        guard let localPreviewMedia, let player else { return nil }
        let tracks = player.videoTracks
        let sourceWidth = (tracks.first(where: { $0.isSelected }) ?? tracks.first)?.width ?? 0
        let previewWidth = sourceWidth > 0 ? sourceWidth : 1920
        guard let data = try? await localPreviewMedia.thumbnail(at: .seconds(seconds), width: previewWidth,
                                                                seekMode: .fast, timeout: .seconds(1)) else { return nil }
        return UIImage(data: data)
    }
    public func shutdown() async {
        resetSeekAudio()
        timelineEvents?.cancel(); timelineEvents = nil; pendingSeekTime = nil
        localPreviewMedia = nil
        pip?.onRestoreUserInterface = nil; pip?.stop(); pip = nil
        let old = player
        player = nil
        // Wait for native decoder and output threads, not just async stop().
        await old?.shutdown()
        hosting?.view.removeFromSuperview(); hosting = nil; hasInstalledSurface = false
    }
    public func selectAudio(_ id: String) {
        guard let player, let track = player.audioTracks.first(where: { $0.id == id }) else { return }
        player.selectedAudioTrack = track
    }
    public func selectSubtitle(_ id: String?) {
        guard let player else { return }
        if let requestedID = id {
            guard let track = player.subtitleTracks.first(where: { $0.id == requestedID }) else { return }
            player.selectedSubtitleTrack = track
        } else {
            player.selectedSubtitleTrack = nil
        }
    }
    public func setPiPActive(_ active: Bool) {}
    public func startPiP() { player?.aspectRatio = .default; pip?.start() }
    public func stopPiP() { pip?.stop() }
    private func seconds(_ duration: Duration) -> Double { Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18 }
}

public enum VLCMediaProbe {
    public static func inspect(_ url: URL) async throws -> MediaProbe {
        let media = try Media(url: url)
        let metadata = try await media.parse(timeout: .seconds(10))
        let videos = media.tracks().filter { $0.type == .video }
        var result = MediaProbe()
        result.hasVideo = !videos.isEmpty
        if let video = videos.first { result.width = video.width ?? 0; result.height = video.height ?? 0; result.fields["视频编码"] = video.codecString }
        if let duration = metadata.duration { result.duration = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18 }
        return result
    }
    public static func thumbnail(_ url: URL) async throws -> Data {
        let media = try Media(url: url)
        return try await media.thumbnail(at: .zero, width: 600, seekMode: .fast)
    }
}
