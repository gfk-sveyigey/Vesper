import SwiftUI
import UIKit

enum MediaGridCardImageState {
    case loading
    case loaded(UIImage)
    case unavailable
    case failed(retry: () -> Void)
}

enum MediaGridCardMenuPresentation: Equatable {
    case none
    case onCard
    case button
    case buttonAndCard

    var showsButton: Bool { self == .button || self == .buttonAndCard }
    var showsContextMenu: Bool { self == .onCard || self == .buttonAndCard }
}

struct MediaGridCardArtworkTreatment {
    enum BottomEffect {
        case textLegibilityGradient
        case blurredRegion(radius: CGFloat, heightFraction: CGFloat,
                           lightTintOpacity: CGFloat, darkTintOpacity: CGFloat)
        case blendedStrip(sourceFraction: CGFloat, radius: CGFloat, startFraction: CGFloat,
                         fadeLength: CGFloat, lightTintOpacity: CGFloat, darkTintOpacity: CGFloat)
    }

    var bottomEffect: BottomEffect?

    static let none = MediaGridCardArtworkTreatment(bottomEffect: nil)
    static let recentArtwork = MediaGridCardArtworkTreatment(bottomEffect: .textLegibilityGradient)
    static let continueWatchingArtwork = MediaGridCardArtworkTreatment(bottomEffect: .textLegibilityGradient)
    static let episodeArtwork = MediaGridCardArtworkTreatment(
        bottomEffect: .blendedStrip(sourceFraction: 1.0 / 6.0, radius: 22, startFraction: 0.38,
                                    fadeLength: 45, lightTintOpacity: 0.40, darkTintOpacity: 0.35)
    )
}

enum MediaGridCardArtworkContentMode {
    case fill
    case fit
    case fitTop
}

struct MediaGridCardArtworkTransitionSource {
    let id: AnyHashable
    let namespace: Namespace.ID
}

struct MediaGridCardArtworkSurface: View {
    let image: UIImage
    let contentMode: MediaGridCardArtworkContentMode
    let treatment: MediaGridCardArtworkTreatment
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .bottom) {
                baseArtwork(size: size)
                if let effect = treatment.bottomEffect {
                    bottomEffect(effect, size: size)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func baseArtwork(size: CGSize) -> some View {
        switch contentMode {
        case .fill:
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: size.width, height: size.height).clipped()
        case .fit:
            Image(uiImage: image).resizable().scaledToFit()
                .frame(width: size.width, height: size.height)
        case .fitTop:
            let height = size.width * image.size.height / max(1, image.size.width)
            Image(uiImage: image).resizable()
                .frame(width: size.width, height: height)
                .frame(width: size.width, height: size.height, alignment: .top)
                .clipped()
        }
    }

    @ViewBuilder
    private func bottomEffect(_ effect: MediaGridCardArtworkTreatment.BottomEffect, size: CGSize) -> some View {
        switch effect {
        case .textLegibilityGradient:
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.6), location: 0.1),
                    .init(color: .black.opacity(0.2), location: 0.25),
                    .init(color: .black.opacity(0), location: 0.4)
                ],
                startPoint: .bottom,
                endPoint: .top
            )
            .frame(width: size.width, height: size.height)
        case let .blurredRegion(radius, heightFraction, lightTintOpacity, darkTintOpacity):
            let height = min(size.height, max(1, size.height * heightFraction))
            let tint = colorScheme == .dark ? Color.black.opacity(darkTintOpacity) : Color.white.opacity(lightTintOpacity)
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: size.width, height: size.height)
                .clipped()
                .padding(.bottom, radius * 2)
                .blur(radius: radius)
                .frame(width: size.width, height: height, alignment: .bottom)
                .offset(y: radius * 2)
                .frame(height: height)
                .clipped()
                .overlay { tint }
                .mask {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                }
        case let .blendedStrip(sourceFraction, radius, startFraction, fadeLength, lightTintOpacity, darkTintOpacity):
            let start = min(size.height * startFraction, max(0, imageDisplayHeight(in: size) - 32))
            let height = max(1, size.height - start)
            blendedStrip(sourceFraction: sourceFraction, radius: radius, size: size, height: height,
                         fadeLength: fadeLength, lightTintOpacity: lightTintOpacity,
                         darkTintOpacity: darkTintOpacity)
                .frame(width: size.width, height: height)
        }
    }

    private func blendedStrip(sourceFraction: CGFloat, radius: CGFloat, size: CGSize, height: CGFloat,
                              fadeLength: CGFloat, lightTintOpacity: CGFloat, darkTintOpacity: CGFloat) -> some View {
        ZStack {
            if let strip = bottomStrip(fraction: sourceFraction) {
                Image(uiImage: strip).resizable().scaledToFill()
                    .frame(width: size.width + radius * 2, height: height + radius * 2)
                    .blur(radius: radius)
            }
            (colorScheme == .dark ? Color.black.opacity(darkTintOpacity) : Color.white.opacity(lightTintOpacity))
        }
        .frame(width: size.width, height: height)
        .clipped()
        .mask {
            LinearGradient(colors: [.clear, .black], startPoint: .top,
                           endPoint: UnitPoint(x: 0.5, y: min(1, fadeLength / height)))
        }
    }

    private func imageDisplayHeight(in size: CGSize) -> CGFloat {
        size.width * image.size.height / max(1, image.size.width)
    }

    private func bottomStrip(fraction: CGFloat) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        let height = max(1, min(cgImage.height, Int(CGFloat(cgImage.height) * fraction)))
        return cgImage.cropping(to: CGRect(x: 0, y: cgImage.height - height,
                                           width: cgImage.width, height: height))
            .map { UIImage(cgImage: $0) }
    }
}

