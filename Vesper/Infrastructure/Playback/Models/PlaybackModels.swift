import Foundation

enum PlaybackMode: String, CaseIterable, Sendable {
    case sequential, stopAfterCurrent, repeatOne, repeatAll, shuffle

    var title: String {
        switch self {
        case .sequential: "顺序播放"
        case .stopAfterCurrent: "播完停止"
        case .repeatOne: "单个循环"
        case .repeatAll: "列表循环"
        case .shuffle: "随机播放"
        }
    }

    var symbol: String {
        switch self {
        case .sequential: "list.number"
        case .stopAfterCurrent: "stop.circle"
        case .repeatOne: "repeat.1"
        case .repeatAll: "repeat"
        case .shuffle: "shuffle"
        }
    }

    // Shuffle once, not each time a preview, remote command or preloader asks for the next item.
    func orderedQueue(_ items: [MediaItem], startingAt id: MediaID) -> [MediaItem] {
        guard self == .shuffle, let first = items.first(where: { $0.id == id }) else { return items }
        return [first] + items.filter { $0.id != id }.shuffled()
    }

    var advancesToAnotherItem: Bool { self != .repeatOne && self != .stopAfterCurrent }

    func repeatsCurrent(queueCount: Int) -> Bool {
        self == .repeatOne || (self == .repeatAll && queueCount <= 1)
    }

    // Stop and repeat-one only govern automatic transitions. Manual navigation stays available.
    func adjacentIndex(to index: Int, count: Int, forward: Bool) -> Int? {
        guard count > 1, (0..<count).contains(index) else { return nil }
        let target = index + (forward ? 1 : -1)
        if (0..<count).contains(target) { return target }
        guard self == .repeatAll else { return nil }
        return forward ? 0 : count - 1
    }
}

struct PlaybackTrack: Identifiable, Equatable {
    let id: Int32
    let name: String
    let isSelected: Bool
}

struct PlaybackVideoDetails: Sendable {
    let fileName: String
    let dimensions: String?
    let byteCount: Int?
    let synopsis: String?
    let sourceName: String
    let technical: [PlaybackDetailField]
    var duration: Double? = nil
}

struct PlaybackDetailField: Sendable {
    let label: String
    let value: String
}

struct PlaybackQueueInfo: Sendable {
    var duration: Double = 0
    var dimensions: String?
    var byteCount: Int?
}

struct PlaybackHistoryEntry: Identifiable, Codable, Sendable {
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
