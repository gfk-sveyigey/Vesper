import Foundation
import Combine
import UIKit
import AVKit
internal import AetherEngine

@MainActor public final class AetherDriver {
    private var engine: AetherEngine?
    private var localPreview: FrameExtractor?
    private let surface = AetherPlayerView(frame: .zero)
    private var configuration = EngineConfiguration()
    private var lastUsableSnapshot: EngineSnapshot?
    private var manualPiPRequested = false
    private var measuresNetworkInput = false
    private var downloadSessionID = UUID().uuidString
    private var pip: AVPictureInPictureController?
    private weak var pipLayer: AVPlayerLayer?
    private weak var pipSampleLayer: AVSampleBufferDisplayLayer?
    public var view: UIView { surface }
    public var nowPlayingAVPlayer: AVPlayer? { engine?.currentAVPlayer }
    public init() {}

    /// Process-wide sink: do not capture a driver or reinstall for every load.
    public static func setLogHandler(_ handler: @escaping @Sendable (String) -> Void) {
        EngineLog.structuredHandler = { @Sendable line, category, _ in
            handler("[Aether][\(category.rawValue)] \(line)")
        }
    }
    public var nativePiPController: AVPictureInPictureController? {
        guard let engine else { return nil }
        // Do not attach a PiP content source for audio-only backgrounding.
        // Remove the system candidate entirely instead of relying on a
        // later lifecycle callback to dismiss an unwanted automatic window.
        guard configuration.automaticPiP || manualPiPRequested else {
            discardPiPController()
            return nil
        }
        if let layer = engine.nativePlayerLayer {
            if pipLayer !== layer {
                pip?.stopPictureInPicture()
                pipLayer = layer; pipSampleLayer = nil
                pip = AVPictureInPictureController(playerLayer: layer)
            }
        } else if let source = engine.softwarePiPSource {
            // The engine owns the sample-buffer playback delegate.
            if pipSampleLayer !== source.layer {
                pip?.stopPictureInPicture()
                pipLayer = nil; pipSampleLayer = source.layer
                pip = source.makePictureInPictureController()
            }
        }
        pip?.canStartPictureInPictureAutomaticallyFromInline = configuration.automaticPiP
        return pip
    }
    public var snapshot: EngineSnapshot {
        var result = EngineSnapshot()
        guard let engine else { return result }
        if engine.needsForegroundVideoRestore {
            // Background teardown parks selections inside Aether but clears
            // the public track lists. Preserve the last usable App snapshot
            // so a host-level Emby re-resolution can carry those choices.
            result = lastUsableSnapshot ?? result
            result.phase = .paused
            result.requiresForegroundReload = true
            result.pipPossible = pip?.isPictureInPicturePossible ?? false
            result.pipActive = pip?.isPictureInPictureActive ?? false
            return result
        }
        switch engine.state {
        case .idle: result.phase = .idle
        case .loading: result.phase = .loading; result.isWaitingForMedia = true
        case .seeking: result.phase = .loading
        case .playing:
            let waiting = engine.videoRoute == .loopback && engine.currentAVPlayer?.timeControlStatus == .waitingToPlayAtSpecifiedRate
            result.phase = waiting ? .loading : .playing
            result.isWaitingForMedia = waiting
        case .paused: result.phase = .paused
        case .ended: result.phase = .ended
        case .error(let message): result.phase = .failed(message)
        }
        result.time = engine.clock.currentTime
        result.duration = engine.duration
        result.buffered = engine.bufferedPosition
        result.bufferedRanges = engine.residentRanges
        result.seekable = result.duration > 0
        if let decoder = engine.activeVideoDecoder {
            if decoder.contains("(SW)") { result.actualDecoder = .software }
            else if decoder.contains("(HW)") { result.actualDecoder = .hardware }
        }
        if engine.playbackBackend == .native { result.actualDecoder = .hardware }
        result.audio = engine.audioTracks.map {
            .init(id: String($0.id), name: $0.name, language: $0.language, codec: $0.codec,
                  selected: $0.id == engine.activeAudioTrackIndex, channels: $0.channels > 0 ? $0.channels : nil)
        }
        result.subtitles = engine.subtitleTracks.map { .init(id: String($0.id), name: $0.name, language: $0.language, codec: $0.codec, selected: $0.id == engine.activeSubtitleTrackIndex) }
        if let pip = nativePiPController {
            result.pipPossible = pip.isPictureInPicturePossible
            result.pipActive = pip.isPictureInPictureActive
        } else {
            // Keep the manual button available without creating an automatic
            // system candidate. Actual readiness is checked after preparePiP.
            result.pipPossible = AVPictureInPictureController.isPictureInPictureSupported()
                && (engine.nativePlayerLayer?.isReadyForDisplay == true || engine.softwarePiPSource != nil)
        }
        if result.duration > 0 { lastUsableSnapshot = result }
        return result
    }
    public var mediaInformation: MediaProbe? {
        guard let engine else { return nil }
        var result = MediaProbe()
        result.duration = engine.duration
        result.width = Int(engine.sourceVideoWidth)
        result.height = Int(engine.sourceVideoHeight)
        result.hasVideo = result.width > 0 && result.height > 0
        result.container = engine.sourceContainerFormat
        result.fields["视频编码"] = engine.sourceVideoCodecName
        if result.hasVideo { result.fields["动态范围"] = String(describing: engine.sourceVideoFormat) }
        if let rate = engine.sourceVideoFrameRate, rate.isFinite, rate > 0 {
            result.fields["帧率"] = String(format: "%.3f fps", rate)
        }
        if engine.sourceVideoBitrate > 0 {
            result.fields["视频码率"] = String(format: "%.1f kbit/s", Double(engine.sourceVideoBitrate) / 1000)
        }
        if let format = engine.sourceVideoStreamFormat {
            result.fields["像素格式"] = format.pixelFormat
            result.fields["视频位深"] = format.bitDepth.map { "\($0) bit" }
            result.fields["色彩原色"] = format.colorPrimaries
            result.fields["传递函数"] = format.transfer
            result.fields["色彩矩阵"] = format.matrix
            result.fields["全范围色彩"] = format.range
            result.fields["编码规格"] = format.profile
        }
        result.fields["音轨数量"] = String(engine.audioTracks.count)
        if let audio = engine.audioTracks.first(where: { $0.id == engine.activeAudioTrackIndex }) ?? engine.audioTracks.first {
            result.fields["音频编码"] = audio.codec
            result.fields["音频语言"] = audio.language
            if audio.sampleRate > 0 { result.fields["采样率"] = "\(audio.sampleRate) Hz" }
            if audio.channels > 0 { result.fields["声道数"] = String(audio.channels) }
            if audio.bitrate > 0 { result.fields["音频码率"] = String(format: "%.1f kbit/s", Double(audio.bitrate) / 1000) }
            if audio.bitsPerSample > 0 { result.fields["音频位深"] = String(audio.bitsPerSample) }
            result.fields["声道布局"] = audio.channelLayout
        }
        return result
    }