struct MediaGridCardArtworkRequest {
    let identity: AnyHashable
    let load: @MainActor () async throws -> Data?

    init(identity: AnyHashable, load: @escaping @MainActor () async throws -> Data?) {
        self.identity = identity
        self.load = load
    }
}

enum MediaCardStatusMaterialLevel: String, CaseIterable, Identifiable {
    static let storageKey = "debug.mediaCard.statusMaterial"
    static let defaultValue = MediaCardStatusMaterialLevel.regular

    case ultraThin
    case thin
    case regular
    case thick
    case ultraThick

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .ultraThin: "超薄"
        case .thin: "薄"
        case .regular: "标准"
        case .thick: "厚"
        case .ultraThick: "超厚"
        }
    }

    var material: Material {
        switch self {
        case .ultraThin: .ultraThinMaterial
        case .thin: .thinMaterial
        case .regular: .regularMaterial
        case .thick: .thickMaterial
        case .ultraThick: .ultraThickMaterial
        }
    }
}

struct MediaCardStatusBackground: View {
    @AppStorage(MediaCardStatusMaterialLevel.storageKey) private var statusMaterialRawValue = MediaCardStatusMaterialLevel.defaultValue.rawValue

    private var configuredStatusMaterial: Material {
        MediaCardStatusMaterialLevel(rawValue: statusMaterialRawValue)?.material
            ?? MediaCardStatusMaterialLevel.defaultValue.material
    }

    var body: some View {
        Rectangle()
            .fill(configuredStatusMaterial)
            .mask {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
            }
    }
}

struct MediaGridCardActionMenu<Items: View>: View {
    @ViewBuilder let items: () -> Items
    let style: MediaGridCardStyle

    var body: some View {
        Menu { items() } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: style.actionMenuSymbolSize, weight: style.actionMenuSymbolWeight))
                .foregroundStyle(style.actionMenuForeground)
                .frame(width: style.actionMenuWidth, height: style.actionMenuHeight)
                .background {
                    if style.actionMenuUsesMaterialBackground {
                        Circle().fill(.ultraThinMaterial)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多操作")
    }
}

struct MediaGridCardOverlay<Content: View>: View {
    let alignment: Alignment
    let insets: EdgeInsets
    @ViewBuilder let content: () -> Content

