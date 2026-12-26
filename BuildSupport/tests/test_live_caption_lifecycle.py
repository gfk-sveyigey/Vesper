from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class LiveCaptionLifecycleTests(unittest.TestCase):
    def test_language_switch_invalidates_translation_inventory_until_refreshed(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        enable = session.split('func enable(locale: Locale)', 1)[1].split('func disable()', 1)[0]
        self.assertIn('translationLanguages = []', enable)
        self.assertIn('translationSources = [:]', enable)
        self.assertIn('translationInventoryReady = false', enable)
        self.assertLess(enable.index('translationSources = [:]'), enable.index('requestID = UUID()'))

    def test_revised_recognition_cannot_reuse_old_translation_for_same_range(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        results = session.split('let results = Task { @MainActor in', 1)[1].split('do {', 1)[0]
        self.assertLess(results.index('self.translatedCues.removeAll'), results.index('self.cues.append(contentsOf: update)'))
        self.assertIn('self.revision == token', results)

    def test_analyzer_input_uses_contiguous_timeline_and_tracks_media_mapping(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        recognize = session.split('private func recognize(locale:', 1)[1].split('/// Speech may request', 1)[0]
        self.assertIn('return AnalyzerInput(buffer: buffer)', recognize)
        self.assertNotIn('bufferStartTime:', recognize)
        self.assertIn('CaptionTimeAnchor(analyzerTime: convertedTimeline, mediaTime: sample.time)', recognize)
        self.assertIn('var receivedSample = false', recognize)
        self.assertIn('sample.discontinuity && receivedSample', recognize)

    def test_seek_hides_and_restarts_caption_task(self):
        player = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        overlay = player.split('private struct PlayerLiveCaptionOverlay', 1)[1]
        self.assertIn('&& !session.isSeeking', overlay)
        self.assertIn('.task(id: request)', overlay)
        self.assertIn('await session.liveCaptions.run(on: driver)', overlay)

    def test_translation_output_is_discarded_after_cancel_or_language_change(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        translation = session.split('let translation: Task<Void, Never>?', 1)[1].split('defer {', 1)[0]
        self.assertGreaterEqual(translation.count('self.revision == token'), 2)
        self.assertIn('self.translatedCues.append', translation)


if __name__ == '__main__':
    unittest.main()
