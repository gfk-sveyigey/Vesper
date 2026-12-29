from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SESSION = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()


class EpisodePreviewTests(unittest.TestCase):
    def test_cancel_suppresses_both_handoffs_and_preloading(self):
        cancel = SESSION.split('func cancelEpisodeAdvance(', 1)[1].split('func playPreviewedEpisode', 1)[0]
        self.assertIn('nextEpisodePreview?.item.id == id', cancel)
        self.assertIn('cancelledEpisodeAdvance = true', cancel)
        self.assertIn('cancelNextPreparation()', cancel)
        self.assertIn('!skippedCredits, sleepTimer != .endOfVideo, !cancelledEpisodeAdvance', SESSION)
        self.assertIn('guard !cancelledEpisodeAdvance else { return }', SESSION)
        advance = SESSION.split('private func advanceAfterPlaybackEnd()', 1)[1].split('private func endEpisodeHandoff', 1)[0]
        self.assertLess(advance.index('|| cancelledEpisodeAdvance'), advance.index('playNext('))

    def test_preview_uses_existing_queue_and_player_timeline(self):
        preview = SESSION.split('var nextEpisodePreview:', 1)[1].split('func cancelEpisodeAdvance', 1)[0]
        for guard in ('!isPictureInPictureActive', 'sleepTimer != .endOfVideo', 'source.kind == .emby',
                      'item.embyItemType == "Episode"', 'let item = automaticNextItem', 'Double(effectiveRate)'):
            self.assertIn(guard, preview)
        screen = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        region = screen.split('private func episodePreview(', 1)[1].split('private func transportControls', 1)[0]
        self.assertIn('PlayerTimelineRegion', region)
        self.assertIn('session.cancelEpisodeAdvance(to: preview.item.id)', region)
        self.assertNotIn('Task.sleep', region)

    @unittest.skipUnless(shutil.which('swiftc'), 'Swift compiler required')
    def test_countdown_respects_credits_speed_seek_and_sleep_timer(self):
        block = SESSION.split('struct EpisodePreview {', 1)[1].split('var nextEpisodePreview:', 1)[0]
        code = 'import Foundation\nstruct MediaItem {}\nstruct EpisodePreview {' + block + '''
precondition(EpisodePreview.countdown(position: 94.9, duration: 100, credits: nil, rate: 1) == nil)
precondition(EpisodePreview.countdown(position: 95, duration: 100, credits: nil, rate: 1) == 5)
precondition(EpisodePreview.countdown(position: 70, duration: 100, credits: 80, rate: 2) == 5)
precondition(EpisodePreview.countdown(position: 79.6, duration: 100, credits: 80, rate: 1) == 1)
precondition(EpisodePreview.countdown(position: 80, duration: 100, credits: 80, rate: 1) == nil)
precondition(EpisodePreview.countdown(position: 95, duration: 100, credits: 200, rate: 1) == 5)
precondition(EpisodePreview.countdown(position: 96, duration: 100, credits: nil, rate: 1, timerRemaining: 4) == nil)
precondition(EpisodePreview.countdown(position: 96, duration: 100, credits: nil, rate: 1, timerRemaining: 4.2) == 4)
precondition(EpisodePreview.countdown(position: 96, duration: 100, credits: nil, rate: 0) == nil)
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'main.swift'
            path.write_text(code)
            binary = Path(directory) / 'test'
            subprocess.run(['swiftc', str(path), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
