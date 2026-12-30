import SwiftUI
import UIKit

struct EmbyPreviewFacts: View {
    let item: MediaItem
    var seasonFacts: [String] = []

    var body: some View {
        let metadata = item.embyPresentation
        let date = metadata?.premiereDate.flatMap { date -> String? in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
            let components = calendar.dateComponents([.year, .month], from: date)
            guard let year = components.year else { return nil }
            return String(year)
        }
        let kind: String? = switch item.embyItemType {
        case "Series": VesperLocalization.string("剧集")
        case "Movie": VesperLocalization.string("电影")
        default: nil
        }
        let genres = (metadata?.genres ?? []).prefix(3)
        let tags = ([kind].compactMap { $0 } + seasonFacts + genres)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: " · ")
        let details = [date, tags.isEmpty ? nil : tags].compactMap { $0 }.joined(separator: "  ")
        if !details.isEmpty {
            Text(verbatim: details)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }
}

enum EmbySeriesSeasonFacts {
    @MainActor
    static func initialEpisode(in episodes: [EmbyEpisode], playback: PlaybackSession) -> EmbyEpisode? {
        episodes.first { !playback.effectivePlayed(for: $0.item) } ?? episodes.last
    }

    static func labels(season: Int?, seasonCount: Int, episodeCount: Int) -> [String] {
        guard let season else { return [] }
        let count = VesperLocalization.localized("\(episodeCount)集")
        guard seasonCount > 1 else { return [count] }
        return [VesperLocalization.localized("\(embySeasonName(season))/共\(seasonCount)季"), count]
    }
}

struct EmbySeriesHeroFooter: View {
    let series: MediaItem
    let season: Int?
    let seasonCount: Int
    let episodes: [EmbyEpisode]
    var runtime: String? = nil
    var selectedEpisode: EmbyEpisode? = nil
    var seriesSeasonCount = 1
    var selectedEpisodeIsPlayed = false
    var selectedEpisodeResumePosition: Double = 0
    var playSelectedEpisode: () -> Void = {}
    var toggleSelectedEpisodePlayed: () -> Void = {}
    var mediaFacts: [String]? = nil
    var showsItemActions = false
    var itemIsPlayed = false
    var itemResumePosition: Double = 0
    var playItem: () -> Void = {}
    var toggleItemPlayed: () -> Void = {}
    private let buttonHeight: CGFloat = 50

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if selectedEpisode != nil || showsItemActions {
                HStack(spacing: 10) {
                    Button(action: showsItemActions ? playItem : playSelectedEpisode) {
                        Label(playButtonTitle, systemImage: "play.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .frame(width: buttonHeight * 3.8, height: buttonHeight)
                    }
                    .buttonStyle(SeriesHeroPlayButtonStyle())
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)

                    Button {
                        withAnimation(.snappy(duration: 0.32)) {
                            if showsItemActions { toggleItemPlayed() } else { toggleSelectedEpisodePlayed() }
                        }
                    } label: {
                        Image(systemName: (showsItemActions ? itemIsPlayed : selectedEpisodeIsPlayed) ? "checkmark" : "plus")
                            .font(.system(size: 16, weight: .semibold))
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: buttonHeight, height: buttonHeight)
                    }
                    .buttonStyle(SeriesHeroWatchButtonStyle())
                    .clipShape(Circle())
                    .accessibilityLabel((showsItemActions ? itemIsPlayed : selectedEpisodeIsPlayed) ? "标记为未观看" : "标记为已观看")
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 8)
            }

            Text(verbatim: series.embyPresentation?.overview ?? "")
                .font(.subheadline)
                .lineLimit(2, reservesSpace: true)

            if !facts.isEmpty || !episodes.isEmpty {
                HStack(spacing: 7) {
                    Text(verbatim: facts.joined(separator: " · "))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    if mediaFacts == nil && episodes.contains(where: \.is4K) {
                        Image(systemName: "4k.tv")
                            .accessibilityLabel("4K")
                    }
                    if mediaFacts == nil && episodes.contains(where: \.dolbyVision) {
                        Text("Dolby Vision").fontWeight(.semibold)
                    }
                    if mediaFacts == nil && episodes.contains(where: \.dolbyAtmos) {
                        Text("Dolby Atmos").fontWeight(.semibold)
                    }
                }
                .font(.system(size: 14))
                .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
    }

    private var facts: [String] {
        if let mediaFacts { return mediaFacts }
        var facts = [series.subtitle].compactMap { $0 }
        if let runtime { facts.append(runtime) }
        facts += EmbySeriesSeasonFacts.labels(season: season, seasonCount: seasonCount, episodeCount: episodes.count)
        return facts
    }

    private var playButtonTitle: String {
        if showsItemActions {
            return Self.playbackActionTitle(played: itemIsPlayed, position: itemResumePosition)
        }
        guard let selectedEpisode else { return VesperLocalization.string("开始播放") }
        let played = selectedEpisodeIsPlayed
        let position = selectedEpisodeResumePosition
        let number = String(format: "%02d", selectedEpisode.number ?? 0)
        guard played || position > 0 else { return selectedEpisodeLabel(selectedEpisode) }
        if seriesSeasonCount > 1 {
            let season = String(format: "%02d", selectedEpisode.season)
            let key = played ? "重新播放 S%@E%@" : "继续播放 S%@E%@"
            return String(format: VesperLocalization.string(key), season, number)
        }
        let key = played ? "重新播放 E%@" : "继续播放 E%@"
        return String(format: VesperLocalization.string(key), number)
    }

    private static func playbackActionTitle(played: Bool, position: Double) -> String {
        if played { return VesperLocalization.string("重新播放") }
        if position > 0 { return VesperLocalization.string("继续播放") }
        return VesperLocalization.string("开始播放")
    }

    private func selectedEpisodeLabel(_ episode: EmbyEpisode) -> String {
        let number = String(format: "%02d", episode.number ?? 0)
        if seriesSeasonCount <= 1 { return VesperLocalization.localized("开始播放 E\(number)") }
        return VesperLocalization.localized("开始播放 S\(String(format: "%02d", episode.season))E\(number)")
    }
}

