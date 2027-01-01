import SwiftUI
import UIKit
import Network

@MainActor
final class MediaLayoutSettings: ObservableObject {
    static let shared = MediaLayoutSettings()

    enum Metric: String, CaseIterable {
        case thumbnailHeight, groupSpacing, titlePadding, scrollPadding
        case itemWidth, itemHeight, itemVerticalPadding, itemSpacing, endPadding, episodeCardWidth, episodeCardHeight
        case browserListTop, browserListLeading, browserListBottom, browserListTrailing
        case browserListRowHeight, browserListImageTop, browserListImageLeading, browserListImageBottom, browserListImageTrailing
        case sourceListRowHeight, sourceListIconTop, sourceListIconLeading, sourceListIconBottom, sourceListIconTrailing
        case mediaToolbarIconSize

        case mediaHeaderHeight, mediaGlassStrength, mediaGlassTint, mediaContentBlur
        case mediaGlassBorderWidth, mediaGlassBorderBlur, mediaGlassBorderOpacity
        case mediaContentOpacityCurve, mediaContentBlurCurve
        case mediaSnapThreshold, mediaSnapCollapsedThreshold, mediaSnapConflict, mediaSnapDuration, mediaSnapCurve
        case mediaEdgeTopStrength, mediaEdgeTopMaxStrength, mediaEdgeHeightCurve, mediaEdgeBottomStrength, mediaEdgeTint, mediaEdgeCurve

        case carouselBlurHeight, carouselBlurFadeHeight, carouselBlurStrength, carouselBlurTint

        var usesPercent: Bool {
            switch self {
            case .mediaGlassStrength, .mediaGlassTint, .mediaGlassBorderOpacity, .mediaEdgeTopStrength, .mediaEdgeTopMaxStrength, .mediaEdgeBottomStrength, .mediaEdgeTint, .carouselBlurHeight, .carouselBlurStrength, .carouselBlurTint: true
            default: false
            }
        }

        var defaultValue: Int {
            switch self {
            case .thumbnailHeight, .titlePadding, .scrollPadding: 0
            case .groupSpacing: 20
            case .itemWidth: 104
            case .itemHeight: 156
            case .itemVerticalPadding, .itemSpacing: 12
            case .endPadding: 20
            case .episodeCardWidth: 246
            case .episodeCardHeight: 230
            case .browserListTop: 0
            case .browserListBottom: 12
            case .browserListLeading, .browserListTrailing: 20
            case .browserListRowHeight: 80
            case .browserListImageTop, .browserListImageLeading, .browserListImageBottom, .browserListImageTrailing: 4
            case .sourceListRowHeight: 104
            case .sourceListIconTop, .sourceListIconLeading, .sourceListIconBottom, .sourceListIconTrailing: 8
            case .mediaToolbarIconSize: 17
            case .mediaHeaderHeight: 54
            case .mediaGlassStrength: 5
            case .mediaGlassTint: 50
            case .mediaGlassBorderWidth: 10
            case .mediaGlassBorderBlur: 0
            case .mediaGlassBorderOpacity: 15
            case .mediaContentBlur: 3
            case .mediaContentOpacityCurve, .mediaContentBlurCurve: 2
            case .mediaSnapThreshold, .mediaSnapCollapsedThreshold: 70
            case .mediaSnapConflict: 0
            case .mediaSnapDuration: 300
            case .mediaSnapCurve: 3
            case .mediaEdgeTopStrength: 5
            case .mediaEdgeTopMaxStrength: 70
            case .mediaEdgeBottomStrength: 0
            case .mediaEdgeTint: 50
            case .mediaEdgeCurve: 1
            case .mediaEdgeHeightCurve: 3
            case .carouselBlurHeight: 30
            case .carouselBlurFadeHeight: 110
            case .carouselBlurStrength: 60
            case .carouselBlurTint: 14
            }
        }

        var range: ClosedRange<Int> {
            switch self {
            case .thumbnailHeight: 0...600
            case .itemWidth, .itemHeight: 24...480
            case .browserListRowHeight: 60...320
            case .browserListImageTop, .browserListImageLeading, .browserListImageBottom, .browserListImageTrailing: 0...60
            case .sourceListRowHeight: 64...240
            case .sourceListIconTop, .sourceListIconLeading, .sourceListIconBottom, .sourceListIconTrailing: 0...60
            case .mediaToolbarIconSize: 10...32
            case .episodeCardWidth, .episodeCardHeight: 120...1200
            case .mediaHeaderHeight: 30...120
            case .mediaGlassStrength, .mediaGlassTint, .mediaGlassBorderOpacity, .mediaEdgeTopStrength, .mediaEdgeTopMaxStrength, .mediaEdgeBottomStrength, .mediaEdgeTint, .carouselBlurHeight, .carouselBlurStrength, .carouselBlurTint: 0...100
            case .mediaContentOpacityCurve, .mediaContentBlurCurve, .mediaEdgeCurve, .mediaEdgeHeightCurve: 0...4
            case .mediaSnapThreshold, .mediaSnapCollapsedThreshold: 5...95
            case .mediaSnapConflict: 0...1
            case .mediaSnapDuration: 100...1000
            case .mediaSnapCurve: 0...4
            case .mediaContentBlur: 0...40
            case .mediaGlassBorderWidth: 0...40
            case .mediaGlassBorderBlur: 0...10
            default: 0...120
            }
        }
    }

    private static let storageKey = "debug.mediaLayout"
    @Published private var values: [String: Int]

    private init() {
        values = UserDefaults.standard.dictionary(forKey: Self.storageKey) as? [String: Int] ?? [:]
    }

    subscript(_ metric: Metric) -> Int {
        get {
            let value = values[metric.rawValue] ?? metric.defaultValue
            return min(max(value, metric.range.lowerBound), metric.range.upperBound)
        }
        set {
            var updated = values
            updated[metric.rawValue] = min(max(newValue, metric.range.lowerBound), metric.range.upperBound)
            values = updated
            UserDefaults.standard.set(updated, forKey: Self.storageKey)
        }
    }

    // Store one integer tick per 0.05 pt.
    var mediaGlassBorderWidth: CGFloat { CGFloat(self[.mediaGlassBorderWidth]) / 20 }

    var thumbnailHeight: CGFloat? {
        let value = self[.thumbnailHeight]
        return value == 0 ? nil : CGFloat(value)
    }

    var episodeCardWidth: CGFloat { CGFloat(self[.episodeCardWidth]) }
    var episodeCardHeight: CGFloat { CGFloat(self[.episodeCardHeight]) }

    var carouselBlur: CarouselPosterBlur {
        CarouselPosterBlur(heightFraction: CGFloat(self[.carouselBlurHeight]) / 100,
                           fadeHeight: CGFloat(self[.carouselBlurFadeHeight]),
                           strength: Double(self[.carouselBlurStrength]) / 100,
                           tintOpacity: Double(self[.carouselBlurTint]) / 100)
    }

    func reset(_ metrics: [Metric]) {
        var updated = values
        for metric in metrics {
            updated.removeValue(forKey: metric.rawValue)
        }
        values = updated
        UserDefaults.standard.set(updated, forKey: Self.storageKey)
    }
}

struct MediaView: View {
    @Binding var path: NavigationPath
    @EnvironmentObject private var library: SourceLibrary
    @EnvironmentObject private var playback: PlaybackSession
    @EnvironmentObject private var incomingVideos: IncomingVideoReceiver
    @AppStorage("appearance.accent") private var accent = "vesper"
    private var localDeviceBrowser = DeviceMediaBrowserPreferences(sourceKind: .local)
    private var photosDeviceBrowser = DeviceMediaBrowserPreferences(sourceKind: .photos)
    private var deviceBrowser: DeviceMediaBrowserPreferences {
        library.selectedSource?.kind == .photos ? photosDeviceBrowser : localDeviceBrowser
    }
    @ObservedObject private var layout = MediaLayoutSettings.shared
    @Namespace private var artworkZoom
    @Namespace private var mediaSourceGlass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsEmbyShortcuts = false
    @State private var mediaScrollPosition = ScrollPosition(edge: .top)
    @State private var mediaScrollOffset: CGFloat = 0
    @State private var mediaScrollPhase: ScrollPhase = .idle
    @State private var pendingCarouselRoute: EmbyMediaRoute?
    @State private var hidesCarouselInformation = false
    @State private var carouselCrossfade = CarouselDetailCrossfade()
    @State private var localNetworkDenied = false
    @State private var routeAuthorization: EmbyRouteAuthorizationRequest?

