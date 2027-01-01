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

/// Legacy presentation has no source capability, media URL or actionable item.
struct LegacyHistoryRow: Identifiable {
    let id: Int
    let title: String
    let sourceName: String
    let position: Double
    let duration: Double
    let played: Bool

    static func visible(_ entries: [PlaybackHistoryEntry], protectsSources: Bool, privacyEnabled: Bool,
                        protectedIDs: Set<UUID>, privacyUnknown: Bool) -> [Self] {
        entries.enumerated().compactMap { index, entry in
            guard entry.hiddenFromHistory != true,
                  !protectsSources || privacyEnabled || (!privacyUnknown && !protectedIDs.contains(entry.source.id)
                    && !protectedIDs.contains(entry.mediaID.sourceID)) else { return nil }
            return Self(id: index, title: entry.title, sourceName: entry.source.name,
                        position: entry.position.isFinite ? max(0, entry.position) : 0,
                        duration: entry.duration.isFinite ? max(0, entry.duration) : 0, played: entry.isFullyWatched)
        }
    }
}
