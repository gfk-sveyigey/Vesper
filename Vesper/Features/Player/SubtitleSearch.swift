import Foundation
import SwiftUI
import Security
import ZIPFoundation

enum SubtitleProvider: String, CaseIterable, Sendable {
    case subsource = "SubSource", subdl = "SubDL", wyzie = "Wyzie Subs", open = "OpenSubtitles"

    var preference: String { "subtitles.enabled." + rawValue }
    static let orderKey = "subtitles.providerOrder"

    static func ordered(_ saved: String) -> [Self] {
        var seen = Set<Self>()
        let known = saved.split(separator: "|").compactMap { Self(rawValue: String($0)) }
        return (known + allCases).filter { seen.insert($0).inserted }
    }
    var registration: URL {
        switch self {
        case .subsource: URL(string: "https://subsource.net/api-docs")!
        case .subdl: URL(string: "https://subdl.com/developers")!
        case .wyzie: URL(string: "https://sub.wyzie.io/redeem")!
        case .open: URL(string: "https://www.opensubtitles.com/consumers")!
        }
    }
}

struct OnlineSubtitle: Identifiable, Sendable {
    enum Source: Sendable {
        case open(Int), subsource(Int), subdl(URL), wyzie(URL), page(URL), file(URL)
        case entry(String, Int, SubtitleProvider?)
    }
    let title: String
    let language: String
    let source: Source
    var provider: SubtitleProvider? {
        switch source {
        case .open: .open
        case .subsource: .subsource
        case .wyzie: .wyzie
        case .subdl: .subdl
        case .entry(_, _, let origin): origin
        case .page, .file: nil
        }
    }
    var languageID: String { Self.languageID(language) }
    static func languageID(_ code: String) -> String {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "_", with: "-")
        let key = SubtitleQuery.languageNames.first { $0.value == normalized }?.key.lowercased() ?? normalized
        switch key {
        case "zh-cn", "zh-hans": return "zh-Hans"
        case "zh-tw", "zh-hant": return "zh-Hant"
        case "br-pt", "pt-br": return "pt-BR"
        default: return key
        }
    }
    var website: String { provider?.rawValue ?? "Subtitle Cat" }
    var format: String? {
        switch source {
        case .page: nil
        case .subsource: "ZIP"
        case .subdl(let url): url.pathExtension.lowercased() == "zip" ? "ZIP" : nil
        case .entry: (title as NSString).pathExtension.uppercased()
        case .open, .file, .wyzie: "SRT"
        }
    }
    var id: String {
        switch source {
        case .open(let id): return "os:\(id)"
        case .subsource(let id): return "ss:\(id)"
        case .subdl(let url), .wyzie(let url): return url.absoluteString
        case .entry(let parent, let index, _): return "\(parent)#\(index)"
        case .page(let url), .file(let url): return url.absoluteString
        }
    }
}

enum SubtitleLookup {
    static func identifiers(imdb: String?, tmdb: String?, season: Int? = nil, episode: Int? = nil) -> [String: String] {
        var query: [String: String] = [:]
        let parent = season != nil && episode != nil
        let prefix = parent ? "parent_" : ""
        let digits = imdb?.lowercased().replacingOccurrences(of: "^tt", with: "", options: .regularExpression)
        if let number = Int(digits ?? ""), number > 0 { query[prefix + "imdb_id"] = String(number) }
        else if let number = Int(tmdb ?? ""), number > 0 { query[prefix + "tmdb_id"] = String(number) }
        else { return [:] }
        if let season, let episode {
            query["season_number"] = String(season)
            query["episode_number"] = String(episode)
        }
        return query
    }