    var body: some View {
        Group {
            if let source = library.selectedSource, source.kind == .local {
                LocalFilesView(source: source,
                               path: $path,
                               onVerticalOffsetChange: updateMediaScrollOffset,
                               onVerticalScrollPhaseChange: updateMediaScrollPhase,
                               onTopPullChange: expandEmbyShortcuts(forTopPull:)) { busy, createFolder in
                    mediaSourceMenu(localBusy: busy, createLocalFolder: createFolder)
                }
                    .id(source.id)
            } else {
                mediaContent
            }
        }
        .onChange(of: library.selectedID) { _, _ in
            path = NavigationPath()
            showsEmbyShortcuts = false
            pendingCarouselRoute = nil
            hidesCarouselInformation = false
        }
        .onChange(of: path.isEmpty) { _, isEmpty in
            if !isEmpty {
                pendingCarouselRoute = nil
            } else {
                hidesCarouselInformation = false
            }
        }
        .onDisappear {
            pendingCarouselRoute = nil
        }
        .task(id: pendingCarouselRoute) {
            guard pendingCarouselRoute != nil else { return }
            // Release the pending tap if the scroll is interrupted without reaching the top.
            do {
                try await Task.sleep(for: .seconds(6))
                pendingCarouselRoute = nil
            } catch {
                return
            }
        }
        .navigationDestination(for: EmbyMediaRoute.self) { route in
            if route.opensLibrary || route.opensFavorites || route.opensResume {
                let scope: EmbyBrowseScope = route.opensResume ? .resume : (route.opensFavorites ? .favorites : .titles)
                EmbySeriesBrowserView(source: route.source, groupTitle: route.title,
                                      parentID: route.opensLibrary ? route.itemID : nil,
                                      scope: scope,
                                      artworkZoom: route.opensFavorites ? artworkZoom : nil,
                                      openDetail: { path.append($0) })
                    .navigationTransition(.automatic)
            } else if let item = route.item {
                if route.origin == .carousel {
                    let detail = MediaDetailView(source: route.source, series: item,
                                                      startsWithCarouselInformationHidden: true,
                                                      initialHeroArtwork: library.embyHome?.featuredArtwork?[item.id])
                        .background {
                            CarouselDetailCrossfade.ReturnObserver(transition: carouselCrossfade,
                                                                   reduceMotion: reduceMotion)
                        }
                    detail
                } else if route.usesStandardDetailTransition {
                    MediaDetailView(source: route.source, series: item)
                        .navigationTransition(.automatic)
                } else {
                    MediaDetailView(source: route.source, series: item)
                        .navigationTransition(.zoom(sourceID: route, in: artworkZoom))
                }
            }
        }
        .navigationDestination(for: LocalDirectoryRoute.self) { route in
            if let source = library.selectedSource, source.kind == .local {
                LocalFilesView(source: source, directory: route.path, path: $path,
                               sourceMenu: { busy, createFolder in
                    mediaSourceMenu(localBusy: busy, createLocalFolder: createFolder)
                })
            }
        }
    }

    private var featured: [MediaItem] {
        guard library.selectedSource?.kind == .emby,
              let source = library.selectedSource, let home = library.embyHome,
              home.scope == AppCacheStore.scope(for: source) else { return [] }
        return home.featured
    }

    private var isLoadingMedia: Bool {
        if library.isLoadingEmbyHome { return true }
        if case .loading = library.content { return true }
        return false
    }

