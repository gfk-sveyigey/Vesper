"""Run the production Foundation XML parser without an Apple SDK."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]

class DanmakuTests(unittest.TestCase):
    def test_parser(self):
        compiler = os.environ.get('SWIFTC') or shutil.which('swiftc')
        if not compiler:
            self.skipTest('Swift compiler unavailable')
        main = r'''
import Foundation
func parse(_ xml: String) throws -> [DanmakuComment] {
    try DanmakuXMLParser.parse(Data(xml.utf8))
}
let entries = try parse("""
<i><d p="2,1,25,16777215">hello &amp; world</d>
<d p="1,5,25,255">top</d><d p="1,4,25,1">bottom</d>
<d p="nan,1,25,0">bad</d><d p="-1,1,25,0">bad</d>
<d p="3,7,25,0">unsupported</d><d p="4,1,25,999999999">bad</d></i>
""")
assert(entries.count == 3)
assert(entries[0].text == "top" && entries[1].text == "bottom")
assert(entries[2].text == "hello & world" && entries[2].time == 2)
for xml in ["not xml", "<i></i>", "<i><d p='1,1,25,0'>broken"] {
    do { _ = try parse(xml); fatalError("Should reject invalid document") } catch {}
}
do {
    _ = try DanmakuXMLParser.parse(Data(repeating: 32, count: 16 * 1024 * 1024 + 1))
    fatalError("Should reject oversized data")
} catch DanmakuImportError.tooLarge {} catch { fatalError("Wrong error") }
let long = try parse("<i><d p='1,1,25,0'>" + String(repeating: "字", count: 1000) + "</d></i>")
assert(long[0].text.count == 500)
let many = "<i>" + String(repeating: "<d p='1,1,25,0'>a</d>", count: 50001) + "</i>"
do { _ = try parse(many); fatalError("Should reject too many comments") }
catch DanmakuImportError.tooLarge {} catch { fatalError("Wrong count error") }
'''
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / 'main.swift').write_text(main)
            subprocess.run([compiler, str(ROOT / 'Vesper/Infrastructure/Theme/VesperLocalization.swift'), str(ROOT / 'Vesper/Features/Player/DanmakuDocument.swift'),
                            str(folder / 'main.swift'), '-o', str(folder / 'test')], check=True,
                           capture_output=True, text=True)
            subprocess.run([str(folder / 'test')], check=True, capture_output=True, text=True)


class DanmakuAPITests(unittest.TestCase):
    def test_player_search_prefill_does_not_require_source_library_environment(self):
        source = (ROOT / 'Vesper/Features/Player/DanmakuAPISettingsView.swift').read_text()
        search = source.split('struct DanmakuAPISearchView:', 1)[1].split('private struct DanmakuAPIEpisodesView:', 1)[0]
        self.assertNotIn('@EnvironmentObject', search)
        self.assertIn('let seriesCatalog = MediaSourceServices.seriesCatalog', search)
        self.assertIn('keyword = fallback', search)
        self.assertIn('if keyword == fallback { keyword = query }', search)

    def test_auto_match_scope_and_opt_out(self):
        player = ROOT / 'Vesper/Features/Player'
        document = (player / 'DanmakuOverlay.swift').read_text().split('struct DanmakuOverlay:', 1)[0]
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        self.assertIn('danmaku.retire()', session)
        self.assertIn('danmaku.prepare(item: item, source: source, details: metadataTask)', session)
        self.assertIn('AppCacheStore.scope(for: source)', document)
        self.assertIn('let season = info.seasonNumber, season > 0', document)
        self.assertIn('defaults.set(false, forKey: itemKey)', document)
        self.assertIn('"danmaku.autoMatch"', document)
        self.assertIn('PlayerDanmaku.digest($0.address) == endpoint', document)
        self.assertNotIn('DanmakuAPI.search(', document)
        self.assertIn('!self.retired, self.comments.isEmpty', document)

    def test_api_urls_and_json(self):
        compiler = os.environ.get('SWIFTC') or shutil.which('swiftc')
        if not compiler:
            self.skipTest('Swift compiler unavailable')
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            (folder / 'main.swift').write_text((ROOT / 'Tests/Fixtures/DanmakuAPIChecks.swift').read_text())
            sources = ROOT / 'Vesper/Features/Player'
            subprocess.run([compiler, '-swift-version', '6', str(ROOT / 'Vesper/Infrastructure/Theme/VesperLocalization.swift'), str(sources / 'DanmakuDocument.swift'),
                            str(sources / 'DanmakuAPI.swift'), str(folder / 'main.swift'),
                            '-o', str(folder / 'test')], check=True, capture_output=True, text=True)
            subprocess.run([str(folder / 'test')], check=True, capture_output=True, text=True)
