import Foundation

enum CheckFailure: Error { case assertion(String), injected }
@MainActor func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw CheckFailure.assertion(message) }
}
@MainActor func fails(_ body: () throws -> Void) throws {
    do { try body() } catch { return }
    throw CheckFailure.assertion("Expected a rejected operation")
}

@MainActor final class MemoryValues: IdentityValueStorage {
    var values: [String: Data] = [:]
    var beforeRead: ((String) throws -> Void)?
    var beforeWrite: ((String, Data) throws -> Void)?
    var afterWrite: ((String, Data) throws -> Void)?
    var writes: [String] = []
    func read(_ key: String) throws -> Data? { try beforeRead?(key); return values[key] }
    func write(_ data: Data, key: String) throws {
        try beforeWrite?(key, data)
        values[key] = data; writes.append(key)
        try afterWrite?(key, data)
    }
}
@MainActor final class MemoryVault: EmbyCredentialVault {
    var records: [String: EmbyCredentialRecord] = [:]
    var oldSlot = Data([0, 1, 2, 255])
    var failRead = false
    var failAdd = false
    func read(slot: String) throws -> EmbyCredentialRecord? {
        if failRead { throw CheckFailure.injected }; return records[slot]
    }
    func add(_ credential: EmbyCredentialRecord) throws {
        if failAdd { throw CheckFailure.injected }
        if let previous = records[credential.slot], previous != credential { throw CheckFailure.injected }
        records[credential.slot] = credential
    }
}

/// Explicit arrival and release, deliberately ignores cancellation.
@MainActor final class Gate {
    private var entered = false
    private var opened = false
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
        entered = true; arrivals.forEach { $0.resume() }; arrivals = []
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func waitForEntry() async {
        if entered { return }
        await withCheckedContinuation { arrivals.append($0) }
    }
    func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
}
@MainActor private final class RequestLog { var requests: [URLRequest] = [] }

@MainActor final class Fixture {
    let id = UUID()
    let authority = EmbyIdentityAuthority()
    let vault = MemoryVault()
    func candidate(_ server: String = "S1", _ user: String? = "U1") throws -> (MediaSource, EmbyCredentialRecord) {
        let identity = try user.map { try EmbyIdentity(serverID: server, userID: $0) }
        let binding = EmbySourceBinding(identity: identity)
        var configuration = EmbySourceConfiguration(title: "Same nickname", note: "", serverAddress: "https://fixture.invalid", username: "same", serverID: server, userID: user)
        let endpoint = try EmbyEndpoint(configuration.serverAddress)
        let grant = EmbyRouteAuthorization(endpoint: endpoint, serverID: server, namespace: binding.namespace)
        configuration.routeAuthorization = grant // This isolated identity fixture explicitly grants only its endpoint.
        let source = MediaSource(id: id, name: configuration.title, kind: .emby, emby: configuration, embyBinding: binding)
        return (source, EmbyCredentialRecord(sourceID: id, binding: binding, token: user == nil ? nil : UUID().uuidString,
                                            deviceID: "synthetic-device", customHeaders: ["X-Fixture": UUID().uuidString],
                                            endpoint: endpoint, routeAuthorizationID: grant.id))
    }
    func activate(_ server: String = "S1", _ user: String? = "U1") throws -> MediaSource {
        var (source, record) = try candidate(server, user)
        try vault.add(record)
        source.operationContext = try authority.activate(sourceID: id, binding: record.binding)
        return source
    }
}

@main struct SourceIdentityChecks {
    @MainActor static func main() async throws {
        let groups: [(String, @MainActor () async throws -> Void)] = [
            ("namespaces and lossless keys", keyIdentity),
            ("account/server collisions and cold records", recordIsolation),
            ("reauthentication, nickname, route and checkpoint", continuity),
            ("exact immutable credential slots and cold leases", credentials),
            ("HTTP in flight and stale client acquisition", httpFences),
            ("queued mutations and ignored cancellation/ABA", mutationQueue),
            ("late record commit, rollback and remote state", lateRecords),
            ("authentication/save reentry and deletion", saveFences),
            ("Keychain and snapshot commit fault matrix", sourceFaults),
            ("snapshot uncertain commit and exact recovery", uncertainSources),
            ("device/Photos migration and unclaimed Emby", migration),
            ("legacy corruption, privacy and raw retention", corruptLegacy),
            ("migration interruptions and idempotent restart", migrationFaults),
            ("corrupt v2 fail closed and failed writes", corruptFinal),
            ("missing fields, guest and backward decoding", guestAndMissing),
            ("production report/transcode queue retirement", reporting),
            ("production Trakt identity/queue/rate/retry retirement", traktQueue),
            ("real defaults and source/record object reconstruction", defaultsRestart),
            ("production subtitle delay namespace and cold storage", subtitleIsolation),
            ("production source saves, continuity and cold reconstruction", sourceSaveIntegration),
            ("production authentication reentry, edit, delete and cancellation", sourceReentryIntegration),
            ("production credentials, HTTP and current playback ABA", sourceABAIntegration),
            ("production source commit faults, recovery and legacy reauthentication", sourceFailureIntegration),
            ("ambiguous migration and complete interruption matrix", migrationIntegrationMatrix),
            ("production image inventory cache commit ABA", imageCacheIntegration),
        ]
        for (name, run) in groups {
            FileHandle.standardOutput.write(Data(("RUN " + name + "\n").utf8))
            do { try await run() }
            catch {
                FileHandle.standardError.write(Data(("FAIL " + name + ": " + String(describing: error) + "\n").utf8))
                throw error
            }
            FileHandle.standardOutput.write(Data(("PASS " + name + "\n").utf8))
        }
        FileHandle.standardOutput.write(Data("SOURCE_IDENTITY_BEHAVIORS passed=25 failed=0 skipped=0\n".utf8))
        try await runRouteAuthorizationChecks()
        try await runReviewRemediationChecks()
    }