    public var downloadSample: EngineDownloadSample? {
        guard measuresNetworkInput, let engine, !engine.needsForegroundVideoRestore else { return nil }
        let bytes: Int64
        switch engine.videoRoute {
        case .remoteBypass:
            guard let telemetry = engine.liveTelemetry else { return nil }
            guard let transferred = telemetry.networkTransferredBytes else { return nil }
            bytes = transferred
        case .loopback, .software:
            guard let telemetry = engine.liveTelemetry else { return nil }
            bytes = telemetry.demuxerBytesFetched
        default: return nil
        }
        let route = engine.videoRoute.rawValue
        return .init(counterID: "\(downloadSessionID):\(route)", bytes: bytes)
    }

    public var diagnosticMetrics: [EngineDiagnosticMetric] {
        guard let engine else { return [] }
        var metrics = [EngineDiagnosticMetric("播放后端", engine.playbackBackend.rawValue)]
        if let decoder = engine.activeVideoDecoder {
            metrics.append(.init("解码器", decoder))
        }
        guard let telemetry = engine.liveTelemetry else { return metrics }
        func add(_ title: String, _ value: Double?, suffix: String, digits: Int = 1) {
            guard let value, value.isFinite else { return }
            metrics.append(.init(title, String(format: "%.*f%@", digits, value, suffix)))
        }
        add("当前码率", telemetry.instantBitrateMbps, suffix: " Mb/s")
        add("平均码率", telemetry.averageBitrateMbps, suffix: " Mb/s")
        add("网络吞吐", telemetry.networkThroughputMbps, suffix: " Mb/s")
        add("视频帧率", telemetry.observedFps, suffix: " fps")
        if let dropped = telemetry.droppedFrameCount { metrics.append(.init("丢帧数", "\(dropped)")) }
        add("前向缓冲", telemetry.forwardBufferSeconds, suffix: " s")
        add("显示队列", telemetry.displayCushionSeconds, suffix: " s")
        if let bytes = telemetry.readerWindowAheadBytes { metrics.append(.init("读取缓存", Self.byteCount(bytes))) }
        if let bytes = telemetry.cachedBytes { metrics.append(.init("数据缓存", Self.byteCount(bytes))) }
        add("音画偏差", telemetry.avSyncGapMs, suffix: " ms")
        metrics.append(.init("内存占用", "\(telemetry.rssMb) MB"))
        return metrics
    }

