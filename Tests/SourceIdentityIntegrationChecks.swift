import Foundation

enum IdentityRequestTrace {
    @TaskLocal static var phase = "unscoped"
}

struct IdentityTransportEvent: Sendable {
    let id: UUID
    let sequence: Int
    let phase: String
    let request: URLRequest
    let order: Int
    let capture: EmbyTransportCapture?
}

struct IdentityCausalityEvent: Codable {
    let order: Int
    let kind: String
    let requestID: UUID?
    let capture: EmbyTransportCapture?
}

struct IdentityAdmissionBoundary {
    let transportCount: Int
    let receivedCount: Int
    let admitted: Set<UUID>
}

/// Capture transport entry before its MainActor delivery can be delayed. All values are synthetic.
final class IdentityTransportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [IdentityTransportEvent] = []
    private var timeline: [IdentityCausalityEvent] = []
    func record(_ request: URLRequest) -> IdentityTransportEvent {
        lock.lock(); defer { lock.unlock() }
        let event = IdentityTransportEvent(id: UUID(), sequence: entries.count, phase: IdentityRequestTrace.phase, request: request,
                                           order: timeline.count, capture: EmbyTransportTrace.capture)
        entries.append(event)
        timeline.append(.init(order: timeline.count, kind: "transport_entry", requestID: event.id, capture: event.capture))
        return event
    }
    var events: [IdentityTransportEvent] { lock.lock(); defer { lock.unlock() }; return entries }
    var causality: [IdentityCausalityEvent] { lock.lock(); defer { lock.unlock() }; return timeline }
    func mark(_ kind: String, requestID: UUID? = nil, capture: EmbyTransportCapture? = nil) {
        lock.lock(); defer { lock.unlock() }
        timeline.append(.init(order: timeline.count, kind: kind, requestID: requestID, capture: capture))
    }
}

/// Only HTTP is synthetic. Authentication parsing, credential acquisition,
/// saving, repository routing and the player's current identity state are real.
@MainActor final class IdentityHTTP {
    private let log: IdentityTransportLog
    init(log: IdentityTransportLog) { self.log = log }
    var requests: [URLRequest] = []
    var receivedEvents: [IdentityTransportEvent] = []
    private var completedEvents: [IdentityTransportEvent] = []
    private var responseWaiters: [(phase: String, path: String, gate: Gate)] = []
    var delayedDelivery: (phase: String, gate: Gate, completed: Gate)?
    var authGate: Gate?
    var probeGate: Gate?
    var inventoryGate: Gate?
    var publicGate: Gate?
    var userGate: Gate?
    var domainsGate: Gate?
    var routes: [[String: String]] = []
    var rejectedUserHosts: Set<String> = []
    var missingAuthentication = false
    var imageIndex = 1

    func deliver(_ event: IdentityTransportEvent) async throws -> (Data, URLResponse) {
        var completion: Gate?
        if let delay = delayedDelivery, event.phase == delay.phase,
           event.request.url?.path.hasSuffix("/Views") == true {
            delayedDelivery = nil; completion = delay.completed
            log.mark("fixture_delivery_held", requestID: event.id, capture: event.capture)
            await delay.gate.hold() // Deliberately model already admitted I/O ignoring cancellation.
        }
        defer {
            completedEvents.append(event)
            let matching = responseWaiters.filter { $0.phase == event.phase && $0.path == event.request.url?.path }
            responseWaiters.removeAll { $0.phase == event.phase && $0.path == event.request.url?.path }
            matching.forEach { $0.gate.open() }
            completion?.open()
        }
        receivedEvents.append(event)
        log.mark("fixture_receive", requestID: event.id, capture: event.capture)
        return try await response(event.request)
    }

    func waitForResponse(phase: String, path: String) async {
        if completedEvents.contains(where: { $0.phase == phase && $0.request.url?.path == path }) { return }
        let gate = Gate(); responseWaiters.append((phase, path, gate))
        await gate.hold()
    }