    private var mediaContent: some View {
        let featured = featured
        let showsFeaturedRegion = library.selectedSource?.kind == .emby
        let title: LocalizedStringKey = library.selectedSource.map { LocalizedStringKey("\($0.name)") } ?? "媒体"
        return VesperRootScrollView(title: title, extendsContentUnderHeader: showsFeaturedRegion,
                                   showsLoading: isLoadingMedia,
                                   scrollPosition: $mediaScrollPosition,
                                   onVerticalOffsetChange: updateMediaScrollOffset,
                                   onVerticalScrollPhaseChange: updateMediaScrollPhase,
                                   onTopPullChange: expandEmbyShortcuts(forTopPull:)) {
            if let source = library.selectedSource, source.kind == .emby {
                LazyVStack(alignment: .leading, spacing: 0) {
                    EmbyFeaturedCarousel(source: source, items: featured,
                                         featuredArtwork: library.embyHome?.featuredArtwork,
                                         isMediaRoot: path.isEmpty && pendingCarouselRoute == nil,
                                         hidesInformation: hidesCarouselInformation,
                                         openDetail: openCarouselDetail)
                        .background {
                            CarouselDetailCrossfade.Anchor(transition: carouselCrossfade)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    if library.embyHome != nil {
                        recentPlaybackGroup(source: source)
                        embyMediaGroups
                    } else if !library.isLoadingEmbyHome {
                        mediaSourceContent
                            .padding(.top, 20)
                    }
                }
            } else {
                mediaSourceContent
            }
        } actions: {
            if !library.visibleSources.isEmpty {
                mediaSourceMenu()
            }
        }
        .background(VesperTheme.background.ignoresSafeArea())
        .modifier(ConditionalMediaRefresh(enabled: library.selectedSource?.kind != .emby) { [library] in
            library.reload()
        })
        .sheet(item: $routeAuthorization) { request in
            EmbyEndpointAuthorizationSheet(address: request.address, account: request.account, expectedActivation: request.expectedActivation) { consent in
                try await library.switchEmbyRoute(request.sourceID, address: request.address, consent: consent)
            }
        }
        .alert("无法访问本地网络", isPresented: $localNetworkDenied) {
            Button("取消", role: .cancel) {}
            Button("前往设置") {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
        } message: {
            Text("请在系统设置中允许 Vesper 访问本地网络，然后重新选择 Emby 来源。")
        }
    }

    @ViewBuilder
    private var mediaSourceContent: some View {
        if let source = library.selectedSource {
            switch library.content {
            case .unselected: EmptyView()
            case .loading: EmptyView()
            case .loaded(let items):
                if items.isEmpty {
                    VesperCenteredEmptyContent(message: "来源中暂无媒体", symbol: AppSection.media.symbol)
                } else {
                    deviceMedia(items, source: source)
                }
            case .failed(let error):
                if source.kind == .emby {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("媒体来源无效")
                            .font(.headline)
                        Text("Emby登录失败，请检查来源设置。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 220)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, CGFloat(layout[.endPadding]))
                } else if case .message(let message) = error {
                    ContentUnavailableView {
                        Label("无法加载来源", systemImage: "exclamationmark.triangle")
                    } description: { Text(verbatim: message) } actions: {
                        Button("重试") { library.reload() }
                    }
                } else {
                    ContentUnavailableView {
                        Label("无法加载来源", systemImage: "exclamationmark.triangle")
                    } actions: {
                        Button("重试") { library.reload() }
                    }
                }
            }
        } else {
            VesperCenteredEmptyContent(message: "未选择媒体来源", symbol: AppSection.media.symbol)
        }
    }

    @ViewBuilder
    private func recentPlaybackGroup(source: MediaSource) -> some View {
        let entries = library.continueWatching(for: source)
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                groupHeader {
                    groupTitleLink(.resume(source), totalCount: library.continueWatchingCount(for: source))
                }
                ScrollView(.horizontal) {
                    LazyHStack(spacing: CGFloat(layout[.itemSpacing])) {
                        ForEach(entries) { entry in
                            RecentEmbyPlaybackCard(source: source, entry: entry, artworkZoom: artworkZoom,
                                                   open: { route in
                                                       path.append(route)
                                                   },
                                                   clear: { item in
                                                       Task {
                                                           do {
                                                               try await playback.clearProgress(for: item, source: source)
                                                               library.didClearContinueWatchingProgress(for: item.id, source: source)
                                                           } catch { }
                                                       }
                                                   },
                                                   setPlayed: { item, played in
                                                       playback.setPlayed(played, for: item, source: source)
                                                   })
                        }
                    }
                    .padding(.vertical, CGFloat(layout[.itemVerticalPadding]))
                }
                .scrollClipDisabled()
                .scrollIndicators(.hidden)
                .contentMargins(.horizontal, CGFloat(layout[.endPadding]), for: .scrollContent)
                .scrollTargetBehavior(.viewAligned(limitBehavior: .never, anchor: .leading))
                .id(library.refreshGeneration)
                .padding(.vertical, CGFloat(layout[.scrollPadding]))
            }
            .padding(.top, 20)
        }
    }

    @ViewBuilder
    private var embyMediaGroups: some View {
        if let source = library.selectedSource, let home = library.embyHome,
           home.scope == AppCacheStore.scope(for: source) {
            let visibleGroups = home.groups.filter {
                $0.isLoading || !$0.items.isEmpty
            }
            if visibleGroups.isEmpty {
                VesperCenteredEmptyContent(message: "来源中暂无媒体", symbol: AppSection.media.symbol)
                    .padding(.top, 20)
            } else {
                ForEach(visibleGroups) { group in
                    VStack(alignment: .leading, spacing: 0) {
                        groupTitle(group, source: source)
                        ScrollView(.horizontal) {
                            LazyHStack(spacing: CGFloat(layout[.itemSpacing])) {
                                if group.isLoading && group.items.isEmpty {
                                    ForEach(0..<5, id: \.self) { _ in groupPlaceholder(group) }
                                } else {
                                    ForEach(group.items) { item in
                                        groupCard(item, in: group, source: source)
                                    }
                                }
                            }
                            .scrollTargetLayout()
                            .padding(.vertical, CGFloat(layout[.itemVerticalPadding]))
                        }
                        .scrollClipDisabled()
                        .scrollIndicators(.hidden)
                        .contentMargins(.horizontal, CGFloat(layout[.endPadding]), for: .scrollContent)
                        .scrollTargetBehavior(.viewAligned(limitBehavior: .never, anchor: .leading))
                        .id(library.refreshGeneration)
                        .padding(.vertical, CGFloat(layout[.scrollPadding]))
                    }
                    .padding(.top, group.id == visibleGroups.first?.id ? 20 : CGFloat(layout[.groupSpacing]))
                }
            }
        }
    }

    private func groupTitle(_ group: EmbyMediaGroup, source: MediaSource) -> some View {
        groupHeader {
            if group.id == EmbyMediaGroup.librariesID {
                Text("我的媒体")
            } else {
                groupTitleLink(.library(source, id: group.id, title: group.title), totalCount: group.totalCount)
            }
        }
    }

    private func groupTitleLink(_ route: EmbyMediaRoute, totalCount: Int?) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 6) {
                Text(verbatim: totalCount.map { "\(route.title) · \($0)" } ?? route.title)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color(uiColor: .systemGray2))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func groupHeader<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, CGFloat(layout[.endPadding]))
            .padding(.vertical, CGFloat(layout[.titlePadding]))
    }

    @ViewBuilder
    private func groupCard(_ item: MediaItem, in group: EmbyMediaGroup, source: MediaSource) -> some View {
        let size = groupCardSize(group)
        if group.id == EmbyMediaGroup.librariesID {
            let route = EmbyMediaRoute.library(source, id: item.id.localID, title: item.title)
            let aspectRatio = size.width / size.height
            let artworkRequest = MediaGridCardArtworkRequest(
                identity: "\(AppCacheStore.embyArtworkKey(for: item, source: source))|\(aspectRatio)|landscape",
                load: {
                    await MediaThumbnailLoader.shared.load(item, source: source, aspectRatio: aspectRatio,
                                                           imageOrientation: .landscape)
                }
            )
            NavigationLink(value: route) {
                MediaGridCard(
                    artworkRequest: artworkRequest,
                    menuPresentation: .onCard,
                    style: MediaGridCardStyle(
                        cardWidth: size.width,
                        cardHeight: size.height,
                        imageAspectRatio: aspectRatio,
                        fixedImageHeight: size.height,
                        artworkContentMode: .fill,
                        imageCornerRadius: 12
                    ),
                    placeholder: { state in
                        switch state {
                        case .failed(_), .unavailable:
                            MediaCardBackdrop(showsMissingArtwork: true)
                        case .loading, .loaded(_):
                            MediaCardBackdrop()
                        }
                    },
                    menuPreview: { _ in
                        VStack(alignment: .leading, spacing: 10) {
                            VStack(alignment: .leading, spacing: 8) {
                                MediaThumbnail(source: source, item: item, aspectRatio: aspectRatio,
                                               imageOrientation: .landscape, cacheOnly: true)
                                    .mediaArtworkBorder()
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: item.title).font(.headline).lineLimit(2)
                                    EmbyPreviewFacts(item: item)
                                }
                            }
                            .frame(width: 280)
                        }
                        .padding(12)
                    },
                    menuItems: {
                        Button("打开媒体库", systemImage: "arrow.right") { path.append(route) }
                    },
                    title: { EmptyView() }
                )
                    .frame(width: size.width, height: size.height)
                    .mediaArtworkBorder()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: item.title))
        } else {
            let route = EmbyMediaRoute.detail(source, item, origin: .shelf(group.id))
            let aspectRatio = size.width / size.height
            let artworkRequest = MediaGridCardArtworkRequest(
                identity: "\(AppCacheStore.embyArtworkKey(for: item, source: source))|\(aspectRatio)|portrait",
                load: {
                    await MediaThumbnailLoader.shared.load(item, source: source, aspectRatio: aspectRatio,
                                                           imageOrientation: .portrait)
                }
            )
            NavigationLink(value: route) {
                MediaGridCard(
                    artworkRequest: artworkRequest,
                    showsStatusInfo: playback.resumePosition(for: item) > 0,
                    style: MediaGridCardStyle(
                        cardWidth: size.width,
                        cardHeight: size.height,
                        imageAspectRatio: aspectRatio,
                        fixedImageHeight: size.height,
                        artworkContentMode: .fill,
                        imageCornerRadius: 12,
                        artworkBackground: VesperTheme.mediaCardBackground,
                        borderWidth: 1
                    ),
                    artworkTransitionSource: MediaGridCardArtworkTransitionSource(id: route, namespace: artworkZoom),
                    placeholder: { state in
                        switch state {
                        case .failed(_), .unavailable:
                            MediaCardBackdrop(showsMissingArtwork: true)
                        case .loading, .loaded(_):
                            MediaCardBackdrop()
                        }
                    },
                    statusInfo: {
                        ThumbnailPlaybackProgress(session: playback, source: source, item: item)
                    },
                    title: { EmptyView() }
                )
                    .frame(width: size.width, height: size.height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(width: size.width, height: size.height)
            .mediaCardMenuBounds()
            .modifier(MediaThumbnailMenu(source: source, item: item, playback: playback,
                                          showsEmbyFacts: true, openEmbyDetails: { path.append(route) }) { EmptyView() })
            .accessibilityLabel(Text(verbatim: item.title))
        }
    }

    private func groupPlaceholder(_ group: EmbyMediaGroup) -> some View {
        let size = groupCardSize(group)
        return MediaCardBackdrop()
            .frame(width: size.width, height: size.height)
            .mediaArtworkBorder()
    }

    private func groupCardSize(_ group: EmbyMediaGroup) -> CGSize {
        let isLibraries = group.id == EmbyMediaGroup.librariesID
        let width = CGFloat(layout[.itemWidth])
        let height = CGFloat(layout[.itemHeight])
        if isLibraries {
            let libraryWidth: CGFloat = 246
            return CGSize(width: libraryWidth, height: libraryWidth * 9 / 16)
        }
        return CGSize(width: width, height: height)
    }

    private var embyHomeSource: MediaSource? {
        guard let source = library.selectedSource, source.kind == .emby else { return nil }
        return source
    }

    private var supportsSourceShortcuts: Bool {
        embyHomeSource != nil || library.selectedSource?.kind == .local
    }

    private func updateMediaScrollOffset(_ offset: CGFloat) {
        mediaScrollOffset = offset
        showPendingCarouselDestinationIfAtTop()
        if showsEmbyShortcuts, offset > 1, supportsSourceShortcuts {
            setEmbyShortcutsExpanded(false)
        }
    }

    private func expandEmbyShortcuts(forTopPull pull: CGFloat) {
        guard pull >= 18, supportsSourceShortcuts, !showsEmbyShortcuts else { return }
        setEmbyShortcutsExpanded(true)
    }

    private func setEmbyShortcutsExpanded(_ expanded: Bool) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86)) {
            showsEmbyShortcuts = expanded
        }
    }

    private func updateMediaScrollPhase(_ phase: ScrollPhase, offset: CGFloat) {
        mediaScrollPhase = phase
        mediaScrollOffset = offset
        if phase == .interacting {
            pendingCarouselRoute = nil
        }
        showPendingCarouselDestinationIfAtTop()
    }

    private var isMediaScrollAtRestAtTop: Bool {
        mediaScrollPhase == .idle && abs(mediaScrollOffset) <= 0.5
    }

    private func openCarouselDetail(_ route: EmbyMediaRoute) {
        guard path.isEmpty, pendingCarouselRoute == nil else { return }
        pendingCarouselRoute = route
        if isMediaScrollAtRestAtTop {
            showPendingCarouselDestinationIfAtTop()
            return
        }
        if reduceMotion {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                mediaScrollPosition.scrollTo(edge: .top)
            }
        } else {
            withAnimation(.easeOut(duration: 0.28)) {
                mediaScrollPosition.scrollTo(edge: .top)
            }
        }
    }

    private func showPendingCarouselDestinationIfAtTop() {
        guard isMediaScrollAtRestAtTop, let route = pendingCarouselRoute else { return }
        pendingCarouselRoute = nil
        hidesCarouselInformation = true
        Task { @MainActor in
            await Task.yield()
            if !reduceMotion { try? await Task.sleep(for: .milliseconds(180)) }
            guard path.isEmpty, library.selectedID == route.source.id else { return }
            showCarouselDestination(route)
        }
    }

    private func showCarouselDestination(_ route: EmbyMediaRoute) {
        guard path.isEmpty, library.selectedID == route.source.id else { return }
        // A missing snapshot should skip only the fade, never slide the poster.
        if !reduceMotion { carouselCrossfade.coverMediaPage() }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            path.append(route)
        }
    }

    private func mediaSourceMenu(localBusy: Bool = false, createLocalFolder: (() -> Void)? = nil) -> some View {
        let source = embyHomeSource
        let isLocal = library.selectedSource?.kind == .local && createLocalFolder != nil
        return HStack(spacing: 8) {
            if library.selectedSource?.kind == .local || library.selectedSource?.kind == .photos {
                deviceBrowser.sortMenuButton(iconSize: CGFloat(layout[.mediaToolbarIconSize]))
            }
            if let source {
                GlassEffectContainer(spacing: 8) {
                    HStack(spacing: 8) {
                        if showsEmbyShortcuts {
                            sourceShortcutButtons(source: source, localBusy: localBusy,
                                                  createLocalFolder: nil)
                                .glassEffect(.regular.interactive(), in: .capsule)
                                .glassEffectID("media-source-origin", in: mediaSourceGlass)
                                .glassEffectTransition(.matchedGeometry)
                        }
                        sourceMenuButton()
                            .transaction { transaction in transaction.animation = nil }
                            .glassEffect(.regular.interactive(), in: .circle)
                            .glassEffectID(showsEmbyShortcuts ? "media-source-selector" : "media-source-origin",
                                           in: mediaSourceGlass)
                            .glassEffectTransition(.matchedGeometry)
                    }
                }
            } else {
                if isLocal {
                    sourceShortcutButtons(source: nil, localBusy: localBusy,
                                          createLocalFolder: createLocalFolder)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                sourceMenuButton()
                    .transaction { transaction in transaction.animation = nil }
                    .glassEffect(.regular.interactive(), in: .circle)
            }
        }
    }

    private func sourceShortcutButtons(source: MediaSource?, localBusy: Bool,
                                       createLocalFolder: (() -> Void)?) -> some View {
        HStack(spacing: 0) {
            if let source {
                refreshButton(inMenu: false).frame(width: 44, height: 44)
                favoritesButton(source, inMenu: false).frame(width: 44, height: 44)
            } else if let createLocalFolder {
                localImportButton(busy: localBusy).frame(width: 44, height: 44)
                localFolderButton(busy: localBusy, action: createLocalFolder).frame(width: 44, height: 44)
            }
        }
        .font(.system(size: CGFloat(layout[.mediaToolbarIconSize]), weight: .medium))
        .labelStyle(.iconOnly)
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func localImportButton(busy: Bool) -> some View {
        Button { incomingVideos.selectVideo() } label: {
            Label { Text("导入视频") } icon: {
                Image(systemName: "document.badge.plus")
                    .renderingMode(.template)
            }
        }.disabled(busy)
    }

    private func localFolderButton(busy: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text("新建文件夹") } icon: {
                Image(systemName: "folder.badge.plus")
                    .renderingMode(.template)
            }
        }.disabled(busy)
    }

    private func refreshButton(inMenu: Bool = true) -> some View {
        Button { library.reload() } label: {
            Label { Text("刷新页面") } icon: {
                if inMenu { menuSymbol("arrow.clockwise") }
                else { Image(systemName: "arrow.clockwise") }
            }
        }
        .disabled(library.isLoadingEmbyHome)
    }

    private func favoritesButton(_ source: MediaSource, inMenu: Bool = true) -> some View {
        Button { path.append(EmbyMediaRoute.favorites(source)) } label: {
            Label { Text("收藏媒体") } icon: {
                if inMenu { menuSymbol("heart") }
                else { Image(systemName: "heart") }
            }
        }
    }

    private func sourceSymbol(_ source: MediaSource?) -> String {
        switch source?.kind {
        case .photos: "play.rectangle.on.rectangle"
        case .local: "folder"
        case .emby: "server.rack"
        case nil: "externaldrive"
        }
    }

    // Bake the theme color into original-rendering images so native menus retain it.
    private func menuSymbol(_ name: String, visible: Bool = true) -> Image {
        let configuration = UIImage.SymbolConfiguration(pointSize: 20, weight: .medium)
        let tint = visible ? UIColor(VesperTheme.accent(accent)) : UIColor.clear
        let icon = UIImage(systemName: name, withConfiguration: configuration)?
            .withTintColor(tint, renderingMode: .alwaysOriginal)
        return icon.map { Image(uiImage: $0).renderingMode(.original) } ?? Image(systemName: name)
    }

    private func sourceMenuIcon(_ source: MediaSource, size: CGFloat, inMenu: Bool = true) -> Image {
        let configuredIcon = source.emby?.iconData.flatMap { UIImage(data: $0) }
        let image = configuredIcon ?? UIImage(named: "EmbyLogo")
        guard let image, image.size.width > 0, image.size.height > 0 else {
            return inMenu ? menuSymbol(sourceSymbol(source)) : Image(systemName: sourceSymbol(source))
        }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let canvas = CGSize(width: size, height: size)
        let icon = UIGraphicsImageRenderer(size: canvas, format: format).image { context in
            let bounds = CGRect(origin: .zero, size: canvas)
            UIBezierPath(roundedRect: bounds, cornerRadius: size * 0.23).addClip()
            let scale = configuredIcon == nil
                ? min(size / image.size.width, size / image.size.height)
                : max(size / image.size.width, size / image.size.height)
            let width = image.size.width * scale
            let height = image.size.height * scale
            image.draw(in: CGRect(x: (size - width) / 2, y: (size - height) / 2, width: width, height: height))
        }
        return Image(uiImage: icon).renderingMode(.original)
    }

    private func selectSource(_ source: MediaSource) {
        guard source.id != library.selectedID else { return }
        guard source.kind == .emby, let address = source.emby?.serverAddress,
              LocalNetworkPermissionProbe.isLocalAddress(address) else {
            library.select(source.id)
            return
        }
        Task {
            if await LocalNetworkPermissionProbe.check(address) == .denied {
                localNetworkDenied = true
            } else {
                library.select(source.id)
            }
        }
    }

    private func routeMenuItem(_ source: MediaSource, address: String, title: String) -> some View {
        let isSelected = EmbyRouteOptions.key(source.emby?.serverAddress ?? "")
            == EmbyRouteOptions.key(address)

        return Button {
            routeAuthorization = .init(sourceID: source.id, address: address, account: source.emby?.username ?? "", expectedActivation: source.embyBinding?.activationID)
        } label: {
            Label { Text(verbatim: title) } icon: {
                menuSymbol("checkmark", visible: isSelected)
                    .frame(width: 20, height: 20)
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func sourceMenuButton() -> some View {
        let iconFont = Font.system(size: 17, weight: .medium)
        return Menu {
            if library.selectedSource?.kind == .local || library.selectedSource?.kind == .photos {
                Section { deviceBrowser.layoutMenuItems }
            }
            if let source = embyHomeSource, !showsEmbyShortcuts {
                Section { refreshButton() }
                Section { favoritesButton(source) }
            }
            Section {
                ForEach(library.visibleSources) { source in
                    Button {
                        selectSource(source)
                    } label: {
                        Label {
                            Text(verbatim: source.kind == .local ? VesperLocalization.string("本地视频")
                                 : source.kind == .photos ? VesperLocalization.string("相册视频") : source.name)
                        } icon: {
                            if source.kind == .emby {
                                sourceMenuIcon(source, size: 22)
                            } else {
                                menuSymbol(sourceSymbol(source))
                            }
                        }
                    }
                    .accessibilityAddTraits(source.id == library.selectedID ? .isSelected : [])
                }
            }
            if let source = library.selectedSource, let configuration = source.emby,
               (!configuration.backupRoutes.isEmpty || configuration.routeAuthorization == nil) {
                Section {
                    Menu {
                        routeMenuItem(source, address: configuration.primaryRoute,
                                      title: VesperLocalization.localized("主线路"))
                        ForEach(Array(configuration.backupRoutes.enumerated()), id: \.element) { index, address in
                            let title = configuration.alternateRouteNames?[EmbyRouteOptions.key(address)]
                                ?? VesperLocalization.localized("备用线路 \(index + 1)")
                            routeMenuItem(source, address: address, title: title)
                        }
                    } label: {
                        Label { Text("切换线路") } icon: { menuSymbol("arrow.left.arrow.right") }
                    }
                }
            }
        } label: {
            Group {
                if let source = library.selectedSource, source.kind == .emby {
                    sourceMenuIcon(source, size: 40, inMenu: false)
                        .frame(width: 40, height: 40)
                        .clipShape(Circle())
                } else if let source = library.selectedSource, source.kind == .local || source.kind == .photos {
                    Image(systemName: sourceSymbol(source))
                        .font(iconFont)
                        .foregroundStyle(.primary)
                        .contentTransition(.symbolEffect(.replace))
                } else {
                    Image(systemName: sourceSymbol(library.selectedSource))
                        .font(iconFont)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Circle())
            .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("选择媒体来源")
    }

    private func deviceMedia(_ items: [MediaItem], source: MediaSource) -> some View {
        let sorted = deviceBrowser.sorted(items, name: \.title, dateAdded: \.dateAdded, identifier: \.id.localID)
        return DeviceMediaCollection(displayLayout: deviceBrowser.displayLayout, items: sorted,
                                     columnSpacing: CGFloat(layout[.itemSpacing]),
                                     rowSpacing: CGFloat(layout[.itemVerticalPadding]) * 2) { item in
            if deviceBrowser.displayLayout == .grid {
                let aspectRatio: CGFloat = 2.0 / 3.0
                let artworkRequest = MediaGridCardArtworkRequest(
                    identity: "\(source.id)|\(item.id.localID)|\(layout.thumbnailHeight ?? 0)|portrait",
                    load: {
                        await MediaThumbnailLoader.shared.load(item, source: source, aspectRatio: aspectRatio,
                                                               imageOrientation: .portrait)
                    }
                )
                Button {
                    playback.play(item, in: source, queue: sorted)
                } label: {
                    MediaGridCard(
                        artworkRequest: artworkRequest,
                        showsStatusInfo: playback.resumePosition(for: item) > 0,
                        style: MediaGridCardStyle(imageAspectRatio: aspectRatio,
                                                  fixedImageHeight: layout.thumbnailHeight,
                                                  imageCornerRadius: 12,
                                                  showsStatusBackground: false),
                        placeholder: { _ in MediaCardBackdrop() },
                        statusInfo: {
                            ThumbnailPlaybackProgress(session: playback, source: source, item: item)
                        },
                        title: { EmptyView() }
                    )
                    .modifier(DeviceMediaCardBackground())
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .mediaCardMenuBounds()
                .modifier(DeviceMediaContextMenu(source: source, item: item, playback: playback, isGrid: true))
                .accessibilityLabel(Text(verbatim: item.title))
            } else {
                Button {
                    playback.play(item, in: source, queue: sorted)
                } label: {
                    MediaLibraryListRow(source: source, item: item, playback: playback)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: item.title))
            }
        }
        .padding(.horizontal, CGFloat(layout[.endPadding]))
        .padding(.vertical, CGFloat(layout[.itemVerticalPadding] + layout[.scrollPadding]))
    }
}

enum LocalNetworkPermissionProbe {
    enum Result: Equatable, Sendable { case allowed, denied, unknown }

    private final class CompletionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var completed = false

        func run(_ action: () -> Void) {
            lock.lock()
            guard !completed else { lock.unlock(); return }
            completed = true
            lock.unlock()
            action()
        }
    }

    static func isLocalAddress(_ address: String) -> Bool {
        guard let components = URLComponents(string: address.contains("://") ? address : "http://\(address)"),
              let host = components.host?.lowercased() else { return false }
        if host == "localhost" || host.hasSuffix(".local") { return true }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        return octets[0] == 10 || octets[0] == 127 || (octets[0] == 192 && octets[1] == 168)
            || (octets[0] == 172 && (16...31).contains(Int(octets[1])))
    }

    static func check(_ address: String) async -> Result {
        guard let components = URLComponents(string: address.contains("://") ? address : "http://\(address)"),
              let host = components.host else { return .unknown }
        let rawPort = components.port ?? (components.scheme == "https" ? 443 : 80)
        guard let portValue = UInt16(exactly: rawPort),
              let port = NWEndpoint.Port(rawValue: portValue) else { return .unknown }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        return await withCheckedContinuation { continuation in
            let gate = CompletionGate()
            @Sendable func finish(_ result: Result) {
                gate.run {
                    connection.cancel()
                    continuation.resume(returning: result)
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.allowed)
                case .waiting(let error), .failed(let error):
                    if case .posix(let code) = error, code == .EPERM || code == .EACCES {
                        finish(.denied)
                    } else if case .waiting = state {
                        return
                    } else {
                        finish(.unknown)
                    }
                default: break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { finish(.unknown) }
        }
    }
}

/// Keeps both page frames stationary while UIKit drives the navigation transition.
@MainActor
private final class CarouselDetailCrossfade {
    private weak var anchor: UIView?
    private weak var mediaWindow: UIWindow?
    private var mediaWindowBounds = CGRect.zero
    private var mediaSnapshot: UIView?
    private weak var pushCover: UIView?
    private weak var returnCover: UIView?

    func coverMediaPage() {
        pushCover?.removeFromSuperview()
        mediaSnapshot = nil
        guard let window = anchor?.window else { return }
        let frame = window.bounds
        guard let snapshot = snapshot(in: window, frame: frame) else { return }

        mediaWindow = window
        mediaWindowBounds = window.bounds
        mediaSnapshot = snapshot
        let cover = makeCover(in: window, frame: frame)
        snapshot.frame = cover.bounds
        cover.addSubview(snapshot)
        pushCover = cover
    }

    func revealDetail() {
        guard let cover = pushCover, cover.alpha == 1 else { return }
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut]) {
            cover.alpha = 0
        } completion: { _ in
            cover.removeFromSuperview()
        }
    }

    private func crossfadeReturn(using coordinator: any UIViewControllerTransitionCoordinator,
                                 in window: UIWindow) {
        guard returnCover == nil, let mediaSnapshot,
              mediaWindow === window, mediaWindowBounds == window.bounds else { return }

        // Capture the last rendered detail frame before UIKit moves either page.
        let frame = window.bounds
        guard let detail = snapshot(in: window, frame: frame) else { return }
        pushCover?.removeFromSuperview()
        let cover = makeCover(in: window, frame: frame)
        mediaSnapshot.frame = cover.bounds
        cover.addSubview(mediaSnapshot)
        detail.frame = cover.bounds
        cover.addSubview(detail)
        returnCover = cover

        // The same coordinator scrubs the fade during a swipe and reverses it on cancellation.
        let registered = coordinator.animateAlongsideTransition(in: cover) { _ in
            detail.alpha = 0
        } completion: { [weak self, weak cover] context in
            cover?.removeFromSuperview()
            guard let self, let cover, self.returnCover === cover else { return }
            self.returnCover = nil
            if !context.isCancelled { self.mediaSnapshot = nil }
        }
        if !registered {
            cover.removeFromSuperview()
            returnCover = nil
        }
    }

    private func snapshot(in window: UIWindow, frame: CGRect) -> UIView? {
        guard !frame.isEmpty else { return nil }
        return window.resizableSnapshotView(from: frame, afterScreenUpdates: false, withCapInsets: .zero)
            ?? window.snapshotView(afterScreenUpdates: false)
    }

    private func makeCover(in window: UIWindow, frame: CGRect) -> UIView {
        let cover = UIView(frame: frame)
        cover.isUserInteractionEnabled = false
        cover.accessibilityElementsHidden = true
        window.addSubview(cover)
        return cover
    }

    struct Anchor: UIViewRepresentable {
        let transition: CarouselDetailCrossfade

        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.isUserInteractionEnabled = false
            transition.anchor = view
            return view
        }

        func updateUIView(_ view: UIView, context: Context) {
            transition.anchor = view
        }
    }

    struct ReturnObserver: UIViewControllerRepresentable {
        let transition: CarouselDetailCrossfade
        let reduceMotion: Bool

        func makeUIViewController(context: Context) -> ReturnController {
            let controller = ReturnController()
            controller.view.isUserInteractionEnabled = false
            updateUIViewController(controller, context: context)
            return controller
        }

        func updateUIViewController(_ controller: ReturnController, context: Context) {
            controller.transition = transition
            controller.reduceMotion = reduceMotion
        }
    }

    final class ReturnController: UIViewController {
        weak var transition: CarouselDetailCrossfade?
        var reduceMotion = false
        private weak var navigation: UINavigationController?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            navigation = navigationController
            // The destination is mounted; reveal it without waiting for network data.
            if !reduceMotion { transition?.revealDetail() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            guard !reduceMotion, let window = view.window,
                  let navigation = navigationController ?? self.navigation,
                  let coordinator = transitionCoordinator ?? navigation.transitionCoordinator,
                  coordinator.isAnimated,
                  let from = coordinator.viewController(forKey: .from),
                  let to = coordinator.viewController(forKey: .to),
                  to === navigation.viewControllers.first,
                  isHosted(by: from) else { return }
            transition?.crossfadeReturn(using: coordinator, in: window)
        }

        private func isHosted(by controller: UIViewController) -> Bool {
            var ancestor = parent
            while let current = ancestor {
                if current === controller { return true }
                ancestor = current.parent
            }
            return false
        }
    }
}

private struct ConditionalMediaRefresh: ViewModifier {
    let enabled: Bool
    let action: @MainActor @Sendable () -> Void
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.refreshable { [action] in await action() } }
        else { content }
    }
}