    init(
        alignment: Alignment,
        insets: EdgeInsets = EdgeInsets(),
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.alignment = alignment
        self.insets = insets
        self.content = content
    }

    var body: some View {
        content()
            .padding(insets)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
    }
}

enum MediaGridCardCommonMenuItems {
    @ViewBuilder
    static func details(action: @escaping () -> Void) -> some View {
        Button("详情", systemImage: "info.circle", action: action)
    }

    @ViewBuilder
    static func share(action: @escaping () -> Void) -> some View {
        Button("分享", systemImage: "square.and.arrow.up", action: action)
    }

    @ViewBuilder
    static func favorite(isFavorite: Bool, isEnabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(isFavorite ? "取消收藏" : "收藏",
               systemImage: isFavorite ? "heart.slash" : "heart", action: action)
            .disabled(!isEnabled)
    }

    @ViewBuilder
    static func watched(isWatched: Bool, isEnabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(isWatched ? "标记为未观看" : "标记为已观看",
               systemImage: isWatched ? "circle" : "checkmark.circle", action: action)
            .disabled(!isEnabled)
    }

    @ViewBuilder
    static func clearPlaybackProgress(isEnabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button("清除播放进度", systemImage: "clock.arrow.circlepath", action: action)
            .disabled(!isEnabled)
    }
}

struct MediaGridCardStyle {
    var cardWidth: CGFloat? = nil
    var cardHeight: CGFloat? = nil
    var artworkWidth: CGFloat? = nil
    var imageAspectRatio: CGFloat = 2.0 / 3.0
    var fixedImageHeight: CGFloat? = nil
    var artworkContentMode: MediaGridCardArtworkContentMode = .fill
    var imageCornerRadius: CGFloat = 12
    var usesCircularArtwork = false
    var artworkBackground: Color? = nil
    var backgroundCornerRadius: CGFloat = 16
    var borderColor: Color? = nil
    var borderWidth: CGFloat = 0
    var selectedBorderColor: Color = .accentColor.opacity(0.5)
    var detailsSpacing: CGFloat = 6
    var artworkTreatment: MediaGridCardArtworkTreatment = .none
    var showsStatusBackground = true
    var overlayTrailingInset: CGFloat = 8
    var overlayBottomInset: CGFloat = 8
    var actionMenuWidth: CGFloat = 32
    var actionMenuHeight: CGFloat = 32
    var actionMenuSymbolSize: CGFloat = 14
    var actionMenuSymbolWeight: Font.Weight = .semibold
    var actionMenuForeground: Color = .primary
    var actionMenuUsesMaterialBackground = true
    var titleFont: Font = .headline
    var titleColor: Color = .primary
    var titleLineLimit: Int? = 1
    var metadataFont: Font = .caption
    var metadataColor: Color = .secondary
    var metadataLineLimit: Int? = 1
    var showsTitle = true
    var showsMetadata = true

    static let standard = MediaGridCardStyle()
}

/// The card owns layout, image request state, overlays, and menu presentation; sources and actions are injected.
struct MediaGridCard<Placeholder: View, Overlay: View, Preview: View, MenuItems: View, StatusInfo: View, Title: View, Metadata: View>: View {
    let artworkRequest: MediaGridCardArtworkRequest
    let showsStatusInfo: Bool
    let menuPresentation: MediaGridCardMenuPresentation
    let isSelected: Bool
    let style: MediaGridCardStyle
    let artworkTransitionSource: MediaGridCardArtworkTransitionSource?
    @ViewBuilder let overlays: () -> Overlay
    @ViewBuilder let placeholder: (MediaGridCardImageState) -> Placeholder
    @ViewBuilder let menuPreview: (MediaGridCardImageState) -> Preview
    @ViewBuilder let menuItems: () -> MenuItems
    @ViewBuilder let statusInfo: () -> StatusInfo
    @ViewBuilder let title: () -> Title
    @ViewBuilder let metadata: () -> Metadata
    @Environment(\.colorScheme) private var colorScheme
    @State private var resolvedArtwork: ResolvedArtwork?
    @State private var retryGeneration = 0

