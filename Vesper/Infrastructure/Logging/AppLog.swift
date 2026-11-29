import Foundation
import Combine
import VesperAetherBridge
import VesperVLCBridge

/// Shared runtime storage and process-wide playback-engine log forwarding.
@MainActor
enum AppLog {
    static let runtimeEntries = RuntimeLogEntries()
    private static let engineBuffer = EngineLogBuffer()
    private static var engineLoggingInstalled = false

    static func installEngineLogging() {
        guard !engineLoggingInstalled else { return }
        engineLoggingInstalled = true
        let buffer = engineBuffer
        AetherDriver.setLogHandler { buffer.append($0) }
        VLCDriver.setLogHandler { buffer.append($0) }
    }
}

@MainActor
final class RuntimeLogEntries: ObservableObject {
    @Published private(set) var entries: [RuntimeLogEntry] = []
    @Published private(set) var storageError: String?
    @Published private(set) var isLoading = false
    private let writer = DispatchQueue(label: "com.aholic.vesper.log-writer", qos: .utility)
    private var retentionDays = max(0, UserDefaults.standard.object(forKey: "runtimeLogs.retentionDays") as? Int ?? 7)
    private var nextMaintenance = Date.distantPast
    private var maintenanceScheduled = false
    private var pending: [String] = []
    private var flushScheduled = false
    private var showsHistory = false
    private var generation = 0
    private var olderOffset: UInt64?

    func append(_ entry: String) {
        pending.append(entry)
        guard !flushScheduled else { return }
        flushScheduled = true
        // Never publish ObservableObject changes inside a UIKit layout/update callback.
        DispatchQueue.main.async { [weak self] in self?.flushPending() }
    }

    func showHistory() {
        showsHistory = true
        reloadHistory()
    }

    func hideHistory() {
        showsHistory = false
        invalidateHistory()
    }

    func loadOlder() {
        guard showsHistory, !isLoading, let olderOffset else { return }
        flushPending()
        readPage(before: olderOffset)
    }

    func setRetention(days: Int) {
        let days = max(0, days)
        guard days != retentionDays else { return }
        retentionDays = days
        UserDefaults.standard.set(days, forKey: "runtimeLogs.retentionDays")
        nextMaintenance = .distantPast
        if showsHistory { reloadHistory() }
    }