    static func match(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let result = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(result.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    static func filenameIDs(_ text: String) -> [String: String] {
        let marker = match(#"(?:^|[ ._\-\[])(s\d{1,3}e\d{1,4})(?!\d)"#, in: text)
        return identifiers(imdb: match(#"\b(tt[0-9]{5,10})\b"#, in: text),
                           tmdb: match(#"\btmdb(?:id)?[ :=_-]+([0-9]+)\b"#, in: text),
                           season: marker.flatMap { match(#"s(\d+)"#, in: $0) }.flatMap(Int.init),
                           episode: marker.flatMap { match(#"e(\d+)"#, in: $0) }.flatMap(Int.init))
    }

    static func searchTitle(_ title: String, metadata: String?, localFile: URL?) -> String {
        let marker = #"(?i)(?:^|[ ._\-\[]+)(?:s\d{1,3}(?:[ ._-]*e\d{1,4})?|season[ ._-]*\d+|(?:ep?|episode)[ ._-]*\d+|第[零〇一二三四五六七八九十百两\d]+[季集话話])(?=$|[ ._\-\]]).*"#
        func clean(_ raw: String) -> String {
            raw.replacingOccurrences(of: marker, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let metadata, !clean(metadata).isEmpty { return clean(metadata) }
        let label = clean(keyword(title))
        if !label.isEmpty { return label }
        guard let localFile, localFile.isFileURL else { return "" }
        let file = clean(keyword(localFile.lastPathComponent))
        if !file.isEmpty { return file }
        let folder = localFile.deletingLastPathComponent()
        for directory in [folder, folder.deletingLastPathComponent()] {
            let name = clean(directory.lastPathComponent)
            if !name.isEmpty, !["/", "tmp", "Documents", "Downloads", "Inbox"].contains(name), UUID(uuidString: name) == nil { return name }
        }
        return ""
    }

    static func keyword(_ title: String) -> String {
        let name = title.replacingOccurrences(of: #"(?i)\.(mp4|mov|avi|webm|m4v|mkv|ts|wmv|flv)$"#, with: "", options: .regularExpression)
        if let code = match(#"(?<![a-z0-9])((?:fc2[-_ ](?:ppv[-_ ])?[0-9]{5,9}|[a-z]{2,8}[-_][0-9]{3,6}))(?![0-9])"#, in: name),
           !["xvid", "hevc", "hdtv", "web", "bluray", "movie"].contains(code.lowercased().prefix(while: { $0.isLetter }).description) {
            return code.replacingOccurrences(of: "_", with: "-").uppercased()
        }
        return name
    }

    static func allowed(_ url: URL, cat: Bool) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased(), url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return false }
        if cat { return ["subtitlecat.com", "www.subtitlecat.com"].contains(host) }
        return ["opensubtitles.com", "opensubtitles.org"].contains { host == $0 || host.hasSuffix("." + $0) }
    }

    static func catLinks(_ html: String, page: URL, title: String? = nil) throws -> [OnlineSubtitle] {
        let regex = try NSRegularExpression(pattern: #"<a\s+([^>]{1,4096})>"#, options: .caseInsensitive)
        var seen = Set<URL>()
        var rows: [OnlineSubtitle] = []
        for link in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(link.range(at: 1), in: html) else { continue }
            let attributes = String(html[range])
            guard let raw = match(#"(?:^|\s)href\s*=\s*["']([^"']+)["']"#, in: attributes),
                  let url = URL(string: raw.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: page)?.absoluteURL,
                  allowed(url, cat: true), url.path.hasPrefix("/subs/"), seen.insert(url).inserted else { continue }
            if let title {
                guard url.pathExtension.lowercased() == "srt",
                      let lang = match(#"\bid=["']download_([a-z0-9_-]+)["']"#, in: attributes) else { continue }
                rows.append(.init(title: title, language: lang, source: .file(url)))
            } else if url.pathExtension.lowercased() == "html" {
                rows.append(.init(title: url.deletingPathExtension().lastPathComponent, language: "", source: .page(url)))
            }
            if rows.count >= 300 { break }
        }
        return rows
    }

    struct Page: Decodable, Sendable {
        struct Entry: Decodable, Sendable {
            struct Attributes: Decodable, Sendable {
                struct File: Decodable, Sendable { let file_id: Int; let file_name: String? }
                let language: String
                let release: String?
                let files: [File]
            }
            let attributes: Attributes
        }
        let data: [Entry]
        var results: [OnlineSubtitle] {
            data.flatMap { row -> [OnlineSubtitle] in
                let a = row.attributes
                return a.files.map { .init(title: $0.file_name ?? a.release ?? "OpenSubtitles", language: a.language, source: .open($0.file_id)) }
            }
        }
    }
}

struct SubtitleQuery: Sendable {
    let ids: [String: String]
    let title: String
    let language: String
    var imdb: String? {
        guard let digits = ids["imdb_id"] ?? ids["parent_imdb_id"] else { return nil }
        return "tt" + String(repeating: "0", count: max(0, 7 - digits.count)) + digits
    }
    var tmdb: String? { ids["tmdb_id"] ?? ids["parent_tmdb_id"] }
    var season: String? { ids["season_number"] }
    var episode: String? { ids["episode_number"] }
    static let languageNames = ["en":"english", "ja":"japanese", "ko":"korean", "de":"german", "es":"spanish",
                                "fr":"french", "ru":"russian", "it":"italian", "pt-BR":"brazilian-portuguese",
                                "zh-CN":"chinese-simplified", "zh-TW":"chinese-traditional"]
    func parameters(for provider: SubtitleProvider) -> [String: String] {
        var params: [String: String] = [:]
        switch provider {
        case .open:
            params = ids
            params["order_by"] = "download_count"
            params["order_direction"] = "desc"
            if !language.isEmpty { params["languages"] = language }
        case .subdl:
            params["imdb_id"] = imdb
            params["tmdb_id"] = tmdb
            params["season_number"] = season
            params["episode_number"] = episode
            params["type"] = season == nil ? "movie" : "tv"
            params["subs_per_page"] = "30"
            if !language.isEmpty {
                params["languages"] = ["zh-CN":"ZH", "zh-TW":"ZH", "pt-BR":"BR_PT"][language] ?? language.uppercased()
            }
        case .wyzie:
            params["id"] = imdb ?? tmdb
            params["season"] = season
            params["episode"] = episode
            params["format"] = "srt"
            if !language.isEmpty { params["language"] = language }
        case .subsource:
            params = imdb.map { ["searchType":"imdb", "imdb":$0] } ?? ["searchType":"text", "q":title]
            params["season"] = season
        }
        return params
    }
}

struct SubtitleFilters {
    var language = ""
    var website = ""
    var format = ""
    var active: Bool { !language.isEmpty || !website.isEmpty || !format.isEmpty }

    func matches(_ row: OnlineSubtitle) -> Bool {
        (language.isEmpty || language == row.languageID) &&
        (website.isEmpty || website == row.website) &&
        (format.isEmpty || format == row.format)
    }
}

private enum SubtitleFailure: Error {
    case credentials, quota, invalid
    var message: String {
        switch self {
        case .credentials: "请检查 API Key"
        case .quota: "已达到请求或下载上限"
        case .invalid: "无法获取字幕，请重试。"
        }
    }
}

private struct SubtitleBatch: Sendable {
    let provider: SubtitleProvider
    var rows: [OnlineSubtitle] = []
    var failure: SubtitleFailure?
}

private final class SubtitleRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let old = task.originalRequest, old.value(forHTTPHeaderField: "Api-Key") == nil,
              old.value(forHTTPHeaderField: "X-API-Key") == nil,
              let from = old.url, let to = request.url,
              SubtitleService.trusted(to),
              (from.host == to.host || (SubtitleLookup.allowed(from, cat: true) && SubtitleLookup.allowed(to, cat: true)) ||
                (SubtitleLookup.allowed(from, cat: false) && SubtitleLookup.allowed(to, cat: false))) else { completionHandler(nil); return }
        completionHandler(request)
    }
}

private enum SubtitleService {
    static let api = URL(string: "https://api.opensubtitles.com/api/v1/")!
    static let cat = URL(string: "https://www.subtitlecat.com/index.php")!
    static let subsource = URL(string: "https://api.subsource.net/api/v1/")!
    static let subdl = URL(string: "https://api.subdl.com/api/v1/subtitles")!
    static let wyzie = URL(string: "https://sub.wyzie.io/search")!

    static func trusted(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        return SubtitleLookup.allowed(url, cat: true) || SubtitleLookup.allowed(url, cat: false) ||
            ["api.subsource.net", "api.subdl.com", "dl.subdl.com", "sub.wyzie.io"].contains(url.host ?? "")
    }

    static func request(_ url: URL, query: [String: String] = [:], key: String? = nil, file: Int? = nil) async throws -> Data {
        guard trusted(url), key == nil || url.host == api.host || url.host == subsource.host else { throw SubtitleFailure.invalid }
        var target = url
        if !query.isEmpty {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let value = components.url else { throw SubtitleFailure.invalid }
            target = value
        }
        var request = URLRequest(url: target, timeoutInterval: 20)
        if let key {
            guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw SubtitleFailure.credentials }
            request.setValue(key, forHTTPHeaderField: url.host == api.host ? "Api-Key" : "X-API-Key")
            request.setValue("Vesper v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")", forHTTPHeaderField: "User-Agent")
            if url.host == api.host { request.setValue("application/json", forHTTPHeaderField: "Accept") }
        }
        if let file {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["file_id": file, "sub_format": "srt"])
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 60
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: SubtitleRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw SubtitleFailure.invalid }
        switch http.statusCode {
        case 200...299: break
        case 401, 403: throw SubtitleFailure.credentials
        case 404 where url == wyzie: return Data("[]".utf8)
        case 406, 429: throw SubtitleFailure.quota
        default: throw SubtitleFailure.invalid
        }
        let limit = 5 * 1024 * 1024
        guard response.expectedContentLength <= Int64(limit) else { throw SubtitleFailure.invalid }
        var data = Data()
        for try await byte in stream {
            if data.count.isMultiple(of: 4096) { try Task.checkCancellation() }
            guard data.count < limit else { throw SubtitleFailure.invalid }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }

    static func search(_ provider: SubtitleProvider, query: SubtitleQuery) async -> SubtitleBatch {
        do {
            let key = SubtitleKey(provider: provider).read()
            guard !key.isEmpty else { throw SubtitleFailure.credentials }
            let decoder = JSONDecoder()
            var params = query.parameters(for: provider)
            switch provider {
            case .open:
                let data = try await request(api.appendingPathComponent("subtitles"), query: params, key: key)
                let result = try decoder.decode(SubtitleLookup.Page.self, from: data)
                return SubtitleBatch(provider: provider, rows: result.results)
            case .wyzie:
                struct Row: Decodable {
                    let url: URL
                    let language: String
                    let fileName, release, media: String?
                }
                params["key"] = key
                let data = try await request(wyzie, query: params)
                let rows = try decoder.decode([Row].self, from: data).compactMap { row -> OnlineSubtitle? in
                    guard trusted(row.url), row.url.host == wyzie.host else { return nil }
                    return OnlineSubtitle(title: row.fileName ?? row.release ?? row.media ?? query.title,
                                          language: row.language, source: .wyzie(row.url))
                }
                return SubtitleBatch(provider: provider, rows: rows)
            case .subdl:
                struct Response: Decodable {
                    struct Row: Decodable {
                        let url: String
                        let name, release_name, lang, language: String?
                    }
                    let status: Bool
                    let subtitles: [Row]?
                    let error: String?
                }
                params["api_key"] = key
                let data = try await request(subdl, query: params)
                let result = try decoder.decode(Response.self, from: data)
                if !result.status {
                    if result.error?.localizedCaseInsensitiveContains("key") == true { throw SubtitleFailure.credentials }
                    throw SubtitleFailure.invalid
                }
                let base = URL(string: "https://dl.subdl.com/")!
                let rows = (result.subtitles ?? []).compactMap { row -> OnlineSubtitle? in
                    guard let url = URL(string: row.url, relativeTo: base)?.absoluteURL,
                          trusted(url), url.host == base.host else { return nil }
                    return OnlineSubtitle(title: row.release_name ?? row.name ?? query.title,
                                          language: row.lang ?? row.language ?? query.language, source: .subdl(url))
                }
                return SubtitleBatch(provider: provider, rows: rows)
            case .subsource:
                struct Movies: Decodable {
                    struct Movie: Decodable {
                        let movieId: Int
                        let tmdbId: String?
                        let season: Int?

                        enum CodingKeys: String, CodingKey { case movieId, tmdbId, season }
                        init(from decoder: Decoder) throws {
                            let fields = try decoder.container(keyedBy: CodingKeys.self)
                            movieId = try fields.decode(Int.self, forKey: .movieId)
                            tmdbId = (try? fields.decode(String.self, forKey: .tmdbId)) ??
                                (try? fields.decode(Int.self, forKey: .tmdbId)).map(String.init)
                            season = try fields.decodeIfPresent(Int.self, forKey: .season)
                        }
                    }
                    let data: [Movie]
                }
                struct Response: Decodable {
                    struct Row: Decodable {
                        let subtitleId: Int
                        let language: String
                        let releaseInfo: [String]?
                    }
                    let data: [Row]
                }
                let movies = try await request(subsource.appendingPathComponent("movies/search"), query: params, key: key)
                let matches = try decoder.decode(Movies.self, from: movies).data
                guard let movie = matches.first(where: { movie in
                    (query.tmdb == nil || movie.tmdbId == query.tmdb) &&
                    (query.season == nil || movie.season.map(String.init) == query.season)
                }) else { return SubtitleBatch(provider: provider) }
                var filters = ["movieId":String(movie.movieId), "limit":"100", "sort":"popular"]
                filters["language"] = SubtitleQuery.languageNames[query.language]
                let data = try await request(subsource.appendingPathComponent("subtitles"), query: filters, key: key)
                let result = try decoder.decode(Response.self, from: data)
                let rows = result.data.compactMap { row -> OnlineSubtitle? in
                    let title = (row.releaseInfo ?? []).joined(separator: " · ")
                    if let episode = query.episode, let number = SubtitleLookup.match(#"\bS\d+E(\d+)\b"#, in: title),
                       Int(number) != Int(episode) { return nil }
                    let code = SubtitleQuery.languageNames.first { $0.value == row.language.lowercased() }?.key
                    return OnlineSubtitle(title: title.isEmpty ? query.title : title, language: code ?? row.language,
                                          source: .subsource(row.subtitleId))
                }
                return SubtitleBatch(provider: provider, rows: rows)
            }
        } catch {
            return SubtitleBatch(provider: provider, failure: error as? SubtitleFailure ?? .invalid)
        }
    }

    static func download(_ result: OnlineSubtitle, key: String) async throws -> Data {
        let url: URL
        switch result.source {
        case .open(let id):
            struct Download: Decodable { let link: URL }
            let response = try await request(api.appendingPathComponent("download"), key: key, file: id)
            url = try JSONDecoder().decode(Download.self, from: response).link
            guard SubtitleLookup.allowed(url, cat: false) else { throw SubtitleFailure.invalid }
        case .subsource(let id): return try await request(subsource.appendingPathComponent("subtitles/\(id)/download"), key: key)
        case .file(let link), .subdl(let link), .wyzie(let link): url = link
        case .page, .entry: throw SubtitleFailure.invalid
        }
        let bytes = try await request(url)
        guard !bytes.isEmpty, !String(decoding: bytes.prefix(512), as: UTF8.self).lowercased().contains("<html") else { throw SubtitleFailure.invalid }
        return bytes
    }
}

struct SubtitleKey {
    let provider: SubtitleProvider
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: provider.rawValue,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "Vesper") + ".subtitles"]
    }
    func read() -> String {
        var request = query
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let bytes = value as? Data else { return "" }
        return String(decoding: bytes, as: UTF8.self)
    }
    func save(_ key: String) throws {
        if key.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw SubtitleFailure.credentials }
            return
        }
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw SubtitleFailure.credentials }
        let values: [String: Any] = [kSecValueData as String: Data(key.utf8),
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil) == errSecSuccess else {
                throw SubtitleFailure.credentials
            }
        } else if status != errSecSuccess { throw SubtitleFailure.credentials }
    }
}

private struct SubtitleResultRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let result: OnlineSubtitle
    let language: String

    private var heading: Text {
        if case .page = result.source { return Text("选择字幕语言") }
        return language.isEmpty ? Text("未指定") : Text(verbatim: language)
    }

    private var metadata: some View {
        HStack(spacing: 6) {
            Text(verbatim: result.website)
            if let format = result.format {
                Text(verbatim: "·").accessibilityHidden(true)
                Text(verbatim: format).fontWeight(.medium)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        heading.font(.headline).fixedSize()
                        Spacer(minLength: 0)
                        metadata.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        heading.font(.headline)
                        metadata
                    }
                }
                Text(verbatim: result.title).font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2).truncationMode(.middle).multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            switch result.source {
            case .page: Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.secondary)
            case .entry: Image(systemName: "captions.bubble").foregroundStyle(.tint)
            default: Image(systemName: "arrow.down.circle").font(.title3).foregroundStyle(.tint)
            }
        }
        .foregroundStyle(.primary)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct SubtitleFilterMenu: View {
    let rows: [OnlineSubtitle]
    @Binding var selection: SubtitleFilters
    let languageName: (String) -> String

    private struct Option: Identifiable {
        let id: String
        let name: String
    }

    private func choices(_ title: LocalizedStringKey, _ values: [String], selection: Binding<String>,
                         label: (String) -> String = { $0 }) -> some View {
        let options = Set(values).filter { !$0.isEmpty }.map { Option(id: $0, name: label($0)) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Menu(title) {
            Picker(title, selection: selection) {
                Text("全部").tag("")
                ForEach(options) { option in Text(verbatim: option.name).tag(option.id) }
            }.pickerStyle(.inline)
        }.disabled(options.isEmpty)
    }

    var body: some View {
        Menu {
            choices("语言", rows.map(\.languageID), selection: $selection.language, label: languageName)
            choices("字幕来源", rows.map(\.website), selection: $selection.website)
            choices("字幕格式", rows.compactMap(\.format), selection: $selection.format)
            if selection.active { Button("清除筛选") { selection = SubtitleFilters() } }
        } label: {
            Label("筛选", systemImage: selection.active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                .frame(minHeight: 44)
        }
    }
}

@MainActor
struct SubtitleSearchView: View {
    @ObservedObject var session: PlaybackSession
    let item: MediaItem
    let close: () -> Void
    @Environment(\.locale) private var locale
    @State private var ids: [String: String] = [:]
    @State private var resolving = true
    @State private var originalKeyword = ""
    @State private var keyword = ""
    @State private var providers: [SubtitleProvider] = []
    @State private var errors: [SubtitleProvider: String] = [:]
    @AppStorage(SubtitleProvider.orderKey) private var providerOrder = ""
    @State private var isSearching = false
    @State private var searching: SubtitleProvider?
    @State private var archive: Data?
    @State private var results: [OnlineSubtitle] = []
    @State private var files: [OnlineSubtitle]?
    @State private var message: String?
    @State private var work: Task<Void, Never>?

    @State private var filters = SubtitleFilters()
    @State private var fileFilters = SubtitleFilters()
    @State private var showFailures = false
    @FocusState private var focused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private var busy: Bool { work != nil || resolving }
    private var query: String { keyword.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func languageName(_ code: String) -> String {
        let identifier = OnlineSubtitle.languageID(code)
        guard !identifier.isEmpty else { return "" }
        return locale.localizedString(forIdentifier: identifier) ?? code
    }

    private var searchBar: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .trailing)) : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("片名或番号", text: Binding(get: { keyword }, set: { value in
                    guard value != keyword else { return }
                    cancelWork()
                    reset()
                    keyword = value
                }))
                .autocorrectionDisabled().submitLabel(.search).focused($focused)
                .onSubmit { search() }
                if !keyword.isEmpty {
                    Button("清除搜索", systemImage: "xmark.circle.fill") {
                        cancelWork(); reset(); keyword = ""; focused = true
                    }
                    .labelStyle(.iconOnly).foregroundStyle(.secondary).frame(minWidth: 44, minHeight: 44)
                }
            }
            .disabled(work != nil && !isSearching)
            .padding(.leading, 12).frame(minHeight: 44)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            if isSearching {
                Button("停止搜索", systemImage: "stop.circle") { cancelWork() }
                    .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
            } else {
                Button("搜索", systemImage: "magnifyingglass") { search() }
                    .labelStyle(.titleOnly).frame(minWidth: 44, minHeight: 44)
                    .disabled(busy || query.isEmpty)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private var failureList: some View {
        ForEach(providers, id: \.self) { provider in
            if let error = errors[provider] {
                Text(verbatim: provider.rawValue + ": " + VesperLocalization.string(error)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var status: some View {
        if let searching { ProgressView { Text(verbatim: searching.rawValue) } }
        else if isSearching { ProgressView("正在搜索") }
        else if busy { ProgressView() }
        if let message { Text(verbatim: VesperLocalization.string(message)).foregroundStyle(.secondary) }
        if files == nil, results.isEmpty, !busy {
            if !errors.isEmpty { failureList }
            if !errors.isEmpty || (message != nil && message != "未找到可用字幕") {
                Button("重试") { search() }
            }
        }
    }

    private var resultList: some View {
        let rows = files ?? results
        let selection = files == nil ? $filters : $fileFilters
        let filter = selection.wrappedValue
        let visible = filter.active ? rows.filter(filter.matches) : rows
        return List {
            status
            if !rows.isEmpty {
                Section {
                    if visible.isEmpty {
                        Text("没有符合筛选条件的字幕").foregroundStyle(.secondary)
                        Button("清除筛选") { selection.wrappedValue = SubtitleFilters() }
                    }
                    ForEach(visible) { result in
                        Button { choose(result) } label: {
                            SubtitleResultRow(result: result, language: languageName(result.language))
                        }.buttonStyle(.plain).disabled(busy && !isSearching)
                    }
                } header: {
                    HStack {
                        Text("搜索结果")
                        Text(verbatim: String(visible.count)).monospacedDigit()
                        Spacer()
                        SubtitleFilterMenu(rows: rows, selection: selection, languageName: languageName)
                    }.textCase(nil)
                }
            }
            if files == nil, !results.isEmpty, !errors.isEmpty {
                DisclosureGroup(isExpanded: $showFailures) {
                    failureList
                } label: {
                    HStack {
                        Text("字幕源搜索失败")
                        Text(verbatim: String(errors.count)).monospacedDigit()
                    }.foregroundStyle(.secondary)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollContentBackground(.hidden)
        .clipped()
    }

    var body: some View {
        VStack(spacing: 0) {
            if files == nil { searchBar }
            else {
                Button("返回搜索结果", systemImage: "chevron.left") {
                    files = nil; archive = nil; message = nil; fileFilters = SubtitleFilters()
                }.disabled(busy).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).padding(.horizontal)
            }
            resultList
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("搜索字幕")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color(uiColor: .systemGroupedBackground), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .accessibilityAction(.escape) { close() }
        .task { await resolve() }
        .onDisappear { cancelWork() }
    }

    // Keychain reads are synchronous; keep them off the sheet presentation path.
    @concurrent private nonisolated static func configuredProviders(_ providerOrder: String) async -> [SubtitleProvider] {
        SubtitleProvider.ordered(providerOrder).filter { provider in
            let enabled = UserDefaults.standard.object(forKey: provider.preference) as? Bool ?? (provider == .open)
            return enabled && !SubtitleKey(provider: provider).read().isEmpty
        }
    }

    private func resolve() async {
        async let configured = Self.configuredProviders(providerOrder)
        var metadataTitle: String?
        var values: [String: String] = [:]
        if let source = session.queueSource, source.kind == .emby {
            if let info = try? await MediaSourceServices.identity.skipIdentity(for: item, source: source) {
                metadataTitle = info.title
                values = SubtitleLookup.identifiers(imdb: info.provider("Imdb"), tmdb: info.provider("Tmdb"),
                                                    season: info.season, episode: info.episode)
            }
            if item.embyItemType == "Episode", metadataTitle?.isEmpty != false,
               let detail = try? await MediaSourceServices.seriesCatalog.detailMetadata(for: item, source: source) {
                metadataTitle = detail.series?.title
            }
            if values.isEmpty, item.embyItemType == "Episode",
               let info = try? await MediaSourceServices.identity.traktIdentity(for: item, source: source) {
                values = SubtitleLookup.identifiers(imdb: info.ids["imdb"], tmdb: info.ids["tmdb"],
                                                    season: info.season, episode: info.episode)
            }
        }
        let available = await configured
        guard !Task.isCancelled else { return }
        providers = available
        let localFile = item.resource?.url.isFileURL == true ? item.resource?.url : nil
        let title = SubtitleLookup.searchTitle(item.title, metadata: metadataTitle, localFile: localFile)
        originalKeyword = SubtitleLookup.keyword(title).trimmingCharacters(in: .whitespacesAndNewlines)
        if keyword.isEmpty && !focused { keyword = originalKeyword }
        ids = values.isEmpty ? SubtitleLookup.filenameIDs(item.title) : values
        if ids.isEmpty, let localFile { ids = SubtitleLookup.filenameIDs(localFile.lastPathComponent) }
        resolving = false
    }

    private func reset() {
        results = []; files = nil; archive = nil; message = nil
        errors = [:]
        filters = SubtitleFilters(); fileFilters = SubtitleFilters(); showFailures = false
    }

    private func cancelWork() {
        work?.cancel()
        work = nil
        searching = nil
        isSearching = false
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        message = nil
        work = Task { @MainActor in
            defer { if !Task.isCancelled { work = nil; searching = nil; isSearching = false } }
            guard !Task.isCancelled else { return }
            do { try await operation() }
            catch {
                guard !Task.isCancelled else { return }
                switch error {
                case SubtitleFailure.credentials: message = "请检查 API Key"
                case SubtitleFailure.quota: message = "已达到请求或下载上限"
                default: message = "无法获取字幕，请重试。"
                }
            }
        }
    }

    private func search() {
        let query = self.query
        guard !busy, !query.isEmpty else { return }
        focused = false
        isSearching = true
        let searchIDs = query == originalKeyword ? ids : SubtitleLookup.filenameIDs(query)
        reset()
        perform {
            if searchIDs.isEmpty || providers.isEmpty {
                let data = try await SubtitleService.request(SubtitleService.cat, query: ["search": query])
                try Task.checkCancellation()
                results = try SubtitleLookup.catLinks(String(decoding: data, as: UTF8.self), page: SubtitleService.cat)
            } else {
                let lookup = SubtitleQuery(ids: searchIDs, title: query, language: "")
                var seen = Set(results.map(\.id))
                for provider in providers {
                    try Task.checkCancellation()
                    searching = provider
                    let batch = await SubtitleService.search(provider, query: lookup)
                    try Task.checkCancellation()
                    errors[batch.provider] = batch.failure?.message
                    results += batch.rows.filter { seen.insert($0.id).inserted }
                }
            }
            if results.isEmpty && errors.isEmpty { message = "未找到可用字幕" }
        }
    }

    private func choose(_ result: OnlineSubtitle) {
        if isSearching { cancelWork() }
        perform {
            if case .page(let url) = result.source {
                let data = try await SubtitleService.request(url)
                try Task.checkCancellation()
                let links = try SubtitleLookup.catLinks(String(decoding: data, as: UTF8.self), page: url, title: result.title)
                files = links.sorted { languageName($0.language).localizedStandardCompare(languageName($1.language)) == .orderedAscending }
                if links.isEmpty { message = "未找到可用字幕" }
                return
            }
            let bytes: Data
            var selected = result
            if case .entry(_, let index, _) = result.source, let archive {
                bytes = try await SubtitleService.extract(archive, index: index)
            } else {
                let key = result.provider.map { SubtitleKey(provider: $0).read() } ?? ""
                let data = try await SubtitleService.download(result, key: key)
                if data.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
                    let options = try await SubtitleService.entries(data, result: result)
                    try Task.checkCancellation()
                    if options.count > 1 { archive = data; files = options; return }
                    guard let first = options.first, case .entry(_, let index, _) = first.source else { throw SubtitleFailure.invalid }
                    selected = first
                    bytes = try await SubtitleService.extract(data, index: index)
                } else { bytes = data }
            }
            try Task.checkCancellation()
            try await session.installSubtitle(bytes, result: selected, for: item.id)
            if !Task.isCancelled { close() }
        }
    }
}

private extension SubtitleService {
    static func entries(_ data: Data, result: OnlineSubtitle) async throws -> [OnlineSubtitle] {
        let archive = try Archive(data: data, accessMode: .read)
        var rows: [OnlineSubtitle] = []
        for (index, entry) in archive.enumerated() {
            try Task.checkCancellation()
            guard index < 512 else { throw SubtitleFailure.invalid }
            let name = (entry.path as NSString).lastPathComponent
            guard entry.type == .file, entry.uncompressedSize > 0, entry.uncompressedSize <= 5 * 1024 * 1024,
                  !name.hasPrefix("."), ["srt", "vtt", "ass", "ssa"].contains((name as NSString).pathExtension.lowercased()) else { continue }
            rows.append(OnlineSubtitle(title: name, language: result.language, source: .entry(result.id, index, result.provider)))
        }
        return rows
    }

    static func extract(_ data: Data, index: Int) async throws -> Data {
        let archive = try Archive(data: data, accessMode: .read)
        guard let entry = archive.enumerated().first(where: { $0.offset == index })?.element else { throw SubtitleFailure.invalid }
        var bytes = Data()
        let checksum = try archive.extract(entry) { chunk in
            try Task.checkCancellation()
            guard bytes.count + chunk.count <= 5 * 1024 * 1024 else { throw SubtitleFailure.invalid }
            bytes.append(chunk)
        }
        guard checksum == entry.checksum, bytes.count == entry.uncompressedSize else { throw SubtitleFailure.invalid }
        return bytes
    }
}