struct EmbyMediaRoute: Hashable {
    enum Origin: Hashable {
        case carousel
        case shelf(String)
        case library(String)
        case favorites
        case resume
        case person(EmbyPerson)
    }

    let source: MediaSource
    let title: String
    let itemID: String
    let item: MediaItem?
    var origin: Origin? = nil
    var opensFavorites: Bool { item == nil && origin == .favorites }
    var opensResume: Bool { item == nil && origin == .resume }
    var opensLibrary: Bool { item == nil && origin == nil }
    var usesStandardDetailTransition: Bool {
        switch origin {
        case .library?, .resume?: true
        default: false
        }
    }

    static func favorites(_ source: MediaSource) -> Self {
        Self(source: source, title: VesperLocalization.string("收藏媒体"), itemID: "", item: nil, origin: .favorites)
    }

    static func resume(_ source: MediaSource) -> Self {
        Self(source: source, title: VesperLocalization.string("继续播放"), itemID: "", item: nil, origin: .resume)
    }

    static func library(_ source: MediaSource, id: String, title: String) -> Self {
        Self(source: source, title: title, itemID: id, item: nil)
    }

    static func detail(_ source: MediaSource, _ item: MediaItem, origin: Origin) -> Self {
        Self(source: source, title: item.title, itemID: item.id.localID, item: item, origin: origin)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source.id == rhs.source.id && lhs.itemID == rhs.itemID && lhs.opensLibrary == rhs.opensLibrary && lhs.origin == rhs.origin
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(source.id)
        hasher.combine(itemID)
        hasher.combine(opensLibrary)
        hasher.combine(origin)
    }
}

