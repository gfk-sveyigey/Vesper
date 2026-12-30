from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
PLAYBACK = ROOT / 'Vesper/Infrastructure/Playback'


class LocalSubtitleTests(unittest.TestCase):
    def test_picker_and_target(self):
        project = (ROOT / 'Vesper.xcodeproj/project.pbxproj').read_text()
        self.assertIn('Vesper/Infrastructure/Playback/LocalSubtitle.swift', project)
        declarations = plistlib.loads((ROOT / 'Info.plist').read_bytes())['UTImportedTypeDeclarations']
        extensions = {ext for row in declarations for ext in row['UTTypeTagSpecification']['public.filename-extension']}
        self.assertTrue({'ass', 'ssa', 'vtt', 'srt'} <= extensions)
        screen = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        self.assertEqual(screen.count('.fileImporter('), 1)
        self.assertIn('case .danmaku: return [.xml]', screen)
        self.assertIn('requestFileImport(.subtitle(itemID))', screen)
        self.assertIn('session.importLocalSubtitle(result.get(), for: itemID)', screen)

    def test_session_scoping_and_limits(self):
        session = (PLAYBACK / 'PlaybackSession.swift').read_text()
        resolver = (PLAYBACK / 'PlaybackResourceResolver.swift').read_text()
        self.assertIn('discoverLocalSubtitles: Bool = false', resolver)
        self.assertEqual(session.count('discoverLocalSubtitles: true'), 1)
        self.assertIn('source?.kind == .local, case .automatic = subtitleIntent', session)
        manual = session.split('func importLocalSubtitle(', 1)[1].split('var selectedImportedSubtitleKey', 1)[0]
        self.assertIn('currentItem?.id == itemID', manual)
        self.assertEqual(manual.count('generation == token, core.driver === driver'), 2)
        self.assertLess(manual.index('try await driver.installSubtitle'), manual.index('core.selectSubtitle(id)'))
        local = (PLAYBACK / 'LocalSubtitle.swift').read_text()
        self.assertIn('url.stopAccessingSecurityScopedResource()', local)
        self.assertIn('data.count + chunk.count <= byteLimit', local)
        self.assertIn('values.isSymbolicLink != true', local)
        self.assertNotIn('removeItem(', local)

    @unittest.skipUnless(shutil.which('swiftc'), 'Swift compiler required')
    def test_match_video_stem_and_language_suffix(self):
        source = (PLAYBACK / 'LocalSubtitle.swift').read_text()
        block = source[source.index('    private static let labels'):source.index('    @concurrent nonisolated static func discover')]
        checks = '''
for name in ["Show.S01E01", "show.s01e01.EN", "Show.S01E01.zh-Hans", "Show.S01E01.zh_TW.sdh", "Show.S01E01.简中"] {
    precondition(LocalSubtitle.matches(name, stem: "Show.S01E01"), name)
}
for name in ["Show.S01E010", "Show.S01E01.", "Show.S01E01.1080p", "Show.S01E01.en.bakfile", "Show.S01E02.zh"] {
    precondition(!LocalSubtitle.matches(name, stem: "Show.S01E01"), name)
}
'''
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'main.swift'
            path.write_text('import Foundation\nenum LocalSubtitle {\n' + block + '}\n' + checks)
            binary = Path(folder) / 'match'
            subprocess.run(['swiftc', str(path), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
