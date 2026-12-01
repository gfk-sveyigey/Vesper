from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2] / "Vesper/Features/Media/EmbyFeaturedCarousel.swift"
SOURCE = ROOT.read_text()


class CarouselSharedBottomBlurTests(unittest.TestCase):
    def test_carousel_draws_one_viewport_blur_above_sliding_pages(self):
        carousel = SOURCE.split("struct EmbyFeaturedCarousel:", 1)[1].split("private struct EmbyCarouselRevealLayout", 1)[0]
        self.assertIn("EmbyCarouselBottomBlur(size: geometry.size", carousel)
        self.assertIn("EmbyCarouselInformation(item: items[page]", carousel)
        self.assertLess(carousel.index("EmbyCarouselBottomBlur(size: geometry.size"),
                        carousel.index("EmbyCarouselInformation(item: items[page]"))
        self.assertIn(".clipped()\n                .contentShape(Rectangle())", carousel)

    def test_carousel_pages_disable_per_page_blur_but_detail_pages_keep_it(self):
        page = SOURCE.split("struct EmbyFeaturedPage:", 1)[1].split("private struct EmbyFeaturedPageControl", 1)[0]
        self.assertIn("usesSharedCarouselBlur: true", SOURCE)
        self.assertIn("if !usesEpisodeArtwork && !usesSharedCarouselBlur { bottomBlur }", page)
        self.assertIn("private var bottomBlur: some View {\n        EmbyCarouselBottomBlur(size: size", page)


if __name__ == "__main__":
    unittest.main()
