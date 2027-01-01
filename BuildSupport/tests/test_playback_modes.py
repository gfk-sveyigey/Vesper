"""Queue ordering, playback mode selection and handoff contracts."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SESSION = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()


class PlaybackModeTests(unittest.TestCase):
    def test_source_and_external_queues_use_the_same_default(self):
        self.assertIn('startQueue(queue, current: item)', SESSION)
        self.assertIn('startQueue([], current: item)', SESSION)
        self.assertIn('source?.id.uuidString ?? "external"', SESSION)
        self.assertIn('string(forKey: playbackModeKey) ?? "") ?? .sequential', SESSION)
        self.assertIn('$0.id.sourceID == current.id.sourceID && $0.id.recordNamespace == current.id.recordNamespace', SESSION)
        self.assertIn('&& !$0.isContainer && seen.insert($0.id).inserted', SESSION)
        mode = SESSION.split('func setPlaybackMode(', 1)[1].split('private var nextQueueItem', 1)[0]
        self.assertIn('cancelNextPreparation()', mode)
        self.assertIn('mode.orderedQueue(originalQueue, startingAt: currentItem.id)', mode)
        self.assertIn('updateNowPlaying(force: true)', mode)
        self.assertNotIn('load(', mode)

    def test_photo_loop_transfers_the_temporary_file_before_teardown(self):
        load = SESSION.split('private func load(_ item:', 1)[1].split('func startSleepTimer', 1)[0]
        self.assertIn('automaticAdvance && carriesSelection && source?.kind == .photos', load)
        self.assertLess(load.index('if repeatedPhoto != nil { resource = nil }'), load.index('tearDownPlayer('))
        self.assertLess(load.index('resolved = repeatedPhoto'), load.index('PlaybackResourceResolver().resolve('))
        self.assertIn('if !Task.isCancelled, self.source?.isAccessCurrent != false, self.generation == token { self.cancelNextPreparation() }', SESSION)

    def test_end_preview_and_preload_share_the_target(self):
        advance = SESSION.split('private func advanceAfterPlaybackEnd()', 1)[1].split('private func endEpisodeHandoff', 1)[0]
        self.assertNotIn('source.kind == .emby', advance)
        self.assertLess(advance.index('sleepTimer == .endOfVideo'), advance.index('playbackMode.repeatsCurrent'))
        self.assertLess(advance.index('!awaitingSourceAuthentication'), advance.index('playbackMode.repeatsCurrent'))
        self.assertIn('position: 0, rate: playbackRate', advance)
        for entry in ('var nextEpisodePreview:', 'func applySkipMarkers()', 'func prepareNextEpisodeIfNeeded()',
                      'func advanceAfterPlaybackEnd()'):
            block = SESSION.split(entry, 1)[1].split('\n    }', 1)[0]
            self.assertIn('automaticNextItem', block, entry)

    @unittest.skipUnless(shutil.which('swiftc'), 'Swift compiler required')
    def test_real_queue_policy(self):
        models = (ROOT / 'Vesper/Infrastructure/Playback/Models/PlaybackModels.swift').read_text()
        code = models.split('struct PlaybackTrack:', 1)[0] + '''
typealias MediaID = Int
struct MediaItem { let id: Int }
let items = (0..<20).map { MediaItem(id: $0) }
for mode in PlaybackMode.allCases {
    let ordered = mode.orderedQueue(items, startingAt: 9).map { $0.id }
    precondition(ordered.sorted() == Array(0..<20))
    if mode == .shuffle { precondition(ordered.first == 9) }
    else { precondition(ordered == Array(0..<20)) }
    precondition(mode.adjacentIndex(to: 0, count: 0, forward: true) == nil)
    precondition(mode.adjacentIndex(to: 0, count: 1, forward: true) == nil)
    precondition(mode.adjacentIndex(to: 0, count: 3, forward: true) == 1)
    precondition(mode.adjacentIndex(to: 1, count: 3, forward: false) == 0)
    precondition(mode.adjacentIndex(to: 2, count: 3, forward: true) == (mode == .repeatAll ? 0 : nil))
    precondition(mode.adjacentIndex(to: 0, count: 3, forward: false) == (mode == .repeatAll ? 2 : nil))
    precondition(mode.advancesToAnotherItem == [PlaybackMode.sequential, .shuffle, .repeatAll].contains(mode))
    precondition(mode.repeatsCurrent(queueCount: 1) == [PlaybackMode.repeatOne, .repeatAll].contains(mode))
    precondition(mode.repeatsCurrent(queueCount: 3) == (mode == .repeatOne))
}
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'main.swift'
            path.write_text(code)
            binary = Path(directory) / 'checks'
            subprocess.run(['swiftc', str(path), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