    private struct ResolvedArtwork {
        let identity: AnyHashable
        let generation: Int
        let image: UIImage?
        let failed: Bool
    }

    private struct ArtworkTaskIdentity: Hashable {
        let request: AnyHashable
        let generation: Int
    }

    init(
        artworkRequest: MediaGridCardArtworkRequest,
        showsStatusInfo: Bool = false,
        menuPresentation: MediaGridCardMenuPresentation = .none,
        isSelected: Bool = false,
        style: MediaGridCardStyle = .standard,
        artworkTransitionSource: MediaGridCardArtworkTransitionSource? = nil,
        @ViewBuilder overlays: @escaping () -> Overlay = { EmptyView() },
        @ViewBuilder placeholder: @escaping (MediaGridCardImageState) -> Placeholder,
        @ViewBuilder menuPreview: @escaping (MediaGridCardImageState) -> Preview = { _ in EmptyView() },
        @ViewBuilder menuItems: @escaping () -> MenuItems = { EmptyView() },
        @ViewBuilder statusInfo: @escaping () -> StatusInfo = { EmptyView() },
        @ViewBuilder title: @escaping () -> Title,
        @ViewBuilder metadata: @escaping () -> Metadata = { EmptyView() }
    ) {
        self.artworkRequest = artworkRequest
        self.showsStatusInfo = showsStatusInfo
        self.menuPresentation = menuPresentation
        self.isSelected = isSelected
        self.style = style
        self.artworkTransitionSource = artworkTransitionSource
        self.overlays = overlays
        self.placeholder = placeholder
        self.menuPreview = menuPreview
        self.menuItems = menuItems
        self.statusInfo = statusInfo
        self.title = title
        self.metadata = metadata
    }

