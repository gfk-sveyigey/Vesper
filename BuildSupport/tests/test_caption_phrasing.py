"""Exercise the production caption splitter with synthetic word timings on macOS."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('swiftc'), 'Apple Swift SDK required')
class CaptionPhrasingTests(unittest.TestCase):
    def test_breaks_and_timing(self):
        source = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        splitter = source[source.index('private enum CaptionPhrasing'):source.index('/// Owns recognition independently')]
        checks = r'''
func lines(_ words: [String], step: Int = 300, pause: Int = 0) -> [String] {
    var input: [CaptionPhrasing.Part] = []
    for (i, word) in words.enumerated() {
        let start = Int64(i * step + (i > 0 ? pause : 0))
        input.append(.init(text: word, start: CMTime(value: start, timescale: 1000),
                           end: CMTime(value: start + Int64(step), timescale: 1000)))
    }
    let result = CaptionPhrasing.split(input)
    precondition(result.first?.start == input.first?.start && result.last?.end == input.last?.end)
    return result.map(\.text)
}
precondition(lines(["他说：“走吧。”", "我点点头。 "]) == ["他说：“走吧。”", "我点点头。"])
precondition(lines(["好，", "我们出发。"], pause: 550) == ["好，我们出发。"])
precondition(lines(["等一下", "我来了"], pause: 950) == ["等一下", "我来了"])
precondition(lines(["今天", "我们", "一起", "回家。"], step: 1200) == ["今天我们一起回家。"])
precondition(lines(["版本是", "3.", "14。", "继续。 "]) == ["版本是3.14。", "继续。"])
precondition(lines(["Dr.", " Smith", " arrived.", " Welcome!"]) == ["Dr. Smith arrived.", "Welcome!"])
let clause = "如果明天早上天气晴朗，"
let rest = "我们就一起坐最早的那班火车去海边看日出。"
precondition(lines((clause + rest).map { String($0) }, step: 100) == [clause, rest])
'''
        with tempfile.TemporaryDirectory() as tmp:
            file = Path(tmp) / 'main.swift'
            file.write_text('import Foundation\nimport NaturalLanguage\nimport CoreMedia\n' + splitter + checks)
            binary = Path(tmp) / 'check'
            subprocess.run(['swiftc', str(file), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