    func response(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let url = request.url!, path = url.path
        let server = url.host?.hasPrefix("s2.") == true ? "S2" : "S1"
        let bytes: Data
        var pause: Gate?
        if path.hasSuffix("System/Info/Public") {
            bytes = try JSONSerialization.data(withJSONObject: ["Id": server, "ServerName": "Synthetic server"])
            pause = publicGate; publicGate = nil
        } else if path.hasSuffix("Users/AuthenticateByName") {
            let form = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
            let user = form["Username"]!, password = form["Pw"]!
            let result: [String: Any] = missingAuthentication ? ["User": ["Id": user]] :
                ["AccessToken": "synthetic-\(server)-\(user)-\(password)", "User": ["Id": user], "ServerId": server]
            bytes = try JSONSerialization.data(withJSONObject: result)
            pause = authGate; authGate = nil
        } else if path.hasSuffix("System/Ext/ServerDomains") {
            bytes = try JSONSerialization.data(withJSONObject: ["ok": true, "data": routes])
            pause = domainsGate; domainsGate = nil
        } else if path.hasSuffix("IdentityProbe") {
            bytes = Data("{}".utf8); pause = probeGate; probeGate = nil
        } else if path.hasSuffix("/Images") {
            bytes = try JSONSerialization.data(withJSONObject: [["ImageType": "Screenshot", "ImageIndex": imageIndex,
                                                               "Width": 1920, "Height": 1080]])
        } else if path.contains("/Users/"), !path.contains("/Items"), !path.hasSuffix("/Views") {
            bytes = try JSONSerialization.data(withJSONObject: ["Id": rejectedUserHosts.contains(url.host!) ? "wrong-user" : url.lastPathComponent])
            pause = userGate; userGate = nil
        } else {
            bytes = Data("{\"Items\":[],\"TotalRecordCount\":0}".utf8)
        }
        // The response and original request are fixed before this real HTTP await.
        if let pause { await pause.hold() }
        return (bytes, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
    func prepareInventory(_ source: MediaSource) async {
        let pause = inventoryGate; inventoryGate = nil
        if let pause { await pause.hold() }
    }
}

@MainActor final class IdentityIntegrationFixture {
    let id = UUID()
    let suite: String
    let defaults: UserDefaults
    let root: URL
    let http: IdentityHTTP
    let transportLog: IdentityTransportLog
    var traceRequestsOnClose = true
    let vault: MemoryVault
    let storage: any IdentityValueStorage
    var cache: AppCacheStore
    var accounts: EmbyAccountStore
    var repository: EmbyRepository
    var library: SourceLibrary
    var records: PlaybackRecordStore
    var playback = PlaybackIdentityState()
    var failCheckpoint = false

    init(storage supplied: (any IdentityValueStorage)? = nil) {
        let suite = "Vesper.IdentityIntegration.\(UUID())"
        self.suite = suite
        let defaults = UserDefaults(suiteName: suite)!
        self.defaults = defaults
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        self.root = root
        let storage = supplied ?? DefaultsIdentityStorage(defaults)
        self.storage = storage
        let cache = AppCacheStore(directory: root, legacyDirectory: nil)
        self.cache = cache
        let transportLog = IdentityTransportLog(), vault = MemoryVault()
        let http = IdentityHTTP(log: transportLog)
        self.http = http; self.vault = vault; self.transportLog = transportLog
        let accounts = EmbyAccountStore(vault: vault, defaults: defaults, transport: { request in
            let event = transportLog.record(request)
            return try await http.deliver(event)
        })
        self.accounts = accounts
        let repository = EmbyRepository(clientProvider: { try accounts.client(for: $0) },
                                        prepareImageInventoryCommit: { await http.prepareInventory($0) })
        self.repository = repository
        library = SourceLibrary(defaults: defaults, accounts: accounts, repository: repository, storage: storage, cache: cache)
        records = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage))
        wirePlayback()
    }
    func restart() {
        for source in library.sources { accounts.authority.invalidate(source.id) }
        let http = self.http, transportLog = self.transportLog
        cache = AppCacheStore(directory: root, legacyDirectory: nil)
        let accounts = EmbyAccountStore(vault: vault, defaults: defaults, transport: { request in
            let event = transportLog.record(request)
            return try await http.deliver(event)
        })
        self.accounts = accounts
        repository = EmbyRepository(clientProvider: { try accounts.client(for: $0) },
                                    prepareImageInventoryCommit: { await http.prepareInventory($0) })
        library = SourceLibrary(defaults: defaults, accounts: accounts, repository: repository, storage: storage, cache: cache)
        records = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage))
        playback = PlaybackIdentityState()
        wirePlayback()
    }
    private func wirePlayback() {
        let state = playback
        library.willCommitSourceChange = { [weak self] old, next in
            try state.checkpoint(from: old, to: next, position: 15, rate: 1, playing: true) {
                if self?.failCheckpoint == true { throw CheckFailure.injected }
            }
        }
        library.didCommitSourceChange = { [weak self] old, next in
            guard let old else { return }
            self?.transportLog.mark("source_did_commit_retired", capture: .init(context: old.operationContext, attempt: nil, purpose: .bound))
            if let context = old.operationContext { self?.records.retire(context) }
            let continuation = state.retire(from: old, to: next)
            if let continuation, let next { state.resume(continuation, with: next) }
        }
    }
    func configuration(_ server: String = "S1", _ user: String = "U1") -> EmbySourceConfiguration {
        .init(title: "Same nickname", note: "", serverAddress: "https://\(server.lowercased()).fixture.invalid",
              username: user, customHeaders: ["X-Fixture": server + "/" + user])
    }
    @discardableResult
    func save(_ server: String = "S1", _ user: String = "U1", password: String = "one") async throws -> MediaSource {
        let id = library.sources.first { $0.kind == .emby }?.id
        let config = configuration(server, user)
        let consent = try EmbyEndpointConsent(address: config.primaryRoute, expectedActivation: library.sources.first { $0.id == id }?.embyBinding?.activationID, proxyHeaders: config.customHeaders)
        try await library.saveEmby(id, configuration: config, password: password, consent: consent)
        return library.sources.first { $0.kind == .emby }!
    }
    func settledSave() async throws -> MediaSource {
        let phase = "settled-initial-content/" + UUID().uuidString
        let source = try await IdentityRequestTrace.$phase.withValue(phase) { try await save() }
        await http.waitForResponse(phase: phase, path: "/emby/Users/U1/Views")
        await http.waitForResponse(phase: phase, path: "/emby/Users/U1/Items/Resume")
        return source
    }
    func admissionBoundary(_ label: String, client: EmbyAPIClient? = nil) -> IdentityAdmissionBoundary {
        transportLog.mark("boundary/" + label, capture: client?.transportCapture)
        let events = transportLog.events
        return .init(transportCount: events.count, receivedCount: http.receivedEvents.count, admitted: Set(events.map(\.id)))
    }
    func assertNoNewAdmission(_ boundary: IdentityAdmissionBoundary, _ label: String) throws {
        try check(transportLog.events.count == boundary.transportCount, "No new transport admission: " + label)
        try check(http.receivedEvents.dropFirst(boundary.receivedCount).allSatisfy { boundary.admitted.contains($0.id) },
                  "Every late receive has a transport ID admitted before the boundary: " + label)
    }
    func play(_ source: MediaSource, played: Bool = false) {
        playback.generation = UUID(); playback.source = source
        var item = SourceIdentityChecks.item(source); item.isPlayed = played
        playback.currentItem = item; playback.queue = [item]
    }
    func assertQuarantined(_ source: MediaSource, oldClient: EmbyAPIClient, boundary: Int, label: String) async throws {
        traceRequestsOnClose = true
        let received = http.receivedEvents.count
        let admitted = Set(transportLog.events.prefix(boundary).map(\.id))
        try check(!source.isAccessCurrent, "Quarantined source has no current capability: " + label)
        try fails { _ = try accounts.client(for: source) }
        do { _ = try await oldClient.get("IdentityProbe"); throw CheckFailure.assertion("Retired token sent: " + label) }
        catch SourceIdentityFailure.stale { }
        var raw = URLRequest(url: oldClient.baseURL.appendingPathComponent("IdentityProbe"))
        var parts = URLComponents(url: raw.url!, resolvingAgainstBaseURL: false)!
        parts.queryItems = [.init(name: "api_key", value: "synthetic-quarantine-query")]
        raw.url = parts.url; raw.httpMethod = "POST"
        raw.httpBody = Data("synthetic-quarantine-password".utf8)
        raw.allHTTPHeaderFields = oldClient.requestHeaders(accept: "application/json")
        raw.setValue("synthetic-quarantine-proxy", forHTTPHeaderField: "X-Quarantine-Proxy")
        do { _ = try await oldClient.data(for: raw); throw CheckFailure.assertion("Retired password/proxy/query sent: " + label) }
        catch SourceIdentityFailure.stale { }
        library.reload(); library.testRouteLatencies()
        do { try await library.saveEmby(source.id, configuration: source.emby!, password: nil)
            throw CheckFailure.assertion("Unattended quarantine recovery accepted: " + label)
        } catch EmbyError.authentication { } catch SourceIdentityFailure.corrupt { }
        await Task.yield()
        try check(transportLog.events.count == boundary, "Unknown cold/runtime source admits zero new token/password/proxy/query transport calls: " + label)
        try check(http.receivedEvents.dropFirst(received).allSatisfy { admitted.contains($0.id) },
                  "Every late sink request was admitted before quarantine: " + label)
        let row: [String: Any] = ["label": label, "sourceID": source.id.uuidString,
            "namespace": source.recordNamespace ?? "",
            "retiredActivation": oldClient.operationContext?.binding.activationID.uuidString ?? "",
            "retiredRevision": oldClient.operationContext?.binding.credentialRevision.uuidString ?? "",
            "transportBoundary": boundary, "transportCount": transportLog.events.count,
            "receivedBoundary": received, "receivedCount": http.receivedEvents.count]
        var bytes = Data("IDENTITY_ADMISSION_BOUNDARY ".utf8)
        bytes.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])); bytes.append(10)
        FileHandle.standardOutput.write(bytes)
    }
    func close() {
        if traceRequestsOnClose {
            for event in transportLog.events {
                let request = event.request
                let row: [String: Any] = [
                    "fixtureID": id.uuidString, "transportOrder": event.order,
                    "id": event.id.uuidString, "sequence": event.sequence, "phase": event.phase,
                    "method": request.httpMethod ?? "GET", "url": request.url?.absoluteString ?? "",
                    "headers": request.allHTTPHeaderFields ?? [:],
                    "bodyBase64": request.httpBody?.base64EncodedString() ?? "",
                    "receivedIndex": http.receivedEvents.firstIndex { $0.id == event.id } ?? -1,
                    "capture": event.capture.flatMap { try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) } ?? NSNull()
                ]
                if let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
                   let value = String(data: data, encoding: .utf8) {
                    var bytes = Data(("IDENTITY_REQUEST " + value).utf8); bytes.append(10)
                    FileHandle.standardOutput.write(bytes)
                }
            }
            for event in transportLog.causality {
                if let data = try? JSONEncoder().encode(event),
                   var row = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    row["fixtureID"] = id.uuidString
                    var bytes = Data("IDENTITY_CAUSALITY ".utf8)
                    bytes.append((try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])) ?? Data()); bytes.append(10)
                    FileHandle.standardOutput.write(bytes)
                }
            }
        }
        for source in library.sources { accounts.authority.invalidate(source.id) }
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