struct EmbyPersonWorksView: View {
    let source: MediaSource
    let person: EmbyPerson
    @Namespace private var artworkZoom
    @State private var openedWork: EmbyMediaRoute?

    var body: some View {
        EmbySeriesBrowserView(source: source, groupTitle: person.name, parentID: nil, scope: .person(person),
                              artworkZoom: artworkZoom, openDetail: { openedWork = $0 })
            .navigationDestination(item: $openedWork) { route in
                workDestination(route)
            }
    }

    // A series can open another person’s works page.
    private func workDestination(_ route: EmbyMediaRoute) -> AnyView {
        guard let item = route.item else { return AnyView(EmptyView()) }
        if item.isEmbySeries {
            return AnyView(
                MediaDetailView(source: source, series: item)
                    .navigationTransition(.zoom(sourceID: route, in: artworkZoom))
            )
        }
        return AnyView(MediaDetailView(source: source, series: item))
    }
}

enum MediaBrowserLayout: String, CaseIterable, Identifiable {
    case grid, list
    var id: String { rawValue }
    var title: LocalizedStringKey { self == .grid ? "网格显示" : "列表显示" }
    var symbol: String { self == .grid ? "square.grid.2x2" : "list.bullet" }
}

struct DeviceMediaBrowserPreferences: DynamicProperty {
    enum SortField: String {
        case name, added
    }

