import SwiftUI
import UIKit
import Network

struct RecentEmbyPlaybackCard: View {
    let source: MediaSource
    let entry: PlaybackHistoryEntry
    let artworkZoom: Namespace.ID
    let open: (EmbyMediaRoute) -> Void
    let clear: (MediaItem) -> Void
    let setPlayed: (MediaItem, Bool) -> Void

    @EnvironmentObject private var playback: PlaybackSession
    @EnvironmentObject private var library: SourceLibrary
    @State private var item: MediaItem
    @State private var title: String

    init(source: MediaSource, entry: PlaybackHistoryEntry, artworkZoom: Namespace.ID,
         open: @escaping (EmbyMediaRoute) -> Void, clear: @escaping (MediaItem) -> Void,
         setPlayed: @escaping (MediaItem, Bool) -> Void) {
        self.source = source
        self.entry = entry
        self.artworkZoom = artworkZoom
        self.open = open
        self.clear = clear
        self.setPlayed = setPlayed
        _item = State(initialValue: entry.item)
        _title = State(initialValue: entry.title)
    }

    private var detailRoute: EmbyMediaRoute {
        .detail(source, item, origin: .shelf("recent"))
    }

    private var artworkRequest: MediaGridCardArtworkRequest {
        MediaGridCardArtworkRequest(
            identity: "\(AppCacheStore.embyArtworkKey(for: item, source: source))|recent-landscape",
            load: {
                await MediaThumbnailLoader.shared.load(item, source: source, aspectRatio: 1.5,
                                                       imageOrientation: .landscape, allowsRemotePrimary: false,
                                                       prefersLandscapeMovieArtwork: true)
            }
        )
    }

    var body: some View {
        MediaGridCard(
            artworkRequest: artworkRequest,
            showsStatusInfo: true,
            menuPresentation: .buttonAndCard,
            style: MediaGridCardStyle(
                cardWidth: 246,
                cardHeight: 164,
                imageAspectRatio: 1.5,
                fixedImageHeight: 164,
                artworkContentMode: .fill,
                imageCornerRadius: 12,
                artworkTreatment: .recentArtwork,
                overlayTrailingInset: 10,
                overlayBottomInset: 10,
                actionMenuWidth: 36,
                actionMenuHeight: 30,
                actionMenuSymbolSize: 18,
                actionMenuSymbolWeight: .semibold,
                actionMenuForeground: .secondary,
                actionMenuUsesMaterialBackground: false,
                showsTitle: false,
                showsMetadata: false
            ),
            artworkTransitionSource: MediaGridCardArtworkTransitionSource(id: detailRoute, namespace: artworkZoom),
            placeholder: { state in
                switch state {
                case .failed(_), .unavailable:
                    MediaCardBackdrop(showsMissingArtwork: true)
                case .loading, .loaded(_):
                    MediaCardBackdrop()
                }
            },
            menuPreview: { _ in
                MediaThumbnailPreview(source: source, item: item, historyEntry: entry,
                                      previewTitle: title, usesLandscapeArtwork: true)
            },
            menuItems: { playbackActions },
            statusInfo: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    MediaPlaybackStatus(position: entry.position, duration: entry.duration,
                                        played: playback.effectivePlayed(for: item))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .shadow(color: Color(uiColor: .systemBackground).opacity(0.85), radius: 2)
                .padding(.leading, 12)
                .padding(.trailing, 50)
                .padding(.bottom, 5)
            },
            title: { EmptyView() }
        )
            .mediaArtworkBorder()
            .onTapGesture { open(detailRoute) }
            .task(id: "\(source.id)|\(entry.mediaID.localID)") {
                do {
                    let details = try await library.seriesCatalog.detailMetadata(for: entry.item, source: source)
                    guard !Task.isCancelled else { return }
                    item = details.item
                    if details.item.embyItemType == "Episode", let series = details.series {
                        var seasonCount = series.embyPresentation?.seasonCount
                        if seasonCount == nil {
                            seasonCount = try? await library.seriesCatalog.seriesSeasonCount(for: series, source: source)
                        }
                        guard !Task.isCancelled else { return }
                        let count = seasonCount ?? 1
                        var parts = [series.title]
                        if count > 1, let season = details.seasonNumber {
                            parts.append(VesperLocalization.localized("第\(season)季"))
                        }
                        if let number = details.episodeNumber {
                            parts.append(VesperLocalization.localized("第\(number)集"))
                        }
                        title = parts.joined(separator: " · ")
                    } else {
                        title = details.item.title
                    }
                } catch { }
            }
    }

    @ViewBuilder
    private var playbackActions: some View {
        Button(item.embyItemType == "Episode" ? "前往单集" : "详情", systemImage: "info.circle") { open(detailRoute) }
        if entry.position > 0 {
            Button("清除播放进度", systemImage: "clock.arrow.circlepath") { clear(item) }
        }
        let played = playback.effectivePlayed(for: item)
        Button(played ? "标记为未观看" : "标记为已观看",
               systemImage: played ? "circle" : "checkmark.circle") {
            setPlayed(item, !played)
        }
    }

}