    private static func byteCount<T: BinaryInteger>(_ count: T) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }
    public func load(url: URL, configuration: EngineConfiguration) async throws {
        let engine = try AetherEngine()
        self.engine = engine
        engine.deactivatesAudioSessionOnStop = false
        // Preserve paused sessions across background suspension instead of
        // tearing down after the default grace window. System-invalidated
        // pipelines still use the existing foreground/error recovery paths.
        engine.retainsVideoPipelineWhenBackgrounded = true
        engine.bind(view: surface)
        try await load(url: url, configuration: configuration, on: engine)
    }

    public var canReplaceMediaInPictureInPicture: Bool {
        pip?.isPictureInPictureActive == true && pipLayer != nil && pipLayer === engine?.nativePlayerLayer
    }

    public func replaceMediaInPictureInPicture(url: URL, configuration: EngineConfiguration) async throws {
        guard let engine else { throw PlaybackCoreError.failed("画中画播放器已关闭。") }
        engine.prepareForItemReplacement()
        try await load(url: url, configuration: configuration, on: engine)
    }

    private func load(url: URL, configuration: EngineConfiguration, on engine: AetherEngine) async throws {
        clearDownloadedSubtitles()
        cueSubscription = engine.$subtitleCues.sink { [weak self] cues in
            self?.timeline = SubtitleTimeline(cues)
            self?.subtitleTimelineChanged = true
        }
        await localPreview?.shutdown()
        try Task.checkCancellation()
        localPreview = url.isFileURL ? FrameExtractor(url: url) : nil
        measuresNetworkInput = ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        downloadSessionID = UUID().uuidString
        self.configuration = configuration
        lastUsableSnapshot = nil
        configure(configuration)
        var options = LoadOptions()
        options.autoplay = configuration.autoplay
        options.audioShaping = AudioShaping(binaural: configuration.headphoneSpatialAudio)
        options.preferredDecodePath = configuration.decoder == .software ? .software : .automatic
        options.httpHeaders = configuration.requestHeaders
        // Prepare native renditions for PiP and external playback, not inline overlays.
        options.prepareNativeSubtitles = true
        if let limit = configuration.preloadCacheLimitBytes {
            options.sessionCacheByteBudget = limit
            options.sessionCacheHardLimitBytes = limit
        }
        options.externalSubtitles = configuration.externalSubtitles.map {
            ExternalSubtitleTrack(url: $0.url, name: $0.name, language: $0.language,
                                  httpHeaders: $0.headers, formatHint: $0.format)
        }
        _ = try await engine.load(url: url, startPosition: configuration.position, options: options)
        try Task.checkCancellation()
        engine.clearSubtitle()
        syncSubtitleOutput(engine)
        configure(configuration)
    }
    var maximumPlaybackRate: Float { engine?.maxSupportedRate ?? 2 }
    private var temporaryRate: Float?

    func setTemporaryRate(_ rate: Float?) {
        temporaryRate = rate
        engine?.setRate(rate ?? configuration.rate)
    }

    public func configure(_ configuration: EngineConfiguration) {
        let disablingAutomaticPiP = self.configuration.automaticPiP && !configuration.automaticPiP
        let spatialAudioChanged = self.configuration.headphoneSpatialAudio != configuration.headphoneSpatialAudio
        self.configuration = configuration
        if disablingAutomaticPiP {
            manualPiPRequested = false
            discardPiPController()
        }
        updateSubtitles(style: configuration.subtitleStyle, delay: configuration.subtitleDelay)
        if spatialAudioChanged {
            engine?.setAudioShaping(AudioShaping(binaural: configuration.headphoneSpatialAudio))
        }
        engine?.backgroundPlaybackEnabled = configuration.backgroundEnabled
        engine?.volume = configuration.muted ? 0 : 1
        engine?.setRate(temporaryRate ?? configuration.rate)
        engine?.currentAVPlayer?.allowsExternalPlayback = true
        applyVideoGravity(pipActive: pip?.isPictureInPictureActive == true || engine?.pictureInPictureActive == true)
        pip?.canStartPictureInPictureAutomaticallyFromInline = configuration.automaticPiP
    }

    func updateSubtitles(style: VesperSubtitleStyle, delay: Double) {
        configuration.subtitleStyle = style
        configuration.subtitleDelay = delay
        engine?.setSoftwareSubtitleDelay(delay)
        engine?.invalidateSubtitleFrameOverlay()
        if let engine { syncNativeSubtitleStyle(engine) }
    }

    private weak var styledSubtitleItem: AVPlayerItem?
    private var appliedSubtitleStyle: VesperSubtitleStyle?

    private func syncNativeSubtitleStyle(_ engine: AetherEngine) {
        guard let player = engine.currentAVPlayer, let item = player.currentItem else { return }
        let style = configuration.subtitleStyle
        guard styledSubtitleItem !== item || appliedSubtitleStyle != style else { return }
        func argb(_ rgb: Int, alpha: Double) -> [Double] {
            [alpha, Double((rgb >> 16) & 255) / 255, Double((rgb >> 8) & 255) / 255, Double(rgb & 255) / 255]
        }
        let attributes: [String: Any] = [
            kCMTextMarkupAttribute_RelativeFontSize as String: style.size / 22 * 100,
            kCMTextMarkupAttribute_FontFamilyName as String: style.subtitleFont.familyName,
            kCMTextMarkupAttribute_BoldStyle as String: style.bold,
            kCMTextMarkupAttribute_ForegroundColorARGB as String: argb(style.color, alpha: 1),
            kCMTextMarkupAttribute_BackgroundColorARGB as String: argb(style.background, alpha: style.opacity)
        ]
        guard let rule = AVTextStyleRule(textMarkupAttributes: attributes) else { return }
        item.textStyleRules = [rule]
        styledSubtitleItem = item
        appliedSubtitleStyle = style
    }
    public func play() { engine?.play() }
    public func pause() { engine?.pause() }
    public var renderedFrameMarker: Double? {
        guard let engine, engine.sourceTimeFollowsPicture, engine.sourceTime.isFinite else { return nil }
        return engine.sourceTime
    }
    public func seek(to seconds: Double) async throws { try await seek(to: seconds, fast: false) }
    public func seek(to seconds: Double, fast: Bool) async throws {
        guard let engine else { throw PlaybackCoreError.cancelled }
        await engine.seek(to: seconds, exact: !fast)
        try Task.checkCancellation()
    }
    public func scrubPreview(at seconds: Double) async -> UIImage? {
        guard let engine else { return nil }
        let sourceWidth = Int(engine.sourceVideoWidth)
        let previewWidth = sourceWidth > 0 ? sourceWidth : 1920
        if let localPreview {
            let image = await localPreview.thumbnail(at: seconds, maxWidth: previewWidth)
            return image.map { UIImage(cgImage: $0) }
        }
        let frame = await engine.scrubPreviewFrame(atSeconds: seconds, refined: false, maxWidth: previewWidth,
                                                   isCancelled: { Task.isCancelled })
        return frame.map { UIImage(cgImage: $0.image) }
    }
    // Only this process owns these working files. Clear crash leftovers once, before first use.
    private static let subtitleWorkDirectory: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("VesperSubtitleWork", isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        return url
    }()

    static func prepareSubtitleWorkspace() {
        _ = subtitleWorkDirectory
    }

    private var downloadedSubtitles: [String: (id: Int, url: URL, attachment: SubtitleAttachment)] = [:]
    private var subtitleCanvas: SubtitleCanvas?
    private var timeline = SubtitleTimeline()
    private var subtitleTimelineChanged = false
    private var cueSubscription: AnyCancellable?
    private var pipFrames: SubtitlePiPFrames?
    private var nativeSubtitlesRequested = false

    private func syncSubtitleOutput(_ engine: AetherEngine) {
        syncNativeSubtitleStyle(engine)
        let pipActive = engine.pictureInPictureActive
        let external = engine.currentAVPlayer?.isExternalPlaybackActive == true
        let native = external || (pipActive && engine.videoRoute == .loopback)
        if native != nativeSubtitlesRequested {
            nativeSubtitlesRequested = native
            engine.setNativeSubtitleRendering(native)
        }
        if pipActive && engine.videoRoute == .software {
            if pipFrames == nil {
                let frames = SubtitlePiPFrames()
                pipFrames = frames
                engine.subtitleFrameOverlayProvider = { pts, size, cached in
                    frames.render(pts: pts, size: size, cached: cached)
                }
            }
        } else if pipFrames != nil {
            engine.subtitleFrameOverlayProvider = nil
            pipFrames = nil
        }
    }

    var subtitleVideoSize: CGSize {
        guard let engine else { return .zero }
        if let display = engine.softwareDisplaySize ?? engine.currentAVPlayer?.currentItem?.presentationSize,
           display.width > 0, display.height > 0 { return display }
        return CGSize(width: CGFloat(engine.sourceVideoWidth), height: CGFloat(engine.sourceVideoHeight))
    }

    func refreshSubtitles(at mediaTime: Double) {
        guard let engine else { return }
        syncSubtitleOutput(engine)
        guard engine.isSubtitleActive, let id = engine.activeSubtitleTrackIndex,
              !engine.needsForegroundVideoRestore, !nativeSubtitlesRequested else {
            subtitleCanvas?.isHidden = true
            pipFrames?.update(.init())
            return
        }
        // Remote HLS renditions are drawn by AVPlayer. Downloaded files still supply cues.
        let downloaded = downloadedSubtitles.values.contains(where: { $0.id == id })
        let time = downloaded ? mediaTime : engine.sourceTime
        guard engine.subtitleTracks.first(where: { $0.id == id })?.isNativelyRenderedSubtitle != true else {
            subtitleCanvas?.isHidden = true
            pipFrames?.update(.init())
            return
        }
        let style = configuration.subtitleStyle
        let delay = configuration.subtitleDelay
        if let pipFrames {
            subtitleCanvas?.isHidden = true
            // Embedded cues use the frame PTS directly, even while the playback clock is unavailable.
            // For downloaded cues keep the last input until the two clocks can be mapped again.
            let sourceTime = engine.sourceTime
            guard !downloaded || (mediaTime.isFinite && sourceTime.isFinite) else { return }
            let shift = downloaded ? mediaTime - sourceTime : 0
            pipFrames.update(.init(timeline: timeline, style: style, timeShift: shift - delay))
            if subtitleTimelineChanged {
                subtitleTimelineChanged = false
                engine.invalidateSubtitleFrameOverlay()
            }
            return
        }
        if subtitleCanvas == nil {
            let canvas = SubtitleCanvas(frame: surface.bounds)
            surface.addSubview(canvas)
            subtitleCanvas = canvas
        }
        let coded = CGSize(width: CGFloat(engine.sourceVideoWidth), height: CGFloat(engine.sourceVideoHeight))
        subtitleCanvas?.update(timeline.frame(at: time - delay), style: style,
                               coded: coded, display: subtitleVideoSize, mode: configuration.aspectMode)
    }

    func installSubtitle(_ data: Data, key: String, name: String, language: String?, format: String,
                         created: Date = Date()) async throws -> String {
        guard let engine else { throw CancellationError() }
        if let existing = downloadedSubtitles[key] {
            let candidate = try await engine.prepareExternalSubtitle(id: existing.id)
            try Task.checkCancellation()
            guard self.engine === engine else { throw CancellationError() }
            return String(try engine.commitExternalSubtitle(candidate).id)
        }
        let ext = ["vtt", "ass", "ssa"].contains(format.lowercased()) ? format.lowercased() : "srt"
        try FileManager.default.createDirectory(at: Self.subtitleWorkDirectory, withIntermediateDirectories: true)
        let url = Self.subtitleWorkDirectory.appendingPathComponent("\(UUID()).\(ext)")
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            let track = ExternalSubtitleTrack(url: url, name: name, language: language, httpHeaders: [:])
            let candidate = try await engine.prepareExternalSubtitle(track)
            try Task.checkCancellation()
            guard self.engine === engine else { throw CancellationError() }
            let info = try engine.commitExternalSubtitle(candidate)
            let attachment = SubtitleAttachment(key: key, name: name, language: language, format: ext, created: created)
            downloadedSubtitles[key] = (info.id, url, attachment)
            return String(info.id)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    func subtitleAttachment(for id: String) -> (SubtitleAttachment, URL)? {
        guard let entry = downloadedSubtitles.values.first(where: { String($0.id) == id }) else { return nil }
        return (entry.attachment, entry.url)
    }

    func isDownloadedSubtitle(_ id: String) -> Bool {
        downloadedSubtitles.values.contains { String($0.id) == id }
    }

    func importedSubtitleKey(for id: String) -> String? {
        downloadedSubtitles.first { $0.key.hasPrefix("local:") && String($0.value.id) == id }?.key
    }

    func removeImportedSubtitle(key: String) {
        guard key.hasPrefix("local:"), let file = downloadedSubtitles.removeValue(forKey: key) else { return }
        engine?.removeExternalSubtitleTrack(id: file.id)
        try? FileManager.default.removeItem(at: file.url)
    }

    private func clearDownloadedSubtitles() {
        cueSubscription = nil
        timeline = SubtitleTimeline()
        subtitleCanvas?.removeFromSuperview()
        subtitleCanvas = nil
        engine?.subtitleFrameOverlayProvider = nil
        pipFrames = nil
        nativeSubtitlesRequested = false
        for file in downloadedSubtitles.values { try? FileManager.default.removeItem(at: file.url) }
        downloadedSubtitles.removeAll()
    }

    public func shutdown() async {
        pip?.delegate = nil; pip?.stopPictureInPicture(); pip = nil; pipLayer = nil; pipSampleLayer = nil
        engine?.stop(finalTeardown: true)
        clearDownloadedSubtitles()
        await engine?.releaseScrubPreviewDecoders()
        await localPreview?.shutdown()
        localPreview = nil
        engine = nil
        manualPiPRequested = false
    }
    public func selectAudio(_ id: String) { if let index = Int(id) { engine?.selectAudioTrack(index: index) } }
    public func selectSubtitle(_ id: String?) {
        subtitleCanvas?.isHidden = true
        pipFrames?.update(.init())
        engine?.invalidateSubtitleFrameOverlay()
        if let id, let index = Int(id) { engine?.selectSubtitleTrack(index: index) }
        else { engine?.clearSubtitle() }
    }
    private func applyVideoGravity(pipActive: Bool) {
        let mode: VideoAspectMode = pipActive ? .automatic : configuration.aspectMode
        if mode.stretches { engine?.videoGravity = .resize }
        else { engine?.videoGravity = mode == .fill ? .resizeAspectFill : .resizeAspect }
    }

    public func setPiPActive(_ active: Bool) {
        if !active { manualPiPRequested = false }
        engine?.pictureInPictureActive = active
        if let engine { syncSubtitleOutput(engine) }
        applyVideoGravity(pipActive: active)
    }
    public func preparePiP() { manualPiPRequested = true }
    public func startPiP() {
        engine?.videoGravity = .resizeAspect
        nativePiPController?.startPictureInPicture()
    }
    public func stopPiP() { pip?.stopPictureInPicture() }

    private func discardPiPController() {
        guard pip != nil else { return }
        pip?.delegate = nil
        pip?.stopPictureInPicture()
        pip?.contentSource = nil
        pip = nil; pipLayer = nil; pipSampleLayer = nil
        engine?.pictureInPictureActive = false
    }

}

