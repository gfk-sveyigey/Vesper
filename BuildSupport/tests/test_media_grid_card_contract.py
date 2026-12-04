from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]


class MediaGridCardContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.card = (ROOT / "Vesper/Features/Media/MediaGridCard.swift").read_text()
        cls.media = (ROOT / "Vesper/Features/Media/MediaView.swift").read_text()
        cls.debug = (ROOT / "Vesper/Features/Settings/DebugSettingsView.swift").read_text()

    def test_card_owns_artwork_loading_and_refresh_identity(self):
        self.assertIn("let load: @MainActor () async throws -> Data?", self.card)
        self.assertIn(".task(id: artworkTaskIdentity)", self.card)
        for state in ("case loading", "case loaded(UIImage)", "case unavailable", "case failed(retry:"):
            self.assertIn(state, self.card)
        self.assertIn("retryGeneration &+= 1", self.card)
        self.assertIn("generation == retryGeneration", self.card)

    def test_card_exposes_positioned_overlays_and_reusable_menu(self):
        self.assertIn("struct MediaGridCardOverlay<Content: View>", self.card)
        self.assertIn("MediaGridCardArtworkSurface(image: image, contentMode: style.artworkContentMode,", self.card)
        self.assertIn("static let episodeArtwork", self.card)
        self.assertIn("static let recentArtwork", self.card)
        self.assertIn("Menu { items() } label:", self.card)
        self.assertIn(".contextMenu { items() } preview: { preview() }", self.card)
        self.assertIn("if Preview.self == EmptyView.self", self.card)
        self.assertIn("private var imageOnlyMenuPreview", self.card)
        self.assertIn("MediaGridCardArtworkTransitionSource(id: route, namespace: artworkZoom)", self.media)
        self.assertIn("enum MediaGridCardMenuPresentation: Equatable", self.card)
        self.assertIn("case buttonAndCard", self.card)
        self.assertNotIn("AnyView", self.card)
        for action in ("details", "share", "favorite", "watched", "clearPlaybackProgress"):
            self.assertIn(f"static func {action}(", self.card)

    def test_playback_artwork_uses_the_requested_bottom_legibility_gradient(self):
        for treatment in ("recentArtwork", "continueWatchingArtwork"):
            self.assertIn(f"static let {treatment} = MediaGridCardArtworkTreatment(bottomEffect: .textLegibilityGradient)",
                          self.card)
        effect = self.card.split("case .textLegibilityGradient:", 1)[1].split("case let .blurredRegion", 1)[0]
        for stop in (
            ".init(color: .black.opacity(0.6), location: 0.1)",
            ".init(color: .black.opacity(0.2), location: 0.25)",
            ".init(color: .black.opacity(0), location: 0.4)",
        ):
            self.assertIn(stop, effect)
        self.assertIn("startPoint: .bottom", effect)
        self.assertIn("endPoint: .top", effect)

    def test_default_artwork_borders_are_quaternary_but_selected_episode_stays_accented(self):
        borders = (ROOT / "Vesper/Features/Media/MediaCardStyles.swift").read_text()
        self.assertIn("static let color = Color(uiColor: .quaternaryLabel)", borders)
        self.assertIn("isSelected ? Color.accentColor.opacity(0.5) : Self.color", borders)
        self.assertIn("style.borderColor ?? MediaArtworkBorder.color", self.card)
        self.assertIn("style.selectedBorderColor", self.card)

    def test_artwork_overlays_use_dark_appearance_independent_of_app_scheme(self):
        artwork = self.card.split("private var artworkContent:", 1)[1].split(
            "private var artworkBorderColor:", 1
        )[0]
        self.assertIn(".environment(\\.colorScheme, .dark)", artwork)
        recent = (ROOT / "Vesper/Features/Media/RecentEmbyPlaybackCard.swift").read_text()
        history = (ROOT / "Vesper/Features/History/HistoryView.swift").read_text()
        self.assertIn(".foregroundStyle(.white)", recent)
        self.assertIn(".foregroundStyle(.white.opacity(0.82))", recent)
        self.assertIn(".foregroundStyle(.white.opacity(0.82))", history)

    def test_detail_poster_passes_scroll_offset_to_shared_artwork_layer(self):
        detail = (ROOT / "Vesper/Features/Media/EmbySeriesDetailView.swift").read_text()
        hero = detail.split("private func hero(viewportWidth:", 1)[1].split("private func episodeHeroAspectRatio", 1)[0]
        self.assertIn("posterScrollOffset: geometry.frame(in: .scrollView(axis: .vertical)).minY", hero)
        self.assertIn(".modifier(EmbyPosterStretch(geometry: geometry))", hero)

    def test_zoom_source_is_the_styled_thumbnail_without_corner_menu(self):
        artwork_area = self.card.split("private var artworkArea:", 1)[1].split("private var thumbnail:", 1)[0]
        thumbnail = self.card.split("private var thumbnail:", 1)[1].split("private var framedArtwork:", 1)[0]
        artwork_content = self.card.split("private var artworkContent:", 1)[1].split("private var artworkBorderColor:", 1)[0]
        self.assertIn("thumbnail.matchedTransitionSource(id: artworkTransitionSource.id,", self.card)
        self.assertIn(".clipShape(", thumbnail)
        self.assertIn(".strokeBorder(", thumbnail)
        self.assertIn("statusInfo()", artwork_content)
        self.assertNotIn("MediaGridCardActionMenu(", artwork_content)
        self.assertLess(artwork_area.index("transitionedArtwork"), artwork_area.index("MediaGridCardActionMenu("))

    def test_cast_avatar_is_clipped_before_expanding_to_card_width(self):
        detail = (ROOT / "Vesper/Features/Media/EmbySeriesDetailView.swift").read_text()
        credits = detail.split("private var creditsSection:", 1)[1].split("private var linksSection:", 1)[0]
        self.assertIn("artworkWidth: 78", credits)
        self.assertIn("fixedImageHeight: 78", credits)
        self.assertIn("usesCircularArtwork: true", credits)
        self.assertIn("clippedArtwork(in: Circle())", self.card)
        framed = self.card.split("private var framedArtwork:", 1)[1].split("private var transitionedArtwork:", 1)[0]
        self.assertIn(".frame(width: style.artworkWidth", framed)
        self.assertNotIn(".frame(maxWidth: .infinity", framed)

    def test_emby_browser_grid_menu_hit_region_is_confined_to_each_cell(self):
        browser = self.media.split("private var browserItems:", 1)[1].split("private func loadPage()", 1)[0]
        self.assertIn(".frame(maxWidth: .infinity, alignment: .topLeading)", browser)
        self.assertIn(".contentShape(Rectangle())", browser)
        self.assertIn(".clipped()", browser)
        self.assertLess(browser.index(".contentShape(Rectangle())"), browser.index(".modifier(MediaThumbnailMenu"))

    def test_media_tab_registers_menus_on_sized_card_bounds(self):
        local = (ROOT / "Vesper/Features/Media/LocalFilesView.swift").read_text()
        for source, menu in (
            (self.media, ".modifier(MediaThumbnailMenu"),
            (self.media, ".modifier(DeviceMediaContextMenu"),
            (local, ".contextMenu { fileActions(entry) }"),
            (local, ".modifier(LocalVideoContextMenu"),
            (self.card, ".contextMenu { items() } preview: { preview() }"),
        ):
            with self.subTest(menu=menu):
                self.assertRegex(source, rf"\.mediaCardMenuBounds\(\)\s+{re.escape(menu)}")
        self.assertIn(".contentShape(.interaction, Rectangle())", self.card)

    def test_status_material_is_debug_configurable(self):
        self.assertIn("if showsStatusInfo", self.card)
        self.assertIn("var showsStatusBackground = true", self.card)
        self.assertIn("if style.showsStatusBackground", self.card)
        self.assertIn("MediaCardStatusMaterialLevel.storageKey", self.debug)
        self.assertIn("SettingsPicker(\"卡片状态材质\"", self.debug)

    def test_always_visible_status_cards_disable_only_the_status_background(self):
        for relative_path, artwork_treatment in (
            ("Vesper/Features/Media/EmbyEpisodeCard.swift", ".episodeArtwork"),
            ("Vesper/Features/Media/RecentEmbyPlaybackCard.swift", ".continueWatchingArtwork"),
            ("Vesper/Features/History/HistoryView.swift", ".recentArtwork"),
        ):
            with self.subTest(card=relative_path):
                source = (ROOT / relative_path).read_text()
                card = source.split("MediaGridCard(", 1)[1].split("title: {", 1)[0]
                self.assertIn("showsStatusInfo: true", card)
                self.assertIn("showsStatusBackground: false", card)
                self.assertIn("statusInfo: {", card)
                self.assertIn(f"artworkTreatment: {artwork_treatment}", card)

    def test_existing_media_card_surfaces_use_the_shared_component(self):
        self.assertIn("struct MediaGridCard<", self.card)
        for relative_path in (
            "Vesper/Features/Media/MediaView.swift",
            "Vesper/Features/Media/LocalFilesView.swift",
            "Vesper/Features/Media/EmbyEpisodeCard.swift",
            "Vesper/Features/Media/RecentEmbyPlaybackCard.swift",
            "Vesper/Features/Media/EmbySeriesDetailView.swift",
            "Vesper/Features/History/HistoryView.swift",
        ):
            source = (ROOT / relative_path).read_text()
            self.assertIn("MediaGridCard(", source, relative_path)


if __name__ == "__main__":
    unittest.main()
