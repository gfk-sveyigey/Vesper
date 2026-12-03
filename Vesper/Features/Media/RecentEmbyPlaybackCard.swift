import SwiftUI
import UIKit
import Network

struct RecentEmbyPlaybackCard: View {
    let source: MediaSource
    let entry: EmbyResumeEntry
    let artworkZoom: Namespace.ID
    let open: (EmbyMediaRoute) -> Void
    let clear: (MediaItem) -> Void
    let setPlayed: (MediaItem, Bool) -> Void

    private var item: MediaItem { entry.item }
    private var title: String {
        guard entry.item.embyItemType == "Episode" else { return entry.item.title }
        let series = entry.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = [entry.item.title]
        if let series, !series.isEmpty { parts[0] = series }
        if let season = entry.seasonNumber {
            parts.append(season == 0
                         ? VesperLocalization.string("特别篇")
                         : VesperLocalization.localized("第\(season)季"))
        } else if let seasonName = entry.seasonName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !seasonName.isEmpty {
            parts.append(seasonName)
        }
        if let episode = entry.episodeNumber {
            parts.append(VesperLocalization.localized("第\(episode)集"))
        }
        return parts.joined(separator: " · ")
    }

    init(source: MediaSource, entry: EmbyResumeEntry, artworkZoom: Namespace.ID,
         open: @escaping (EmbyMediaRoute) -> Void, clear: @escaping (MediaItem) -> Void,
         setPlayed: @escaping (MediaItem, Bool) -> Void) {
        self.source = source
        self.entry = entry
        self.artworkZoom = artworkZoom
        self.open = open
        self.clear = clear
        self.setPlayed = setPlayed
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
                borderWidth: 1,
                artworkTreatment: .continueWatchingArtwork,
                showsStatusBackground: false,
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
                MediaThumbnailPreview(source: source, item: item, previewTitle: title,
                                      usesLandscapeArtwork: true, serverResume: entry)
            },
            menuItems: { playbackActions },
            statusInfo: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(uiColor: .label))
                        .lineLimit(1)
                    MediaPlaybackStatus(position: entry.position, duration: entry.item.duration,
                                        played: entry.item.isPlayed == true)
                        .font(.caption)
                        .foregroundStyle(Color(uiColor: .secondaryLabel))
                }
                .padding(.leading, 12)
                .padding(.trailing, 50)
                .padding(.bottom, 5)
            },
            title: { EmptyView() }
        )
            .onTapGesture { open(detailRoute) }
    }

    @ViewBuilder
    private var playbackActions: some View {
        Button(item.embyItemType == "Episode" ? "前往单集" : "详情", systemImage: "info.circle") { open(detailRoute) }
        if entry.position > 0 {
            Button("清除播放进度", systemImage: "clock.arrow.circlepath") { clear(item) }
        }
        let played = entry.item.isPlayed == true
        Button(played ? "标记为未观看" : "标记为已观看",
               systemImage: played ? "circle" : "checkmark.circle") {
            setPlayed(item, !played)
        }
    }

}