extension SourceIdentityChecks {
    @MainActor static func subtitleIsolation() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        var ids: [MediaID] = []
        for (index, pair) in [("S1", "U1"), ("S1", "U2"), ("S2", "U1")].enumerated() {
            let source = try await f.save(pair.0, pair.1), id = item(source).id
            ids.append(id)
            f.defaults.set(9, forKey: "player.subtitle.delay.\(id.sourceID.uuidString).\(id.localID)")
            let delays = PlaybackSubtitleDelayStore(defaults: f.defaults)
            try check(delays.value(for: id, source: source) == 0, "Unattributed v1 Emby delay is never inherited")
            try check(delays.save(Double(index + 1), for: id, source: source), "Store each identity delay")
        }
        let original = f.library.sources[0]
        let fresh = try await f.save()
        var route = f.library.embyConfiguration(for: fresh.id)!
        route.title = "Delay nickname"; route.serverAddress = "https://s1-backup.fixture.invalid"; route.primaryRouteAddress = nil
        try await f.library.saveEmby(fresh.id, configuration: route, password: nil)
        try check(f.library.sources[0].emby?.serverAddress == fresh.emby?.serverAddress, "Editing a route is only a candidate")
        try await f.library.switchEmbyRoute(fresh.id, address: route.serverAddress, consent: .init(address: route.serverAddress, expectedActivation: f.library.sources[0].embyBinding?.activationID))
        let routed = f.library.sources[0], delays = PlaybackSubtitleDelayStore(defaults: f.defaults)
        try check(delays.value(for: item(routed).id, source: routed) == 1
            && !delays.save(59, for: item(original).id, source: original), "Real nickname/route retain delay; stale activation cannot rewrite it")
        f.restart()
        for (index, pair) in [("S1", "U1"), ("S1", "U2"), ("S2", "U1")].enumerated() {
            let source = try await f.save(pair.0, pair.1, password: "rotated")
            let delays = PlaybackSubtitleDelayStore(defaults: UserDefaults(suiteName: f.suite)!)
            try check(source.mediaID(localID: ids[index].localID) == ids[index] && delays.value(for: ids[index], source: source) == Double(index + 1),
                      "Cold reconstruction and token rotation preserve only this delay")
            try check(delays.save(0, for: ids[index], source: source) && delays.value(for: ids[index], source: source) == 0, "Explicit zero clears target delay")
        }
        let device = MediaSource(id: UUID(), name: "Device", kind: .local), id = item(device).id
        f.defaults.set(4, forKey: "player.subtitle.delay.\(id.sourceID.uuidString).\(id.localID)")
        try check(PlaybackSubtitleDelayStore(defaults: f.defaults).value(for: id, source: device) == 4, "Device delay remains compatible")
    }

    @MainActor static func sourceSaveIntegration() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let pairs = [("S1", "U1"), ("S1", "U2"), ("S2", "U1")]
        var ids: [MediaID] = []
        for (index, pair) in pairs.enumerated() {
            let source = try await f.save(pair.0, pair.1), id = item(source).id
            ids.append(id)
            try check(f.records.storedProgress(for: id) == nil && f.records.localPlayed(for: id) == nil, "Real save opens an isolated record space")
            f.records.saveProgress(for: id, position: Double(index * 10), duration: 100, context: source.operationContext)
            f.records.setLocalPlayed(index != 1, for: id, context: source.operationContext)
            f.records.record(entry(source, played: index != 1), played: index != 1, persistLocalMarker: false)
        }
        let oldSource = f.library.sources[0]
        f.restart()
        try fails { _ = try f.accounts.client(for: oldSource) }
        for (index, pair) in pairs.enumerated() {
            let source = try await f.save(pair.0, pair.1)
            let id = ids[index]
            try check(f.records.storedProgress(for: id) == Double(index * 10) && f.records.localPlayed(for: id) == (index != 1), "Three identities survive real library/account/store reconstruction")
            f.records.setLocalPlayed(nil, for: id, context: source.operationContext)
            try check(f.records.localPlayed(for: id) == nil, "Cleared played is missing, not false or another identity")
            f.records.setLocalPlayed(false, for: id, context: source.operationContext)
            f.records.clearProgress(for: id, context: source.operationContext)
            f.records.removeHistoryEntry(for: id, removing: true, context: source.operationContext)
            try check(f.records.storedProgress(for: id) == nil && f.records.entry(for: id) == nil, "Each identity clears its own progress/history")
            f.records.saveProgress(for: id, position: Double(index + 1), duration: 100, context: source.operationContext)
        }
        let a = try await f.save()
        f.records.setLocalPlayed(true, for: item(a).id, context: a.operationContext)
        f.play(a)
        let a2 = try await f.save(password: "two")
        try check(!a.isAccessCurrent && a2.recordNamespace == a.recordNamespace && f.playback.source?.operationContext === a2.operationContext,
                  "Real reauthentication resumes same identity using new current playback context")
        var renamed = f.library.embyConfiguration(for: a2.id)!
        renamed.title = "Renamed"; renamed.serverAddress = "https://s1-backup.fixture.invalid"; renamed.primaryRouteAddress = nil
        try await f.library.saveEmby(a2.id, configuration: renamed, password: nil)
        try check(f.library.sources[0].emby?.serverAddress == a2.emby?.serverAddress, "Nickname/route edit does not authorize a target")
        try await f.library.switchEmbyRoute(a2.id, address: renamed.serverAddress, consent: .init(address: renamed.serverAddress, expectedActivation: f.library.sources[0].embyBinding?.activationID))
        let current = f.library.sources[0]
        try check(current.name == "Renamed" && current.recordNamespace == a.recordNamespace && f.records.localPlayed(for: item(current).id) == true
                  && f.records.storedProgress(for: item(current).id) == 1, "Real nickname/same-server route verification retains progress and watched state")
        let authRequests = f.http.requests.filter { $0.url!.path.hasSuffix("AuthenticateByName") }
        try check(!authRequests.isEmpty && authRequests.allSatisfy { $0.value(forHTTPHeaderField: "X-Emby-Token") == nil
            && $0.value(forHTTPHeaderField: "Authorization")?.contains("UserId=") != true }, "Real login never inherits old account credentials")
    }

    @MainActor static func sourceReentryIntegration() async throws {
        for change in ["newer", "ABA", "delete", "route", "cancel", "other"] {
            let f = IdentityIntegrationFixture(); defer { f.close() }
            let a = try await f.save(), gate = Gate()
            f.http.authGate = gate
            let delayed = Task { try await f.library.saveEmby(a.id, configuration: f.configuration(), password: "late", consent: .init(address: f.configuration().primaryRoute, expectedActivation: a.embyBinding?.activationID, proxyHeaders: f.configuration().customHeaders)) }
            await gate.waitForEntry()
            switch change {
            case "newer", "ABA":
                _ = try await f.save("S1", "U2")
                if change == "ABA" { _ = try await f.save(password: "new-current") }
            case "delete": f.library.remove(a.id)
            case "route": try await f.library.switchEmbyRoute(a.id, address: "https://s1-backup.fixture.invalid", consent: .init(address: "https://s1-backup.fixture.invalid", expectedActivation: f.library.sources[0].embyBinding?.activationID))
            case "cancel": delayed.cancel()
            default: try await f.library.saveEmby(nil, configuration: f.configuration("S2", "U2"), password: "other", consent: .init(address: f.configuration("S2", "U2").primaryRoute, proxyHeaders: f.configuration("S2", "U2").customHeaders))
            }
            let before = try SourceSnapshotStorage(storage: f.storage).load()
            gate.open()
            let result = await delayed.result
            if change == "other" {
                try result.get()
                try check(f.library.sources.count == 2, "Real late save merges into latest sources rather than replacing other source edits")
            } else {
                if case .success = result { throw CheckFailure.assertion("Real stale/cancelled save committed: " + change) }
                let after = try SourceSnapshotStorage(storage: f.storage).load()
                try check(after == before, "Rejected callback preserves committed configuration, binding and exact slot pointer")
                if let active = f.library.sources.first { _ = try f.accounts.client(for: active) }
            }
        }
    }

    @MainActor static func sourceABAIntegration() async throws {
        for aba in [false, true] {
            let f = IdentityIntegrationFixture(); defer { f.close() }
            let a = try await f.save(), gate = Gate()
            f.play(a)
            let oldWork = f.playback.capture()!, preload = f.playback.capture(target: item(a, "next").id)!
            let client = try f.accounts.client(for: a)
            let originalToken = client.token
            f.http.probeGate = gate
            var stale = item(a); stale.isPlayed = false
            let delayedItem = stale
            let delayed = Task { () -> Bool in
                _ = try? await client.get("IdentityProbe")
                f.records.saveProgress(for: item(a).id, position: 99, duration: 100, context: a.operationContext)
                return f.playback.publish(delayedItem, work: oldWork)
            }
            await gate.waitForEntry()
            let b = try await f.save("S1", "U2")
            try check(f.playback.currentItem == nil && f.playback.queue.isEmpty, "Different real activation synchronously retires current playback state")
            f.play(b, played: true)
            let bClient = try f.accounts.client(for: b)
            _ = try await bClient.get("IdentityProbe")
            f.records.saveProgress(for: item(b).id, position: 20, duration: 100, context: b.operationContext)
            let current = aba ? try await f.save(password: "current-A") : b
            if aba { f.play(current, played: true) }
            try fails { _ = try f.accounts.client(for: a) }
            delayed.cancel(); gate.open()
            let accepted = await delayed.value
            try check(!accepted, "Ignored cancellation cannot roll back actual current playback state")
            try check(f.playback.currentItem?.isPlayed == true && f.playback.source?.operationContext === current.operationContext
                      && !f.playback.accepts(preload) && f.playback.canRestore,
                      "Old work cannot preload/restore through A-B or A-B-A; current work remains restorable")
            try check(f.records.storedProgress(for: item(a).id) == nil && f.records.storedProgress(for: item(b).id) == 20, "Late source writes rejected while B independently writes")
            let requests = f.http.requests.filter { $0.url!.path.hasSuffix("IdentityProbe") }
            try check(requests.count == 2 && requests[0].url?.host == "s1.fixture.invalid"
                && requests[0].value(forHTTPHeaderField: "X-Emby-Token") == originalToken
                && requests[0].value(forHTTPHeaderField: "Authorization")?.contains("UserId=\"U1\"") == true
                && requests[0].value(forHTTPHeaderField: "X-Fixture") == "S1/U1"
                && requests[1].value(forHTTPHeaderField: "Authorization")?.contains("UserId=\"U2\"") == true,
                "Actual production client sends URL, UserId, token and custom headers from one immutable identity snapshot")
            let acquisition = Gate(), captured = f.library.sources[0]
            let acquiringRepository = EmbyRepository(clientProvider: { source in
                await acquisition.hold()
                return try f.accounts.client(for: source)
            })
            let waiting = Task { try await acquiringRepository.search(for: captured, query: "acquisition-probe") }
            await acquisition.waitForEntry()
            let originalUser = captured.emby!.userID!
            _ = try await f.save("S1", originalUser == "U1" ? "U2" : "U1")
            if aba { _ = try await f.save("S1", originalUser, password: "newest") }
            acquisition.open()
            if case .success = await waiting.result { throw CheckFailure.assertion("Real provider upgraded an old source after its await") }
            try check(!f.http.requests.contains { request in
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains {
                    $0.name == "SearchTerm" && $0.value == "acquisition-probe"
                } == true
            }, "Production provider checks around its actual await and real account client before any old request is sent")
        }
    }

    @MainActor static func sourceFailureIntegration() async throws {
        let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
        f.traceRequestsOnClose = true
        let a = try await f.save()
        f.play(a)
        let original = values.values[SourceSnapshotStorage.key], oldSlots = f.vault.records
        f.vault.failAdd = true
        do { _ = try await f.save("S1", "U2"); throw CheckFailure.assertion("Vault fault accepted") } catch CheckFailure.injected { }
        try check(values.values[SourceSnapshotStorage.key] == original && f.vault.records == oldSlots && f.playback.source?.isAccessCurrent == true,
                  "Real save precommit failure keeps old source, credentials and current playback")
        f.vault.failAdd = false
        values.beforeWrite = { key, _ in if key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
        do { _ = try await f.save("S1", "U2"); throw CheckFailure.assertion("Snapshot fault accepted") } catch SourceIdentityFailure.storage { }
        values.beforeWrite = nil
        try check(values.values[SourceSnapshotStorage.key] == original && f.library.sources[0].embyBinding == a.embyBinding, "Orphan candidate never changes active pointer")
        f.failCheckpoint = true
        do { _ = try await f.save(); throw CheckFailure.assertion("Failed playback checkpoint accepted") } catch CheckFailure.injected { }
        f.failCheckpoint = false
        try check(f.library.sources[0].isAccessCurrent && f.playback.currentItem != nil, "Checkpoint failure aborts real activation")
        values.afterWrite = { key, _ in if key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
        let b = try await f.save("S1", "U2")
        try check(b.isAccessCurrent && !a.isAccessCurrent && f.playback.currentItem == nil, "Postwrite error resolves complete new commit and retires old playback")
        values.afterWrite = nil
        f.restart()
        try check(f.library.sources[0].embyBinding == b.embyBinding && (try f.accounts.client(for: f.library.sources[0])).userID == "U2", "Cold real source restores exact committed revision")
        f.http.missingAuthentication = true
        do { _ = try await f.save(); throw CheckFailure.assertion("Missing authentication fields accepted") } catch EmbyError.authentication { }
        f.http.missingAuthentication = false
        try check(f.library.sources[0].embyBinding == b.embyBinding, "Missing fields preserve prior identity")
        let retiredClient = try f.accounts.client(for: f.library.sources[0])
        var inaccessible = false
        values.beforeRead = { key in if inaccessible && key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
        values.afterWrite = { key, _ in if key == SourceSnapshotStorage.key { inaccessible = true; throw CheckFailure.injected } }
        do { _ = try await f.save(); throw CheckFailure.assertion("Uncertain result accepted") } catch SourceIdentityFailure.uncertain { }
        try check(f.library.storageFailed && !f.library.sources[0].isAccessCurrent, "Real unknown commit fails closed")
        let admissionBoundary = f.transportLog.events.count
        inaccessible = false; values.beforeRead = nil; values.afterWrite = nil
        f.restart()
        let quarantined = f.library.sources[0]
        try check(!quarantined.isAccessCurrent && quarantined.emby?.userID == "U1", "Readable candidate remains quarantined until explicit recovery")
        try await f.assertQuarantined(quarantined, oldClient: retiredClient, boundary: admissionBoundary, label: "main-save/cold-unknown")
        _ = try await f.save(password: "explicit-after-unknown-save")
        f.restart()
        try check(f.library.sources[0].isAccessCurrent && f.library.sources[0].emby?.userID == "U1", "Later cold read restores complete candidate, never a latest-token guess")
        let guest = try await f.save("S1", "", password: "")
        f.records.saveProgress(for: item(guest).id, position: 40, duration: 100, context: guest.operationContext)
        f.records.setLocalPlayed(true, for: item(guest).id, context: guest.operationContext)
        try check(guest.isAccessCurrent && !guest.hasPersonalIdentity && f.records.storedProgress(for: item(guest).id) == nil
            && f.records.localPlayed(for: item(guest).id) == nil, "Real guest authentication has no personal namespace writes")
        let guest2 = try await f.save("S1", "", password: "")
        try check(guest2.recordNamespace != guest.recordNamespace && !guest.isAccessCurrent, "Real guest activation never shares a previous guest nonce")
        let (legacyValues, _, _, emby) = try legacyFixture(), legacy = IdentityIntegrationFixture(storage: legacyValues)
        defer { legacy.close() }
        try await legacy.library.saveEmby(emby.id, configuration: legacy.configuration(), password: "new-auth", consent: .init(address: legacy.configuration().primaryRoute, proxyHeaders: legacy.configuration().customHeaders))
        let authenticated = legacy.library.sources.first { $0.id == emby.id }!
        try check(legacy.records.legacyHistory.count == 1 && legacy.records.storedProgress(for: item(authenticated).id) == nil,
                  "Real legacy reauthentication cannot claim old Emby progress/history")
        try await sourceCommitInterruptionChecks(operation: "save")
        try await sourceCommitInterruptionChecks(operation: "persist")
    }

    @MainActor static func migrationIntegrationMatrix() async throws {
        for ambiguity in ["unknown", "duplicate", "kind-conflict"] {
            let (values, local, photos, emby) = try legacyFixture()
            let history = try JSONDecoder().decode([PlaybackHistoryEntry].self, from: values.values["player.history.v1"]!)
            let evidence: [MediaSource]
            if ambiguity == "unknown" { evidence = [photos, emby] }
            else if ambiguity == "duplicate" { evidence = [local, local, photos, emby] }
            else { evidence = [MediaSource(id: local.id, name: "Conflicting kind", kind: .photos), photos, emby] }
            values.values["sources.snapshot.v1"] = try JSONEncoder().encode(SourceSnapshot(sources: evidence))
            let raw = values.values
            let migrated = PlaybackRecordArchive(storage: values)
            try check(!migrated.value.history.contains { $0.mediaID == history[0].mediaID }
                && migrated.value.legacyHistory.contains { $0.mediaID == history[0].mediaID }, "Ambiguous device evidence never authorizes records: " + ambiguity)
            for (key, bytes) in raw { try check(values.values[key] == bytes, "Ambiguous original retained") }
        }
        for key in PlaybackRecordArchive.legacyKeys + [PlaybackRecordArchive.key] {
            let (values, _, _, _) = try legacyFixture(), raw = values.values
            values.beforeRead = { candidate in if candidate == key { throw CheckFailure.injected } }
            let failed = PlaybackRecordArchive(storage: values)
            try check(failed.recoveryRequired && values.values[PlaybackRecordArchive.key] == nil, "Every initial input read failure blocks completion")
            for (key, bytes) in raw { try check(values.values[key] == bytes, "Read failure preserves original") }
            values.beforeRead = nil
            let recovered = PlaybackRecordArchive(storage: values), bytes = values.values[PlaybackRecordArchive.key]
            let repeated = PlaybackRecordArchive(storage: values)
            try check(!recovered.recoveryRequired && repeated.value.history.count == 2 && values.values[PlaybackRecordArchive.key] == bytes, "Read failure retry and restart are idempotent")
        }
        for key in [PlaybackRecordArchive.stagedKey, PlaybackRecordArchive.key] {
            for truncate in [false, true] {
                let (values, _, _, _) = try legacyFixture(), raw = values.values
                var unreadable = false
                values.beforeRead = { candidate in if unreadable && candidate == key { throw CheckFailure.injected } }
                values.afterWrite = { candidate, _ in
                    if candidate == key {
                        if truncate { values.values[key] = Data([0, 255, 1]) }
                        else { unreadable = true }
                        throw CheckFailure.injected
                    }
                }
                let interrupted = PlaybackRecordArchive(storage: values)
                try check(interrupted.recoveryRequired, "Truncated/unreadable migration commit is never accepted")
                for (key, bytes) in raw { try check(values.values[key] == bytes, "Every interrupted stage preserves all original inputs") }
                unreadable = false; values.beforeRead = nil; values.afterWrite = nil
                let cold = PlaybackRecordArchive(storage: values)
                if key == PlaybackRecordArchive.key && truncate {
                    try check(cold.recoveryRequired && values.values[key] == Data([0, 255, 1]) && values.values[PlaybackRecordArchive.stagedKey] != nil,
                              "Corrupt final remains preserved and blocked; complete staged recovery input remains available")
                } else {
                    try check(!cold.recoveryRequired && cold.value.history.count == 2, "Recoverable interruption reopens one complete migration")
                }
            }
        }
    }

    @MainActor static func imageCacheIntegration() async throws {
        let f = IdentityIntegrationFixture(); defer { f.close() }
        let a = try await f.save(), gate = Gate()
        f.http.inventoryGate = gate
        let delayed = Task { await f.repository.screenshotURLs(for: item(a), source: a) }
        await gate.waitForEntry()
        _ = try await f.save("S1", "U2")
        let a2 = try await f.save(password: "new-A")
        f.http.imageIndex = 2
        gate.open()
        let stale = await delayed.value
        try check(stale.isEmpty, "Actual image cache commit rejects A1 after precheck and ABA")
        let current = await f.repository.screenshotURLs(for: item(a2), source: a2)
        try check(current.count == 1 && current[0].lastPathComponent == "2", "A2 fetches its inventory instead of consuming A1 stale cache write")
        let count = f.http.requests.filter { $0.url!.path.hasSuffix("/Images") }.count
        _ = await f.repository.screenshotURLs(for: item(a2), source: a2)
        try check(f.http.requests.filter { $0.url!.path.hasSuffix("/Images") }.count == count && count == 2, "Valid cache still reuses same-identity inventory")
    }
}
