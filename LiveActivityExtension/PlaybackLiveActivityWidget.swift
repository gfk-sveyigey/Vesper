import ActivityKit
import AppIntents
import SwiftUI
import UIKit
import WidgetKit

@main
struct PlaybackLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: PlaybackActivityAttributes.self) { context in
            VStack(spacing: 12) {
                header(context.state)
                progress(context.state)
                controls(context.state)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .activityBackgroundTint(Color(uiColor: .secondarySystemBackground))
            .widgetURL(PlaybackActivityAttributes.playerURL)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    header(context.state)
                        .padding(.horizontal, 8)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 4) {
                        progress(context.state)
                        controls(context.state)
                    }
                    .padding(.horizontal, 8)
                }
            } compactLeading: {
                Image(systemName: "play.rectangle.fill")
                    .accessibilityLabel("Vesper")
            } compactTrailing: {
                islandStatus(context.state)
            } minimal: {
                islandStatus(context.state)
            }
            .widgetURL(PlaybackActivityAttributes.playerURL)
        }
    }

    private func header(_ state: PlaybackActivityAttributes.ContentState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "play.rectangle.fill")
                .font(.title3)
                .frame(width: 40, height: 40)
                .background(.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: state.title ?? "Vesper")
                    .font(.headline)
                    .lineLimit(1)
                if state.isLoading {
                    Text("正在加载")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func progress(_ state: PlaybackActivityAttributes.ContentState) -> some View {
        if state.duration > 0 {
            if let interval = state.progressInterval {
                ProgressView(timerInterval: interval, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
            } else {
                ProgressView(value: state.position, total: state.duration)
            }
        }
    }

    private func controls(_ state: PlaybackActivityAttributes.ContentState) -> some View {
        HStack(spacing: 26) {
            Button(intent: PlaybackActivityIntent("backward")) {
                Label("快退", systemImage: "gobackward.10")
                    .frame(width: 44, height: 44)
            }
            .disabled(!state.canSeek)
            Button(intent: PlaybackActivityIntent("toggle")) {
                Label(state.isPlaying ? "暂停" : "播放",
                      systemImage: state.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title2)
                    .frame(width: 44, height: 44)
            }
            .disabled(!state.canControl)
            Button(intent: PlaybackActivityIntent("forward")) {
                Label("快进", systemImage: "goforward.10")
                    .frame(width: 44, height: 44)
            }
            .disabled(!state.canSeek)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.title3)
        .frame(maxWidth: .infinity)
    }

    private func islandStatus(_ state: PlaybackActivityAttributes.ContentState) -> some View {
        Image(systemName: state.isLoading ? "ellipsis" : state.isPlaying ? "waveform" : "pause.fill")
            .accessibilityLabel(Text(state.isLoading ? "正在加载" : state.isPlaying ? "播放" : "暂停"))
    }
}
