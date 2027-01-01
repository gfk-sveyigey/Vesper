from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
INFRA = ROOT / 'Vesper/Infrastructure'
CACHE = (INFRA / 'Sources/Caching/AppCacheStore.swift').read_text()


class SubtitleMemoryTests(unittest.TestCase):
    def test_selection_and_restore(self):
        session = (INFRA / 'Playback/PlaybackSession.swift').read_text()
        self.assertIn('AppCacheStore.scope(for: source))|\\(id.localID)', session)
        self.assertIn('if explicitSubtitleSelection { rememberSubtitle(nil) }', session)
        self.assertIn('rememberSubtitle(id, data: file.data)', session)
        self.assertIn('rememberSubtitle(id, data: data)', session)
        self.assertIn('core.selectSubtitle(key)\n        rememberSubtitle(key)', session)
        restore = session.split('private func restoreSubtitleIfNeeded()', 1)[1].split('func importLocalSubtitle', 1)[0]
        self.assertIn('created: file.created', restore)
        self.assertIn('await pending?.value', restore)
        self.assertIn('self.core.driver === driver', restore)
        self.assertNotIn('OnlineSubtitle', restore)
        self.assertIn('await AppCacheStore.shared.pruneSubtitles()', (ROOT / 'Vesper/App/VesperApp.swift').read_text())
        self.assertIn('trim(.subtitles, limit: 32 * 1024 * 1024)', CACHE)

    @unittest.skipUnless(shutil.which('swiftc'), 'Swift compiler required')
    def test_cache_lifetime_and_replacement(self):
        # Run the real cache methods in an isolated directory without the app dependencies.
        model = CACHE[CACHE.index('struct SubtitleAttachment'):CACHE.index('actor AppCacheStore')]
        methods = CACHE[CACHE.index('    private struct SavedSubtitle'):CACHE.index('    func sizes()')]
        helpers = CACHE[CACHE.index('    private func files('):CACHE.index('    private func migrateIfNeeded')]
        source = 'import Foundation\n' + model + '''
struct Fixture {
    let directory: URL
    enum Category { case subtitles }
    func folder(_ category: Category) -> URL { directory }
    func file(_ key: String, category: Category) -> URL { directory.appendingPathComponent(key) }
''' + methods + helpers + '''
}
let cache = Fixture(directory: URL(fileURLWithPath: CommandLine.arguments[1]))
let now = Date()
let online = SubtitleAttachment(key: "online:x", name: "en", language: "en", format: "srt", created: now)
let local = SubtitleAttachment(key: "local:x", name: "en", language: nil, format: "srt", created: now)
let bytes = Data([1,2,3])
precondition(!online.expired(at: now.addingTimeInterval(604799)))
precondition(online.expired(at: now.addingTimeInterval(604800)))
precondition(!local.expired(at: now.addingTimeInterval(604800)))
for key in ["a", "b"] { cache.rememberSubtitle(online, for: key, data: bytes, temporaryURL: nil) }
precondition(cache.subtitle(for: "a")?.1 == bytes)
cache.rememberSubtitle(local, for: "a", data: bytes, temporaryURL: nil)
cache.pruneSubtitles(now: now.addingTimeInterval(604801))
precondition(cache.subtitle(for: "b") == nil)
precondition(cache.subtitle(for: "a")?.0.key == local.key)
cache.rememberSubtitle(nil, for: "a", data: nil, temporaryURL: nil)
precondition(cache.subtitle(for: "a") == nil)
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'main.swift'
            path.write_text(source)
            executable = Path(directory) / 'test'
            identity_units = [str(INFRA / name) for name in [
                'Theme/VesperLocalization.swift', 'Sources/EmbyAPIClient.swift',
                'Sources/Models/MediaModels.swift', 'Sources/SourceIdentity.swift',
            ]]
            subprocess.run(['swiftc', *identity_units, str(path), '-o', str(executable)], check=True)
            subprocess.run([str(executable), str(Path(directory) / 'cache')], check=True)
