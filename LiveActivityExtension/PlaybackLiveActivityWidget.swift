import ActivityKit
import SwiftUI
import WidgetKit

@main
struct PlaybackLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PlaybackActivityAttributes.self) { context in
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    title(context.state)
                        .font(.headline)
                        .lineLimit(1)
                    Text(status(context.state))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: symbol(context.state))
                    .frame(width: 28)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "play.rectangle")
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Image(systemName: symbol(context.state))
                        .accessibilityLabel(Text(status(context.state)))
                }
                DynamicIslandExpandedRegion(.bottom) {
                    title(context.state)
                        .font(.headline)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: "play.rectangle")
                    .accessibilityLabel("Vesper")
            } compactTrailing: {
                Image(systemName: symbol(context.state))
                    .accessibilityLabel(Text(status(context.state)))
            } minimal: {
                Image(systemName: symbol(context.state))
                    .accessibilityLabel(Text(status(context.state)))
            }
        }
    }

    private func title(_ state: PlaybackActivityAttributes.ContentState) -> Text {
        if let title = state.title { return Text(verbatim: title) }
        return Text("Vesper")
    }

    private func status(_ state: PlaybackActivityAttributes.ContentState) -> LocalizedStringKey {
        if state.isLoading { return "正在加载" }
        return state.isPlaying ? "播放" : "暂停"
    }

    private func symbol(_ state: PlaybackActivityAttributes.ContentState) -> String {
        if state.isLoading { return "ellipsis" }
        return state.isPlaying ? "play.fill" : "pause.fill"
    }
}
