import Foundation
import CryptoKit

enum AppCacheCategory: String, CaseIterable, Hashable, Sendable {
    case library, images, videos, subtitles, danmaku, shareInbox, other
}

struct SubtitleAttachment: Codable, Sendable {
    let key: String
    let name: String
    let language: String?
    let format: String
    let created: Date

    var online: Bool { !key.hasPrefix("local:") }
    static let lifetime: TimeInterval = 7 * 24 * 60 * 60

    func expired(at now: Date) -> Bool {
        online && now.timeIntervalSince(created) >= Self.lifetime
    }
}

actor AppCacheStore {
    static let shared = AppCacheStore()
    private let directory: URL
    private let legacyDirectory: URL?
    private var migrated = false
    private var imageGeneration = UUID()
    private(set) var libraryGeneration = UUID()
    private var writes: [AppCacheCategory: Int] = [:]

    init(directory: URL = URL.cachesDirectory.appending(path: "VesperCache-v1", directoryHint: .isDirectory),
         legacyDirectory: URL? = URL.cachesDirectory.appending(path: "EmbyMedia-v1", directoryHint: .isDirectory)) {
        self.directory = directory; self.legacyDirectory = legacyDirectory
    }

    nonisolated static func scope(for source: MediaSource) -> String {
        MediaSourceCacheIdentity.scope(for: source)
    }

    nonisolated static func embyArtworkKey(for item: MediaItem, source: MediaSource) -> String {
        MediaSourceCacheIdentity.artworkKey(for: item, source: source)
    }

    func items(scope: String, key: String) -> [MediaItem]? {
        migrateIfNeeded()
        return read("items|\(scope)|\(key)", category: .library)
            .flatMap { try? JSONDecoder().decode([MediaItem].self, from: $0) }
    }

    func save(_ items: [MediaItem], scope: String, key: String, generation: UUID, context: EmbyOperationContext? = nil) {
        guard generation == libraryGeneration, items.allSatisfy({ $0.resource == nil }),
              let data = try? JSONEncoder().encode(items) else { return }
        migrateIfNeeded()
        if let context { try? context.withCurrentCommit { write(data, key: "items|\(scope)|\(key)", category: .library) } }
        else { write(data, key: "items|\(scope)|\(key)", category: .library) }
    }

    func image(key: String) -> (Data?, UUID) {
        migrateIfNeeded()
        return (read("image|\(key)", category: .images), imageGeneration)
    }

    func saveImage(_ data: Data, key: String, generation: UUID, context: EmbyOperationContext? = nil) {
        guard generation == imageGeneration else { return }
        if let context { try? context.withCurrentCommit { write(data, key: "image|\(key)", category: .images) } }
        else { write(data, key: "image|\(key)", category: .images) }
    }

    func imageMetadata(key: String) -> (Data?, UUID) {
        migrateIfNeeded()
        return (read("image-metadata|\(key)", category: .images), imageGeneration)
    }

    func saveImageMetadata(_ data: Data, key: String, generation: UUID, context: EmbyOperationContext? = nil) {
        guard generation == imageGeneration else { return }
        if let context { try? context.withCurrentCommit { write(data, key: "image-metadata|\(key)", category: .images) } }
        else { write(data, key: "image-metadata|\(key)", category: .images) }
    }

    private struct SavedSubtitle: Codable, Sendable {
        let attachment: SubtitleAttachment
        let data: Data
    }

    private func subtitleURL(_ key: String, online: Bool) -> URL {
        file(key, category: .subtitles).appendingPathExtension(online ? "online" : "local")
    }

    func pruneSubtitles(now: Date = Date()) {
        for entry in files(in: folder(.subtitles)) where entry.url.pathExtension == "online"
            && now.timeIntervalSince(entry.date) >= SubtitleAttachment.lifetime {
            try? FileManager.default.removeItem(at: entry.url)
        }
        trim(.subtitles, limit: 32 * 1024 * 1024)
    }

    func subtitle(for key: String) -> (SubtitleAttachment, Data)? {
        for online in [false, true] {
            let url = subtitleURL(key, online: online)
            guard let bytes = try? Data(contentsOf: url) else { continue }
            guard let saved = try? PropertyListDecoder().decode(SavedSubtitle.self, from: bytes),
                  saved.attachment.online == online, !saved.attachment.expired(at: Date()),
                  !saved.data.isEmpty, saved.data.count <= 5 * 1024 * 1024 else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            return (saved.attachment, saved.data)
        }
        return nil
    }

    func rememberSubtitle(_ attachment: SubtitleAttachment?, for key: String, data: Data?, temporaryURL: URL?, context: EmbyOperationContext? = nil) {
        func commit() {
            let manager = FileManager.default
            guard let attachment, !attachment.expired(at: Date()),
                  let contents = data ?? temporaryURL.flatMap({ try? Data(contentsOf: $0) }),
                  !contents.isEmpty, contents.count <= 5 * 1024 * 1024 else {
                for online in [false, true] { try? manager.removeItem(at: subtitleURL(key, online: online)) }
                return
            }
            let url = subtitleURL(key, online: attachment.online)
            try? manager.removeItem(at: subtitleURL(key, online: !attachment.online))
            do {
                let bytes = try PropertyListEncoder().encode(SavedSubtitle(attachment: attachment, data: contents))
                try manager.createDirectory(at: folder(.subtitles), withIntermediateDirectories: true)
                try bytes.write(to: url, options: [.atomic, .completeFileProtection])
                // Reselecting an already loaded track must not extend its download lifetime.
                try manager.setAttributes([.modificationDate: attachment.created], ofItemAtPath: url.path)
                pruneSubtitles()
            } catch {
                try? manager.removeItem(at: url)
            }
        }
        if let context { try? context.withCurrentCommit(commit) } else { commit() }
    }

    func sizes() -> [AppCacheCategory: Int64] {
        migrateIfNeeded()
        var sizes = Dictionary(uniqueKeysWithValues: AppCacheCategory.allCases.filter { $0 != .shareInbox }.map { category in
            (category, files(in: folder(category)).reduce(0) { $0 + $1.bytes })
        })
        if let root = SharedVideoInbox.root {
            sizes[.shareInbox] = SharedVideoInbox.temporaryDirectories(in: root).reduce(0) { total, directory in
                total + files(in: directory).reduce(0) { $0 + $1.bytes }
            }
        }
        return sizes
    }

    func clear(_ categories: Set<AppCacheCategory>) -> Set<AppCacheCategory> {
        migrateIfNeeded()
        if categories.contains(.images) { imageGeneration = UUID() }
        if categories.contains(.library) { libraryGeneration = UUID() }
        var failures = Set<AppCacheCategory>()
        for category in categories {
            if category == .shareInbox {
                if let root = SharedVideoInbox.root, !SharedVideoInbox.clearTemporaryBatches(in: root) {
                    failures.insert(category)
                }
                continue
            }
            do {
                try FileManager.default.removeItem(at: folder(category))
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                continue
            } catch {
                failures.insert(category)
            }
        }
        return failures
    }

    private func folder(_ category: AppCacheCategory) -> URL {
        directory.appending(path: category.rawValue, directoryHint: .isDirectory)
    }

    private func file(_ key: String, category: AppCacheCategory) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder(category).appending(path: digest)
    }

    private func read(_ key: String, category: AppCacheCategory) -> Data? {
        try? Data(contentsOf: file(key, category: category))
    }

    private func write(_ data: Data, key: String, category: AppCacheCategory) {
        guard data.count <= 8 * 1024 * 1024 else { return }
        try? FileManager.default.createDirectory(at: folder(category), withIntermediateDirectories: true)
        try? data.write(to: file(key, category: category), options: .atomic)
        writes[category, default: 0] += 1
        if writes[category] == 1 || writes[category, default: 0].isMultiple(of: 32) {
            trim(category, limit: (category == .images ? 128 : 32) * 1024 * 1024)
        }
    }

    private func files(in folder: URL) -> [(url: URL, bytes: Int64, date: Date)] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return [] }
        var entries: [(URL, Int64, Date)] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            entries.append((url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast))
        }
        return entries
    }

    private func trim(_ category: AppCacheCategory, limit: Int64) {
        let entries = files(in: folder(category))
        var bytes = entries.reduce(0) { $0 + $1.bytes }
        for entry in entries.sorted(by: { $0.date < $1.date }) where bytes > limit {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { bytes -= entry.bytes }
        }
    }

    private func migrateIfNeeded() {
        guard !migrated else { return }
        migrated = true
        guard let legacy = legacyDirectory else { return }
        let manager = FileManager.default
        for entry in files(in: legacy) {
            guard let handle = try? FileHandle(forReadingFrom: entry.url) else { continue }
            let firstByte = try? handle.read(upToCount: 1)
            try? handle.close()
            let category: AppCacheCategory = firstByte?.first == 91 ? .library : .images
            let folder = folder(category)
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                let target = folder.appending(path: entry.url.lastPathComponent)
                if manager.fileExists(atPath: target.path) {
                    try manager.removeItem(at: entry.url)
                } else {
                    try manager.moveItem(at: entry.url, to: target)
                }
            } catch {
                // The old entry can be migrated on the next launch.
            }
        }
        if (try? manager.contentsOfDirectory(atPath: legacy.path).isEmpty) == true {
            try? manager.removeItem(at: legacy)
        }
    }
}