    var body: some View {
        cardContent
            .task(id: artworkTaskIdentity) { await loadArtwork() }
            .modifier(MediaGridCardContextMenu(
                isEnabled: menuPresentation.showsContextMenu,
                preview: { resolvedMenuPreview },
                items: menuItems
            ))
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: style.detailsSpacing) {
            artworkArea

            if style.showsTitle {
                title()
                    .font(style.titleFont)
                    .foregroundStyle(style.titleColor)
                    .lineLimit(style.titleLineLimit)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if style.showsMetadata {
                metadata()
                    .font(style.metadataFont)
                    .foregroundStyle(style.metadataColor)
                    .lineLimit(style.metadataLineLimit)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(width: style.cardWidth, height: style.cardHeight, alignment: .leading)
    }

    private var artworkArea: some View {
        transitionedArtwork
            .overlay(alignment: .bottomTrailing) {
                if menuPresentation.showsButton {
                    MediaGridCardActionMenu(items: menuItems, style: style)
                        .padding(.trailing, style.overlayTrailingInset)
                        .padding(.bottom, style.overlayBottomInset)
                }
            }
            .frame(maxWidth: .infinity, alignment: .center)
    }

    @ViewBuilder
    private var thumbnail: some View {
        if style.usesCircularArtwork {
            clippedArtwork(in: Circle())
        } else {
            clippedArtwork(in: RoundedRectangle(cornerRadius: style.imageCornerRadius))
        }
    }

    private func clippedArtwork<S: InsettableShape>(in shape: S) -> some View {
        framedArtwork
            .background {
                if let artworkBackground = style.artworkBackground {
                    RoundedRectangle(cornerRadius: style.backgroundCornerRadius)
                        .fill(artworkBackground)
                }
            }
            .clipShape(shape)
            .overlay {
                if style.borderWidth > 0 {
                    shape.strokeBorder(artworkBorderColor, lineWidth: style.borderWidth)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private var framedArtwork: some View {
        Group {
            if let fixedImageHeight = style.fixedImageHeight {
                artworkContent.frame(height: fixedImageHeight)
            } else {
                artworkContent.aspectRatio(style.imageAspectRatio, contentMode: .fit)
            }
        }
        .frame(width: style.artworkWidth, alignment: .center)
    }

    @ViewBuilder
    private var transitionedArtwork: some View {
        if let artworkTransitionSource {
            thumbnail.matchedTransitionSource(id: artworkTransitionSource.id,
                                               in: artworkTransitionSource.namespace)
        } else {
            thumbnail
        }
    }

    private var artworkContent: some View {
        ZStack {
            if case let .loaded(image) = imageState {
                MediaGridCardArtworkSurface(image: image, contentMode: style.artworkContentMode,
                                            treatment: style.artworkTreatment)
                    .id(artworkTaskIdentity)
            } else {
                placeholder(imageState)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay {
            overlays()
        }
        .overlay(alignment: .bottom) {
            if showsStatusInfo {
                VStack(alignment: .leading, spacing: 0) {
                    Spacer(minLength: 0)
                    statusInfo()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background {
                    if style.showsStatusBackground {
                        MediaCardStatusBackground()
                    }
                }
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private var artworkBorderColor: Color {
        if isSelected { return style.selectedBorderColor }
        return style.borderColor ?? MediaArtworkBorder.color
    }

    private var imageState: MediaGridCardImageState {
        guard let resolvedArtwork,
              resolvedArtwork.identity == artworkRequest.identity,
              resolvedArtwork.generation == retryGeneration else { return .loading }
        if resolvedArtwork.failed { return .failed(retry: retryArtwork) }
        if let image = resolvedArtwork.image { return .loaded(image) }
        return .unavailable
    }

    private var artworkTaskIdentity: ArtworkTaskIdentity {
        ArtworkTaskIdentity(request: artworkRequest.identity, generation: retryGeneration)
    }

    private var resolvedMenuPreview: some View {
        Group {
            if Preview.self == EmptyView.self {
                imageOnlyMenuPreview
            } else {
                menuPreview(imageState)
            }
        }
    }

    @ViewBuilder
    private var imageOnlyMenuPreview: some View {
        let width: CGFloat = 280
        let height = style.fixedImageHeight ?? width / max(0.01, style.imageAspectRatio)
        Group {
            if case let .loaded(image) = imageState {
                MediaGridCardArtworkSurface(image: image, contentMode: style.artworkContentMode,
                                            treatment: style.artworkTreatment)
            } else {
                MediaCardBackdrop()
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: style.imageCornerRadius))
        .overlay {
            if style.borderWidth > 0 {
                let borderColor = isSelected ? style.selectedBorderColor : (style.borderColor ?? MediaArtworkBorder.color)
                RoundedRectangle(cornerRadius: style.imageCornerRadius)
                    .strokeBorder(borderColor, lineWidth: style.borderWidth)
            }
        }
        .padding(12)
    }

    @MainActor
    private func loadArtwork() async {
        let identity = artworkRequest.identity
        let generation = retryGeneration
        do {
            let data = try await artworkRequest.load()
            let cacheKey = (artworkRequest.identity.base as? String).map { "card|\($0)" }
            let image = await MediaThumbnailLoader.prepareForDisplay(data, cacheKey: cacheKey)
            guard !Task.isCancelled else { return }
            resolvedArtwork = ResolvedArtwork(identity: identity, generation: generation,
                                              image: image, failed: false)
        } catch {
            guard !Task.isCancelled else { return }
            resolvedArtwork = ResolvedArtwork(identity: identity, generation: generation, image: nil, failed: true)
        }
    }

    @MainActor
    private func retryArtwork() {
        retryGeneration &+= 1
    }
}

private struct MediaGridCardContextMenu<Preview: View, Items: View>: ViewModifier {
    let isEnabled: Bool
    @ViewBuilder let preview: () -> Preview
    @ViewBuilder let items: () -> Items

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .mediaCardMenuBounds()
                .contextMenu { items() } preview: { preview() }
        } else {
            content
        }
    }
}

extension View {
    /// Apply to the sized card or row before registering its context menu.
    func mediaCardMenuBounds() -> some View {
        clipped()
            .contentShape(.interaction, Rectangle())
    }
}
