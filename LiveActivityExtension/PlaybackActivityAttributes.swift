import ActivityKit
import Foundation

struct PlaybackActivityAttributes: ActivityAttributes {
    static let playerURL = URL(string: "vesper://player")!

    struct ContentState: Codable, Hashable, Sendable {
        let title: String?
        let isPlaying: Bool
        let isLoading: Bool
        let canControl: Bool
        let canSeek: Bool
        let duration: TimeInterval
        let position: TimeInterval
        let rate: Double
        let sampledAt: Date

        var progressInterval: ClosedRange<Date>? {
            guard rate > 0, duration > 0 else { return nil }
            let start = sampledAt.addingTimeInterval(-position / rate)
            let end = sampledAt.addingTimeInterval((duration - position) / rate)
            return start...end
        }
    }
}
