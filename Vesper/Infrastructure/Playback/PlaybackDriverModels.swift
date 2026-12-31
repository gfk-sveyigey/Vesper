import Foundation
import UIKit
import AVKit

public enum DecodePreference: String, Sendable { case hardware, software }
public enum EnginePhase: Sendable, Equatable { case idle, loading, playing, paused, ended, failed(String) }

public struct EngineTrack: Sendable, Equatable {
    public let id: String
    public let name: String
    public let language: String?
    public let codec: String?
    public let selected: Bool
    public let sourceTitle: String?
    public let channels: Int?
    public init(id: String, name: String, language: String? = nil, codec: String? = nil, selected: Bool = false,
                sourceTitle: String? = nil, channels: Int? = nil) {
        self.id = id; self.name = name; self.language = language; self.codec = codec; self.selected = selected
        self.sourceTitle = sourceTitle; self.channels = channels
    }
}

public struct EngineDiagnosticMetric: Identifiable, Sendable, Equatable {
    public let title: String
    public let value: String
    public var id: String { title }

    public init(_ title: String, _ value: String) {
        self.title = title
        self.value = value
    }
}
/// Cumulative input bytes, with a key that changes when the measured link changes.
public struct EngineDownloadSample: Sendable {
    public let counterID: String
    public let bytes: Int64
    public init(counterID: String, bytes: Int64) {
        self.counterID = counterID
        self.bytes = bytes
    }
}

/// A short wall-clock mean over arriving source bytes, including idle time.
public struct DownloadSpeedSampler {
    private var counterID: String?
    private var samples: [(time: TimeInterval, bytes: Int64)] = []
    public init() {}

    public static func megabytesPerSecond(_ bytesPerSecond: Double?) -> String {
        guard let bytesPerSecond, bytesPerSecond.isFinite, bytesPerSecond >= 0 else { return "—" }
        return String(format: "%.2f MB/s", bytesPerSecond / 1_000_000)
    }

    public mutating func update(_ sample: EngineDownloadSample?, at time: TimeInterval) -> Double? {
        guard let sample, sample.bytes >= 0, time.isFinite else {
            counterID = nil
            samples.removeAll()
            return nil
        }
        if counterID != sample.counterID {
            samples.removeAll()
        }
        if let last = samples.last,
           time <= last.time || time - last.time > 5 || sample.bytes < last.bytes {
            samples.removeAll()
        }
        counterID = sample.counterID
        samples.append((time, sample.bytes))
        while samples.count > 2 && time - samples[1].time >= 2 {
            samples.removeFirst()
        }
        guard let first = samples.first, time > first.time else { return nil }
        return Double(sample.bytes - first.bytes) / (time - first.time)
    }
}

public struct MediaProbe: Sendable {
    public var duration: Double = 0
    public var width: Int = 0
    public var height: Int = 0
    public var hasVideo = false
    public var container: String?
    public var fields: [String: String] = [:]
    public init() {}
}

enum VideoAspectMode: CaseIterable, Sendable {
    case automatic, fill, stretch, widescreen, standard, cinema, square

    var fixedSize: CGSize? {
        switch self {
        case .automatic, .fill, .stretch: nil
        case .widescreen: CGSize(width: 16, height: 9)
        case .standard: CGSize(width: 4, height: 3)
        case .cinema: CGSize(width: 21, height: 9)
        case .square: CGSize(width: 1, height: 1)
        }
    }

    var usesFullViewport: Bool { self == .fill || self == .stretch }
    var stretches: Bool { self == .stretch || fixedSize != nil }
}

public enum VideoViewportLayout {
    public static func contentRect(sourceSize: CGSize?, viewport: CGRect, fillsScreen: Bool) -> CGRect {
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0 else { return .zero }
        guard !fillsScreen,
              let sourceSize,
              sourceSize.width.isFinite, sourceSize.height.isFinite,
              sourceSize.width > 0, sourceSize.height > 0 else { return viewport }

        let scale = min(viewport.width / sourceSize.width, viewport.height / sourceSize.height)
        let size = CGSize(width: sourceSize.width * scale, height: sourceSize.height * scale)
        return CGRect(x: viewport.midX - size.width / 2,
                      y: viewport.midY - size.height / 2,
                      width: size.width,
                      height: size.height)
    }
}

struct VesperSubtitleStyle: Codable, Equatable, Sendable {
    enum Face: String, Codable, Sendable { case system, rounded, serif, mono }
    var size = 22.0
    var face = Face.system
    var bold = true
    var color = 0xFFFFFF
    var outline = 4.0
    var shadow = true
    var background = 0x000000
    var opacity = 0.0
    var lineSpacing = 2.0
    var portrait = 12.0
    var landscape = 6.0

    static let key = "player.subtitle.style.v1"
    static func saved() -> Self {
        guard let bytes = UserDefaults.standard.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: bytes) else { return Self() }
        return value
    }
}

public struct EngineConfiguration: Sendable {
    public var decoder: DecodePreference = .hardware
    public var position: Double = 0
    public var autoplay = true
    public var rate: Float = 1
    public var muted = false
    public var headphoneSpatialAudio = true
    var aspectMode: VideoAspectMode = .automatic
    public var backgroundEnabled = true
    public var automaticPiP = false
    var subtitleStyle = VesperSubtitleStyle()
    var subtitleDelay = 0.0
    /// Optional Emby compressed-media cache budget, in bytes.
    public var preloadCacheLimitBytes: Int? = nil
    public var requestHeaders: [String: String] = [:]
    public var externalSubtitles: [EngineExternalSubtitle] = []
    public init() {}
}

public struct EngineExternalSubtitle: Sendable {
    public let url: URL
    public let name: String
    public let language: String?
    public let format: String
    public let headers: [String: String]
    public init(url: URL, name: String, language: String?, format: String, headers: [String: String] = [:]) {
        self.url = url; self.name = name; self.language = language; self.format = format; self.headers = headers
    }
}
/// Value-only state shared between the driver and playback UI.
@MainActor public struct EngineSnapshot {
    public var phase: EnginePhase = .idle
    public var isWaitingForMedia = false
    public var time: Double = 0
    public var duration: Double = 0
    public var buffered: Double = 0
    /// Cached media ranges on the timeline. Empty means the engine only exposes a frontier.
    public var bufferedRanges: [ClosedRange<Double>] = []
    public var seekable = false
    public var actualDecoder: DecodePreference?
    public var audio: [EngineTrack] = []
    public var subtitles: [EngineTrack] = []
    public var pipPossible = false
    public var pipActive = false
    /// The source is retained but its background video pipeline was released.
    /// The host must rebuild before seeking or sending another play command.
    public var requiresForegroundReload = false
    public init() {}
}
public enum PlaybackCoreError: LocalizedError {
    case failed(String), cancelled
    public var errorDescription: String? {
        switch self { case .failed(let message): message; case .cancelled: "Playback cancelled" }
    }
}