    @MainActor static func item(_ source: MediaSource, _ localID: String = "same:item|/:雪") -> MediaItem {
        MediaItem(id: source.mediaID(localID: localID), title: "Synthetic title", resource: nil, embyItemID: localID)
    }
    @MainActor static func entry(_ source: MediaSource, position: Double = 12, played: Bool = false) -> PlaybackHistoryEntry {
        PlaybackHistoryEntry(mediaID: item(source).id, title: "Synthetic title", source: source,
                             watchedAt: Date(timeIntervalSince1970: 1), position: position, duration: 100, isPlayed: played)
    }
    @MainActor static func keyIdentity() async throws {
        let one = try EmbyIdentity(serverID: "S:1", userID: "U/|雪")
        let two = try EmbyIdentity(serverID: "S", userID: "1:U/|雪")
        try check(one.namespace != two.namespace, "Delimited IDs must not alias")
        let f = Fixture(), a = try f.activate(), b = try f.activate("S1", "U2"), c = try f.activate("S2", "U1")
        try check(Set([item(a).id, item(b).id, item(c).id]).count == 3, "MediaID must include S/U namespace")
        for source in [a, b, c] {
            let id = item(source, String(repeating: "a:/|雪", count: 100)).id
            try check(RecordKeyCodec.decode(RecordKeyCodec.encode(id)) == id, "Record key must round trip")
        }
        var anotherConfig = c
        anotherConfig = MediaSource(id: UUID(), name: c.name, kind: .emby, emby: c.emby, embyBinding: c.embyBinding)
        try check(item(anotherConfig).id != item(c).id, "Separate configurations must stay separate")
    }

