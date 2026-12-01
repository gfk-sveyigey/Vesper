from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class StageFlowcaseCarouselRulesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.carousel = (ROOT / "Vesper/Features/Media/EmbyFeaturedCarousel.swift").read_text()
        cls.debug = (ROOT / "Vesper/Features/Settings/DebugSettingsView.swift").read_text()

    def test_stage_uses_size_class_black_gradient_and_theme_branches(self):
        self.assertIn("let topAlpha = isRegularSizeClass ? 0.475 : 0.30", self.carousel)
        self.assertIn("[0, 0.21, 0.34, 0.65, 1]", self.carousel)
        self.assertIn("[0, 0.49, 0.63, 1]", self.carousel)
        self.assertIn("[0, 0, 0.05, 0.15, 0.20]", self.carousel)
        self.assertIn("[0, 0, 0.14, 0.41, 0.55]", self.carousel)
        self.assertIn("[0, 0, 0.11, 0.20]", self.carousel)
        self.assertIn("[0, 0, 0.29, 0.55]", self.carousel)
        self.assertIn("UnitPoint(x: 0.65, y: 0.75)", self.carousel)
        self.assertIn("UnitPoint(x: 0, y: 1)", self.carousel)

    def test_flowcase_keeps_metadata_and_static_single_item_branches_distinct(self):
        flowcase = self.carousel.split("private var flowcaseGradients:", 1)[1].split("struct EmbyFeaturedPage", 1)[0]
        self.assertIn("if showsInformation", flowcase)
        self.assertIn("color.opacity(0.53)", flowcase)
        self.assertIn("else if isSingleCase", flowcase)
        self.assertIn("EmptyView()", flowcase)
        self.assertIn("EmbyCarouselPalette.sample(data, aspectRatio: ratio)", self.carousel)
        self.assertIn("Double(red) / divisor", self.carousel)
        self.assertIn("Apple\n    // uses theme metadata", self.carousel)
        self.assertNotIn("UIBlurEffect(style:", flowcase)

    def test_debug_switch_remains_explicit(self):
        self.assertIn("@AppStorage(EmbyCarouselStyle.storageKey)", self.debug)
        self.assertIn(".tag(EmbyCarouselStyle.stage)", self.debug)
        self.assertIn(".tag(EmbyCarouselStyle.flowcase)", self.debug)


if __name__ == "__main__":
    unittest.main()
