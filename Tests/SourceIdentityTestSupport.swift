import Foundation

// Only player/remote I/O contracts unavailable in this Foundation executable.
// No identity, key codec, commit, migration or record algorithm is replaced.
struct TranscodedPlaybackResource: Sendable {
    let url: URL
    let headers: [String: String]
    let timelineOffset: Double
    let originalDuration: Double
}
@MainActor protocol PlaybackTranscodingProvider: AnyObject {
    func transcode(position: Double, forceVideoTranscode: Bool) async throws -> TranscodedPlaybackResource
    func didActivateTranscoding()
    func stopTranscoding() async
}
struct EngineExternalSubtitle: Sendable {
    let url: URL
    let name: String
    let language: String?
    let format: String
    var headers: [String: String] = [:]
}
@MainActor final class AppLock {
    static let shared = AppLock()
    var protectsSources = false
}
struct DeviceSourceAdapter: SourceAdapter {
    func media(in source: MediaSource) async throws -> [MediaItem] { [] }
}
struct EmbyFeaturedArtwork: Sendable { var poster: Data?; var logo: Data? }
@MainActor final class MediaThumbnailLoader {
    static let shared = MediaThumbnailLoader()
    func prepareCarouselArtwork(_ items: [MediaItem], source: MediaSource) async -> [MediaID: EmbyFeaturedArtwork] { [:] }
}
@MainActor enum AppLog { static var runtimeEntries: [String] = [] }
enum SharedVideoInbox {
    static var root: URL? { fatalError("Share inbox I/O is outside identity fixtures") }
    static func temporaryDirectories(in root: URL) -> [URL] { fatalError("Unexpected share inbox I/O") }
    static func clearTemporaryBatches(in root: URL) -> Bool { fatalError("Unexpected share inbox I/O") }
}
