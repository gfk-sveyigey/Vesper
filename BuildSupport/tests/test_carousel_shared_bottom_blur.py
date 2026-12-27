from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2] / "Vesper/Features/Media/EmbyFeaturedCarousel.swift"
SOURCE = ROOT.read_text()


class CarouselSharedBottomBlurTests(unittest.TestCase):
    def test_carousel_keeps_mirrored_edges_inside_parallax_clip(self):
        self.assertIn('let edgeWidth = size.width * mirroredEdgeFraction', SOURCE)
        self.assertRegex(SOURCE, r'\.padding\(\.horizontal, edgeWidth\)\s*'
                                 r'\.posterParallax\(offset: posterParallaxOffset\)\s*'
                                 r'\.padding\(\.horizontal, -edgeWidth\)')

    def test_carousel_push_stays_stationary_even_without_snapshot(self):
        media = ROOT.with_name('MediaView.swift').read_text()
        self.assertRegex(media, r'openDetail: openCarouselDetail\)\s*\.background \{\s*CarouselDetailCrossfade.Anchor')
        push = media.split('private func showCarouselDestination(', 1)[1].split('private func mediaSourceMenu', 1)[0]
        self.assertEqual(push.count('path.append(route)'), 1)
        self.assertIn('carouselCrossfade.coverMediaPage()', push)
        self.assertRegex(push, r'transaction.disablesAnimations = true\s*withTransaction\(transaction\) \{\s*path.append\(route\)')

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

    def test_carousel_and_detail_poster_overlays_always_use_dark_appearance(self):
        blur = SOURCE.split("private struct EmbyCarouselBottomBlur:", 1)[1].split(
            "private struct EmbyCarouselInformation", 1
        )[0]
        information = SOURCE.split("private struct EmbyCarouselInformation:", 1)[1].split(
            "struct EmbyFeaturedPage:", 1
        )[0]
        page = SOURCE.split("struct EmbyFeaturedPage:", 1)[1].split(
            "private struct EmbyFeaturedPageControl", 1
        )[0]
        episode_surface = (ROOT.parent / "EmbyEpisodeCard.swift").read_text().split(
            "struct EmbyEpisodeArtworkSurface:", 1
        )[1].split("struct EmbyEpisodeCard:", 1)[0]
        self.assertIn(".environment(\\.colorScheme, .dark)", blur)
        self.assertIn("let tint = Color.black", blur)
        self.assertIn(".foregroundStyle(.white)", information)
        self.assertIn(".foregroundStyle(.white)", page)
        self.assertIn("Color.black.opacity(0.35)", episode_surface)
        self.assertNotIn("colorScheme ==", information + page + episode_surface)

    def test_carousel_image_uses_scroll_parallax_without_moving_shared_overlays(self):
        carousel = SOURCE.split("struct EmbyFeaturedCarousel:", 1)[1].split(
            "private struct EmbyCarouselRevealLayout", 1
        )[0]
        page = SOURCE.split("struct EmbyFeaturedPage:", 1)[1].split(
            "private extension View", 1
        )[0]
        self.assertIn("posterScrollOffset: geometry.frame(in: .scrollView(axis: .vertical)).minY", carousel)
        self.assertIn(".posterParallax(offset: posterParallaxOffset)", page)
        self.assertIn("private var posterParallaxOffset", page)
        self.assertIn("min(max(-posterScrollOffset * 0.2, 0), size.height * 0.08)", page)
        self.assertIn("EmbyCarouselBottomBlur(size: geometry.size", carousel)
        self.assertIn("EmbyCarouselInformation(item: items[page]", carousel)

    def test_poster_parallax_only_changes_position_and_keeps_artwork_clipped(self):
        parallax = SOURCE.split("private extension View", 1)[1].split("private struct EmbyFeaturedPageControl", 1)[0]
        self.assertIn("func posterParallax(offset: CGFloat)", parallax)
        self.assertIn("offset(y: offset)", parallax)
        self.assertNotIn("scaleEffect", parallax)
        self.assertIn(".clipped()", parallax)


if __name__ == "__main__":
    unittest.main()