/// Probing does not create a playback engine or touch the audio session.
public enum AetherMediaProbe {
    static func thumbnail(_ url: URL) async -> UIImage? {
        let image = await FrameExtractor(url: url).thumbnail(at: 0, maxWidth: 900)
        return image.map { UIImage(cgImage: $0) }
    }

    public static func inspect(_ url: URL) throws -> MediaProbe {
        let probe = try AetherEngine.probe(url: url)
        var result = MediaProbe()
        result.duration = probe.durationSeconds
        result.width = Int(probe.videoWidth); result.height = Int(probe.videoHeight)
        result.hasVideo = probe.videoCodecID != 0 && result.width > 0 && result.height > 0
        result.container = probe.containerFormat
        result.fields["视频编码"] = probe.videoCodecName
        result.fields["动态范围"] = String(describing: probe.videoFormat)
        result.fields["视频轨道数量"] = result.hasVideo ? "1" : "0"
        result.fields["音轨数量"] = String(probe.audioTracks.count)
        if let rate = probe.videoFrameRate { result.fields["帧率"] = String(format: "%.3f fps", rate) }
        if let format = probe.videoStreamFormat {
            result.fields["像素格式"] = format.pixelFormat
            result.fields["视频位深"] = format.bitDepth.map { "\($0) bit" }
            result.fields["色彩原色"] = format.colorPrimaries
            result.fields["传递函数"] = format.transfer
            result.fields["色彩矩阵"] = format.matrix
            result.fields["全范围色彩"] = format.range
            result.fields["编码规格"] = format.profile
        }
        if let audio = probe.audioTracks.first {
            result.fields["音频编码"] = audio.codec
            if audio.sampleRate > 0 { result.fields["采样率"] = "\(audio.sampleRate) Hz" }
            if audio.channels > 0 { result.fields["声道数"] = String(audio.channels) }
            if audio.bitrate > 0 { result.fields["音频码率"] = String(format: "%.1f kbit/s", Double(audio.bitrate) / 1000) }
        }
        return result
    }
}

/// Prepare a source without opening another playback session.
public enum AetherSourcePrewarm {
    public static func prepare(url: URL, headers: [String: String], byteBudget: Int) async -> Bool {
        let report = await AetherEngine.prewarm(url: url, httpHeaders: headers, byteBudget: byteBudget)
        return report.isWarm
    }

    public static func discard() { AetherEngine.discardPrewarmedSources() }
}
