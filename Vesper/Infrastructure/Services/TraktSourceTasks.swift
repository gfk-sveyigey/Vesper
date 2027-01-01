import Foundation

struct TraktMediaIdentity: Sendable, Equatable {
    let kind: String
    let ids: [String: String]
    var season: Int? = nil
    var episode: Int? = nil

    var apiID: String? {
        ["trakt", "imdb", "tmdb", "tvdb"].compactMap { ids[$0] }.first
    }

    static func supportedIDs(_ providers: [String: String]) -> [String: String] {
        var ids: [String: String] = [:]
        for (key, value) in providers {
            let key = key.lowercased()
            if ["trakt", "tmdb", "tvdb"].contains(key),
               let number = Int(value), number > 0 { ids[key] = String(number) }
            if key == "imdb", value.hasPrefix("tt"),
               value.dropFirst(2).isEmpty == false,
               value.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }) { ids[key] = value }
        }
        return ids
    }

    var jsonIDs: [String: Any] {
        ids.reduce(into: [:]) { result, entry in
            if entry.key == "imdb" { result[entry.key] = entry.value }
            else if let number = Int(entry.value) { result[entry.key] = number }
        }
    }
}

struct TraktEpisodeKey: Hashable, Sendable {
    let season: Int
    let episode: Int
}



struct TraktScrobbleState {
    enum Action: String { case start, pause, stop }
    private(set) var started = false
    private(set) var playing = false
    private(set) var stopped = false

    mutating func update(playing: Bool, ended: Bool) -> Action? {
        guard !stopped else { return nil }
        if ended { return finish() }
        if playing {
            guard !self.playing else { return nil }
            started = true
            self.playing = true
            return .start
        }
        guard started, self.playing else { return nil }
        self.playing = false
        return .pause
    }

    mutating func finish() -> Action? {
        guard started, !stopped else { return nil }
        stopped = true
        playing = false
        return .stop
    }

    static func progress(position: Double, duration: Double) -> Double? {
        guard position.isFinite, duration.isFinite, duration > 0 else { return nil }
        return min(100, max(0, position / duration * 100))
    }
}

@MainActor
protocol TraktSourceAccount: AnyObject {
    var isConnected: Bool { get }
    var accountRevision: UUID { get }
    func api(_ path: String, method: String, body: Data?, revision: UUID, sourceOperation: EmbyOperationContext?) async throws -> Data
    func retryDelay(for error: Error) -> TimeInterval?
    func diagnostic(for error: Error) -> String
}

/// Preserve start/pause/stop order across track changes without blocking the playback actor.
@MainActor
final class TraktScrobbleSender {
    private var tail: Task<Void, Never>?
    private var queued = 0
    private var nextWrite = Date.distantPast
    private var cachedIdentity: TraktMediaIdentity?
    private var cachedPayload: [String: Any]?
    private var cachedRevision: UUID?
    private let log: @MainActor (String) -> Void
    private let wait: @MainActor (TimeInterval) async throws -> Void
    init(log: @escaping @MainActor (String) -> Void,
         wait: @escaping @MainActor (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.log = log; self.wait = wait
    }


    @discardableResult
    func enqueue(_ action: TraktScrobbleState.Action, progress: Double,
                 identity: Task<TraktMediaIdentity?, Never>, revision: UUID, account: any TraktSourceAccount, sourceOperation: EmbyOperationContext) -> Task<Void, Never>? {
        guard queued < 100 else { log("上报队列已满，跳过事件"); return nil }
        queued += 1
        let previous = tail
        let task = Task { [self] in
            await previous?.value
            defer { queued -= 1; if queued == 0 { tail = nil } }
            guard sourceOperation.isCurrent, account.isConnected, account.accountRevision == revision,
                  let media = await identity.value else { return }
            do {
                let payload = try await payload(media, account: account, revision: revision, sourceOperation: sourceOperation)
                var body = payload
                body["progress"] = progress
                let data = try JSONSerialization.data(withJSONObject: body)
                for attempt in 0...2 {
                    guard sourceOperation.isCurrent, account.isConnected, account.accountRevision == revision else { return }
                    let delay = nextWrite.timeIntervalSinceNow
                    if delay > 0 { try await wait(delay) }
                    do {
                        try sourceOperation.requireCurrent()
                        nextWrite = Date().addingTimeInterval(1.1)
                        _ = try await account.api("scrobble/" + action.rawValue, method: "POST", body: data, revision: revision, sourceOperation: sourceOperation)
                        try sourceOperation.requireCurrent()
                        guard account.accountRevision == revision, account.isConnected else { return }
                        log("播放事件同步成功：\(action.rawValue)")
                        return
                    } catch {
                        // A 429 was rejected before execution. Do not replay ambiguous POST failures.
                        guard attempt < 2, let delay = account.retryDelay(for: error) else { throw error }
                        nextWrite = Date().addingTimeInterval(delay)
                    }
                }
            } catch {
                log("播放事件同步失败：\(action.rawValue)，本地播放继续（\(account.diagnostic(for: error))）")
            }
        }
        tail = task
        return task
    }

    private func payload(_ media: TraktMediaIdentity, account: any TraktSourceAccount,
                         revision: UUID, sourceOperation: EmbyOperationContext) async throws -> [String: Any] {
        try sourceOperation.requireCurrent()
        if cachedIdentity == media, cachedRevision == revision, let cachedPayload { return cachedPayload }
        let result = try await resolvePayload(media, account: account, revision: revision, sourceOperation: sourceOperation)
        try sourceOperation.requireCurrent()
        cachedIdentity = media
        cachedRevision = revision
        cachedPayload = result
        return result
    }

    private func resolvePayload(_ media: TraktMediaIdentity, account: any TraktSourceAccount,
                                revision: UUID, sourceOperation: EmbyOperationContext) async throws -> [String: Any] {
        guard let season = media.season, let episode = media.episode else {
            return [media.kind: ["ids": media.jsonIDs]]
        }
        // Series provider IDs must never be sent as episode IDs.
        guard let key = ["trakt", "imdb", "tmdb", "tvdb"].first(where: { media.ids[$0] != nil }),
              let id = media.ids[key] else { throw URLError(.cannotParseResponse) }
        let lookup = try await account.api("search/\(key)/\(id)?type=show", method: "GET", body: nil, revision: revision, sourceOperation: sourceOperation)
        let rows = try JSONSerialization.jsonObject(with: lookup) as? [[String: Any]]
        guard let row = rows?.first(where: { $0["type"] as? String == "show" }),
              let show = row["show"] as? [String: Any],
              let ids = show["ids"] as? [String: Any],
              let trakt = ids["trakt"] as? Int else { throw URLError(.cannotParseResponse) }
        let detail = try await account.api("shows/\(trakt)/seasons/\(season)/episodes/\(episode)", method: "GET", body: nil, revision: revision, sourceOperation: sourceOperation)
        guard let object = try JSONSerialization.jsonObject(with: detail) as? [String: Any],
              let ids = object["ids"] as? [String: Any], ids["trakt"] as? Int != nil else {
            throw URLError(.cannotParseResponse)
        }
        return ["episode": ["ids": ids]]
    }
}
