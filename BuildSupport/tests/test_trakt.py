"""Run the production Trakt state/refresh policies without UIKit or real accounts."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SWIFTC = shutil.which(os.environ.get("SWIFTC", "swiftc"))


def identity_units():
    return [str(ROOT / path) for path in [
        "Vesper/Infrastructure/Theme/VesperLocalization.swift",
        "Vesper/Infrastructure/Sources/EmbyAPIClient.swift",
        "Vesper/Infrastructure/Sources/Models/MediaModels.swift",
        "Vesper/Infrastructure/Sources/SourceIdentity.swift",
        "Vesper/Infrastructure/Playback/Models/PlaybackHistoryEntry.swift",
        "Vesper/Infrastructure/Services/TraktSourceTasks.swift",
    ]]


def production_checks_source(include_checks=True):
    source = (ROOT / "Vesper/Infrastructure/Services/TraktAccountStore.swift").read_text()
    values = source[source.index("struct TraktAccountSettings:"):source.index("/// Loading, seeking and decoder replacement")]
    values += source[source.index("enum EmbyProgressSource:"):source.index("extension TraktAccountStore {")]
    values += source[source.index("enum TraktResumeProgress {"):]
    refresh = source[source.index("    private func accessToken("):source.index("    /// Refreshes once")]
    refresh = refresh.replace("private func accessToken", "func accessToken", 1)
    api = source[source.index("    func api("):source.index("    private func save(")]
    return r"""import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@MainActor final class FakeNetwork {
    var statuses: [Int] = []
    var responseHeaders: [String: String] = [:]
    var requests: [URLRequest] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let status = statuses.removeFirst()
        return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: status,
                 httpVersion: nil, headerFields: responseHeaders)!)
    }
}
@MainActor final class Harness {
    typealias Token = TraktToken
    enum Failure: Error { case disconnected, storage, network }
    struct HTTPFailure: LocalizedError { let status: Int; var retryAfter: TimeInterval? = nil; var serverMessage: String? = nil; var errorDescription: String? { "HTTP \(status)" } }
    var isConnected = true
    let network = FakeNetwork()
    var token: Token? = Token(access_token: "old", refresh_token: "refresh", created_at: 0, expires_in: 100)
    var accountRevision = UUID()
    var refreshing: Task<Token, Error>?
    var refreshID = UUID()
    var calls = 0
    var refreshRequests: [[String: String]] = []
    var savedRefreshTokens: [String] = []
    var saved = false
    var disconnected = false
    var storageFails = false
    var responseStatus: Int?
    var networkFails = false
    func requestToken(_ fields: [String: String]) async throws -> Token {
        refreshRequests.append(fields)
        precondition(fields["grant_type"] == "refresh_token")
        let expected = calls == 0 ? "refresh" : (calls == 1 ? "rotated" : "rotated-\(calls)")
        precondition(fields["refresh_token"] == expected, "Refresh must use the latest rotated credential")
        calls += 1
        let generation = calls
        try await Task.sleep(for: .milliseconds(10))
        if let responseStatus { throw HTTPFailure(status: responseStatus) }
        if networkFails { throw URLError(.notConnectedToInternet) }
        let suffix = generation == 1 ? "" : "-\(generation)"
        return Token(access_token: "new\(suffix)", refresh_token: "rotated\(suffix)",
                     created_at: Date().timeIntervalSince1970, expires_in: 600)
    }
    func save(_ token: Token) throws {
        if storageFails { throw Failure.storage }
        let suffix = calls == 1 ? "" : "-\(calls)"
        precondition(token.access_token == "new\(suffix)" && token.refresh_token == "rotated\(suffix)")
        savedRefreshTokens.append(token.refresh_token)
        saved = true
    }
    func disconnect() {
        disconnected = true
        isConnected = false
        token = nil
        accountRevision = UUID()
        refreshing?.cancel()
        refreshing = nil
        refreshID = UUID()
    }
""" + refresh + api + """
}
enum TraktConfiguration {
    static let clientID = "test-client"
    static let redirectURI = "test://callback"
}
""" + values + ((ROOT / "Tests/TraktChecks.swift").read_text() if include_checks else "")


class TraktChecks(unittest.TestCase):
    def test_series_playback_state_uses_bulk_endpoints_and_unified_session(self):
        account = (ROOT / "Vesper/Infrastructure/Services/TraktAccountStore.swift").read_text()
        coordinator = (ROOT / "Vesper/Infrastructure/Playback/PlaybackRecordCoordinator.swift").read_text()
        session = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        detail = (ROOT / "Vesper/Features/Media/EmbySeriesDetailView.swift").read_text()
        episode_card = (ROOT / "Vesper/Features/Media/EmbyEpisodeCard.swift").read_text()
        self.assertIn('shows/\\(showID)/progress/watched?specials=true', account)
        self.assertIn('sync/playback/episodes', account)
        self.assertIn('func refreshTraktPlaybackState(for series:', session)
        self.assertIn('protocol PlaybackStatusService', coordinator)
        self.assertIn('playbackStatusService.seriesState(for: series, source: source)', session)
        self.assertIn('trakt: recordStore.traktState(for: item.id)?.isPlayed', session)
        self.assertIn('playback.refreshTraktPlaybackState(for: series, source: source, episodes: fetched)', detail)
        self.assertIn('func resumePosition(for item: MediaItem)', session)

    @unittest.skipUnless(SWIFTC, "Swift compiler is required")
    def test_transient_retry_policy_and_mutation_safety(self):
        with tempfile.TemporaryDirectory(prefix="vesper-trakt-retry-") as directory:
            unit = Path(directory) / "Checks.swift"
            binary = Path(directory) / "checks"
            unit.write_text(production_checks_source(include_checks=False) + """