    @MainActor static func recordIsolation() async throws {
        let f = Fixture(), storage = MemoryValues()
        var store = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage))
        var ids: [MediaID] = []
        for (index, pair) in [("S1", "U1"), ("S1", "U2"), ("S2", "U1")].enumerated() {
            let source = try f.activate(pair.0, pair.1), id = item(source).id
            ids.append(id)
            try check(store.storedProgress(for: id) == nil, "New identity must have missing progress")
            store.saveProgress(for: id, position: index == 0 ? 0 : Double(index * 10), duration: 100, context: source.operationContext)
            store.setLocalPlayed(index != 1, for: id, context: source.operationContext)
            store.record(entry(source, played: index != 1), played: index != 1, persistLocalMarker: false)
        }
        store = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage))
        try check(store.history.count == 3 && store.storedProgress(for: ids[0]) == 0, "Cold records preserve explicit zero")
        try check(store.localPlayed(for: ids[0]) == true && store.localPlayed(for: ids[1]) == false, "True and false survive restart")
        let a = try f.activate()
        store.clearProgress(for: ids[1], context: a.operationContext)
        try check(store.storedProgress(for: ids[1]) == 10, "Cross-namespace clear rejected")
        store.clearProgress(for: ids[0], context: a.operationContext)
        try check(store.storedProgress(for: ids[0]) == nil && store.storedProgress(for: ids[2]) == 20, "Only target identity cleared")
        store.removeHistoryEntry(for: ids[0], removing: true, context: a.operationContext)
        try check(store.history.count == 2, "Scoped history deletion")
        let b = try f.activate("S1", "U2")
        store.saveProgress(for: ids[1], position: 25, duration: 100, context: b.operationContext)
        store.setLocalPlayed(true, for: ids[1], context: b.operationContext)
        let cold = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage))
        try check(cold.storedProgress(for: ids[1]) == 25 && cold.localPlayed(for: ids[1]) == true && cold.storedProgress(for: ids[2]) == 20, "Restart and update stay isolated")
    }

    @MainActor static func continuity() async throws {
        let f = Fixture(), a = try f.activate(), storage = MemoryValues()
        let records = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage)), id = item(a).id
        records.saveProgress(for: id, position: 30, duration: 100, context: a.operationContext)
        records.record(entry(a), played: false, persistLocalMarker: false)
        let checkpoint = try SourcePlaybackCheckpoint(source: a, item: item(a), queue: [item(a)], position: 30, rate: 1.5, playing: true)
        let next = try f.activate()
        try check(a.recordNamespace == next.recordNamespace && a.embyBinding != next.embyBinding && !a.isAccessCurrent, "Same identity rotates operation context only")
        try check(checkpoint.canResume(with: next), "Explicit same-identity continuation can resume")
        var renamed = next; renamed.name = "Renamed"; renamed.emby?.username = "new alias"; renamed.emby?.serverAddress = "https://backup.invalid"
        try check(renamed.mediaID(localID: id.localID) == id && renamed.cacheIdentity == next.cacheIdentity, "Metadata and route preserve stable identity")
        try check(records.storedProgress(for: item(renamed).id) == 30 && records.entry(for: id) != nil, "Same identity retains records")
        let b = try f.activate("S1", "U2")
        try check(!checkpoint.canResume(with: b), "Different identity never resumes old playback")
    }

    @MainActor static func credentials() async throws {
        let f = Fixture(), a = try f.activate()
        let record = try BoundEmbyCredentials.capture(source: a, authority: f.authority, vault: f.vault)
        let b = try f.activate("S1", "U2")
        try fails { _ = try BoundEmbyCredentials.capture(source: a, authority: f.authority, vault: f.vault) }
        let bRecord = try BoundEmbyCredentials.capture(source: b, authority: f.authority, vault: f.vault)
        try check(record.slot != bRecord.slot && f.vault.records[record.slot] == record, "Old slots remain immutable")
        let cold = try JSONDecoder().decode(MediaSource.self, from: JSONEncoder().encode(b))
        try check(!cold.isAccessCurrent, "Decoding cannot mint a capability")
        let authority = EmbyIdentityAuthority()
        let restored = BoundEmbyCredentials.restore(source: cold, authority: authority, vault: f.vault)
        try check(restored.isAccessCurrent, "Exact slot restores offline")
        try fails { _ = try BoundEmbyCredentials.capture(source: b, authority: authority, vault: f.vault) }
        f.vault.records[bRecord.slot] = record
        let bad = BoundEmbyCredentials.restore(source: cold, authority: authority, vault: f.vault)
        try check(!bad.isAccessCurrent && !restored.isAccessCurrent, "Mismatched slot fails closed")
    }

    @MainActor static func httpFences() async throws {
        let f = Fixture(), a = try f.activate(), gate = Gate()
        let credential = try BoundEmbyCredentials.capture(source: a, authority: f.authority, vault: f.vault)
        let log = RequestLog()
        let client = try EmbyAPIClient(configuration: a.emby!, token: credential.token, deviceID: credential.deviceID,
                                      operationContext: a.operationContext, transport: { request in
            await MainActor.run { log.requests.append(request) }
            await gate.hold()
            return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let task = Task { try await client.get("Users/U1/Items") }
        await gate.waitForEntry()
        _ = try f.activate("S1", "U2"); _ = try f.activate()
        task.cancel(); gate.open()
        if case .success = await task.result { throw CheckFailure.assertion("Late HTTP response was accepted") }
        try check(log.requests.count == 1 && log.requests[0].value(forHTTPHeaderField: "X-Emby-Token") == credential.token, "In-flight send used original snapshot")
        do { _ = try await client.get("Users/U1/Items"); throw CheckFailure.assertion("Stale send accepted") }
        catch is CheckFailure { throw CheckFailure.assertion("Stale send accepted") } catch { }
        try check(log.requests.count == 1, "Invalid client starts no new send")
        let providerGate = Gate()
        let oldAcquisition = Task { await providerGate.hold(); return try BoundEmbyCredentials.capture(source: a, authority: f.authority, vault: f.vault) }
        await providerGate.waitForEntry(); providerGate.open()
        if case .success = await oldAcquisition.result { throw CheckFailure.assertion("Old provider upgraded credentials") }
    }

    @MainActor static func mutationQueue() async throws {
        let f = Fixture(), a = try f.activate(), queue = IdentityMutationQueue(), gate = Gate()
        var sends = 0
        let first = queue.enqueue(itemID: item(a).id, source: a) { sends += 1; await gate.hold() }
        await gate.waitForEntry()
        let late = queue.enqueue(itemID: item(a).id, source: a) { sends += 1 }
        let b = try f.activate("S1", "U2")
        try await queue.enqueue(itemID: item(b).id, source: b) { sends += 1 }.value
        let a2 = try f.activate()
        first.cancel(); gate.open()
        if case .success = await first.result { throw CheckFailure.assertion("Late mutation completion accepted") }
        if case .success = await late.result { throw CheckFailure.assertion("Queued stale mutation sent") }
        try check(sends == 2, "Queued work never sends after retirement; B has an independent queue")
        try await queue.enqueue(itemID: item(a2).id, source: a2) { sends += 1 }.value
        try check(sends == 3, "New activation can mutate")
    }

    @MainActor static func lateRecords() async throws {
        let f = Fixture(), a = try f.activate(), storage = MemoryValues()
        let records = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage)), gate = Gate()
        records.record(entry(a), played: false, persistLocalMarker: false)
        let old = records.history
        let delayed = Task {
            await gate.hold()
            records.restore(entry: nil, edit: nil, for: item(a).id, context: a.operationContext)
            records.saveProgress(for: item(a).id, position: 80, duration: 100, context: a.operationContext)
            records.applyTraktStates([item(a).id: .init(isPlayed: true, progress: 80)], replacing: [item(a).id], context: a.operationContext)
        }
        await gate.waitForEntry(); _ = try f.activate("S1", "U2"); let a2 = try f.activate()
        delayed.cancel(); gate.open(); await delayed.value
        try check(records.history == old && records.storedProgress(for: item(a2).id) == nil && records.traktState(for: item(a2).id) == nil, "Late rollback/result/record never commits through ABA")
    }

    @MainActor static func saveFences() async throws {
        let f = Fixture(), a = try f.activate(), values = MemoryValues(), fence = SourceSaveFence()
        let snapshots = SourceSnapshotStorage(storage: values), gate = Gate()
        try snapshots.commit(SourceSnapshot(sources: [a], selectedID: a.id))
        let ticketA = fence.begin(a.id, binding: a.embyBinding)
        let (candidateA, credentialA) = try f.candidate()
        let delayed = Task {
            await gate.hold()
            return try SourceBindingCommit.publish(candidate: candidateA, credential: credentialA, current: [a],
                selectedID: a.id, ticket: ticketA, fence: fence, vault: f.vault, snapshots: snapshots, explicitRecovery: true)
        }
        await gate.waitForEntry()
        let (b, bCredential) = try f.candidate("S1", "U2")
        let ticketB = fence.begin(a.id, binding: a.embyBinding)
        _ = try SourceBindingCommit.publish(candidate: b, credential: bCredential, current: [a], selectedID: a.id,
                ticket: ticketB, fence: fence, vault: f.vault, snapshots: snapshots, explicitRecovery: true)
        // The authentication adapter deliberately does not propagate cancellation.
        gate.open()
        if case .success = await delayed.result { throw CheckFailure.assertion("Old authentication replaced newer save") }
        try check(try snapshots.load()?.sources.first?.embyBinding == b.embyBinding, "Newer snapshot remains committed")
        let deleted = fence.begin(a.id, binding: a.embyBinding)
        fence.touch(a.id)
        try fails { _ = try SourceBindingCommit.publish(candidate: candidateA, credential: credentialA, current: [],
                selectedID: nil, ticket: deleted, fence: fence, vault: f.vault, snapshots: snapshots, explicitRecovery: true) }
        let edited = fence.begin(a.id, binding: a.embyBinding)
        fence.touch(a.id)
        try fails { try fence.require(edited, binding: a.embyBinding) }
    }

    @MainActor static func sourceFaults() async throws {
        let f = Fixture(), a = try f.activate(), values = MemoryValues(), fence = SourceSaveFence()
        let snapshots = SourceSnapshotStorage(storage: values)
        try snapshots.commit(SourceSnapshot(sources: [a], selectedID: a.id))
        let oldBytes = values.values[SourceSnapshotStorage.key], oldSlots = f.vault.records
        let (b, credential) = try f.candidate("S1", "U2")
        var ticket = fence.begin(a.id, binding: a.embyBinding)
        f.vault.failAdd = true
        try fails { _ = try SourceBindingCommit.publish(candidate: b, credential: credential, current: [a], selectedID: a.id,
                ticket: ticket, fence: fence, vault: f.vault, snapshots: snapshots, explicitRecovery: true) }
        try check(a.isAccessCurrent && values.values[SourceSnapshotStorage.key] == oldBytes && f.vault.records == oldSlots, "Keychain failure preserves old complete state")
        f.vault.failAdd = false
        values.beforeWrite = { key, _ in if key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
        ticket = fence.begin(a.id, binding: a.embyBinding)
        try fails { _ = try SourceBindingCommit.publish(candidate: b, credential: credential, current: [a], selectedID: a.id,
                ticket: ticket, fence: fence, vault: f.vault, snapshots: snapshots, explicitRecovery: true) }
        try check(a.isAccessCurrent && values.values[SourceSnapshotStorage.key] == oldBytes && f.vault.oldSlot == Data([0, 1, 2, 255]), "Snapshot precommit failure leaves old pointer and old slots")
        try fails { _ = try BoundEmbyCredentials.capture(source: b, authority: f.authority, vault: f.vault) }
        values.beforeWrite = nil
        values.afterWrite = { key, _ in if key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
        ticket = fence.begin(a.id, binding: a.embyBinding)
        let committed = try SourceBindingCommit.publish(candidate: b, credential: credential, current: [a], selectedID: a.id,
                ticket: ticket, fence: fence, vault: f.vault, snapshots: snapshots, explicitRecovery: true)
        try check(try snapshots.load()?.commitID == committed.commitID, "Reported postwrite failure resolves to committed candidate")
        let restored = BoundEmbyCredentials.restore(source: committed.sources[0], authority: EmbyIdentityAuthority(), vault: f.vault)
        try check(restored.isAccessCurrent && restored.embyBinding == b.embyBinding, "Cold snapshot selects exact complete new slot")
        values.afterWrite = { key, bytes in
            if key == SourceSnapshotStorage.key {
                let object = try JSONSerialization.jsonObject(with: bytes)
                values.values[key] = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted])
                throw CheckFailure.injected
            }
        }
        let reencoded = SourceSnapshot(sources: [b], selectedID: b.id)
        try snapshots.commit(reencoded)
        try check(try snapshots.load()?.commitID == reencoded.commitID, "CommitID plus complete snapshot resolves reencoded readback")
    }

    @MainActor static func uncertainSources() async throws {
        let f = Fixture(), a = try f.activate(), values = MemoryValues(), snapshots = SourceSnapshotStorage(storage: values)
        try snapshots.commit(SourceSnapshot(sources: [a], selectedID: a.id))
        let (b, credential) = try f.candidate("S2", "U1"), fence = SourceSaveFence()
        let ticket = fence.begin(a.id, binding: a.embyBinding)
        values.afterWrite = { key, _ in
            if key == SourceSnapshotStorage.key { values.values[key] = Data([255, 0, 1]); throw CheckFailure.injected }
        }
        do {
            _ = try SourceBindingCommit.publish(candidate: b, credential: credential, current: [a], selectedID: a.id,
                ticket: ticket, fence: fence, vault: f.vault, snapshots: snapshots, explicitRecovery: true)
            throw CheckFailure.assertion("Ambiguous pointer accepted")
        } catch SourceIdentityFailure.uncertain { }
        try fails { _ = try snapshots.load() }
        try check(values.values[SourceSnapshotStorage.key] == Data([255, 0, 1]) && f.vault.records.count == 2, "Uncertain data and both slots retained")
        values.afterWrite = nil
        values.values[SourceSnapshotStorage.key] = nil
        var inaccessible = false
        values.beforeRead = { key in if inaccessible && key == SourceSnapshotStorage.key { throw CheckFailure.injected } }
        values.afterWrite = { key, _ in if key == SourceSnapshotStorage.key { inaccessible = true; throw CheckFailure.injected } }
        do { try snapshots.commit(SourceSnapshot(sources: [b], selectedID: b.id)); throw CheckFailure.assertion("Unreadable pointer accepted") }
        catch SourceIdentityFailure.uncertain { }
        inaccessible = false; values.afterWrite = nil
        let cold = try snapshots.load()!
        let restored = BoundEmbyCredentials.restore(source: cold.sources[0], authority: EmbyIdentityAuthority(), vault: f.vault)
        try check(restored.isAccessCurrent && restored.embyBinding == b.embyBinding, "Later read recovers whole committed candidate by pointer")
    }

    @MainActor static func legacyFixture() throws -> (MemoryValues, MediaSource, MediaSource, MediaSource) {
        let values = MemoryValues(), f = Fixture()
        let local = MediaSource(id: UUID(), name: "Device", kind: .local), photos = MediaSource(id: UUID(), name: "Photos", kind: .photos)
        var emby = try f.candidate().0; emby.embyBinding = nil
        values.values["sources.snapshot.v1"] = try JSONEncoder().encode(SourceSnapshot(sources: [local, photos, emby], selectedID: local.id))
        func row(_ source: MediaSource) -> PlaybackHistoryEntry {
            PlaybackHistoryEntry(mediaID: MediaID(sourceID: source.id, localID: "same:item|/:雪"), title: "Legacy", source: source,
                                 watchedAt: Date(timeIntervalSince1970: 1), position: 10, duration: 100, isPlayed: true)
        }
        values.values["player.history.v1"] = try JSONEncoder().encode([row(local), row(photos), row(emby)])
        func plist(_ object: Any) throws -> Data { try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0) }
        let localKey = "\(local.id):same:item|/:雪", photoKey = "\(photos.id):same:item|/:雪", embyKey = "\(emby.id):same:item|/:雪"
        values.values["player.savedProgress"] = try plist([localKey: 0.0, photoKey: 20.0, embyKey: 70.0])
        values.values["player.savedDurations"] = try plist([localKey: 100.0, photoKey: 100.0, embyKey: 100.0])
        values.values["player.localPlayedStates.v1"] = try plist([localKey: true, photoKey: false, embyKey: true])
        values.values["sources.protectedIDs.v1"] = try plist([emby.id.uuidString])
        return (values, local, photos, emby)
    }

    @MainActor static func migration() async throws {
        let (values, local, photos, emby) = try legacyFixture(), original = values.values
        let store = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: values))
        try check(store.history.count == 2 && store.legacyHistory.count == 1 && store.legacyProtected.contains(emby.id), "Only proved device records migrate; legacy privacy preserved")
        try check(store.storedProgress(for: item(local).id) == 0 && store.storedProgress(for: item(photos).id) == 20, "Device progress including zero preserved")
        try check(store.localPlayed(for: item(local).id) == true && store.localPlayed(for: item(photos).id) == false, "Device marker values preserved")
        try check(store.storedProgress(for: MediaID(sourceID: emby.id, localID: item(emby).id.localID)) == nil, "Bare Emby progress never claimed")
        try check(store.legacyCount == 3 && !store.recoveryRequired, "Unattributed values counted without claiming")
        for (key, bytes) in original { try check(values.values[key] == bytes, "Every v1 original is frozen") }
        let final = values.values[PlaybackRecordArchive.key]
        let rebuilt = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: values))
        try check(rebuilt.history.count == 2 && values.values[PlaybackRecordArchive.key] == final, "Cold migration is idempotent")
        try check(rebuilt.legacyHistory[0].source.operationContext == nil && !rebuilt.legacyHistory[0].source.isAccessCurrent, "Legacy has no network capability")
        let hidden = LegacyHistoryRow.visible(rebuilt.legacyHistory, protectsSources: true, privacyEnabled: false,
                                               protectedIDs: rebuilt.legacyProtected, privacyUnknown: false)
        let unlocked = LegacyHistoryRow.visible(rebuilt.legacyHistory, protectsSources: true, privacyEnabled: true,
                                                 protectedIDs: rebuilt.legacyProtected, privacyUnknown: false)
        try check(hidden.isEmpty && unlocked.count == 1 && unlocked[0].title == "Legacy" && unlocked[0].position == 10 && unlocked[0].played,
                  "Production read-only presentation keeps original privacy, title, progress and marker")
        let unknown = LegacyHistoryRow.visible(rebuilt.legacyHistory, protectsSources: true, privacyEnabled: false, protectedIDs: [], privacyUnknown: true)
        try check(unknown.isEmpty, "Unknown original privacy never exposes legacy")
        let legacy = rebuilt.legacyHistory[0]
        let conflicting = PlaybackHistoryEntry(mediaID: MediaID(sourceID: UUID(), localID: legacy.mediaID.localID),
            title: legacy.title, source: legacy.source, watchedAt: legacy.watchedAt, position: legacy.position, duration: legacy.duration)
        try check(LegacyHistoryRow.visible([conflicting], protectsSources: true, privacyEnabled: false,
            protectedIDs: [conflicting.mediaID.sourceID], privacyUnknown: false).isEmpty,
            "Conflicting legacy source evidence cannot bypass original media privacy")
    }

    @MainActor static func corruptLegacy() async throws {
        let (values, _, _, _) = try legacyFixture()
        let damaged = Data([0, 255, 1, 2]); values.values["player.history.v1"] = damaged
        let archive = PlaybackRecordArchive(storage: values)
        try check(!archive.value.migrationComplete && archive.value.legacy["player.history.v1"]?.bytes == damaged, "Corrupt legacy bytes retained with incomplete marker")
        try check(archive.value.legacy["player.history.v1"]?.state == "unreadable" && values.values["player.history.v1"] == damaged, "Damage never becomes an empty successful input")
        let cold = PlaybackRecordArchive(storage: values)
        try check(cold.value.legacy["player.history.v1"]?.digest == archive.value.legacy["player.history.v1"]?.digest, "Retained bytes survive reload")
        let readFail = MemoryValues(); readFail.values["player.history.v1"] = damaged
        readFail.beforeRead = { key in if key == "player.history.v1" { throw CheckFailure.injected } }
        let unavailable = PlaybackRecordArchive(storage: readFail)
        try check(unavailable.recoveryRequired && readFail.values[PlaybackRecordArchive.key] == nil && readFail.values["player.history.v1"] == damaged, "Read failure cannot write migration complete")
        let (privacy, _, _, _) = try legacyFixture()
        privacy.values["sources.protectedIDs.v1"] = damaged
        let privateArchive = PlaybackRecordArchive(storage: privacy)
        try check(privateArchive.value.legacyPrivacyUnknown && !privateArchive.value.migrationComplete, "Unreadable original privacy metadata never exposes legacy as unprotected")
    }

    @MainActor static func migrationFaults() async throws {
        for cut in [PlaybackRecordArchive.stagedKey, PlaybackRecordArchive.key] {
            let (values, _, _, _) = try legacyFixture(), original = values.values
            values.beforeWrite = { key, _ in if key == cut { throw CheckFailure.injected } }
            let first = PlaybackRecordArchive(storage: values)
            try check(first.recoveryRequired && values.values[PlaybackRecordArchive.key] == nil, "Precommit interruption never marks success")
            for (key, bytes) in original { try check(values.values[key] == bytes, "Interrupted migration retains originals") }
            values.beforeWrite = nil
            let retry = PlaybackRecordArchive(storage: values)
            try check(!retry.recoveryRequired && retry.value.history.count == 2 && retry.value.migrationComplete, "Retry produces exactly one migrated payload")
            let again = PlaybackRecordArchive(storage: values)
            try check(again.value.history.count == 2 && again.value.legacyHistory.count == 1, "Repeated restart adds no duplicates")
        }
        let (values, _, _, _) = try legacyFixture()
        values.afterWrite = { key, _ in if key == PlaybackRecordArchive.key { throw CheckFailure.injected } }
        let committed = PlaybackRecordArchive(storage: values)
        try check(!committed.recoveryRequired && committed.value.history.count == 2, "Postwrite error resolves by complete payload")
        let (stagedOnly, _, _, _) = try legacyFixture()
        stagedOnly.afterWrite = { key, _ in if key == PlaybackRecordArchive.stagedKey { throw CheckFailure.injected } }
        let interrupted = PlaybackRecordArchive(storage: stagedOnly)
        try check(interrupted.recoveryRequired && stagedOnly.values[PlaybackRecordArchive.stagedKey] != nil && stagedOnly.values[PlaybackRecordArchive.key] == nil, "Staged-only interruption is incomplete")
        stagedOnly.afterWrite = nil
        let resumed = PlaybackRecordArchive(storage: stagedOnly)
        try check(resumed.value.history.count == 2 && resumed.value.migrationComplete, "Staged-only restart safely retries original inputs")
    }

    @MainActor static func corruptFinal() async throws {
        let (values, local, _, _) = try legacyFixture(), damaged = Data([255, 0, 9])
        values.values[PlaybackRecordArchive.key] = damaged
        let corrupt = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: values))
        corrupt.saveProgress(for: item(local).id, position: 20, duration: 100)
        try check(corrupt.recoveryRequired && values.values[PlaybackRecordArchive.key] == damaged, "Corrupt final is never overwritten by remigration or new writes")
        let storage = MemoryValues(), records = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage))
        records.record(entry(local), played: true, persistLocalMarker: true)
        records.saveProgress(for: item(local).id, position: 20, duration: 100)
        let history = records.history, old = storage.values[PlaybackRecordArchive.key]
        storage.beforeWrite = { key, _ in if key == PlaybackRecordArchive.key { throw CheckFailure.injected } }
        records.remove { _ in true }
        try check(records.history == history && records.storedProgress(for: item(local).id) == 20 && storage.values[PlaybackRecordArchive.key] == old, "Failed deletion publishes nothing")
        storage.beforeWrite = nil
        storage.afterWrite = { key, _ in if key == PlaybackRecordArchive.key { storage.values[key] = damaged; throw CheckFailure.injected } }
        records.saveProgress(for: item(local).id, position: 25, duration: 100)
        try check(records.recoveryRequired && records.storedProgress(for: item(local).id) == 20, "Uncertain record commit blocks further publication")
        storage.afterWrite = nil
        records.saveProgress(for: item(local).id, position: 30, duration: 100)
        try check(storage.values[PlaybackRecordArchive.key] == damaged, "Uncertain state cannot be silently replaced")
    }

    @MainActor static func guestAndMissing() async throws {
        try fails { _ = try EmbyAuthenticationValidation.server(EmbyJSON([:])) }
        try fails { _ = try EmbyAuthenticationValidation.server(EmbyJSON(["Id": " \n"])) }
        for result in [["AccessToken": "token"], ["AccessToken": "", "User": ["Id": "U1"]],
                       ["AccessToken": "token", "User": ["Id": ""]], ["AccessToken": "token", "User": ["Id": "U1"], "ServerId": "other"],
                       ["AccessToken": "token", "User": ["Id": "U1"], "ServerId": 42]] as [[String: Any]] {
            try fails { _ = try EmbyAuthenticationValidation.user(EmbyJSON(result), serverID: "S1") }
        }
        let verified = try EmbyAuthenticationValidation.user(EmbyJSON(["AccessToken": "synthetic", "User": ["Id": "U1"]]), serverID: "S1")
        try check(verified.0 == (try EmbyIdentity(serverID: "S1", userID: "U1")), "Existing authentication fields remain compatible")
        try fails { _ = try EmbyIdentity(serverID: "", userID: "U") }
        try fails { _ = try EmbyIdentity(serverID: "S", userID: " \n") }
        let f = Fixture(), guest = try f.activate("S1", nil), storage = MemoryValues()
        let records = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage))
        records.saveProgress(for: item(guest).id, position: 10, duration: 100, context: guest.operationContext)
        records.record(entry(guest), played: true, persistLocalMarker: true)
        try check(guest.isAccessCurrent && !guest.hasPersonalIdentity && records.history.isEmpty && records.storedProgress(for: item(guest).id) == nil, "Guest can browse but cannot create personal records")
        let guest2 = try f.activate("S1", nil)
        try check(guest.recordNamespace != guest2.recordNamespace, "Guests never share a personal namespace")
        let legacy = Data("{\"sourceID\":\"\(f.id)\",\"localID\":\"one\"}".utf8)
        try check(try JSONDecoder().decode(MediaID.self, from: legacy).recordNamespace == nil, "Missing namespace decodes as legacy, never current identity")
        let a = try f.activate(), slot = try BoundEmbyCredentials.capture(source: a, authority: f.authority, vault: f.vault)
        let bad = EmbyCredentialRecord(sourceID: f.id, binding: slot.binding, token: " \n", deviceID: slot.deviceID, customHeaders: [:])
        try check(!bad.matches(a), "Empty verified token rejected")
        f.vault.failRead = true
        let unavailable = BoundEmbyCredentials.restore(source: a, authority: f.authority, vault: f.vault)
        try check(!unavailable.isAccessCurrent && f.vault.records[slot.slot] == slot, "Unavailable credentials are retained without fallback")
    }

    @MainActor static func reporting() async throws {
        let f = Fixture(), a = try f.activate(), remote = ControlledReporting(), gate = Gate()
        remote.reportGate = gate
        let session = EmbyPlaybackSession(source: a, item: item(a), playSessionID: "old", mediaSourceID: "media", repository: remote)
        session.update(position: 10, paused: false, rate: 1, remembersProgress: true, ready: true)
        await gate.waitForEntry()
        session.didSeek(to: 20, paused: false)
        let b = try f.activate("S1", "U2"); _ = try f.activate()
        let finished = session.finish(reportStop: false)
        gate.open(); await finished?.value
        try check(remote.reports == 1 && remote.stops == 0 && remote.reportContexts.count == 1
                  && remote.reportContexts[0] === a.operationContext, "Unfiltered spy sees only the original in-flight report; no stale report/cleanup call")
        let fresh = try f.activate(), transcodeGate = Gate()
        remote.transcodeGate = transcodeGate
        let transcode = EmbyPlaybackSession(source: fresh, item: item(fresh), playSessionID: "new", mediaSourceID: "media", repository: remote)
        let waiting = Task { try await transcode.transcode(position: 0) }
        await transcodeGate.waitForEntry(); _ = try f.activate("S1", "U2"); transcodeGate.open()
        if case .success = await waiting.result { throw CheckFailure.assertion("Retired transcode was published") }
        try check(!b.isAccessCurrent, "Every prior activation stays retired")
    }

    @MainActor static func traktQueue() async throws {
        let f = Fixture(), a = try f.activate(), identityGate = Gate(), account = ControlledTrakt()
        let media = TraktMediaIdentity(kind: "movie", ids: ["tmdb": "123"])
        let identity = Task<TraktMediaIdentity?, Never> { await identityGate.hold(); return media }
        let sender = TraktScrobbleSender(log: { _ in })
        let delayed = sender.enqueue(.start, progress: 10, identity: identity, revision: account.accountRevision, account: account, sourceOperation: a.operationContext!)!
        await identityGate.waitForEntry(); _ = try f.activate("S1", "U2"); _ = try f.activate()
        delayed.cancel(); identityGate.open(); await delayed.value
        try check(account.requests == 0, "Late Trakt identity cannot authorize a send through ABA")

        let fresh = try f.activate(), waitGate = Gate()
        let waitingSender = TraktScrobbleSender(log: { _ in }, wait: { _ in await waitGate.hold() })
        let ready = Task<TraktMediaIdentity?, Never> { media }
        await waitingSender.enqueue(.start, progress: 10, identity: ready, revision: account.accountRevision, account: account, sourceOperation: fresh.operationContext!)?.value
        let waiting = waitingSender.enqueue(.pause, progress: 11, identity: ready, revision: account.accountRevision, account: account, sourceOperation: fresh.operationContext!)!
        await waitGate.waitForEntry(); _ = try f.activate("S1", "U2"); waitGate.open(); await waiting.value
        try check(account.requests == 1, "Invalidation during actual sender rate wait prevents POST")

        let retrySource = try f.activate(), retryGate = Gate(), retryAccount = ControlledTrakt()
        retryAccount.rejectFirst = true
        let retrySender = TraktScrobbleSender(log: { _ in }, wait: { _ in await retryGate.hold() })
        let retry = retrySender.enqueue(.start, progress: 10, identity: ready, revision: retryAccount.accountRevision, account: retryAccount, sourceOperation: retrySource.operationContext!)!
        await retryGate.waitForEntry(); _ = try f.activate("S1", "U2"); retryGate.open(); await retry.value
        try check(retryAccount.requests == 1, "Retired sender cannot retry rejected POST")

        let queueSource = try f.activate(), remoteGate = Gate(), queueAccount = ControlledTrakt()
        queueAccount.gate = remoteGate
        let serial = TraktScrobbleSender(log: { _ in })
        let first = serial.enqueue(.start, progress: 10, identity: ready, revision: queueAccount.accountRevision, account: queueAccount, sourceOperation: queueSource.operationContext!)!
        await remoteGate.waitForEntry()
        let second = serial.enqueue(.stop, progress: 20, identity: ready, revision: queueAccount.accountRevision, account: queueAccount, sourceOperation: queueSource.operationContext!)!
        _ = try f.activate("S1", "U2"); remoteGate.open(); await first.value; await second.value
        try check(queueAccount.requests == 1, "Queued Trakt event cannot follow retired in-flight event")
    }

    @MainActor static func defaultsRestart() async throws {
        let suite = "Vesper.IdentityChecks.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let raw = Data([1, 255, 4, 0]); defaults.set(raw, forKey: "player.history.v1")
        let storage = DefaultsIdentityStorage(defaults), f = Fixture(), a = try f.activate()
        let records = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: storage))
        records.saveProgress(for: item(a).id, position: 0, duration: 100, context: a.operationContext)
        records.record(entry(a), played: false, persistLocalMarker: false)
        let snapshots = SourceSnapshotStorage(storage: storage)
        try snapshots.commit(SourceSnapshot(sources: [a], selectedID: a.id))
        let coldStorage = DefaultsIdentityStorage(UserDefaults(suiteName: suite)!)
        let decoded = try SourceSnapshotStorage(storage: coldStorage).load()!.sources[0]
        let restored = BoundEmbyCredentials.restore(source: decoded, authority: EmbyIdentityAuthority(), vault: f.vault)
        let coldRecords = PlaybackRecordStore(persistence: PlaybackRecordPersistence(storage: coldStorage))
        try check(restored.isAccessCurrent && coldRecords.storedProgress(for: item(restored).id) == 0 && coldRecords.history.count == 1, "Actual defaults reconstruct exact source and scoped records")
        try check(defaults.data(forKey: "player.history.v1") == raw && coldRecords.recoveryRequired, "Unreadable original retained across actual defaults reload")
        coldRecords.clearProgress(for: item(restored).id, context: restored.operationContext)
        try check(coldRecords.storedProgress(for: item(restored).id) == nil, "Restored capability can clear only its own record")
    }
}