    func clear() {
        pending.removeAll()
        invalidateHistory()
        storageError = nil
        let ticket = generation
        writer.async { [weak self] in
            do {
                try RuntimeLogFile.clear()
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == ticket else { return }
                    self.storageError = "日志文件写入失败。"
                    if self.showsHistory { self.reloadHistory() }
                }
            }
        }
    }

    func prepareExportFile(completion: @escaping @MainActor @Sendable (Result<URL, Error>) -> Void) {
        flushPending()
        let days = retentionDays
        writer.async {
            let result = Result { try RuntimeLogFile.export(retentionDays: days) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func discardExportFile(_ url: URL) {
        writer.async { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    private func invalidateHistory() {
        generation &+= 1
        entries.removeAll()
        olderOffset = nil
        isLoading = false
    }

    private func reloadHistory() {
        flushPending()
        invalidateHistory()
        readPage(before: nil, pruneDays: claimMaintenance())
    }

    private func readPage(before offset: UInt64?, pruneDays: Int? = nil) {
        isLoading = true
        let ticket = generation
        writer.async { [weak self] in
            let result = Result {
                if let pruneDays { try RuntimeLogFile.prune(retentionDays: pruneDays) }
                return try RuntimeLogFile.readPage(before: offset)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == ticket else { return }
                self.isLoading = false
                switch result {
                case .success(let page):
                    self.entries.append(contentsOf: page.entries)
                    self.olderOffset = page.olderOffset
                case .failure:
                    self.storageError = "日志文件读取失败。"
                    if pruneDays != nil { self.nextMaintenance = .distantPast }
                }
            }
        }
    }

    private func flushPending() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        let ticket = generation
        let publish = showsHistory
        writer.async { [weak self] in
            do {
                try RuntimeLogFile.append(batch)
                guard publish else { return }
                let newEntries = batch.reversed().map { RuntimeLogEntry(message: $0) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == ticket else { return }
                    self.entries.insert(contentsOf: newEntries, at: 0)
                }
            } catch {
                DispatchQueue.main.async { [weak self] in self?.storageError = "日志文件写入失败。" }
            }
        }
        scheduleMaintenance()
    }

    // Let the first screen appear before scanning the file for expired records.
    private func scheduleMaintenance() {
        guard retentionDays > 0, Date() >= nextMaintenance, !maintenanceScheduled else { return }
        maintenanceScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(15)) { [weak self] in
            guard let self else { return }
            self.maintenanceScheduled = false
            if self.showsHistory {
                if self.retentionDays > 0, Date() >= self.nextMaintenance { self.reloadHistory() }
            } else if let days = self.claimMaintenance() {
                self.writer.async { [weak self] in
                    do {
                        try RuntimeLogFile.prune(retentionDays: days)
                    } catch {
                        DispatchQueue.main.async { [weak self] in
                            self?.nextMaintenance = .distantPast
                            self?.storageError = "日志文件写入失败。"
                        }
                    }
                }
            }
        }
    }

    private func claimMaintenance() -> Int? {
        guard retentionDays > 0, Date() >= nextMaintenance else { return nil }
        nextMaintenance = Date().addingTimeInterval(86_400)
        return retentionDays
    }
}

struct RuntimeLogEntry: Identifiable, Sendable {
    let id = UUID()
    let message: String
}

private enum RuntimeLogFile {
    struct Page: Sendable {
        let entries: [RuntimeLogEntry]
        let olderOffset: UInt64?
    }

    private static let chunkSize = 32 * 1024
    private static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true).appendingPathComponent("Vesper.log")
    }

    static func append(_ batch: [String]) throws {
        let url = fileURL
        let data = Data((batch.joined(separator: "\n") + "\n").utf8)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: data)
        } else {
            try data.write(to: url, options: .atomic)
        }
    }

    static func clear() throws {
        let url = fileURL
        if FileManager.default.fileExists(atPath: url.path) {
            try Data().write(to: url, options: .atomic)
        }
    }

    static func readPage(before offset: UInt64?, limit: Int = 100, at url: URL? = nil) throws -> Page {
        let url = url ?? fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return Page(entries: [], olderOffset: nil)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var position = try file.seekToEnd()
        if let offset { position = min(position, offset) }
        var entries: [RuntimeLogEntry] = []
        var suffix = Data()

        // The cursor excludes the newline that ended the preceding page.
        while position > 0 {
            let count = Int(min(position, UInt64(chunkSize)))
            position -= UInt64(count)
            try file.seek(toOffset: position)
            guard let chunk = try file.read(upToCount: count), !chunk.isEmpty else { break }
            var end = chunk.endIndex
            for index in chunk.indices.reversed() where chunk[index] == 0x0A {
                var line = Data(chunk[(index + 1)..<end])
                line.append(suffix)
                suffix = Data()
                end = index
                if !line.isEmpty {
                    entries.append(RuntimeLogEntry(message: String(decoding: line, as: UTF8.self)))
                    if entries.count == limit {
                        let cursor = position + UInt64(index)
                        return Page(entries: entries, olderOffset: cursor == 0 ? nil : cursor)
                    }
                }
            }
            var prefix = Data(chunk[..<end])
            prefix.append(suffix)
            suffix = prefix
        }
        if !suffix.isEmpty {
            entries.append(RuntimeLogEntry(message: String(decoding: suffix, as: UTF8.self)))
        }
        return Page(entries: entries, olderOffset: nil)
    }

    static func prune(retentionDays: Int, at url: URL? = nil) throws {
        let url = url ?? fileURL
        let files = FileManager.default
        guard retentionDays > 0, files.fileExists(atPath: url.path) else { return }
        let replacement = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: replacement) }
        if try copyRetained(from: url, to: replacement, retentionDays: retentionDays) {
            _ = try files.replaceItemAt(url, withItemAt: replacement)
        }
    }

    static func export(retentionDays: Int) throws -> URL {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let snapshot = folder.appendingPathComponent("Vesper.log")
        do {
            if files.fileExists(atPath: fileURL.path) {
                if retentionDays > 0 {
                    _ = try copyRetained(from: fileURL, to: snapshot, retentionDays: retentionDays)
                } else {
                    try files.copyItem(at: fileURL, to: snapshot)
                }
            } else {
                try Data().write(to: snapshot)
            }
            return snapshot
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }

    private static func copyRetained(from source: URL, to target: URL, retentionDays: Int) throws -> Bool {
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400)
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        var removed = false
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try Data().write(to: target)
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }

        func keep(_ line: Data.SubSequence) -> Bool {
            guard let space = line.firstIndex(of: 0x20) else { return true }
            let stamp = String(decoding: line[..<space], as: UTF8.self)
            return (fractional.date(from: stamp) ?? whole.date(from: stamp)).map { $0 >= cutoff } ?? true
        }

        var partial = Data()
        while let chunk = try input.read(upToCount: chunkSize), !chunk.isEmpty {
            partial.append(chunk)
            var retained = Data()
            var start = partial.startIndex
            for newline in partial.indices where partial[newline] == 0x0A {
                if keep(partial[start..<newline]) {
                    retained.append(contentsOf: partial[start...newline])
                } else {
                    removed = true
                }
                start = newline + 1
            }
            partial = Data(partial[start...])
            try output.write(contentsOf: retained)
        }
        if keep(partial) {
            try output.write(contentsOf: partial)
        } else {
            removed = true
        }
        return removed
    }
}

