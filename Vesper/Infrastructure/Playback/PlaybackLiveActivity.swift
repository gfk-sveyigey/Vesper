import ActivityKit
import Foundation
import OSLog

@MainActor
final class PlaybackLiveActivity {
    struct Presentation: Equatable, Sendable {
        let content: PlaybackActivityAttributes.ContentState?
        let canStart: Bool
    }

    private var activityID: String?
    private var pending: Presentation?
    private var isUpdating = false
    private var didClearPreviousActivities = false

    func sync(_ presentation: Presentation) {
        pending = presentation
        guard !isUpdating else { return }
        isUpdating = true
        Task {
            // Reconcile sequentially so a slow ActivityKit update cannot outlive a later stop.
            while let presentation = pending {
                pending = nil
                if !didClearPreviousActivities {
                    await Self.clearPreviousActivities()
                    didClearPreviousActivities = true
                    if pending != nil { continue }
                }
                activityID = await Self.apply(presentation, activityID: activityID)
            }
            isUpdating = false
        }
    }

    @concurrent
    private nonisolated static func clearPreviousActivities() async {
        for previous in Activity<PlaybackActivityAttributes>.activities {
            await previous.end(nil, dismissalPolicy: .immediate)
        }
    }

    @concurrent
    private nonisolated static func apply(_ presentation: Presentation, activityID: String?) async -> String? {
        let activity = Activity<PlaybackActivityAttributes>.activities.first { $0.id == activityID }
        guard let state = presentation.content, ActivityAuthorizationInfo().areActivitiesEnabled else {
            if let activity {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            return nil
        }

        if let activity, activity.activityState == .active || activity.activityState == .stale {
            if activity.content.state != state {
                await activity.update(ActivityContent(state: state, staleDate: nil, relevanceScore: state.isPlaying ? 100 : 0))
            }
            return activity.id
        }

        guard presentation.canStart else { return nil }
        do {
            return try Activity.request(
                attributes: PlaybackActivityAttributes(),
                content: ActivityContent(state: state, staleDate: nil, relevanceScore: state.isPlaying ? 100 : 0),
                pushType: nil
            ).id
        } catch {
            let logger = Logger(subsystem: "com.aholic.vesper", category: "PlaybackLiveActivity")
            logger.error("Unable to start playback Live Activity: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