@MainActor private final class ControlledTrakt: TraktSourceAccount {
    var isConnected = true
    var accountRevision = UUID()
    var requests = 0
    var rejectFirst = false
    var gate: Gate?
    func api(_ path: String, method: String, body: Data?, revision: UUID, sourceOperation: EmbyOperationContext?) async throws -> Data {
        requests += 1
        await gate?.hold()
        if rejectFirst && requests == 1 { throw CheckFailure.injected }
        return Data("{}".utf8)
    }
    func retryDelay(for error: Error) -> TimeInterval? { rejectFirst ? 1 : nil }
    func diagnostic(for error: Error) -> String { "synthetic failure" }
}

@MainActor private final class ControlledReporting: MediaSourcePlaybackReportingService {
    var reportGate: Gate?
    var transcodeGate: Gate?
    var reports = 0
    var stops = 0
    var reportContexts: [EmbyOperationContext?] = []
    var stopContexts: [EmbyOperationContext?] = []
    func report(source: MediaSource, itemID: String, playSessionID: String, position: Double,
                mediaSourceID: String, paused: Bool, action: String, playMethod: String, includePosition: Bool) async {
        reports += 1
        reportContexts.append(source.operationContext)
        await reportGate?.hold()
    }
    func stopTranscoding(source: MediaSource, playSessionID: String) async {
        stops += 1; stopContexts.append(source.operationContext)
    }
    func transcodedResource(item: MediaItem, source: MediaSource, position: Double, forceVideoTranscode: Bool) async throws -> EmbyTranscodeResult {
        await transcodeGate?.hold()
        return EmbyTranscodeResult(resource: .init(url: URL(string: "https://fixture.invalid/old")!, headers: [:], timelineOffset: 0, originalDuration: 100), sessionID: "late")
    }
}
