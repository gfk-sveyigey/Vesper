from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2] / "Vesper/Features"


class CarouselArtworkStyleTests(unittest.TestCase):
    def test_poster_palette_uses_the_displayed_artwork(self):
        source = (ROOT / "Media/EmbyFeaturedCarousel.swift").read_text()
        thumbnail = (ROOT / "Media/MediaThumbnail.swift").read_text()
        self.assertIn("images?.poster ?? fallbackPoster", source)
        self.assertIn("onArtworkDataLoaded?(image == nil ? nil : data)", thumbnail)
        self.assertIn("kCGImageSourceCreateThumbnailWithTransform: true", source)
        self.assertIn("Task.detached(priority: .utility)", source)
        self.assertIn("sampledPalette?.isDark", source)
        self.assertIn("let color = palette?.tint ?? .black", source)

    def test_debug_presets_do_not_replace_detail_blur(self):
        source = (ROOT / "Media/EmbyFeaturedCarousel.swift").read_text()
        settings = (ROOT / "Settings/DebugSettingsView.swift").read_text()
        self.assertIn("static let defaultStyle = Self.flowcase", source)
        self.assertIn("if style == .stage { stageGradients } else { flowcaseGradients }", source)
        stage = source.split("private var stageGradients:", 1)[1].split("private var flowcaseGradients:", 1)[0]
        self.assertNotIn(".regularMaterial", stage)
        self.assertIn("if carouselStyle == nil && !usesEpisodeArtwork { bottomBlur }", source)
        self.assertIn("@AppStorage(EmbyCarouselStyle.storageKey)", source)
        self.assertIn("@AppStorage(EmbyCarouselStyle.storageKey)", settings)
        for mode in ("stage", "flowcase"):
            self.assertIn(f".tag(EmbyCarouselStyle.{mode})", settings)
