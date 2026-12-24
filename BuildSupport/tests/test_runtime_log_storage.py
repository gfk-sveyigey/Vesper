"""Guard cold-launch logging and exercise the production reverse file reader."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SOURCE = (ROOT / "Vesper/Infrastructure/Logging/AppLog.swift").read_text()


class RuntimeLogStorageTests(unittest.TestCase):
    def test_startup_appends_without_loading_history(self):
        store = SOURCE.split("final class RuntimeLogEntries:", 1)[1].split("struct RuntimeLogEntry:", 1)[0]
        self.assertIn("var entries: [RuntimeLogEntry] = []", store)
        self.assertNotIn("init()", store)
        append = store.split("private func flushPending()", 1)[1].split("private func scheduleMaintenance()", 1)[0]
        self.assertIn("writer.async", append)
        self.assertIn("try RuntimeLogFile.append(batch)", append)
        self.assertNotIn("readPage(", append)
        self.assertNotIn("prune(", append)
        view = (ROOT / "Vesper/Features/Settings/RuntimeLogsView.swift").read_text()
        self.assertIn(".onAppear { store.showHistory() }", view)
        self.assertIn("store.loadOlder()", view)
        self.assertIn("try RuntimeLogFile.export(retentionDays: days)", store)

    def test_reverse_pages_and_retention_copy(self):
        compiler = os.environ.get("SWIFTC") or shutil.which("swiftc")
        if not compiler:
            self.skipTest("Swift compiler unavailable")
        storage = SOURCE.split("struct RuntimeLogEntry:", 1)[1].split("/// Engine callbacks", 1)[0]
        checks = r"""
extension RuntimeLogFile {
    static func checkRetention(from input: URL, to output: URL) throws {
        let removed = try copyRetained(from: input, to: output, retentionDays: 1)
        precondition(removed)
    }
}

@main struct Checks {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("Vesper.log")
        var lines = (0..<250).map { "log \($0)" }
        lines[130] = String(repeating: "\u{5A18}", count: 25_000)
        try Data(lines.joined(separator: "\n").utf8).write(to: log)
        let expected = Array(lines.reversed())
        let first = try RuntimeLogFile.readPage(before: nil, at: log)
        precondition(first.entries.map(\.message) == Array(expected.prefix(100)))
        precondition(first.olderOffset != nil)

        // A newer append must not shift the byte cursor for older records.
        let handle = try FileHandle(forWritingTo: log)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data("\nnew log\n".utf8))
        try handle.close()
        let second = try RuntimeLogFile.readPage(before: first.olderOffset, at: log)
        precondition(second.entries.map(\.message) == Array(expected[100..<200]))
        precondition(second.olderOffset != nil)
        let third = try RuntimeLogFile.readPage(before: second.olderOffset, at: log)
        precondition(third.entries.map(\.message) == Array(expected.suffix(50)))
        precondition(third.olderOffset == nil)

        let old = "2000-01-01T00:00:00Z expired"
        let recent = "\(ISO8601DateFormatter().string(from: Date())) recent"
        let kept = "\(recent)\nuntimestamped line\n"
        try Data("\(old)\n\(kept)".utf8).write(to: log)
        let filtered = directory.appendingPathComponent("filtered.log")
        try RuntimeLogFile.checkRetention(from: log, to: filtered)
        let result = try String(contentsOf: filtered, encoding: .utf8)
        precondition(result == kept)
    }
}
"""
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "Checks.swift"
            binary = Path(directory) / "checks"
            source.write_text("import Foundation\nstruct RuntimeLogEntry:" + storage + checks)
            subprocess.run([compiler, "-swift-version", "6", "-parse-as-library", str(source),
                            "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
