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
        self.assertIn('message = VesperLocalization.string("正在准备实时字幕…")', enable)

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
        self.assertIn('timeAnchors.count > 2_048', recognize)
        self.assertIn('if sample.discontinuity {', recognize)
        self.assertIn('discontinuity mapped mediaTime=', recognize)
        self.assertNotIn('tap-discontinuity', recognize)

    def test_seek_hides_and_restarts_caption_task(self):
        player = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        overlay = player.split('private struct PlayerLiveCaptionOverlay', 1)[1]
        self.assertIn('&& !session.isSeeking', overlay)
        self.assertIn('.task(id: request)', overlay)
        self.assertIn('await session.liveCaptions.run(on: driver)', overlay)

    def test_translation_switch_does_not_restart_recognition_and_shows_text_immediately(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        select = session.split('func selectTranslation(', 1)[1].split('private(set) var message', 1)[0]
        self.assertIn('translationRevision = UUID()', select)
        self.assertIn('startTranslationWorker(replaying: Array(cues.suffix(3)))', select)
        self.assertNotIn('suspend()', select)
        self.assertNotIn('requestID = UUID()', select)
        self.assertIn('?.text ?? cue.text', session)

    def test_translation_worker_discards_stale_results_and_keeps_only_recent_backlog(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        worker = session.split('private func startTranslationWorker(', 1)[1].split('@MainActor private final class CaptionInputState', 1)[0]
        self.assertIn('bufferingNewest(4)', worker)
        self.assertIn('self.translationRevision == workerToken', worker)
        self.assertIn('self.cues.contains(where:', worker)
        self.assertIn('self.translatedCues.append', worker)
        results = session.split('let results = Task { @MainActor in', 1)[1].split('do {', 1)[0]
        self.assertIn('if !update.isEmpty {', results)
        self.assertNotIn('if result.isFinal, !update.isEmpty', results)

    def test_audio_discontinuity_preserves_the_live_analyzer(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        recognize = session.split('private func recognize(locale:', 1)[1].split('/// Speech may request', 1)[0]
        self.assertIn('discontinuity mapped mediaTime=', recognize)
        self.assertNotIn('return nil', recognize.split('if sample.discontinuity {', 1)[1].split('guard sample.time', 1)[0])


if __name__ == '__main__':
    unittest.main()