    let sourceKind: MediaSource.Kind
    @AppStorage("device.browser.layout") private var localLayout: MediaBrowserLayout = .grid
    @AppStorage("device.browser.sort") private var localSortField: SortField = .name
    @AppStorage("device.browser.ascending") private var localAscending = true
    @AppStorage("device.browser.photos.layout") private var photosLayout: MediaBrowserLayout = .grid
    @AppStorage("device.browser.photos.sort") private var photosSortField: SortField = .name
    @AppStorage("device.browser.photos.ascending") private var photosAscending = true

    init(sourceKind: MediaSource.Kind = .local) {
        self.sourceKind = sourceKind
    }

    var displayLayout: MediaBrowserLayout {
        get { sourceKind == .photos ? photosLayout : localLayout }
        nonmutating set {
            if sourceKind == .photos { photosLayout = newValue } else { localLayout = newValue }
        }
    }

    private var sortField: SortField {
        get { sourceKind == .photos ? photosSortField : localSortField }
        nonmutating set {
            if sourceKind == .photos { photosSortField = newValue } else { localSortField = newValue }
        }
    }

    private var ascending: Bool {
        get { sourceKind == .photos ? photosAscending : localAscending }
        nonmutating set {
            if sourceKind == .photos { photosAscending = newValue } else { localAscending = newValue }
        }
    }

