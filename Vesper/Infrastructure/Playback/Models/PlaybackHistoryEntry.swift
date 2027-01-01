import Foundation

struct PlaybackHistoryEntry: Identifiable, Codable, Equatable, Sendable {
    let mediaID: MediaID
    let title: String
    let source: MediaSource
    let watchedAt: Date
    let position: Double
    let duration: Double
    var isPlayed: Bool? = nil
    var isCompleted: Bool? = nil
    var hiddenFromHistory: Bool? = nil
    var id: MediaID { mediaID }
    var isFullyWatched: Bool { isPlayed ?? isCompleted ?? false }
    static func resolvePlayed(trakt: Bool? = nil, server: Bool?, local: Bool?) -> Bool {
        trakt ?? server ?? local ?? false
    }
    var item: MediaItem {
        MediaItem(id: mediaID, title: title, resource: nil,
                  embyItemID: source.kind == .emby ? mediaID.localID : nil, duration: duration,
                  isPlayed: isFullyWatched)
    }
}

struct TraktEpisodePlaybackState: Sendable {
    var isPlayed: Bool?
    var progress: Double?
}