/// Engine callbacks may run on decoder/network threads. Bound the pending batch
/// and publish at most four batches a second instead of dispatching per log line.
private final class EngineLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.aholic.vesper.engine-logs", qos: .utility)
    private var pending: [(Date, String)] = []
    private var scheduled = false
    private var dropped = 0

    func append(_ message: String) {
        lock.lock()
        if pending.count < 1_000 {
            pending.append((Date(), String(message.prefix(8_192))))
        } else {
            dropped += 1
        }
        let needsFlush = !scheduled
        scheduled = true
        lock.unlock()
        if needsFlush {
            queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [self] in flush() }
        }
    }

    private func flush() {
        lock.lock()
        let batch = pending
        let skipped = dropped
        pending.removeAll(keepingCapacity: true)
        dropped = 0
        scheduled = false
        lock.unlock()

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var lines = batch.map { date, message in
            "\(formatter.string(from: date)) \(Self.redacted(message))"
        }
        if skipped > 0 {
            lines.append("\(formatter.string(from: Date())) [EngineLogs] Suppressed \(skipped) excess log entries")
        }
        let entries = lines
        Task { @MainActor in
            for line in entries { AppLog.runtimeEntries.append(line) }
        }
    }

    // Upstream VLC logs can contain complete request URLs or HTTP headers.
    // Redact all query values, not just Emby's known token parameter names.
    static func redacted(_ message: String) -> String {
        var text = message
        let rules: [(String, String)] = [
            (#"(?i)(https?://)[^/\s@]+@"#, "$1[redacted]@"),
            (#"([?&][^=&\s\"'<>]+?=)[^&\s\"'<>]*"#, "$1[redacted]"),
            (#"(?im)(\b(?:authorization|proxy-authorization|cookie|set-cookie)[\"']?\s*[:=]\s*)[^\r\n]*"#, "$1[redacted]"),
            (#"(?i)(\b(?:api[_-]?key|x-emby-token|x-mediabrowser-token|access[_-]?token|refresh[_-]?token|token|password|passwd|pw)[\"']?\s*[:=]\s*)[\"']?[^&\s\"'<>;,}]+"#, "$1[redacted]")
        ]
        for (pattern, replacement) in rules {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return text.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