    @ViewBuilder var layoutMenuItems: some View {
        Picker(selection: Binding(get: { displayLayout }, set: { displayLayout = $0 })) {
            ForEach(MediaBrowserLayout.allCases) { layout in
                Label(layout.title, systemImage: layout.symbol).tag(layout)
            }
        } label: {
            Label("布局方式", systemImage: "rectangle.grid.2x2")
        }
    }

    @ViewBuilder var sortMenuItems: some View {
        Picker(selection: Binding(get: { sortField }, set: { sortField = $0 })) {
            Text("名称").tag(SortField.name)
            Text("添加日期").tag(SortField.added)
        } label: {
            Label("排序依据", systemImage: "line.3.horizontal.decrease")
        }
        Picker(selection: Binding(get: { ascending }, set: { ascending = $0 })) {
            Text("正序").tag(true)
            Text("倒序").tag(false)
        } label: {
            Label("排序方式", systemImage: "arrow.up.arrow.down")
        }
    }

    func sortMenuIcon(size: CGFloat) -> Image {
        let name = "arrow.up.arrow.down"
        let configuration = UIImage.SymbolConfiguration(pointSize: size, weight: .medium)
        guard let symbol = UIImage(systemName: name, withConfiguration: configuration),
              symbol.size.width > 0, symbol.size.height > 0 else {
            return Image(systemName: name)
        }
        // Give the native toolbar a template image with intrinsic dimensions.
        let artwork = UIGraphicsImageRenderer(size: symbol.size).image { _ in
            symbol.withTintColor(.black, renderingMode: .alwaysOriginal).draw(at: .zero)
        }
        return Image(uiImage: artwork).renderingMode(.template)
    }

    func sortMenuButton(iconSize: CGFloat) -> some View {
        Menu { sortMenuItems } label: {
            sortMenuIcon(size: iconSize)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("排序方式")
    }

    func sorted<Item>(_ items: [Item], name: KeyPath<Item, String>, dateAdded: KeyPath<Item, Date?>,
                      identifier: KeyPath<Item, String>, folder: KeyPath<Item, Bool>? = nil) -> [Item] {
        let sortField = sortField
        let ascending = ascending
        return items.sorted { lhs, rhs in
            if let folder, lhs[keyPath: folder] != rhs[keyPath: folder] { return lhs[keyPath: folder] }
            if sortField == .added {
                switch (lhs[keyPath: dateAdded], rhs[keyPath: dateAdded]) {
                case let (left?, right?) where left != right: return ascending ? left < right : left > right
                case (_?, nil): return true
                case (nil, _?): return false
                default: break
                }
            }
            let order = lhs[keyPath: name].localizedStandardCompare(rhs[keyPath: name])
            if order == .orderedSame { return lhs[keyPath: identifier] < rhs[keyPath: identifier] }
            return order == (ascending ? .orderedAscending : .orderedDescending)
        }
    }
}

private struct DeviceMediaContextMenu: ViewModifier {
    let source: MediaSource
    let item: MediaItem
    let playback: PlaybackSession
    let isGrid: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isGrid {
            content.modifier(MediaThumbnailMenu(source: source, item: item, playback: playback) { EmptyView() })
        } else {
            content
        }
    }
}

struct DeviceMediaCollection<Item: Identifiable, Row: View>: View {
    let displayLayout: MediaBrowserLayout
    let items: [Item]
    let columnSpacing: CGFloat
    let rowSpacing: CGFloat
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        if displayLayout == .grid {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: columnSpacing), count: 3),
                      spacing: rowSpacing) {
                ForEach(items, content: row)
            }
        } else {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    row(item)
                    if let last = items.last, item.id != last.id { Divider() }
                }
            }
        }
    }
}

private enum EmbyBrowserSort: String, CaseIterable, Identifiable {
    case name = "SortName", added = "DateCreated", released = "PremiereDate", year = "ProductionYear"
    case rating = "CommunityRating", lastPlayed = "DatePlayed", runtime = "Runtime"
    case resolution = "Resolution", size = "Size"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .name: "textformat.abc"
        case .added: "calendar.badge.plus"
        case .released: "calendar"
        case .year: "calendar"
        case .rating: "star"
        case .lastPlayed: "clock.arrow.circlepath"
        case .runtime: "timer"
        case .resolution: "tv"
        case .size: "internaldrive"
        }
    }
    var title: LocalizedStringKey {
        switch self {
        case .name: "名称"
        case .added: "添加日期"
        case .released: "发行日期"
        case .year: "年份"
        case .rating: "社区评分"
        case .lastPlayed: "最近播放"
        case .runtime: "时长"
        case .resolution: "分辨率"
        case .size: "文件大小"
        }
    }
}

private struct EmbySeriesBrowserView: View {
    let source: MediaSource
    let groupTitle: String
    let parentID: String?
    let scope: EmbyBrowseScope
    let artworkZoom: Namespace.ID?
    let openDetail: (EmbyMediaRoute) -> Void
    @EnvironmentObject private var playback: PlaybackSession
    @EnvironmentObject private var library: SourceLibrary
    @ObservedObject private var layout = MediaLayoutSettings.shared
    @State private var items: [MediaItem] = []
    @State private var isLoading = false
    @State private var reachedEnd = false
    @State private var didLoadFirstPage = false
    @State private var nextOffset = 0
    @State private var errorMessage: String?
    @State private var loadGeneration = UUID()
    @State private var activeQuery: String?
    @AppStorage("emby.browser.layout") private var displayLayout: MediaBrowserLayout = .list
    @AppStorage("emby.browser.sort") private var sortField: EmbyBrowserSort = .added
    @AppStorage("emby.browser.ascending") private var ascending = false

    private var sortIdentity: String { "\(sortField.rawValue):\(ascending)" }