private struct SeriesHeroPlayButtonStyle: ButtonStyle {

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(VesperTheme.background)
            .background(Color(uiColor: .label).opacity(configuration.isPressed ? 0.82 : 1))
            .clipShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

private struct SeriesHeroWatchButtonStyle: ButtonStyle {

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color(uiColor: .label))
            .background(Color(uiColor: .systemGray4).opacity(configuration.isPressed ? 0.82 : 1))
            .overlay(Circle().strokeBorder(Color(uiColor: .systemGray2), lineWidth: 1))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
    }
}

private func embySeasonName(_ number: Int) -> String {
    number == 0 ? VesperLocalization.string("特别篇") : VesperLocalization.localized("第\(number)季")
}


struct MediaDetailView: View {
    let source: MediaSource
    let series: MediaItem
    var showsCloseButton = false
    var startsWithCarouselInformationHidden = false
    var initialHeroArtwork: EmbyFeaturedArtwork? = nil
    var episode: EmbyEpisode? = nil
    var parentSeries: MediaItem? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var playback: PlaybackSession
    @EnvironmentObject private var library: SourceLibrary
    @AppStorage("appearance.accent") private var accent = "vesper"
    @ObservedObject private var layout = MediaLayoutSettings.shared
    @State private var metadata: EmbyDetailMetadata?
    @State private var selectedMediaSourceID: String?
    @State private var selectedAudioIndex: Int?
    @State private var selectedSubtitleIndex: Int?
    @State private var explicitSubtitleSelection = false
    @State private var episodes: [EmbyEpisode] = []
    @State private var seasonNumbers: [Int] = []
    @State private var similar: [MediaItem] = []
    @State private var leadingEpisode: MediaID?
    @State private var selectedEpisodeID: MediaID?
    @State private var clearedServerProgressIDs: Set<MediaID> = []
    @State private var pendingInitialEpisodeID: MediaID?
    @State private var episodeShelfAtEnd = false
    @State private var selectedSeason: Int?
    @State private var seasonMovesForward = true
    @State private var openedEpisodeID: MediaID?
    @State private var hasScrolled = false
    @Namespace private var recommendationZoom
    @Namespace private var detailToolbarGlass
    @State private var busy: Set<MediaID> = []
    @State private var openedRecommendation: MediaItem?
    @State private var openedPerson: EmbyPerson?
    @State private var loadError: String?
    @State private var episodeVersions: [EmbyMediaVersionDetails] = []
    @State private var versionsEpisodeID: MediaID?
    @State private var favoriteError: String?
    @State private var actionError: String?
    @State private var isLoading = true
    @State private var loadedSeriesID: MediaID?
    @State private var reloadID = 0
    @State private var clearedServerProgress = false
    @State private var carouselDetailReady = false
    @State private var detailDataReady = false
    @State private var screenshotURLs: [URL] = []
    private var detailContentReady: Bool {
        detailDataReady && (!series.isEmbySeries || pendingInitialEpisodeID == nil)
    }

    private var item: MediaItem { metadata?.item ?? series }
    private var preferenceSeriesID: String? {
        if series.isEmbySeries { return series.id.localID }
        guard isEpisode else { return nil }
        return parentSeries?.id.localID ?? item.embySeriesID ?? metadata?.series?.id.localID ?? series.embySeriesID
    }

    private var seriesPreferences: SeriesPlaybackPreferences? {
        SeriesPlaybackPreferences(source: source, seriesID: preferenceSeriesID)
    }

    private var availableVersions: [EmbyMediaVersionDetails] {
        if series.isEmbySeries {
            return versionsEpisodeID == selectedEpisodeID ? episodeVersions : []
        }
        return metadata?.mediaVersions ?? []
    }

    private var selectedVersion: EmbyMediaVersionDetails? {
        availableVersions.first(where: { $0.id == selectedMediaSourceID })
            ?? availableVersions.first(where: { $0.id == item.embyMediaSourceID })
            ?? availableVersions.first
    }
    private var playableItem: MediaItem {
        var result = item
        if let selectedVersion {
            result.embyMediaSourceID = selectedVersion.id
            result.subtitle = selectedVersion.name
            result.duration = selectedVersion.duration ?? result.duration
        }
        return result
    }
    private var isEpisode: Bool { episode != nil || item.embyItemType == "Episode" }
    private var showsScreenshots: Bool { isEpisode || item.embyItemType == "Movie" }

