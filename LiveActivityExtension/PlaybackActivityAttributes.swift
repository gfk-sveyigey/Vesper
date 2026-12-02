import ActivityKit

struct PlaybackActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        let title: String?
        let isPlaying: Bool
        let isLoading: Bool
    }
}