    private let pageSize = 21
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: CGFloat(layout[.itemSpacing])), count: 3)
    }

    private var layoutAndSortMenu: some View {
        Menu {
            Picker("布局方式", selection: $displayLayout) {
                ForEach(MediaBrowserLayout.allCases) { value in
                    Label(value.title, systemImage: value.symbol).tag(value)
                }
            }
            Picker("排序方式", selection: $ascending) {
                Label("正序", systemImage: "arrow.up").tag(true)
                Label("倒序", systemImage: "arrow.down").tag(false)
            }
            Picker("排序依据", selection: $sortField) {
                ForEach(EmbyBrowserSort.allCases) { value in
                    Label(value.title, systemImage: value.symbol).tag(value)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("布局与排序")
    }

    var body: some View {
        ScrollView {
            Group {
                if displayLayout == .grid {
                    LazyVGrid(columns: columns, spacing: CGFloat(layout[.itemVerticalPadding]) * 2) {
                        browserItems
                    }
                    .padding(.horizontal, CGFloat(layout[.endPadding]))
                    .padding(.vertical, CGFloat(layout[.itemVerticalPadding] + layout[.scrollPadding]))
                } else {
                    LazyVStack(spacing: 0) {
                        browserItems
                    }
                    .padding(.top, CGFloat(layout[.browserListTop]))
                    .padding(.leading, CGFloat(layout[.browserListLeading]))
                    .padding(.bottom, CGFloat(layout[.browserListBottom]))
                    .padding(.trailing, CGFloat(layout[.browserListTrailing]))
                }
            }
            if isLoading && didLoadFirstPage { ProgressView().padding() }
            if reachedEnd && items.isEmpty {
                Text(emptyMessage).foregroundStyle(.secondary).padding()
            }
            if let errorMessage {
                Button("重试") { Task { await loadPage() } }
                    .padding()
                Text(verbatim: errorMessage).font(.caption).foregroundStyle(.secondary)
            }
        }
        .id(sortIdentity)
        .background(VesperTheme.background.ignoresSafeArea())
        .overlay {
            if items.isEmpty && !didLoadFirstPage && errorMessage == nil {
                VesperPageLoadingOverlay()
                    .allowsHitTesting(false)
            }
        }
        .scrollIndicators(.hidden)
        .navigationTitle(groupTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if scope == .titles || scope == .resume {
                    layoutAndSortMenu.tint(Color.primary)
                } else {
                    layoutAndSortMenu
                }
            }
        }
        .task(id: queryIdentity) {
            // Keep the loaded rows and pagination when returning to the same query.
            if activeQuery != queryIdentity {
                activeQuery = queryIdentity
                loadGeneration = UUID()
                items = []
                isLoading = false
                reachedEnd = false
                didLoadFirstPage = false
                nextOffset = 0
                errorMessage = nil
            }

            guard !didLoadFirstPage, errorMessage == nil else { return }
            let token = loadGeneration
            if items.isEmpty, scope != .resume {
                let cached = await AppCacheStore.shared.items(scope: cacheScope, key: cacheKey)
                guard !Task.isCancelled, loadGeneration == token else { return }
                if let cached, items.isEmpty { items = cached }
            }
            guard !Task.isCancelled else { return }
            await loadPage()
        }
    }

    private var browserItems: some View {
        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
            let route = EmbyMediaRoute.detail(source, item, origin: detailOrigin)
            let transition = artworkZoom.map { (id: route, namespace: $0) }
            Button { openDetail(route) } label: {
                Group {
                    if displayLayout == .grid {
                        let aspectRatio: CGFloat = 2.0 / 3.0
                        let artworkRequest = MediaGridCardArtworkRequest(
                            identity: "\(AppCacheStore.embyArtworkKey(for: item, source: source))|\(aspectRatio)|portrait",
                            load: {
                                await MediaThumbnailLoader.shared.load(item, source: source, aspectRatio: aspectRatio,
                                                                       imageOrientation: .portrait)
                            }
                        )
                        MediaGridCard(
                            artworkRequest: artworkRequest,
                            style: MediaGridCardStyle(imageAspectRatio: aspectRatio,
                                                      fixedImageHeight: layout.thumbnailHeight,
                                                      borderWidth: 1),
                            artworkTransitionSource: transition.map {
                                MediaGridCardArtworkTransitionSource(id: $0.id, namespace: $0.namespace)
                            },
                            placeholder: { state in
                                switch state {
                                case .failed(_), .unavailable:
                                    MediaCardBackdrop(showsMissingArtwork: true)
                                case .loading, .loaded(_):
                                    MediaCardBackdrop()
                                }
                            },
                            title: { EmptyView() }
                        )
                    } else {
                        MediaLibraryListRow(source: source, item: item, transition: transition)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim: item.title))
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
            .clipped()
            .modifier(MediaThumbnailMenu(source: source, item: item, playback: playback,
                                         showsEmbyFacts: true, showsSeriesSeasonFacts: scope == .titles,
                                         openEmbyDetails: { openDetail(route) }) { EmptyView() })
            .onAppear {
                if didLoadFirstPage, index >= items.count - 5, errorMessage == nil {
                    Task { await loadPage() }
                }
            }
            if displayLayout == .list, index < items.count - 1 {
                Divider().padding(.leading, MediaLibraryListRow(source: source, item: item).dividerInset)
            }
        }
    }

    private var detailOrigin: EmbyMediaRoute.Origin {
        if scope == .resume { return .resume }
        if case .person(let person) = scope { return .person(person) }
        return parentID.map { .library($0) } ?? .favorites
    }

    private var emptyMessage: LocalizedStringKey {
        switch scope {
        case .favorites: "暂无收藏媒体"
        case .person: "暂无作品"
        default: "暂无媒体"
        }
    }

    private var cacheScope: String { AppCacheStore.scope(for: source) }
    private var cacheKey: String { "browser:\(scope.cacheKey):\(parentID ?? ""):\(sortIdentity)" }

    private var queryIdentity: String { "\(cacheScope)|\(cacheKey)" }

    private func loadPage() async {
        guard !isLoading, !reachedEnd else { return }
        let token = loadGeneration
        let key = cacheKey
        let field = sortField.rawValue
        let order = ascending ? "Ascending" : "Descending"
        isLoading = true
        errorMessage = nil
        defer { if loadGeneration == token { isLoading = false } }
        do {
            if scope == .resume {
                try await loadResumePage(token: token, sortBy: field, sortOrder: order)
                return
            }
            let generation = await AppCacheStore.shared.libraryGeneration
            let page = try await library.catalog.items(for: source, parentID: parentID,
                                                             startIndex: nextOffset, limit: pageSize,
                                                             sortBy: field, sortOrder: order,
                                                             scope: scope)
            try Task.checkCancellation()
            guard source.isAccessCurrent, loadGeneration == token else { return }
            if !didLoadFirstPage { items = [] }
            var seen = Set(items.map(\.id))
            items.append(contentsOf: page.filter { seen.insert($0.id).inserted })
            nextOffset += page.count
            reachedEnd = page.count < pageSize
            didLoadFirstPage = true
            await AppCacheStore.shared.save(items, scope: cacheScope, key: key, generation: generation, context: source.operationContext)
        } catch {
            if !Task.isCancelled, loadGeneration == token { errorMessage = error.localizedDescription }
        }
    }

    private func loadResumePage(token: UUID, sortBy: String, sortOrder: String) async throws {
        var offset = nextOffset
        var seen = Set(items.map(\.id))
        while true {
            let page = try await EmbyRepository.shared.resumablePlayback(
                for: source, startIndex: offset, limit: pageSize, sortBy: sortBy, sortOrder: sortOrder
            )
            try Task.checkCancellation()
            guard loadGeneration == token else { return }
            let newItems = page.entries.map(\.item).filter { seen.insert($0.id).inserted }
            offset = page.nextIndex
            if !newItems.isEmpty || !page.hasMore {
                nextOffset = offset
                reachedEnd = !page.hasMore
                items.append(contentsOf: newItems)
                didLoadFirstPage = true
                return
            }
        }
    }
}


struct VesperEmptyContent: View {
    let message: LocalizedStringKey
    let symbol: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(message)
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color(uiColor: .label))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
    }
}

struct VesperEmptyPage<Actions: View>: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let symbol: String
    private let actions: Actions

    init(title: LocalizedStringKey, message: LocalizedStringKey, symbol: String, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.message = message
        self.symbol = symbol
        self.actions = actions()
    }

    var body: some View {
        VesperRootScrollView(title: title) {
            VesperCenteredEmptyContent(message: message, symbol: symbol)
        } actions: {
            actions
        }
    }
}

extension VesperEmptyPage where Actions == EmptyView {
    init(title: LocalizedStringKey, message: LocalizedStringKey, symbol: String) {
        self.init(title: title, message: message, symbol: symbol) { EmptyView() }
    }
}

// Carousel pans should not dim artwork while a button is tracking the touch.
struct EmbyCarouselButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}
