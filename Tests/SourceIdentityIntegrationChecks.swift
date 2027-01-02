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
    func traceRecoveryEvidence(_ label: String, values: MemoryValues) throws {
        let raw = values.values.filter { $0.key == SourceSnapshotStorage.key
            || $0.key.hasPrefix("sources.commitIntent.v1/") || $0.key.hasPrefix("sources.revocation.v1/") }
        // This harness contains only synthetic fixture accounts, never a user's Keychain.
        let slots = try vault.records.mapValues { try JSONEncoder().encode($0).base64EncodedString() }
        let row: [String: Any] = ["fixtureID": id.uuidString, "label": label,
                                  "rawValuesBase64": raw.mapValues { $0.base64EncodedString() }, "syntheticSlotsBase64": slots,
                                  "sourceAdmission": library.sources.map { ["sourceID": $0.id.uuidString, "active": $0.isAccessCurrent] as [String: Any] }]
        var bytes = Data("IDENTITY_RECOVERY_STORAGE ".utf8)
        bytes.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])); bytes.append(10)
        FileHandle.standardOutput.write(bytes)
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
        try await conservativeRecoveryChecks()
        try await coldCredentialEvidenceChecks()
        try await recoveryStorageFaultChecks()
        try await sourceIntentResolutionChecks()
        try await sourceCommitInterruptionChecks(operation: "save")
        try await sourceCommitInterruptionChecks(operation: "persist")
    }

    @MainActor static func conservativeRecoveryChecks() async throws {
        let protection = AppLock.shared.protectsSources
        AppLock.shared.protectsSources = false // Keep every source visible while testing its network gate.
        defer { AppLock.shared.protectsSources = protection }
        for fault in ["confirmed", "missing-intent", "corrupt-intent", "prepared", "missing-marker", "corrupt-marker",
                      "mismatched-marker", "legacy-nil-missing-intent", "legacy-nil-terminal", "missing-grant",
                      "terminal-other-principal", "terminal-self-predecessor", "terminal-no-accepted",
                      "intent-other-source", "intent-version", "marker-other-source", "intent-unreadable", "marker-unreadable"] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            let a = try await f.settledSave(), oldClient = try f.accounts.client(for: a), mediaID = item(a).id
            f.records.saveProgress(for: mediaID, position: 42, duration: 100, context: a.operationContext)
            f.records.setLocalPlayed(true, for: mediaID, context: a.operationContext)
            f.records.record(entry(a), played: true, persistLocalMarker: false)
            let key = SourceCommitIntentStorage.key(a.id), marker = SourceRevocationStorage.key(a.id)
            var snapshot = try SourceSnapshotStorage(storage: values).load()!
            var intent = try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: values.values[key]!)
            if fault.hasPrefix("legacy-nil") {
                let binding = EmbySourceBinding(identity: a.embyBinding!.identity)
                snapshot.sources[0].embyBinding = binding
                let old = try f.vault.read(slot: "v2/\(a.id)/\(a.embyBinding!.credentialRevision)")!
                try f.vault.add(.init(sourceID: a.id, binding: binding, token: old.token, deviceID: old.deviceID,
                                     customHeaders: old.customHeaders, endpoint: old.endpoint, routeAuthorizationID: old.routeAuthorizationID))
                intent.accepted = SourceCommitIntentStorage.Reference(snapshot.sources[0])
                values.values[marker] = nil
            }
            if fault == "missing-grant" { snapshot.sources[0].emby?.routeAuthorization = nil }
            if fault == "prepared" { intent.phase = .prepared; intent.accepted = nil }
            if fault == "terminal-no-accepted" { intent.accepted = nil }
            if fault == "terminal-other-principal" {
                var other = a; other.embyBinding = EmbySourceBinding(identity: try EmbyIdentity(serverID: "S1", userID: "U2"), revocationID: a.embyBinding?.revocationID)
                intent.accepted = SourceCommitIntentStorage.Reference(other)
            }
            if fault == "terminal-self-predecessor" {
                intent = .init(sourceID: a.id, operationID: intent.operationID, predecessor: intent.operationID,
                               snapshotCommitID: snapshot.commitID, phase: .target, accepted: SourceCommitIntentStorage.Reference(a))
            }
            values.values[key] = try JSONEncoder().encode(intent)
            if fault == "intent-other-source" || fault == "intent-version" {
                var object = try JSONSerialization.jsonObject(with: values.values[key]!) as! [String: Any]
                if fault == "intent-other-source" { object["sourceID"] = UUID().uuidString }
                else { object["version"] = 999 }
                values.values[key] = try JSONSerialization.data(withJSONObject: object)
            }
            if ["missing-intent", "legacy-nil-missing-intent"].contains(fault) { values.values[key] = nil }
            if fault == "corrupt-intent" { values.values[key] = Data("corrupt-intent".utf8) }
            if fault == "missing-marker" { values.values[marker] = nil }
            if fault == "corrupt-marker" { values.values[marker] = Data("corrupt-marker".utf8) }
            if fault == "marker-other-source" {
                var object = try JSONSerialization.jsonObject(with: values.values[marker]!) as! [String: Any]
                object["sourceID"] = UUID().uuidString
                values.values[marker] = try JSONSerialization.data(withJSONObject: object)
            }
            if fault == "mismatched-marker" { try SourceRevocationStorage(storage: values).revoke(a.id) }
            if fault.hasPrefix("legacy-nil") || fault == "missing-grant" {
                values.values[SourceSnapshotStorage.key] = try JSONEncoder().encode(snapshot)
            }
            let original = values.values, slots = f.vault.records
            let copy = MemoryValues(); copy.values = original
            copy.beforeRead = { read in
                if fault == "intent-unreadable" && read == key || fault == "marker-unreadable" && read == marker { throw CheckFailure.injected }
            }
            let cold = IdentityIntegrationFixture(storage: copy); defer { cold.close() }
            cold.defaults.set([a.id.uuidString], forKey: "sources.protectedIDs.v1")
            cold.vault.records = slots; cold.restart()
            let restored = cold.library.sources[0]
            try cold.traceRecoveryEvidence("Q6/before/" + fault, values: copy)
            if fault == "confirmed" {
                try check(restored.isAccessCurrent, "Complete terminal, nonnil marker, grant and exact slot restore without guessing")
                _ = try cold.accounts.client(for: restored)
                continue
            }
            f.accounts.authority.invalidate(a.id)
            try await cold.assertQuarantined(restored, oldClient: oldClient, boundary: 0, label: "recovery-evidence/" + fault)
            try fails { _ = try SourceCommitIntentStorage(storage: copy).prepare(a.id, old: restored, target: UUID(), explicitRecovery: false) }
            try check(copy.values == original && cold.vault.records == slots && cold.library.protectedSourceIDs.contains(a.id)
                && cold.records.storedProgress(for: mediaID) == 42 && cold.records.localPlayed(for: mediaID) == true
                && cold.records.entry(for: mediaID) != nil, "Isolation preserves raw bytes, protection, exact slots and personal records: " + fault)
            copy.beforeRead = nil
            let renewed = try await cold.save(password: "explicit-recovery-evidence")
            try check(renewed.isAccessCurrent && renewed.recordNamespace == a.recordNamespace
                && renewed.embyBinding?.revocationID != nil && renewed.embyBinding?.credentialRevision != a.embyBinding?.credentialRevision,
                      "Only explicit authenticated reliable recovery establishes a new grant: " + fault)
            cold.restart()
            try check(cold.library.sources[0].isAccessCurrent && slots.allSatisfy { cold.vault.records[$0.key] == $0.value }
                && cold.records.storedProgress(for: mediaID) == 42 && cold.library.protectedSourceIDs.contains(a.id),
                      "Confirmed recovery alone survives a new account/library/cache reconstruction: " + fault)
            try cold.traceRecoveryEvidence("Q6/after/" + fault, values: copy)
        }
    }

    @MainActor static func coldCredentialEvidenceChecks() async throws {
        for fault in ["missing-slot", "slot-read", "grant-id", "endpoint", "binding", "source"] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            let a = try await f.settledSave(), client = try f.accounts.client(for: a), originalSlots = f.vault.records
            let slot = "v2/\(a.id)/\(a.embyBinding!.credentialRevision)", old = originalSlots["v2/\(a.id)/\(a.embyBinding!.credentialRevision)"]!
            let copy = MemoryValues(); copy.values = values.values
            let cold = IdentityIntegrationFixture(storage: copy); defer { cold.close() }
            cold.vault.records = originalSlots
            if fault == "missing-slot" { cold.vault.records[slot] = nil }
            else if fault == "slot-read" { cold.vault.failRead = true }
            else {
                cold.vault.records[slot] = .init(sourceID: fault == "source" ? UUID() : old.sourceID,
                    binding: fault == "binding" ? old.binding.renewingActivation() : old.binding, token: old.token,
                    deviceID: old.deviceID, customHeaders: old.customHeaders,
                    endpoint: fault == "endpoint" ? (try EmbyEndpoint("https://s1-other.fixture.invalid")) : old.endpoint,
                    routeAuthorizationID: fault == "grant-id" ? UUID() : old.routeAuthorizationID)
            }
            cold.restart(); f.accounts.authority.invalidate(a.id)
            try await cold.assertQuarantined(cold.library.sources[0], oldClient: client, boundary: 0, label: "exact-slot/" + fault)
            try check(copy.values == values.values, "Unavailable or conflicting exact credential evidence never rewrites the source")
            cold.vault.failRead = false
            copy.beforeWrite = { key, _ in if key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
            do { _ = try await cold.save(password: "explicit-slot-recovery"); throw CheckFailure.assertion("Snapshot-before recovery accepted") }
            catch SourceIdentityFailure.storage { }
            copy.beforeWrite = nil
            // Repairing availability does not let a failed recovery turn an inactive old principal into abortOld authority.
            for (key, record) in originalSlots { cold.vault.records[key] = record }
            let boundary = cold.transportLog.events.count
            cold.restart()
            try await cold.assertQuarantined(cold.library.sources[0], oldClient: client, boundary: boundary, label: "exact-slot/failed-recovery/" + fault)
            try cold.traceRecoveryEvidence("Q6/exact-slot/" + fault, values: copy)
            _ = try await cold.save(password: "reliable-explicit-slot-recovery")
            cold.restart()
            try check(cold.library.sources[0].isAccessCurrent && originalSlots.allSatisfy { cold.vault.records[$0.key] == $0.value },
                      "Only complete new explicit recovery restores the exact credential grant")
        }
    }

    @MainActor static func recoveryStorageFaultChecks() async throws {
        for fault in ["authentication", "marker-read", "marker-before", "marker-after", "marker-third", "vault", "snapshot-before", "terminal-before"] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            let a = try await f.settledSave(), oldClient = try f.accounts.client(for: a)
            let key = SourceCommitIntentStorage.key(a.id), marker = SourceRevocationStorage.key(a.id)
            values.values[key] = nil; values.values[marker] = nil
            let raw = values.values[SourceSnapshotStorage.key], slots = f.vault.records
            f.restart()
            f.http.missingAuthentication = fault == "authentication"
            f.vault.failAdd = fault == "vault"
            values.beforeRead = { read in if fault == "marker-read" && read == marker { throw CheckFailure.injected } }
            values.beforeWrite = { written, bytes in
                if fault == "marker-before" && written == marker || fault == "snapshot-before" && written == SourceSnapshotStorage.key { throw CheckFailure.injected }
                if fault == "terminal-before" && written == key,
                   try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes).phase != .prepared { throw CheckFailure.injected }
            }
            values.afterWrite = { written, _ in
                if written == marker && fault == "marker-after" { throw CheckFailure.injected }
                if written == marker && fault == "marker-third" { values.values[marker] = Data("unconfirmed-marker".utf8) }
            }
            let outcome = await Task { try await f.save("S1", "U2", password: "explicit-new-principal") }.result
            if fault == "marker-after" {
                let renewed = try outcome.get()
                try check(renewed.isAccessCurrent && renewed.emby?.userID == "U2", "Complete marker readback accepts write-then-throw")
            } else {
                if case .success = outcome { throw CheckFailure.assertion("Unreliable explicit recovery accepted: " + fault) }
                try check(!f.library.sources[0].isAccessCurrent && !a.isAccessCurrent, "Failed explicit authentication/storage never revives the old or new principal")
                if fault != "terminal-before" { try check(values.values[SourceSnapshotStorage.key] == raw, "Precommit recovery failure preserves original source bytes") }
                if ["authentication", "marker-read", "marker-before", "marker-third", "vault"].contains(fault) {
                    try check(f.vault.records == slots, "Authentication/marker/vault failure does not publish or add a candidate slot")
                }
            }
            values.beforeRead = nil; values.beforeWrite = nil; values.afterWrite = nil
            f.vault.failAdd = false; f.http.missingAuthentication = false
            let boundary = f.transportLog.events.count
            try f.traceRecoveryEvidence("Q6/recovery-failure/" + fault, values: values)
            f.restart()
            if fault != "marker-after" {
                try await f.assertQuarantined(f.library.sources[0], oldClient: oldClient, boundary: boundary, label: "recovery-failure/" + fault)
                _ = try await f.save(password: "reliable-explicit-retry")
                f.restart()
            }
            try check(f.library.sources[0].isAccessCurrent && slots.allSatisfy { f.vault.records[$0.key] == $0.value }, "Explicit retry retains every prior exact slot")
        }
    }

    @MainActor static func sourceIntentResolutionChecks() async throws {
        // Exercise partial multi-source operations and terminal faults without a runtime marker masking the cold evidence.
        for fault in ["prepare-second-before", "prepare-second-third", "target-second-before", "target-second-read",
                      "target-second-third", "abort-second-before", "abort-second-read", "abort-second-third",
                      "prepare-second-first-abort-before", "prepare-second-first-abort-read", "prepare-second-first-abort-third"] {
            let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
            let a = try await f.settledSave(), config = f.configuration("S2", "U2")
            try await f.library.saveEmby(nil, configuration: config, password: "explicit-second-source", consent: .init(address: config.primaryRoute))
            let b = f.library.sources.first { $0.id != a.id }!, key = SourceCommitIntentStorage.key(b.id)
            let snapshots = SourceSnapshotStorage(storage: values), old = values.values[SourceSnapshotStorage.key], slots = f.vault.records
            let firstKey = SourceCommitIntentStorage.key(a.id)
            let partialAbort = fault.hasPrefix("prepare-second-first-abort")
            try f.traceRecoveryEvidence("Q6/multi-source-before/" + fault, values: values)
            var unreadable = false
            values.beforeWrite = { written, bytes in
                if written == SourceSnapshotStorage.key && fault.hasPrefix("abort") { throw CheckFailure.injected }
                if partialAbort && written == firstKey,
                   try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes).phase == .abortOld,
                   fault.hasSuffix("before") { throw CheckFailure.injected }
                if written == key {
                    let prepared = try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes).phase == .prepared
                    if (fault == "prepare-second-before" || partialAbort) && prepared
                        || fault.hasSuffix("before") && fault != "prepare-second-before" && !prepared { throw CheckFailure.injected }
                }
            }
            values.afterWrite = { written, bytes in
                guard written == (partialAbort ? firstKey : key) else { return }
                let prepared = try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes).phase == .prepared
                if fault == "prepare-second-third" && prepared || fault.hasSuffix("third") && !prepared { values.values[written] = Data("conflicting-intent".utf8) }
                if fault.hasSuffix("read") && !prepared { unreadable = true; throw CheckFailure.injected }
            }
            values.beforeRead = { read in if read == (partialAbort ? firstKey : key) && unreadable { throw CheckFailure.injected } }
            do { try snapshots.commit(SourceSnapshot(sources: f.library.sources, selectedID: a.id), guarding: [a.id, b.id]); throw CheckFailure.assertion("Partial intent operation accepted: " + fault) }
            catch SourceIdentityFailure.storage { try check(fault == "prepare-second-before", "Only completely confirmed abort reports storage failure") }
            catch SourceIdentityFailure.uncertain { try check(fault != "prepare-second-before", "Unresolved partial operation reports uncertainty") }
            values.beforeRead = nil; values.beforeWrite = nil; values.afterWrite = nil
            let firstPermitted = fault != "prepare-second-third" && (!partialAbort || fault.hasSuffix("read"))
            let secondPermitted = fault == "prepare-second-before" || fault.hasSuffix("read") || partialAbort
            try check(((try? snapshots.permitsColdRestore(a)) == true) == firstPermitted, "First source uses its own confirmed terminal: " + fault)
            try check(((try? snapshots.permitsColdRestore(b)) == true) == secondPermitted, "Second source requires its own complete terminal: " + fault)
            if fault.hasPrefix("prepare") || fault.hasPrefix("abort") { try check(values.values[SourceSnapshotStorage.key] == old, "Prepare/abort faults preserve exact old snapshot") }
            let copy = MemoryValues(); copy.values = values.values
            try f.traceRecoveryEvidence("Q6/multi-source/" + fault, values: values)
            let cold = IdentityIntegrationFixture(storage: copy); defer { cold.close() }
            cold.vault.records = slots; cold.restart()
            try check(cold.library.sources.first { $0.id == a.id }?.isAccessCurrent == firstPermitted
                && cold.library.sources.first { $0.id == b.id }?.isAccessCurrent == secondPermitted, "Cold source admission follows individual reliable terminal evidence: " + fault)
            try cold.traceRecoveryEvidence("Q6/multi-source-cold/" + fault, values: copy)
            if !firstPermitted { try fails { _ = try cold.accounts.client(for: cold.library.sources.first { $0.id == a.id }!) } }
            if !secondPermitted { try fails { _ = try cold.accounts.client(for: cold.library.sources.first { $0.id == b.id }!) } }
            if !firstPermitted && !secondPermitted {
                cold.library.reload(); cold.library.testRouteLatencies(); await Task.yield()
                try check(cold.transportLog.events.isEmpty, "Partially prepared/corrupt cold sources admit zero transport calls")
            }
            try check(cold.vault.records == slots && copy.values == values.values, "Inspection retains all partial evidence and exact slots")
        }
        let values = MemoryValues(), f = IdentityIntegrationFixture(storage: values); defer { f.close() }
        let a = try await f.settledSave(), key = SourceCommitIntentStorage.key(a.id), a1 = values.values[key]!
        var stalePrepared: SourceCommitIntentStorage.Intent?
        values.afterWrite = { written, bytes in
            if written == key {
                let intent = try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes)
                if intent.phase == .prepared { stalePrepared = intent }
            }
        }
        _ = try await f.save("S1", "U2")
        values.afterWrite = nil
        let currentHead = values.values[key], intents = SourceCommitIntentStorage(storage: values)
        try fails { try intents.resolve(stalePrepared!, accepted: a, target: true) }
        try fails { try intents.resolve(JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: a1), accepted: a, target: false) }
        try check(values.values[key] == currentHead, "A late prepared or terminal resolver cannot replace a newer confirmed operation")
        var cut: [String: Data]?
        values.afterWrite = { written, _ in
            if written == SourceSnapshotStorage.key { values.values[key] = a1; cut = values.values }
        }
        do { _ = try await f.save(password: "explicit-A3"); throw CheckFailure.assertion("Persisted A1 terminal replaced the prepared A3 operation") }
        catch SourceIdentityFailure.uncertain { }
        values.afterWrite = nil
        try check(values.values[key] == a1 && !f.library.sources[0].isAccessCurrent, "Resolve refuses to overwrite a conflicting operation across A-B-A")
        try f.traceRecoveryEvidence("Q6/persistent-ABA", values: values)
        let copy = MemoryValues(); copy.values = cut!
        let cold = IdentityIntegrationFixture(storage: copy); defer { cold.close() }
        cold.vault.records = f.vault.records; cold.restart()
        try check(cold.library.sources[0].recordNamespace == a.recordNamespace && !cold.library.sources[0].isAccessCurrent,
                  "Same namespace is insufficient when the saved activation, credential revision and grant are from another operation")
        try cold.traceRecoveryEvidence("Q6/persistent-ABA-cold", values: copy)
        cold.library.reload(); cold.library.testRouteLatencies(); await Task.yield()
        try check(cold.transportLog.events.isEmpty, "Persisted conflicting A1/A3 evidence never admits a new request")
    }

    @MainActor static func isolatedRecoveryFailureChecks(operation: String, phase: String, stored: [String: Data],
                                                         slots: [String: EmbyCredentialRecord], oldClient: EmbyAPIClient) async throws {
        let protection = AppLock.shared.protectsSources
        AppLock.shared.protectsSources = false
        defer { AppLock.shared.protectsSources = protection }
        for fault in ["snapshot-before", "snapshot-old-after", "snapshot-third", "abort-before", "abort-read",
                      "abort-third", "target-before", "target-read", "target-third", "target-after"] {
            let copy = MemoryValues(); copy.values = stored
            let f = IdentityIntegrationFixture(storage: copy); defer { f.close() }
            f.defaults.set([f.library.sources[0].id.uuidString], forKey: "sources.protectedIDs.v1")
            f.vault.records = slots; f.restart()
            let isolated = f.library.sources[0], key = SourceCommitIntentStorage.key(isolated.id)
            let markerKey = SourceRevocationStorage.key(isolated.id), raw = copy.values[SourceSnapshotStorage.key]
            let marker = try SourceRevocationStorage(storage: copy).current(isolated.id)
            try check(marker != nil && marker == isolated.embyBinding?.revocationID && !isolated.isAccessCurrent,
                      "N02 starts with complete nonnil matching marker, exact slots and a real prepared cold cut")
            var third = try SourceSnapshotStorage(storage: copy).load()!; third.commitID = UUID()
            let thirdBytes = try JSONEncoder().encode(third)
            var unreadable = false
            copy.beforeWrite = { written, bytes in
                // The independent intent must carry isolation even when the later marker cannot change.
                if written == markerKey { throw CheckFailure.injected }
                if written == SourceSnapshotStorage.key && (fault == "snapshot-before" || fault.hasPrefix("abort-")) { throw CheckFailure.injected }
                if written == key {
                    let value = try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes)
                    if fault == "abort-before" && value.phase == .abortOld || fault == "target-before" && value.phase == .target { throw CheckFailure.injected }
                }
            }
            copy.afterWrite = { written, bytes in
                if written == SourceSnapshotStorage.key {
                    if fault == "snapshot-old-after" { copy.values[written] = raw; throw CheckFailure.injected }
                    if fault == "snapshot-third" { copy.values[written] = thirdBytes }
                    if fault == "target-after" { throw CheckFailure.injected }
                }
                if written == key {
                    let value = try JSONDecoder().decode(SourceCommitIntentStorage.Intent.self, from: bytes)
                    if value.phase != .prepared {
                        if fault.hasSuffix("read") { unreadable = true; throw CheckFailure.injected }
                        if fault.hasSuffix("third") && fault != "snapshot-third" { copy.values[key] = Data("corrupt-terminal".utf8) }
                        if fault == "target-after" { throw CheckFailure.injected }
                    }
                }
            }
            copy.beforeRead = { read in if read == key && unreadable { throw CheckFailure.injected } }
            let outcome = await Task { try await f.save("S1", "U2", password: "explicit-isolated-recovery") }.result
            let label = operation + "/" + phase + "/" + fault
            if fault == "target-after" {
                let restored = try outcome.get()
                try check(restored.isAccessCurrent && restored.embyBinding != isolated.embyBinding, "Exact target plus terminal readback accepts write-then-throw: " + label)
            } else {
                if case .success = outcome { throw CheckFailure.assertion("Isolated recovery failure accepted: " + label) }
                try await f.assertQuarantined(f.library.sources[0], oldClient: oldClient, boundary: f.transportLog.events.count, label: "N02/runtime/" + label)
                if ["snapshot-before", "snapshot-old-after", "abort-before", "abort-read", "abort-third"].contains(fault) {
                    try check(copy.values[SourceSnapshotStorage.key] == raw, "Exact old bytes remain preserved after failed recovery: " + label)
                }
            }
            copy.beforeRead = nil; copy.beforeWrite = nil; copy.afterWrite = nil
            try f.traceRecoveryEvidence("N02/failed-recovery/" + label, values: copy)
            try check(try SourceRevocationStorage(storage: copy).current(isolated.id) == marker, "N02 outcome is not masked by changing the existing marker")
            let rebuiltValues = MemoryValues(); rebuiltValues.values = copy.values
            if fault == "target-read" { rebuiltValues.beforeRead = { read in if read == key { throw CheckFailure.injected } } }
            let cold = IdentityIntegrationFixture(storage: rebuiltValues); defer { cold.close() }
            cold.defaults.set([isolated.id.uuidString], forKey: "sources.protectedIDs.v1")
            cold.vault.records = f.vault.records; cold.restart()
            if fault != "target-after" {
                try await cold.assertQuarantined(cold.library.sources[0], oldClient: oldClient, boundary: 0, label: "N02/cold/" + label)
            }
            if fault == "target-read" {
                // A later reliable cold read may confirm the actual new target, never inherit the old grant.
                rebuiltValues.beforeRead = nil; cold.restart()
                try check(cold.library.sources[0].isAccessCurrent && cold.library.sources[0].embyBinding != isolated.embyBinding
                    && cold.library.sources[0].emby?.userID == "U2", "Recovered read confirms only the new authenticated target/terminal")
            } else if fault != "target-after" {
                _ = try await cold.save(password: "reliable-new-explicit-recovery")
                cold.restart()
            }
            try check(cold.library.sources[0].isAccessCurrent && cold.library.sources[0].embyBinding != isolated.embyBinding
                && slots.allSatisfy { cold.vault.records[$0.key] == $0.value }, "Only a reliable new target restores admission; every old slot survives: " + label)
            let recordID = item(isolated).id
            try check(cold.library.protectedSourceIDs.contains(isolated.id) && cold.records.storedProgress(for: recordID) == 42
                && cold.records.localPlayed(for: recordID) == true && cold.records.entry(for: recordID) != nil,
                      "Failed recovery retains privacy and personal records in the original namespace: " + label)
            let row: [String: Any] = ["operation": operation, "cut": phase, "fault": fault, "sourceID": isolated.id.uuidString,
                                      "oldActivation": isolated.embyBinding!.activationID.uuidString, "marker": marker!.uuidString]
            var bytes = Data("IDENTITY_ISOLATED_RECOVERY ".utf8)
            bytes.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])); bytes.append(10)
            FileHandle.standardOutput.write(bytes)
        }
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
