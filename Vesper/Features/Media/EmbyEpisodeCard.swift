import SwiftUI
import UIKit

struct EmbyEpisodeCard: View {
    let source: MediaSource
    let episode: EmbyEpisode
    let width: CGFloat
    let height: CGFloat
    let position: Double
    let isBusy: Bool
    let isSelected: Bool
    let open: () -> Void
    let clear: () -> Void
    let setPlayed: (Bool) -> Void

    @EnvironmentObject private var playback: PlaybackSession
    @Environment(\.colorScheme) private var colorScheme

    private var artworkKey: String {
        "\(AppCacheStore.embyArtworkKey(for: episode.item, source: source))|landscape"
    }

    private var artworkRequest: MediaGridCardArtworkRequest {
        MediaGridCardArtworkRequest(identity: artworkKey) {
            await MediaThumbnailLoader.shared.load(episode.item, source: source, aspectRatio: 16.0 / 9.0,
                                                   imageOrientation: .landscape)
        }
    }

    private var title: String { episode.displayTitle }
    private var showsEpisodeNumber: Bool { episode.displayTitle != episode.numberLabel }

    var body: some View {
        MediaGridCard(
            artworkRequest: artworkRequest,
            showsStatusInfo: true,
            menuPresentation: .buttonAndCard,
            isSelected: isSelected,
            style: MediaGridCardStyle(
                cardWidth: width,
                cardHeight: height,
                imageAspectRatio: 16.0 / 9.0,
                fixedImageHeight: height,
                artworkContentMode: .fitTop,
                imageCornerRadius: 16,
                borderColor: (colorScheme == .dark ? Color.white : Color.black).opacity(0.5),
                borderWidth: 1,
                artworkTreatment: .episodeArtwork,
                overlayTrailingInset: 10,
                overlayBottomInset: 10,
                actionMenuWidth: 36,
                actionMenuHeight: 30,
                actionMenuSymbolSize: 18,
                actionMenuSymbolWeight: .semibold,
                actionMenuForeground: .secondary,
                actionMenuUsesMaterialBackground: false
            ),
            overlays: {
                MediaGridCardOverlay(alignment: .bottomLeading) { details }
            },
            placeholder: { state in
                let missing = if case .unavailable = state { true } else if case .failed(_) = state { true } else { false }
                MediaCardBackdrop(showsMissingArtwork: missing, iconCenterY: 1.0 / 3)
            },
            menuPreview: { state in
                let previewImage: UIImage? = if case let .loaded(image) = state { image } else { nil }
                let missing = if case .unavailable = state { true } else if case .failed(_) = state { true } else { false }
                VStack(alignment: .leading, spacing: 8) {
                    MediaCardBackdrop(showsMissingArtwork: missing)
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay {
                            if let previewImage {
                                Image(uiImage: previewImage).resizable().scaledToFit()
                            }
                        }
                        .mediaArtworkBorder()
                    if showsEpisodeNumber {
                        Text(verbatim: episode.numberLabel).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(verbatim: title).font(.headline).lineLimit(2)
                }
                .frame(width: 280)
                .padding(12)
            },
            menuItems: { actions },
            statusInfo: {
                playbackRow
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
            },
            title: { EmptyView() }
        )
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .onTapGesture(perform: open)
        .accessibilityAddTraits(.isButton)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 4) {
            if showsEpisodeNumber {
                Text(verbatim: episode.numberLabel).font(.caption).foregroundStyle(.secondary)
            }
            Text(verbatim: title).font(.system(size: 16, weight: .semibold)).lineLimit(1)
            Text(verbatim: episode.item.embyPresentation?.overview ?? "")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3, reservesSpace: true)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 34)
        .frame(maxWidth: .infinity, minHeight: height * 0.5, alignment: .bottomLeading)
        .offset(y: 4)
    }

    private var playbackRow: some View {
        HStack(spacing: 7) {
            MediaPlaybackStatus(position: position, duration: episode.item.duration, played: effectivePlayed)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var actions: some View {
        Button("前往单集", systemImage: "info.circle", action: open)
        if position > 0 {
            Button("清除播放进度", systemImage: "clock.arrow.circlepath", action: clear)
                .disabled(isBusy || (playback.resumePosition(for: episode.item) > 0 && source.emby?.userID == nil))
        }
        let played = effectivePlayed
        Button(played ? "标记为未观看" : "标记为已观看",
               systemImage: played ? "circle" : "checkmark.circle") {
            setPlayed(!played)
        }
        .disabled(!playback.canSetPlayed(for: source))
    }

    private var effectivePlayed: Bool {
        playback.effectivePlayed(for: episode.item)
    }
}


// Shared image fill and bottom-edge extension for episode cards and detail heroes.
struct EmbyEpisodeArtworkSurface: View {
    let image: UIImage?
    let size: CGSize
    @Environment(\.colorScheme) private var colorScheme

    private var bottomStrip: UIImage? {
        guard let cgImage = image?.cgImage else { return nil }
        let depth = max(1, cgImage.height / 6)
        return cgImage.cropping(to: CGRect(x: 0, y: cgImage.height - depth,
                                          width: cgImage.width, height: depth))
            .map { UIImage(cgImage: $0) }
    }

    var body: some View {
        if let image {
            let artworkHeight = size.width * image.size.height / max(1, image.size.width)
            let blendStart = min(size.height * 0.38, max(0, artworkHeight - 32))
            let blurHeight = size.height - blendStart
            ZStack(alignment: .top) {
                Image(uiImage: image)
                    .resizable()
                    .frame(width: size.width, height: artworkHeight)
                    .frame(width: size.width, height: size.height, alignment: .top)
                    .clipped()
                ZStack {
                    if let bottomStrip {
                        Image(uiImage: bottomStrip).resizable()
                            .frame(width: size.width + 44, height: blurHeight + 44)
                            .blur(radius: 22)
                    }
                    (colorScheme == .dark ? Color.black.opacity(0.66) : Color.white.opacity(0.74))
                }
                .frame(width: size.width, height: blurHeight)
                .clipped()
                .mask {
                    LinearGradient(colors: [.clear, .black], startPoint: .top,
                                   endPoint: UnitPoint(x: 0.5, y: min(1, 45 / max(1, blurHeight))))
                }
                .offset(y: blendStart)
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .allowsHitTesting(false)
        }
    }
}