    private var runtime: String? {
        guard let duration = playableItem.duration, duration.isFinite, duration > 0 else { return nil }
        return Duration.seconds(duration).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    private var episodeTitle: String {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? episodeNumberLabel ?? VesperLocalization.string("单集") : title
    }

    private var episodeNumberLabel: String? {
        (metadata?.episodeNumber ?? episode?.number).map { VesperLocalization.localized("第\($0)集") }
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    hero(viewportWidth: width)
                    VStack(alignment: .leading, spacing: CGFloat(layout[.groupSpacing])) {
                        if series.isEmbySeries {
                            episodeSection(viewportWidth: width)
                        }
                        VStack(alignment: .leading, spacing: CGFloat(layout[.groupSpacing])) {
                            if !series.isEmbySeries {
                                if isEpisode { parentSeriesSection }
                                if let loadError {
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(verbatim: loadError).font(.footnote).foregroundStyle(.secondary)
                                        Button("重试") { reloadID += 1 }
                                    }
                                    .padding(.horizontal, CGFloat(layout[.endPadding]))
                                }
                            }
                            screenshotSection
                            similarSection
                            creditsSection
                            linksSection
                            seriesInformationSection
                        }
                        .opacity(detailContentReady ? 1 : 0)
                    }
                    .allowsHitTesting(detailContentReady)
                    .accessibilityHidden(!detailContentReady)
                    .animation(reduceMotion ? nil : .easeIn(duration: 0.3), value: detailContentReady)
                }
                .padding(.bottom, 20)
            }
            .scrollBounceBehavior(.always, axes: .vertical)
            .scrollEdgeEffectHidden(true, for: .top)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > 0.5
            } action: { _, hasScrolled in
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) {
                    self.hasScrolled = hasScrolled
                }
            }
        }
        .overlay(alignment: .top) {
            if hasScrolled { VesperMediaStatusBarBlur() }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(VesperTheme.background.ignoresSafeArea())
        .navigationTitle(isEpisode ? episodeTitle : item.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.visible, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Color.clear.frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .topBarTrailing) {
                detailToolbar
            }
            .sharedBackgroundVisibility(.hidden)
            if showsCloseButton {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        Label("关闭", systemImage: "xmark").foregroundStyle(.primary)
                    }
                }
            }
        }
        .navigationDestination(item: $openedEpisodeID) { id in
            if let episode = episodes.first(where: { $0.id == id }) {
                MediaDetailView(source: source, series: episode.item, episode: episode, parentSeries: item)
            }
        }
        .navigationDestination(item: $openedRecommendation) { item in
            recommendationDestination(for: item)
        }
        .navigationDestination(item: $openedPerson) { person in
            EmbyPersonWorksView(source: source, person: person)
        }
        .alert("无法更新收藏", isPresented: Binding(
            get: { favoriteError != nil }, set: { if !$0 { favoriteError = nil } }
        )) {
            Button("好", role: .cancel) { favoriteError = nil }
        } message: { Text(verbatim: favoriteError ?? "") }
        .alert("无法更新观看记录", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button("好", role: .cancel) { actionError = nil }
        } message: { Text(verbatim: actionError ?? "") }
        .onChange(of: playback.isPresented) { _, presented in
            guard !presented, let seriesPreferences else { return }
            if let version = seriesPreferences.choices.version(in: availableVersions) {
                selectedMediaSourceID = version.id
            }
            if let selectedVersion { resetTrackSelection(for: selectedVersion) }
        }
        .task(id: selectedEpisodeID) {
            guard series.isEmbySeries else { return }
            episodeVersions = []
            versionsEpisodeID = nil
            selectedMediaSourceID = nil
            selectedAudioIndex = nil
            selectedSubtitleIndex = nil
            explicitSubtitleSelection = false
            guard let selected = episodes.first(where: { $0.id == selectedEpisodeID }) else { return }
            do {
                let details = try await library.seriesCatalog.detailMetadata(for: selected.item, source: source)
                guard !Task.isCancelled, selectedEpisodeID == selected.id else { return }
                episodeVersions = details.mediaVersions
                versionsEpisodeID = selected.id
                selectedMediaSourceID = seriesPreferences?.choices.version(in: details.mediaVersions)?.id
                    ?? details.mediaVersions.first(where: { $0.id == selected.item.embyMediaSourceID })?.id
                    ?? details.mediaVersions.first?.id
                if let selectedVersion { resetTrackSelection(for: selectedVersion) }
            } catch {
                if !Task.isCancelled { actionError = error.localizedDescription }
            }
        }
        .task(id: "\(series.id.sourceID):\(series.id.localID):\(reloadID)") {
            guard loadedSeriesID != series.id else { return }
            await loadDetail()
        }
        .task(id: "\(series.id.sourceID):\(series.id.localID):\(reloadID):\(showsScreenshots)") {
            screenshotURLs = []
            guard showsScreenshots else { return }
            let urls = await library.seriesCatalog.screenshotURLs(for: series, source: source)
            guard !Task.isCancelled else { return }
            screenshotURLs = urls
        }
    }

    private func recommendationDestination(for item: MediaItem) -> AnyView {
        let detail = MediaDetailView(source: source, series: item)
        if !isEpisode && (item.isEmbySeries || item.embyItemType == "Movie") {
            return AnyView(detail.navigationTransition(.zoom(sourceID: item.id, in: recommendationZoom)))
        }
        return AnyView(detail)
    }

    private func hero(viewportWidth: CGFloat) -> some View {
        GeometryReader { geometry in
            EmbyFeaturedPage(source: source, item: item, size: geometry.size,
                             featuredArtwork: nil,
                             featuredArtworkIsPrepared: false,
                             initialHeroArtwork: initialHeroArtwork,
                             crossfadesArtwork: true,
                             usesEpisodeArtwork: isEpisode,
                             episodeContext: episodeHeroContext,
                             showsInformation: detailContentReady && (!startsWithCarouselInformationHidden || carouselDetailReady),
                             seriesFooter: EmbySeriesHeroFooter(series: item, season: selectedSeason,
                                                               seasonCount: seasonNumbers.count,
                                                               episodes: episodes.filter { $0.season == selectedSeason },
                                                               runtime: series.isEmbySeries ? nil : runtime,
                                                               selectedEpisode: episodes.first { $0.id == selectedEpisodeID },
                                                               seriesSeasonCount: seasonNumbers.count,
                                                               selectedEpisodeIsPlayed: episodes.first { $0.id == selectedEpisodeID }
                                                                .map { playback.effectivePlayed(for: $0.item) } ?? false,
                                                               selectedEpisodeResumePosition: episodes.first { $0.id == selectedEpisodeID }
                                                                .map { resumePosition(for: $0.item) } ?? 0,
                                                               playSelectedEpisode: playSelectedEpisode,
                                                               toggleSelectedEpisodePlayed: toggleSelectedEpisodePlayed,
                                                               mediaFacts: series.isEmbySeries ? nil : heroMediaFacts,
                                                               showsItemActions: !series.isEmbySeries,
                                                               itemIsPlayed: playback.effectivePlayed(for: item),
                                                               itemResumePosition: resumePosition(for: item),
                                                               playItem: playCurrentItem,
                                                               toggleItemPlayed: {
                                                                   let played = playback.effectivePlayed(for: item)
                                                                   setPlayed(!played, for: item)
                                                               }),
                             seriesFooterOpacity: detailContentReady
                                && (!startsWithCarouselInformationHidden || carouselDetailReady) ? 1 : 0,
                             posterScrollOffset: geometry.frame(in: .scrollView(axis: .vertical)).minY)
                .animation(reduceMotion ? nil : .easeIn(duration: 0.3), value: detailContentReady)
                .modifier(EmbyPosterStretch(geometry: geometry))
        }
        .aspectRatio(isEpisode ? episodeHeroAspectRatio(viewportWidth: viewportWidth) : EmbyPosterLayout.aspectRatio, contentMode: .fit)
    }

    private func episodeHeroAspectRatio(viewportWidth: CGFloat) -> CGFloat {
        let margin = CGFloat(layout[.endPadding])
        let cardWidth = min(layout.episodeCardWidth, max(1, viewportWidth - margin * 2))
        return cardWidth / layout.episodeCardHeight
    }

    private var episodeHeroContext: String {
        guard isEpisode else { return "" }
        let season = (metadata?.seasonNumber ?? episode?.season).map(embySeasonName)
        return [(parentSeries ?? metadata?.series)?.title, season, episodeNumberLabel]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func playCurrentItem() {
        var playable = playableItem
        if isEpisode { playable.embySeriesID = preferenceSeriesID }
        if hasClearedServerProgress(for: item) { playable.resumePosition = 0 }
        let audio = selectedVersion?.streams.first { $0.type == "Audio" && $0.id == selectedAudioIndex }
        let subtitle = selectedVersion?.streams.first { $0.type == "Subtitle" && $0.id == selectedSubtitleIndex }
        let streams = selectedVersion?.streams ?? []
        let explicitSubtitleSelection = self.explicitSubtitleSelection
        self.explicitSubtitleSelection = false
        guard isEpisode, let parent = parentSeries ?? metadata?.series else {
            playback.play(playable, in: source, queue: [playable], audio: audio, subtitle: subtitle,
                          streams: streams, explicitSubtitleSelection: explicitSubtitleSelection)
            return
        }
        Task {
            let queue: [MediaItem]
            do {
                let episodes = try await library.seriesCatalog.seriesEpisodes(for: parent, source: source)
                queue = playbackQueue(startingWith: playable, episodes: episodes)
            } catch {
                queue = [playable]
            }
            playback.play(playable, in: source, queue: queue, audio: audio, subtitle: subtitle,
                          streams: streams, explicitSubtitleSelection: explicitSubtitleSelection)
        }
    }

    private func playbackQueue(startingWith item: MediaItem, episodes: [EmbyEpisode]) -> [MediaItem] {
        var queue = episodes.map(\.item)
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return [item] }
        queue[index] = item
        return queue
    }

    private var detailToolbar: some View {
        // Only these empty glass surfaces participate in the system's geometry
        // transition. Menu hosts stay at their expanded coordinates, including
        // while UIKit restores their labels after dismissing a menu.
        ZStack(alignment: .trailing) {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    if !hasScrolled {
                        Color.clear
                            .frame(width: 132, height: 44)
                            .glassEffect(.regular, in: .capsule)
                            .glassEffectID("tracks", in: detailToolbarGlass)
                            .glassEffectTransition(.matchedGeometry)
                    }
                    Color.clear
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular, in: .circle)
                        .glassEffectID("primary", in: detailToolbarGlass)
                        .glassEffectTransition(.matchedGeometry)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)

            HStack(spacing: 0) {
                versionMenu().frame(width: 44, height: 44)
                trackMenu(type: "Audio", symbol: "waveform").frame(width: 44, height: 44)
                trackMenu(type: "Subtitle", symbol: "captions.bubble").frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .frame(width: 132, height: 44)
            // Reveal towards the left and retract towards the stationary primary
            // button, without scaling or translating the underlying menus.
            .mask(alignment: .trailing) {
                Rectangle().frame(width: hasScrolled ? 0 : 132)
            }
            .opacity(hasScrolled ? 0 : 1)
            .offset(x: -56)
            .allowsHitTesting(!hasScrolled)
            .accessibilityHidden(hasScrolled)

            ZStack {
                Image(systemName: hasScrolled ? "ellipsis"
                      : (playback.effectiveFavorite(for: item) ? "heart.fill" : "heart"))
                    .contentTransition(.symbolEffect(.replace))
                    .animation(reduceMotion ? nil : .snappy(duration: 0.3),
                               value: playback.effectiveFavorite(for: item))
                    .accessibilityHidden(true)
                if hasScrolled {
                    Menu {
                        Section {
                            versionMenu(inMenu: true)
                            trackMenu(type: "Audio", symbol: "waveform", inMenu: true)
                            trackMenu(type: "Subtitle", symbol: "captions.bubble", inMenu: true)
                        }
                        Section { favoriteButton }
                    } label: {
                        Color.clear.frame(width: 44, height: 44).contentShape(Circle())
                    }
                    .accessibilityLabel("媒体操作")
                } else {
                    Button(action: toggleFavorite) {
                        Color.clear.frame(width: 44, height: 44).contentShape(Circle())
                    }
                    .accessibilityLabel(playback.effectiveFavorite(for: item) ? "取消收藏" : "收藏")
                    .disabled(source.emby?.userID == nil)
                }
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
        }
        .frame(width: 188, height: 44, alignment: .trailing)
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: hasScrolled)
        .foregroundStyle(.primary)
    }

    private func toggleFavorite() {
        playback.setFavorite(!playback.effectiveFavorite(for: item), for: item, source: source) {
            favoriteError = $0
        }
    }

    private var favoriteButton: some View {
        Button(action: toggleFavorite) {
            Label {
                Text(playback.effectiveFavorite(for: item) ? "取消收藏" : "收藏")
            } icon: {
                let symbol = playback.effectiveFavorite(for: item) ? "heart.fill" : "heart"
                let image = UIImage(systemName: symbol)?
                    .withTintColor(UIColor(VesperTheme.accent(accent)), renderingMode: .alwaysOriginal)
                if let image {
                    Image(uiImage: image).renderingMode(.original)
                } else {
                    Image(systemName: symbol).foregroundStyle(VesperTheme.accent(accent))
                }
            }
        }
        .contentTransition(.symbolEffect(.replace))
        .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: playback.effectiveFavorite(for: item))
        .tint(VesperTheme.accent(accent))
        .foregroundStyle(.primary)
        .disabled(source.emby?.userID == nil)
    }

    private func versionMenu(inMenu: Bool = false) -> some View {
        Menu {
            Picker("媒体版本", selection: Binding<String>(
                get: { selectedVersion?.id ?? "" },
                set: { id in
                    guard let version = availableVersions.first(where: { $0.id == id }) else { return }
                    selectedMediaSourceID = version.id
                    seriesPreferences?.update { $0.format = EmbyVersionMatcher.format(version) }
                    resetTrackSelection(for: version)
                }
            )) {
                ForEach(availableVersions) { version in
                    Text(verbatim: versionMenuTitle(version))
                        .lineLimit(nil)
                        .tag(version.id)
                }
            }
            .pickerStyle(.inline)
        } label: {
            if inMenu { Label("版本", systemImage: "rectangle.stack").labelStyle(.titleAndIcon) }
            else { Image(systemName: "rectangle.stack").foregroundStyle(.primary) }
        }
        .accessibilityLabel("媒体版本")
        .disabled(availableVersions.isEmpty || (series.isEmbySeries && versionsEpisodeID != selectedEpisodeID))
    }

    private func trackMenu(type: String, symbol: String, inMenu: Bool = false) -> some View {
        let audio = type == "Audio"
        let tracks = selectedVersion?.streams.filter { $0.type == type } ?? []
        return Menu {
            Picker(audio ? "音频" : "字幕", selection: Binding<Int?>(
                get: { audio ? selectedAudioIndex : selectedSubtitleIndex },
                set: { index in
                    if audio { selectedAudioIndex = index }
                    else { selectedSubtitleIndex = index; explicitSubtitleSelection = true }
                    seriesPreferences?.update { choices in
                        let track = tracks.first(where: { $0.id == index }).map { SeriesPlaybackPreferences.Track($0) }
                        if audio { choices.audio = track }
                        else { choices.subtitle = track; choices.subtitlesOff = index == nil }
                    }
                }
            )) {
                if !audio { Text("关闭").tag(nil as Int?) }
                ForEach(tracks) { stream in
                    Text(verbatim: stream.displayTitle ?? stream.title ?? stream.displayLanguage ?? stream.language ?? "\(stream.id)")
                        .tag(Optional(stream.id))
                }
            }
        } label: {
            if inMenu { Label(audio ? "音频" : "字幕", systemImage: symbol).labelStyle(.titleAndIcon) }
            else { Image(systemName: symbol).foregroundStyle(.primary) }
        }
        .accessibilityLabel(audio ? "音频" : "字幕")
        .disabled(selectedVersion == nil || tracks.isEmpty || (series.isEmbySeries && versionsEpisodeID != selectedEpisodeID))
    }

    private var heroMediaFacts: [String] {
        var facts: [String] = []
        if let date = item.dateCreated {
            facts.append(date.formatted(date: .numeric, time: .omitted))
        }
        if let runtime { facts.append(runtime) }
        if let video = selectedVersion?.streams.first(where: { $0.type == "Video" }) {
            if let height = video.height, height > 0 {
                let width = video.width ?? 0
                if width >= 7600 || height >= 4000 { facts.append("8K") }
                else if width >= 3800 || height >= 2000 { facts.append("4K") }
                else if width >= 1900 || height >= 1000 { facts.append("1080P") }
                else if width >= 1200 || height >= 700 { facts.append("720P") }
                else { facts.append("\(height)P") }
            }
            if let fps = video.averageFrameRate ?? video.realFrameRate, fps.isFinite, fps > 0 {
                facts.append(String(format: "%.2f fps", fps))
            }
            let range = [video.videoRangeType, video.videoRange].compactMap { $0 }.joined(separator: " ").uppercased()
            if range.contains("DOVI") || range.contains("DOLBY") || range.hasPrefix("DV") {
                facts.append("Dolby Vision")
            } else if range.contains("HLG") { facts.append("HLG") }
            else if range.contains("HDR10PLUS") || range.contains("HDR10+") { facts.append("HDR10+") }
            else if range.contains("HDR") { facts.append("HDR") }
            else if !range.isEmpty { facts.append("SDR") }
        }
        if let size = selectedVersion?.size, size > 0 { facts.append(Self.byteCountLabel(size)) }
        return facts
    }

    private func versionMenuTitle(_ version: EmbyMediaVersionDetails) -> String {
        let details = [version.container?.uppercased(), version.size.map(Self.byteCountLabel)]
            .compactMap { $0 }.joined(separator: " · ")
        return details.isEmpty ? version.name : "\(version.name) · \(details)"
    }

    private static func byteCountLabel(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    @ViewBuilder
    private var parentSeriesSection: some View {
        if let parent = parentSeries ?? metadata?.series {
            Button {
                openedRecommendation = parent
            } label: {
                HStack(spacing: 12) {
                    MediaThumbnail(source: source, item: parent, imageOrientation: .portrait)
                        .frame(width: 44)
                        .mediaArtworkBorder()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("所属剧集").font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: parent.title).font(.headline)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, CGFloat(layout[.endPadding]))
        }
    }

    @ViewBuilder
    private func episodeSection(viewportWidth: CGFloat) -> some View {
        if !episodes.isEmpty {
            let margin = CGFloat(layout[.endPadding])
            let cardWidth = min(layout.episodeCardWidth, max(1, viewportWidth - margin * 2))
            VStack(alignment: .leading, spacing: 0) {
                seasonMenu
                    .opacity(detailContentReady ? 1 : 0)
                    .padding(.horizontal, CGFloat(layout[.endPadding]))
                    .padding(.vertical, CGFloat(layout[.titlePadding]))
                episodeShelf(cardWidth: cardWidth)
                    .opacity(detailContentReady ? 1 : 0)
                    .overlay {
                        if !detailContentReady {
                            episodeLoadingPlaceholders(viewportWidth: viewportWidth)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.vertical, CGFloat(layout[.itemVerticalPadding] + layout[.scrollPadding]))
            }
        } else if isLoading {
            VStack(alignment: .leading, spacing: 0) {
                seasonMenu
                    .hidden()
                    .padding(.horizontal, CGFloat(layout[.endPadding]))
                    .padding(.vertical, CGFloat(layout[.titlePadding]))
                episodeLoadingPlaceholders(viewportWidth: viewportWidth)
                    .padding(.vertical, CGFloat(layout[.itemVerticalPadding] + layout[.scrollPadding]))
            }
        } else if let loadError {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: loadError).font(.footnote).foregroundStyle(.secondary)
                Button("重试") { Task { await loadDetail() } }
            }
            .padding(.horizontal, CGFloat(layout[.endPadding]))
        } else if !isLoading {
            Text("暂无分集").foregroundStyle(.secondary).padding(.horizontal, CGFloat(layout[.endPadding]))
        }
    }

    private func episodeLoadingPlaceholders(viewportWidth: CGFloat) -> some View {
        let margin = CGFloat(layout[.endPadding])
        let cardWidth = min(layout.episodeCardWidth, max(1, viewportWidth - margin * 2))
        return ScrollView(.horizontal) {
            LazyHStack(spacing: CGFloat(layout[.itemSpacing])) {
                ForEach(0..<2, id: \.self) { _ in
                    MediaCardBackdrop()
                        .frame(width: cardWidth, height: layout.episodeCardHeight)
                        .mediaArtworkBorder()
                }
            }
            .scrollTargetLayout()
        }
        .scrollClipDisabled()
        .contentMargins(.horizontal, margin, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .never, anchor: .leading))
        .scrollIndicators(.hidden)
        .accessibilityLabel("正在加载分集")
    }

    @ViewBuilder
    private var seasonMenu: some View {
        if seasonNumbers.count > 1 {
            Menu {
                Picker("季", selection: Binding(
                    get: { selectedSeason ?? seasonNumbers.first ?? 1 },
                    set: { season in
                        guard let first = episodes.first(where: { $0.season == season }) else { return }
                        selectSeason(season, firstEpisode: first.id)
                    }
                )) {
                    ForEach(seasonNumbers, id: \.self) { season in
                        Text(verbatim: embySeasonName(season)).tag(season)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    seasonTitle
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
        } else {
            seasonTitle
        }
    }

    private var seasonTitle: some View {
        let season = selectedSeason ?? seasonNumbers.first ?? 1
        let entry: Edge = seasonMovesForward ? .bottom : .top
        let exit: Edge = seasonMovesForward ? .top : .bottom
        return ZStack(alignment: .leading) {
            Text(verbatim: embySeasonName(season))
                .id(season)
                .transition(reduceMotion ? .identity : .asymmetric(insertion: .move(edge: entry), removal: .move(edge: exit)))
        }
        .font(.system(size: 17, weight: .semibold))
        .foregroundStyle(.primary)
        .clipped()
    }

    private func selectSeason(_ season: Int, firstEpisode: MediaID? = nil) {
        if let selectedSeason, selectedSeason != season {
            seasonMovesForward = season > selectedSeason
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) {
            selectedSeason = season
            if let firstEpisode {
                leadingEpisode = firstEpisode
                selectedEpisodeID = firstEpisode
            }
        }
    }

    private func episodeShelf(cardWidth: CGFloat) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: CGFloat(layout[.itemSpacing])) {
                ForEach(episodes) { episode in
                    EmbyEpisodeCard(source: source, episode: episode, width: cardWidth,
                                    height: layout.episodeCardHeight, position: resumePosition(episode),
                                    isBusy: busy.contains(episode.id), isSelected: episode.id == selectedEpisodeID,
                                    open: { openedEpisodeID = episode.id },
                                    clear: { clearProgress(for: episode) },
                                    setPlayed: { played in
                                        setPlayed(played, for: episode.item)
                                    })
                        .id(episode.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollClipDisabled()
        .contentMargins(.horizontal, CGFloat(layout[.endPadding]), for: .scrollContent)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .never, anchor: .leading))
        .scrollPosition(id: $leadingEpisode, anchor: .leading)
        .scrollIndicators(.hidden)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.width > geometry.containerSize.width + 1
                && geometry.contentOffset.x + geometry.containerSize.width >= geometry.contentSize.width - 2
        } action: { _, isAtEnd in
            episodeShelfAtEnd = isAtEnd
        }
        .onScrollPhaseChange { _, phase in
            guard phase == .idle else { return }
            if let target = pendingInitialEpisodeID {
                guard leadingEpisode == target else { return }
                finishInitialEpisodeSelection(target)
            } else {
                commitSelectedEpisode(episodeShelfAtEnd ? episodes.last?.id : leadingEpisode)
            }
        }
        .task(id: episodes.map(\.id)) {
            guard let target = pendingInitialEpisodeID else { return }
            await Task.yield()
            await Task.yield()
            guard !Task.isCancelled else { return }
            leadingEpisode = target
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, pendingInitialEpisodeID == target,
                  leadingEpisode == target else { return }
            finishInitialEpisodeSelection(target)
        }
    }

    @ViewBuilder
    private var similarSection: some View {
        if !similar.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("类似作品").font(.system(size: 17, weight: .semibold)).padding(.horizontal, CGFloat(layout[.endPadding]))
                    .padding(.vertical, CGFloat(layout[.titlePadding]))
                shelf {
                    ForEach(similar) { item in
                        let aspectRatio: CGFloat = 2.0 / 3.0
                        let artworkRequest = MediaGridCardArtworkRequest(
                            identity: "\(AppCacheStore.embyArtworkKey(for: item, source: source))|recommendation",
                            load: {
                                await MediaThumbnailLoader.shared.load(item, source: source, aspectRatio: aspectRatio,
                                                                       imageOrientation: .portrait)
                            }
                        )
                        Button { openedRecommendation = item } label: {
                            MediaGridCard(
                                artworkRequest: artworkRequest,
                                style: MediaGridCardStyle(
                                    cardWidth: CGFloat(layout[.itemWidth]),
                                    cardHeight: CGFloat(layout[.itemHeight]),
                                    imageAspectRatio: aspectRatio,
                                    fixedImageHeight: CGFloat(layout[.itemHeight]),
                                    borderWidth: 1
                                ),
                                artworkTransitionSource: MediaGridCardArtworkTransitionSource(id: item.id,
                                                                                              namespace: recommendationZoom),
                                placeholder: { state in
                                    if case .unavailable = state {
                                        MediaCardBackdrop(showsMissingArtwork: true)
                                    } else if case .failed(_) = state {
                                        MediaCardBackdrop(showsMissingArtwork: true)
                                    } else {
                                        MediaCardBackdrop()
                                    }
                                },
                                title: { EmptyView() }
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(verbatim: item.title))
                        .modifier(MediaThumbnailMenu(source: source, item: item, playback: playback,
                                                     showsEmbyFacts: true, openEmbyDetails: { openedRecommendation = item }) { EmptyView() })
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var creditsSection: some View {
        if let credits = metadata?.credits, !credits.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("演职人员").font(.system(size: 17, weight: .semibold)).padding(.horizontal, CGFloat(layout[.endPadding]))
                    .padding(.vertical, CGFloat(layout[.titlePadding]))
                shelf {
                    ForEach(credits) { credit in
                        let artworkKey = credit.image.map { AppCacheStore.embyArtworkKey(for: $0, source: source) }
                        let artworkRequest = MediaGridCardArtworkRequest(
                            identity: "\(source.id)|\(credit.id)|\(artworkKey ?? "no-image")",
                            load: {
                                guard let image = credit.image else { return nil }
                                return await MediaThumbnailLoader.shared.load(image, source: source, aspectRatio: 1,
                                                                               imageOrientation: .square)
                            }
                        )
                        Button { openedPerson = credit.person } label: {
                            MediaGridCard(
                                artworkRequest: artworkRequest,
                                style: MediaGridCardStyle(
                                    cardWidth: 104,
                                    artworkWidth: 78,
                                    imageAspectRatio: 1,
                                    fixedImageHeight: 78,
                                    usesCircularArtwork: true,
                                    titleFont: .subheadline,
                                    metadataFont: .caption,
                                    metadataColor: .secondary
                                ),
                                placeholder: { _ in
                                    MediaCardBackdrop(showsMissingArtwork: true,
                                                      missingArtworkSymbol: "person.crop.circle.fill")
                                },
                                title: { Text(verbatim: credit.person.name) },
                                metadata: { Text(verbatim: credit.role) }
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var linksSection: some View {
        if let links = metadata?.links, !links.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("链接").font(.system(size: 17, weight: .semibold)).padding(.horizontal, CGFloat(layout[.endPadding]))
                    .padding(.vertical, CGFloat(layout[.titlePadding]))
                shelf {
                    ForEach(links) { link in
                        Link(destination: link.url) {
                            Label(link.name, systemImage: "arrow.up.right")
                                .font(.subheadline)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(VesperTheme.mediaCardBackground, in: Capsule())
                                .overlay {
                                    Capsule()
                                        .strokeBorder(.primary.opacity(0.5), lineWidth: 1)
                                        .allowsHitTesting(false)
                                }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var seriesInformationSection: some View {
        if series.isEmbySeries, let groups = metadata?.seriesInformation, !groups.isEmpty {
            VStack(alignment: .leading, spacing: 16) {
                Text("剧集详细信息").font(.system(size: 18, weight: .semibold)).accessibilityAddTraits(.isHeader)
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(verbatim: group.title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.fields) { field in
                            LabeledContent {
                                Text(verbatim: field.value)
                                    .multilineTextAlignment(.trailing)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            } label: {
                                Text(verbatim: field.label).foregroundStyle(.secondary)
                            }
                            .font(.subheadline)
                        }
                    }
                    if group.id != groups.last?.id { Divider() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, CGFloat(layout[.endPadding]))
        }
    }

    @ViewBuilder
    private var screenshotSection: some View {
        if !series.isEmbySeries && !screenshotURLs.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text("预览图")
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, CGFloat(layout[.endPadding]))
                    .padding(.vertical, CGFloat(layout[.titlePadding]))
                shelf {
                    ForEach(screenshotURLs.indices, id: \.self) { index in
                        let url = screenshotURLs[index]
                        MediaDetailScreenshotCard(url: url, source: source, catalog: library.seriesCatalog)
                            .id(url)
                            .frame(width: layout.episodeCardWidth, height: layout.episodeCardWidth * 9 / 16)
                            .mediaArtworkBorder()
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("预览图 \(index + 1)")
                            .accessibilityAddTraits(.isImage)
                    }
                }
            }
        }
    }

    private func shelf<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: CGFloat(layout[.itemSpacing])) { content() }
                .scrollTargetLayout()
                .padding(.vertical, CGFloat(layout[.itemVerticalPadding]))
        }
        .scrollClipDisabled()
        .contentMargins(.horizontal, CGFloat(layout[.endPadding]), for: .scrollContent)
        .scrollTargetBehavior(.viewAligned(limitBehavior: .never, anchor: .leading))
        .scrollIndicators(.hidden)
        .padding(.vertical, CGFloat(layout[.scrollPadding]))
    }

    private func resumePosition(_ episode: EmbyEpisode) -> Double {
        resumePosition(for: episode.item)
    }

    private func resumePosition(for item: MediaItem) -> Double {
        if hasClearedServerProgress(for: item) { return 0 }
        return playback.resumePosition(for: item)
    }

    private func hasClearedServerProgress(for item: MediaItem) -> Bool {
        (item.id == series.id && clearedServerProgress) || clearedServerProgressIDs.contains(item.id)
    }

    private func setPlayed(_ played: Bool, for item: MediaItem) {
        let clearsEmbyProgress = !played && source.kind == .emby && source.emby?.userID != nil
        let wasCleared = item.id == series.id
            ? clearedServerProgress
            : clearedServerProgressIDs.contains(item.id)
        if clearsEmbyProgress {
            if item.id == series.id { clearedServerProgress = true }
            else { clearedServerProgressIDs.insert(item.id) }
        }
        playback.setPlayed(played, for: item, source: source) { error in
            if item.id == series.id { clearedServerProgress = wasCleared }
            else if wasCleared { clearedServerProgressIDs.insert(item.id) }
            else { clearedServerProgressIDs.remove(item.id) }
            actionError = error
        }
    }

    private func loadDetail() async {
        let repository = library.seriesCatalog
        loadError = nil
        detailDataReady = false
        pendingInitialEpisodeID = nil
        async let info = repository.detailMetadata(for: series, source: source)
        async let recommendations = isEpisode ? nil : try? repository.similarTitles(for: series, source: source)
        if series.isEmbySeries { await loadEpisodes() }
        do {
            let details = try await info
            try Task.checkCancellation()
            metadata = details
            if !series.isEmbySeries {
                selectedMediaSourceID = seriesPreferences?.choices.version(in: details.mediaVersions)?.id
                    ?? series.embyMediaSourceID ?? details.mediaVersions.first?.id
                if let selectedVersion { resetTrackSelection(for: selectedVersion) }
            }
            loadedSeriesID = series.id
        } catch {
            if !Task.isCancelled {
                if !series.isEmbySeries { loadError = error.localizedDescription }
                loadedSeriesID = series.isEmbySeries ? series.id : nil
            }
        }
        guard !Task.isCancelled else { return }
        detailDataReady = true
        if startsWithCarouselInformationHidden {
            await Task.yield()
            guard !Task.isCancelled else { return }
            carouselDetailReady = true
        }

        let relatedTitles = await recommendations
        guard !Task.isCancelled else { return }
        similar = relatedTitles ?? []
    }

    private func resetTrackSelection(for version: EmbyMediaVersionDetails) {
        let choices = seriesPreferences?.choices ?? SeriesPlaybackPreferences.Choices()
        selectedAudioIndex = choices.selection(version.streams, type: "Audio")
        explicitSubtitleSelection = false
        selectedSubtitleIndex = choices.selection(version.streams, type: "Subtitle")
    }

    private func loadEpisodes() async {
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            let fetched = try await library.seriesCatalog.seriesEpisodes(for: series, source: source)
            try Task.checkCancellation()
            await playback.refreshTraktPlaybackState(for: series, source: source, episodes: fetched)
            try Task.checkCancellation()
            episodes = fetched
            seasonNumbers = Array(Set(fetched.map(\.season))).sorted()
            let target = EmbySeriesSeasonFacts.initialEpisode(in: fetched, playback: playback)
            selectedSeason = target?.season ?? seasonNumbers.first
            selectedEpisodeID = nil
            pendingInitialEpisodeID = target?.id
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func commitSelectedEpisode(_ id: MediaID?) {
        guard let selected = episodes.first(where: { $0.id == id }) ?? episodes.last else { return }
        selectedEpisodeID = selected.id
        if selectedSeason != selected.season { selectedSeason = selected.season }
    }

    private func finishInitialEpisodeSelection(_ id: MediaID) {
        guard let selected = episodes.first(where: { $0.id == id }) else { return }
        selectedEpisodeID = selected.id
        selectedSeason = selected.season
        pendingInitialEpisodeID = nil
    }

    private func playSelectedEpisode() {
        guard let selected = episodes.first(where: { $0.id == selectedEpisodeID }) else { return }
        guard let selectedVersion, versionsEpisodeID == selected.id else { return }
        var playable = selected.item
        playable.embySeriesID = preferenceSeriesID
        playable.embyMediaSourceID = selectedVersion.id
        playable.duration = selectedVersion.duration ?? playable.duration
        let audio = selectedVersion.streams.first { $0.type == "Audio" && $0.id == selectedAudioIndex }
        let subtitle = selectedVersion.streams.first { $0.type == "Subtitle" && $0.id == selectedSubtitleIndex }
        playback.play(playable, in: source,
                      queue: playbackQueue(startingWith: playable, episodes: episodes),
                      audio: audio, subtitle: subtitle, streams: selectedVersion.streams,
                      explicitSubtitleSelection: explicitSubtitleSelection)
        explicitSubtitleSelection = false
    }

    private func toggleSelectedEpisodePlayed() {
        guard let selected = episodes.first(where: { $0.id == selectedEpisodeID }) else { return }
        let played = playback.effectivePlayed(for: selected.item)
        setPlayed(!played, for: selected.item)
    }

    private func clearProgress(for episode: EmbyEpisode) {
        guard busy.insert(episode.id).inserted else { return }
        Task {
            defer { busy.remove(episode.id) }
            do {
                try await playback.clearProgress(for: episode.item, source: source)
                if let index = episodes.firstIndex(where: { $0.id == episode.id }) {
                    episodes[index].item.resumePosition = 0
                }
            } catch { actionError = error.localizedDescription }
        }
    }
}

// Recommendations can show a series recursively, so erase the sheet's view type.
@MainActor
func embyDetailsSheet(source: MediaSource, item: MediaItem, artworkZoom: Namespace.ID) -> AnyView {
    if item.isEmbySeries {
        return AnyView(
            NavigationStack {
                MediaDetailView(source: source, series: item, showsCloseButton: true)
            }
            .navigationTransition(.zoom(sourceID: item.id, in: artworkZoom))
        )
    }
    return AnyView(
        NavigationStack {
            MediaDetailView(source: source, series: item, showsCloseButton: true)
        }
    )
}

extension EmbyEpisode {
    var numberLabel: String {
        number.map { VesperLocalization.localized("第\($0)集") } ?? VesperLocalization.string("单集")
    }

    var displayTitle: String {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? numberLabel : title
    }
}

private struct MediaDetailScreenshotCard: View {
    let url: URL
    let source: MediaSource
    let catalog: any SeriesMediaCatalogService

    private var artworkRequest: MediaGridCardArtworkRequest {
        MediaGridCardArtworkRequest(identity: url.absoluteString) {
            await catalog.screenshotData(at: url, source: source)
        }
    }

    var body: some View {
        MediaGridCard(
            artworkRequest: artworkRequest,
            style: MediaGridCardStyle(imageAspectRatio: 16.0 / 9.0,
                                      artworkContentMode: .fill,
                                      imageCornerRadius: 12),
            placeholder: { state in
                if case .unavailable = state {
                    MediaCardBackdrop(showsMissingArtwork: true)
                } else if case .failed(_) = state {
                    MediaCardBackdrop(showsMissingArtwork: true)
                } else {
                    MediaCardBackdrop()
                }
            },
            title: { EmptyView() }
        )
    }
}
