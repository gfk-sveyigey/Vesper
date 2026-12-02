import ActivityKit
import Foundation
import OSLog

@MainActor
final class PlaybackLiveActivity {
    struct Presentation: Equatable {
        let content: PlaybackActivityAttributes.ContentState?
        let canStart: Bool
    }

    private let logger = Logger(subsystem: "com.aholic.vesper", category: "PlaybackLiveActivity")
    private var activity: Activity<PlaybackActivityAttributes>?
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
                await apply(presentation)
            }
            isUpdating = false
        }
    }

    private func apply(_ presentation: Presentation) async {
        if !didClearPreviousActivities {
            didClearPreviousActivities = true
            for previous in Activity<PlaybackActivityAttributes>.activities {
                await previous.end(nil, dismissalPolicy: .immediate)
            }
            guard pending == nil else { return }
        }

        guard let state = presentation.content, ActivityAuthorizationInfo().areActivitiesEnabled else {
            if let activity {
                self.activity = nil
                await activity.end(nil, dismissalPolicy: .immediate)
            }
            return
        }

        if let activity, activity.activityState == .active || activity.activityState == .stale {
            if activity.content.state != state {
                await activity.update(ActivityContent(state: state, staleDate: nil))
            }
        } else if presentation.canStart {
            do {
                activity = try Activity.request(
                    attributes: PlaybackActivityAttributes(),
                    content: ActivityContent(state: state, staleDate: nil),
                    pushType: nil
                )
            } catch {
                logger.error("Unable to start playback Live Activity: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
