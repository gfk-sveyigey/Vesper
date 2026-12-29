import Foundation
import CryptoKit

/// Only a local library grants directory access. A picked video grants access to that file alone.
enum LocalSubtitle {
    static let formats = ["srt", "ass", "ssa", "vtt"]
    static let byteLimit = 4 * 1024 * 1024 // Aether's default external preparation policy.
    enum Failure: Error { case unsupported, tooLarge, unreadable }

    struct Imported: Sendable {
        let data: Data
        let name: String
        let format: String
        let key: String
    }

    @concurrent nonisolated static func read(_ url: URL) async throws -> Imported {
        let ext = url.pathExtension.lowercased()
        guard url.isFileURL, formats.contains(ext) else { throw Failure.unsupported }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw Failure.unreadable
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard data.count + chunk.count <= byteLimit else { throw Failure.tooLarge }
            data.append(chunk)
        }
        guard !data.isEmpty else { throw Failure.unreadable }
        let digest = Data(SHA256.hash(data: data)).base64EncodedString()
        return Imported(data: data, name: url.lastPathComponent, format: ext, key: "local:\(ext):\(digest)")
    }

    // Only accept a full stem followed by language/track labels, not another episode or cut.
    private static let labels: Set<String> = ["forced", "sdh", "cc", "default", "简中", "繁中", "简体", "繁体", "中英", "中文"]
    private static let languages = Set(Locale.LanguageCode.isoLanguageCodes.map { $0.identifier.lowercased() })
        .union(["chs", "cht", "chi", "zho", "eng", "jpn", "kor", "fra", "fre", "deu", "ger", "spa"])

    static func matches(_ filename: String, stem: String) -> Bool {
        let name = filename.lowercased()
        let base = stem.lowercased()
        guard !base.isEmpty else { return false }
        if name == base { return true }
        guard name.hasPrefix(base + ".") else { return false }
        let tokens = name.dropFirst(base.count + 1).split(separator: ".", omittingEmptySubsequences: false)
        return !tokens.isEmpty && tokens.allSatisfy { token in
            if labels.contains(String(token)) { return true }
            let parts = token.split(omittingEmptySubsequences: false) { $0 == "-" || $0 == "_" }
            guard let first = parts.first, languages.contains(String(first)) else { return false }
            return parts.dropFirst().allSatisfy {
                [2, 4].contains($0.count) && $0.allSatisfy(\.isLetter)
            }
        }
    }

    @concurrent nonisolated static func discover(beside video: URL) async -> [EngineExternalSubtitle] {
        let folder = video.deletingLastPathComponent()
        let stem = video.deletingPathExtension().lastPathComponent
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: folder,
            includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return [] }
        var tracks: [EngineExternalSubtitle] = []
        for url in files {
            if Task.isCancelled { return [] }
            let ext = url.pathExtension.lowercased()
            guard formats.contains(ext), matches(url.deletingPathExtension().lastPathComponent, stem: stem),
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink != true, let bytes = values.fileSize, (1...byteLimit).contains(bytes),
                  url.resolvingSymlinksInPath().standardizedFileURL == url.standardizedFileURL else { continue }
            tracks.append(.init(url: url, name: url.lastPathComponent, language: nil, format: ext))
        }
        return tracks.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
