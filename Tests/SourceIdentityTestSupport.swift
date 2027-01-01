import Foundation

// Only player/remote I/O contracts unavailable in this Foundation executable.
// No identity, key codec, commit, migration or record algorithm is replaced.
struct TranscodedPlaybackResource: Sendable {
    let url: URL
    let headers: [String: String]
    let timelineOffset: Double
    let originalDuration: Double
}
struct EmbyTranscodeResult: Sendable {
    let resource: TranscodedPlaybackResource
    let sessionID: String
}
@MainActor protocol PlaybackTranscodingProvider: AnyObject {
    func transcode(position: Double, forceVideoTranscode: Bool) async throws -> TranscodedPlaybackResource
    func didActivateTranscoding()
    func stopTranscoding() async
}
protocol MediaSourcePlaybackReportingService: Sendable {
    func report(source: MediaSource, itemID: String, playSessionID: String, position: Double,
                mediaSourceID: String, paused: Bool, action: String, playMethod: String, includePosition: Bool) async
    func stopTranscoding(source: MediaSource, playSessionID: String) async
    func transcodedResource(item: MediaItem, source: MediaSource, position: Double,
                            forceVideoTranscode: Bool) async throws -> EmbyTranscodeResult
}
@MainActor enum MediaSourceServices {
    static var reporting: any MediaSourcePlaybackReportingService { fatalError("Inject a controlled remote service") }
}