@main struct RetryPolicyChecks {
    @MainActor static func main() async throws {
        let read = Harness()
        read.token = TraktToken(access_token: "old", refresh_token: "refresh",
                                created_at: Date().timeIntervalSince1970, expires_in: 600)
        read.network.statuses = [503, 200]
        _ = try await read.api("users/settings", revision: read.accountRevision)
        precondition(read.network.requests.count == 2)

        let add = Harness()
        add.token = TraktToken(access_token: "old", refresh_token: "refresh",
                               created_at: Date().timeIntervalSince1970, expires_in: 600)
        add.network.statuses = [503, 200]
        do {
            _ = try await add.api("sync/history", method: "POST", body: Data("{}".utf8), revision: add.accountRevision)
            fatalError("unsafe history add must not retry a 5xx")
        } catch is Harness.HTTPFailure {}
        precondition(add.network.requests.count == 1)

        let remove = Harness()
        remove.token = TraktToken(access_token: "old", refresh_token: "refresh",
                                  created_at: Date().timeIntervalSince1970, expires_in: 600)
        remove.network.statuses = [503, 200]
        _ = try await remove.api("sync/history/remove", method: "POST", body: Data("{}".utf8), revision: remove.accountRevision)
        precondition(remove.network.requests.count == 2)

        let rejected = Harness()
        rejected.token = TraktToken(access_token: "old", refresh_token: "refresh",
                                    created_at: Date().timeIntervalSince1970, expires_in: 600)
        rejected.network.statuses = [400, 200]
        do {
            _ = try await rejected.api("sync/history/remove", method: "POST", body: Data("{}".utf8), revision: rejected.accountRevision)
            fatalError("permanent 4xx must not retry")
        } catch is Harness.HTTPFailure {}
        precondition(rejected.network.requests.count == 1)
    }
}
""")
            subprocess.run([SWIFTC, "-swift-version", "6", "-parse-as-library",
                            *identity_units(), str(unit), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_watched_mutations_sync_to_trakt_history(self):
        account = (ROOT / "Vesper/Infrastructure/Services/TraktAccountStore.swift").read_text()
        session = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        detail = (ROOT / "Vesper/Features/Media/EmbySeriesDetailView.swift").read_text()
        episode_card = (ROOT / "Vesper/Features/Media/EmbyEpisodeCard.swift").read_text()
        self.assertIn('let endpoint = played ? "sync/history" : "sync/history/remove"', account)
        self.assertIn('api(endpoint, method: "POST", body: body, revision: revision, sourceOperation: operation)', account)
        self.assertIn('Self.serverErrorMessage(from: data)', account)
        self.assertIn('Trakt HTTP \\(status)', account)
        self.assertIn('private static func serverErrorMessage(from data: Data)', account)
        self.assertIn("func canSetPlayed(for source: MediaSource)", session)
        self.assertIn("guard succeeded else", session)
        self.assertIn(".disabled(!playback.canSetPlayed(for: source))", episode_card)

    def test_progress_clear_uses_playback_delete(self):
        source = (ROOT / "Vesper/Infrastructure/Services/TraktAccountStore.swift").read_text()
        clear = source.split("func clearPlaybackProgress(", 1)[1].split("/// Fetch paused playback progress", 1)[0]
        self.assertIn('"sync/playback/\\(category)"', clear)
        self.assertIn('"sync/playback/\\(id)"', clear)
        self.assertIn('method: "DELETE"', clear)

    @unittest.skipUnless(SWIFTC, "Swift compiler is required")
    def test_state_matching_and_refresh(self):
        with tempfile.TemporaryDirectory(prefix="vesper-trakt-") as directory:
            unit = Path(directory) / "Checks.swift"
            binary = Path(directory) / "checks"
            unit.write_text(production_checks_source())
            subprocess.run([SWIFTC, "-swift-version", "6", "-parse-as-library",
                            *identity_units(), str(unit), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
