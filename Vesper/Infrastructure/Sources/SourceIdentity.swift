import Foundation
import CryptoKit

enum SourceIdentityFailure: Error { case unbound, stale, invalidIdentity, corrupt, storage, uncertain }

enum EmbyAuthenticationValidation {
    static func server(_ info: EmbyJSON) throws -> String {
        guard let id = info["Id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EmbyError.invalidResponse
        }
        return id
    }
    static func user(_ result: EmbyJSON, serverID: String) throws -> (EmbyIdentity, String) {
        guard let token = result["AccessToken"] as? String, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let user = result["User"] as? [String: Any], let userID = user["Id"] as? String else { throw EmbyError.authentication }
        let identity = try EmbyIdentity(serverID: serverID, userID: userID)
        for raw in [result["ServerId"], user["ServerId"]] {
            if let raw, !(raw is NSNull) {
                guard let extra = raw as? String, extra == serverID else { throw EmbyError.authentication }
            }
        }
        return (identity, token)
    }
}

struct EmbyIdentity: Codable, Hashable, Sendable {
    let serverID: String
    let userID: String

    init(serverID: String, userID: String) throws {
        guard !serverID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SourceIdentityFailure.invalidIdentity
        }
        self.serverID = serverID; self.userID = userID
    }

    var namespace: String {
        // An array encoding preserves opaque IDs, including embedded separators.
        guard let bytes = try? JSONEncoder().encode(["vesper-records-2", serverID, userID]) else { preconditionFailure("String arrays must encode") }
        return "emby2-" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

struct EmbySourceBinding: Codable, Equatable, Sendable {
    var version = 2
    let identity: EmbyIdentity?
    let guestID: UUID?
    let credentialRevision: UUID
    let activationID: UUID
    let revocationID: UUID?

    init(identity: EmbyIdentity?, revocationID: UUID? = nil) {
        self.identity = identity
        self.revocationID = revocationID
        guestID = identity == nil ? UUID() : nil
        credentialRevision = UUID(); activationID = UUID()
    }

    private init(identity: EmbyIdentity?, guestID: UUID?, revocationID: UUID?) {
        self.identity = identity; self.guestID = guestID
        self.revocationID = revocationID
        credentialRevision = UUID(); activationID = UUID()
    }
    func renewingActivation() -> EmbySourceBinding { .init(identity: identity, guestID: guestID, revocationID: revocationID) }

    var namespace: String { identity?.namespace ?? "guest2-\(guestID?.uuidString ?? "invalid")" }
    var isValid: Bool {
        version == 2 && ((identity != nil && guestID == nil) || (identity == nil && guestID != nil))
            && (identity.map { (try? EmbyIdentity(serverID: $0.serverID, userID: $0.userID)) != nil } ?? true)
    }
}

/// A process-local capability. Codable sources never serialize or recreate it.
final class EmbyOperationContext: @unchecked Sendable {
    let sourceID: UUID
    let binding: EmbySourceBinding
    private let lock = NSRecursiveLock()
    private var valid = true

    init(sourceID: UUID, binding: EmbySourceBinding) { self.sourceID = sourceID; self.binding = binding }
    var isCurrent: Bool { lock.lock(); defer { lock.unlock() }; return valid }
    func requireCurrent() throws { if !isCurrent { throw SourceIdentityFailure.stale } }
    func invalidate() { lock.lock(); valid = false; lock.unlock() }
    func withCurrentCommit<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard valid else { throw SourceIdentityFailure.stale }
        return try body()
    }
    func matches(_ id: MediaID, personal: Bool = false) -> Bool {
        isCurrent && id.sourceID == sourceID && id.recordNamespace == binding.namespace
            && (!personal || binding.identity != nil)
    }
}

@MainActor
final class EmbyIdentityAuthority {
    private var active: [UUID: EmbyOperationContext] = [:]
    func activate(sourceID: UUID, binding: EmbySourceBinding) throws -> EmbyOperationContext {
        guard binding.isValid else { throw SourceIdentityFailure.invalidIdentity }
        active[sourceID]?.invalidate()
        let context = EmbyOperationContext(sourceID: sourceID, binding: binding)
        active[sourceID] = context
        return context
    }
    func context(for source: MediaSource) throws -> EmbyOperationContext {
        guard let binding = source.embyBinding, let captured = source.operationContext,
              let current = active[source.id], captured === current, binding == current.binding else {
            throw SourceIdentityFailure.unbound
        }
        try current.requireCurrent()
        return current
    }
    func invalidate(_ id: UUID) { active.removeValue(forKey: id)?.invalidate() }
}

struct EmbyCredentialRecord: Codable, Equatable, Sendable {
    var version = 2
    let sourceID: UUID
    let binding: EmbySourceBinding
    let token: String?
    let deviceID: String
    let customHeaders: [String: String]
    var endpoint: EmbyEndpoint? = nil
    var routeAuthorizationID: UUID? = nil
    var slot: String { "v2/\(sourceID)/\(binding.credentialRevision)" }
    func matches(_ source: MediaSource) -> Bool {
        guard version == 2, sourceID == source.id, binding == source.embyBinding, binding.isValid else { return false }
        if let identity = binding.identity {
            return identity.serverID == source.emby?.serverID && identity.userID == source.emby?.userID
                && token?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && !deviceID.isEmpty
        }
        return source.emby?.userID == nil && token == nil
            && source.emby?.serverID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }
}

@MainActor
protocol EmbyCredentialVault {
    func read(slot: String) throws -> EmbyCredentialRecord?
    func add(_ credential: EmbyCredentialRecord) throws
}

@MainActor
enum BoundEmbyCredentials {
    static func capture(source: MediaSource, authority: EmbyIdentityAuthority,
                        vault: any EmbyCredentialVault) throws -> EmbyCredentialRecord {
        try source.requireCurrent()
        let context = try authority.context(for: source)
        guard let binding = source.embyBinding,
              let record = try vault.read(slot: "v2/\(source.id)/\(binding.credentialRevision)"),
              record.matches(source) else { throw SourceIdentityFailure.unbound }
        try context.requireCurrent()
        return record
    }
    static func restore(source: MediaSource, authority: EmbyIdentityAuthority,
                        vault: any EmbyCredentialVault) -> MediaSource {
        var restored = source
        restored.operationContext = nil
        guard let binding = source.embyBinding,
              let record = try? vault.read(slot: "v2/\(source.id)/\(binding.credentialRevision)"),
              record.matches(source), let config = source.emby, let grant = config.routeAuthorization,
              grant.matches(config, binding: binding), record.endpoint == grant.endpoint,
              record.routeAuthorizationID == grant.id else { authority.invalidate(source.id); return restored }
        restored.operationContext = try? authority.activate(sourceID: source.id, binding: binding)
        return restored
    }
}

/// Used by the production record coordinator. A queued closure never upgrades
/// its captured source to a later activation, even after an A-B-A transition.
@MainActor
final class IdentityMutationQueue {
    private var pending: [MediaID: (UUID, Task<Void, Error>)] = [:]
    func enqueue(itemID: MediaID, source: MediaSource,
                 operation: @escaping @MainActor () async throws -> Void) -> Task<Void, Error> {
        let previous = pending[itemID]?.1
        let revision = UUID()
        let task = Task { [weak self] in
            if let previous { _ = await previous.result }
            defer { if self?.pending[itemID]?.0 == revision { self?.pending[itemID] = nil } }
            try Task.checkCancellation()
            guard source.permitsPersonalRecord(itemID) else { throw SourceIdentityFailure.stale }
            try await operation()
            try source.requireCurrent()
        }
        pending[itemID] = (revision, task)
        return task
    }
}

/// A continuation is explicit and contains media data, never credentials.
/// Only a newly activated lease for the same data identity can consume it.
struct SourcePlaybackCheckpoint {
    let sourceID: UUID
    let namespace: String?
    let retiredActivation: UUID?
    let item: MediaItem
    let queue: [MediaItem]
    let position: Double
    let rate: Float
    let playing: Bool
    init(source: MediaSource, item: MediaItem, queue: [MediaItem], position: Double, rate: Float, playing: Bool) throws {
        guard source.permitsPersonalRecord(item.id), position.isFinite, position >= 0 else { throw SourceIdentityFailure.stale }
        sourceID = source.id; namespace = source.recordNamespace; retiredActivation = source.embyBinding?.activationID
        self.item = item; self.queue = queue.filter { source.matches($0.id) }
        self.position = position; self.rate = rate; self.playing = playing
    }
    func canResume(with source: MediaSource) -> Bool {
        source.id == sourceID && source.recordNamespace == namespace && source.permitsPersonalRecord(item.id)
            && source.embyBinding?.activationID != retiredActivation
    }
}

/// The adapter returns raw Data unchanged, and preserves old dictionaries as plist bytes.
@MainActor
protocol IdentityValueStorage {
    func read(_ key: String) throws -> Data?
    func write(_ data: Data, key: String) throws
}

@MainActor
final class DefaultsIdentityStorage: IdentityValueStorage {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) { self.defaults = defaults }
    func read(_ key: String) throws -> Data? {
        guard let object = defaults.object(forKey: key) else { return nil }
        if let bytes = object as? Data { return bytes }
        return try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
    }
    func write(_ data: Data, key: String) throws { defaults.set(data, forKey: key) }
}

struct SourceSnapshot: Codable, Equatable {
    var schemaVersion = 2
    var commitID = UUID()
    var sources: [MediaSource]
    var selectedID: UUID?
    var routeMigrationDigest: String? = nil
}

/// Independent of the source snapshot: a failed deletion cannot restore an old grant.
/// Markers and immutable credential slots are retained; only explicit login can bind a new grant.
@MainActor
final class SourceRevocationStorage {
    static func key(_ id: UUID) -> String { "sources.revocation.v1/\(id)" }
    private struct Marker: Codable {
        let version: Int
        let sourceID: UUID
        let revocationID: UUID
    }
    private let storage: any IdentityValueStorage
    init(storage: any IdentityValueStorage) { self.storage = storage }
    func current(_ id: UUID) throws -> UUID? {
        guard let bytes = try storage.read(Self.key(id)) else { return nil }
        return try decode(bytes, for: id)
    }
    private func decode(_ bytes: Data, for id: UUID) throws -> UUID {
        let marker = try JSONDecoder().decode(Marker.self, from: bytes)
        guard marker.version == 1, marker.sourceID == id else { throw SourceIdentityFailure.corrupt }
        return marker.revocationID
    }
    /// Called only after a fresh, explicitly permitted login has authenticated.
    /// A read failure is not proof of absence; it must not mint a replacement.
    func confirmForExplicitLogin(_ id: UUID) throws -> UUID {
        let bytes = try storage.read(Self.key(id))
        if let bytes, let existing = try? decode(bytes, for: id) { return existing }
        return try revoke(id)
    }
    @discardableResult
    func revoke(_ id: UUID) throws -> UUID {
        let marker = Marker(version: 1, sourceID: id, revocationID: UUID())
        let bytes = try JSONEncoder().encode(marker)
        do { try storage.write(bytes, key: Self.key(id)) }
        catch {
            guard (try? current(id)) == marker.revocationID else { throw SourceIdentityFailure.storage }
        }
        guard try current(id) == marker.revocationID else { throw SourceIdentityFailure.storage }
        return marker.revocationID
    }
}

/// A snapshot write starts with a durable, source-local admission barrier.
/// It contains only grant references. Missing evidence requires explicit recovery.
@MainActor
final class SourceCommitIntentStorage {
    static func key(_ id: UUID) -> String { "sources.commitIntent.v1/\(id)" }
    struct Reference: Codable, Equatable {
        let binding: EmbySourceBinding?
        let grant: UUID?
        let endpoint: EmbyEndpoint?
        init(_ source: MediaSource) {
            binding = source.embyBinding
            grant = source.emby?.routeAuthorization?.id
            endpoint = source.emby.flatMap { try? EmbyEndpoint($0.serverAddress) }
        }
    }
    struct Intent: Codable, Equatable {
        enum Phase: String, Codable { case prepared, target, abortOld }
        var version = 1
        let sourceID: UUID
        let operationID: UUID
        let predecessor: UUID?
        let snapshotCommitID: UUID
        var phase: Phase = .prepared
        // While prepared, this is only the old grant's proven rollback eligibility.
        // A prepared predecessor never supplies that eligibility to a later recovery.
        var accepted: Reference? = nil
    }
    private let storage: any IdentityValueStorage
    init(storage: any IdentityValueStorage) { self.storage = storage }
    private func decode(_ bytes: Data?, sourceID: UUID) throws -> Intent? {
        guard let bytes else { return nil }
        let value = try JSONDecoder().decode(Intent.self, from: bytes)
        guard value.version == 1, value.sourceID == sourceID, value.operationID != value.predecessor else {
            throw SourceIdentityFailure.corrupt
        }
        return value
    }
    private func accepts(_ intent: Intent, source: MediaSource) throws -> Bool {
        guard let binding = source.embyBinding, binding.isValid, binding.revocationID != nil,
              let config = source.emby, config.routeAuthorization?.matches(config, binding: binding) == true,
              try SourceRevocationStorage(storage: storage).current(source.id) == binding.revocationID else { return false }
        return intent.phase != .prepared && intent.accepted == Reference(source)
    }
    func permits(_ source: MediaSource) throws -> Bool {
        guard let intent = try decode(storage.read(Self.key(source.id)), sourceID: source.id) else { return false }
        return try accepts(intent, source: source)
    }
    func isPrepared(_ id: UUID) throws -> Bool {
        try decode(storage.read(Self.key(id)), sourceID: id)?.phase == .prepared
    }
    func prepare(_ id: UUID, old: MediaSource?, target: UUID, explicitRecovery: Bool, allowOldRestore: Bool = true) throws -> Intent {
        let key = Self.key(id)
        let oldBytes: Data?
        let previous: Intent?
        do {
            oldBytes = try storage.read(key)
            do { previous = try decode(oldBytes, sourceID: id) }
            catch {
                guard explicitRecovery else { throw SourceIdentityFailure.uncertain }
                previous = nil // Only a newly authenticated grant may replace unreadable prior evidence.
            }
        } catch { throw SourceIdentityFailure.uncertain }
        var rollback: Reference?
        if allowOldRestore, let previous, let old, (try? accepts(previous, source: old)) == true {
            rollback = Reference(old)
        }
        guard explicitRecovery || rollback != nil else { throw SourceIdentityFailure.uncertain }
        let intent = Intent(sourceID: id, operationID: UUID(), predecessor: previous?.operationID,
                            snapshotCommitID: target, accepted: rollback)
        let bytes = try JSONEncoder().encode(intent)
        do { try storage.write(bytes, key: key) } catch { /* Classify the exact readback below. */ }
        let actual: Data?
        do { actual = try storage.read(key) } catch { throw SourceIdentityFailure.uncertain }
        if (try? decode(actual, sourceID: id)) == intent { return intent }
        if actual == oldBytes { throw SourceIdentityFailure.storage }
        throw SourceIdentityFailure.uncertain
    }
    func resolve(_ intent: Intent, accepted source: MediaSource?, target: Bool) throws {
        let key = Self.key(intent.sourceID)
        guard intent.phase == .prepared,
              try decode(storage.read(key), sourceID: intent.sourceID) == intent else { throw SourceIdentityFailure.uncertain }
        guard target || intent.accepted == nil || intent.accepted == source.map(Reference.init) else { throw SourceIdentityFailure.uncertain }
        var resolved = intent
        resolved.phase = target ? .target : .abortOld
        resolved.accepted = target ? source.map(Reference.init) : intent.accepted
        let bytes = try JSONEncoder().encode(resolved)
        do { try storage.write(bytes, key: key) } catch { /* A complete terminal readback is authoritative. */ }
        guard try decode(storage.read(key), sourceID: intent.sourceID) == resolved else { throw SourceIdentityFailure.uncertain }
    }
}

@MainActor
final class SourceSnapshotStorage {
    static let key = "sources.snapshot.v2"
    static let routeOriginalKey = "sources.routePolicy.original.v1"
    private struct RouteOriginal: Codable { let key: String; let bytes: Data; let digest: String }
    private let storage: any IdentityValueStorage
    init(storage: any IdentityValueStorage) { self.storage = storage }
    func permitsColdRestore(_ source: MediaSource) throws -> Bool {
        try SourceCommitIntentStorage(storage: storage).permits(source)
    }
    func hasPreparedIntent(_ id: UUID) throws -> Bool {
        try SourceCommitIntentStorage(storage: storage).isPrepared(id)
    }
    func load() throws -> SourceSnapshot? {
        guard let bytes = try storage.read(Self.key) else { return nil }
        let snapshot = try JSONDecoder().decode(SourceSnapshot.self, from: bytes)
        guard snapshot.schemaVersion == 2,
              Set(snapshot.sources.map(\.id)).count == snapshot.sources.count else { throw SourceIdentityFailure.corrupt }
        if let digest = snapshot.routeMigrationDigest { try validateRouteOriginal(digest) }
        return snapshot
    }
    private func digest(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    private func validateRouteOriginal(_ expected: String) throws {
        if expected == "no-original" { return }
        guard let bytes = try storage.read(Self.routeOriginalKey),
              let original = try? JSONDecoder().decode(RouteOriginal.self, from: bytes),
              original.digest == expected, digest(original.bytes) == expected else { throw SourceIdentityFailure.corrupt }
    }
    private func prepareRouteOriginal(_ old: Data?) throws -> String {
        if let old, let current = try? JSONDecoder().decode(SourceSnapshot.self, from: old),
           let expected = current.routeMigrationDigest { try validateRouteOriginal(expected); return expected }
        let key = old == nil ? "sources.snapshot.v1" : Self.key
        guard let originalBytes = try old ?? storage.read(key) else { return "no-original" }
        let original = RouteOriginal(key: key, bytes: originalBytes, digest: digest(originalBytes))
        if let bytes = try storage.read(Self.routeOriginalKey) {
            guard let existing = try? JSONDecoder().decode(RouteOriginal.self, from: bytes),
                  existing.key == key, existing.bytes == originalBytes, existing.digest == original.digest else { throw SourceIdentityFailure.corrupt }
        } else {
            let bytes = try JSONEncoder().encode(original)
            do { try storage.write(bytes, key: Self.routeOriginalKey) }
            catch { guard try storage.read(Self.routeOriginalKey) == bytes else { throw SourceIdentityFailure.storage } }
            guard try storage.read(Self.routeOriginalKey) == bytes else { throw SourceIdentityFailure.storage }
        }
        return original.digest
    }
    @discardableResult
    func commit(_ input: SourceSnapshot, guarding sourceID: UUID? = nil, explicitRecovery: Bool = false,
                allowOldRestore: Bool = true) throws -> SourceSnapshot {
        try commit(input, guarding: sourceID.map { [$0] } ?? [], explicitRecovery: explicitRecovery, allowOldRestore: allowOldRestore)
    }
    @discardableResult
    func commit(_ input: SourceSnapshot, guarding sourceIDs: [UUID], explicitRecovery: Bool = false,
                allowOldRestore: Bool = true) throws -> SourceSnapshot {
        guard input.schemaVersion == 2, Set(input.sources.map(\.id)).count == input.sources.count else {
            throw SourceIdentityFailure.corrupt
        }
        let old = try storage.read(Self.key)
        var snapshot = input
        snapshot.routeMigrationDigest = try prepareRouteOriginal(old)
        let candidate = try JSONEncoder().encode(snapshot)
        let intents = SourceCommitIntentStorage(storage: storage)
        let previous = old.flatMap { try? JSONDecoder().decode(SourceSnapshot.self, from: $0) }
        var prepared: [SourceCommitIntentStorage.Intent] = []
        func resolve(target: Bool) throws {
            for intent in prepared {
                let accepted = (target ? snapshot.sources : previous?.sources ?? []).first { $0.id == intent.sourceID }
                do { try intents.resolve(intent, accepted: accepted, target: target) }
                catch { throw SourceIdentityFailure.uncertain }
            }
        }
        do {
            for id in sourceIDs {
                prepared.append(try intents.prepare(id, old: previous?.sources.first { $0.id == id },
                    target: snapshot.commitID, explicitRecovery: explicitRecovery, allowOldRestore: allowOldRestore))
            }
        } catch {
            if case SourceIdentityFailure.storage = error { try resolve(target: false) }
            throw error
        }
        func containsCandidate(_ bytes: Data?) -> Bool {
            guard let bytes, let actual = try? JSONDecoder().decode(SourceSnapshot.self, from: bytes),
                  actual.commitID == snapshot.commitID else { return false }
            return actual == snapshot
        }
        do {
            try storage.write(candidate, key: Self.key)
            guard containsCandidate(try storage.read(Self.key)) else { throw SourceIdentityFailure.storage }
        } catch {
            // A set may have succeeded before the adapter reported an error.
            let actual: Data?
            do { actual = try storage.read(Self.key) } catch { throw SourceIdentityFailure.uncertain }
            if containsCandidate(actual) { try resolve(target: true); return snapshot }
            if actual == old { try resolve(target: false); throw SourceIdentityFailure.storage }
            throw SourceIdentityFailure.uncertain
        }
        try resolve(target: true)
        return snapshot
    }
}

/// Cancellation only saves resources. Invalidating this ticket rejects later request admission.
final class EmbyRouteAttempt: @unchecked Sendable {
    let id = UUID()
    let sourceID: UUID?
    let capturedBinding: EmbySourceBinding?
    let saveAttemptID: UUID?
    var parentID: UUID? { parent?.id }
    private let lock = NSLock()
    private var valid = true
    private let parent: EmbyRouteAttempt?
    init(parent: EmbyRouteAttempt? = nil, sourceID: UUID? = nil, binding: EmbySourceBinding? = nil, saveAttemptID: UUID? = nil) {
        self.parent = parent; self.sourceID = sourceID; capturedBinding = binding
        self.saveAttemptID = saveAttemptID
    }
    func invalidate() { lock.lock(); valid = false; lock.unlock() }
    func requireCurrent() throws {
        try parent?.requireCurrent()
        lock.lock(); defer { lock.unlock() }
        guard valid else { throw SourceIdentityFailure.stale }
    }
}

/// A sheet owns precisely one operation. Closing an old sheet cannot retire a newer attempt.
@MainActor
final class EmbyAuthorizationOperation {
    let attempt = EmbyRouteAttempt()
    private var task: Task<Void, Never>?
    func start(_ operation: @escaping @MainActor (EmbyRouteAttempt) async -> Void) {
        guard task == nil else { return }
        let attempt = self.attempt
        task = Task { await operation(attempt) }
    }
    func cancel() { attempt.invalidate(); task?.cancel() }
}

@MainActor
final class SourceSaveFence {
    struct Ticket {
        let sourceID: UUID
        let attempt: UUID
        let revision: Int
        let activation: UUID?
        let lease: EmbyRouteAttempt
    }
    private var revisions: [UUID: Int] = [:]
    private var attempts: [UUID: UUID] = [:]
    private var leases: [UUID: EmbyRouteAttempt] = [:]
    func begin(_ id: UUID, binding: EmbySourceBinding?, authorization: EmbyRouteAttempt? = nil) -> Ticket {
        leases[id]?.invalidate()
        let attempt = UUID(); attempts[id] = attempt
        let lease = EmbyRouteAttempt(parent: authorization, sourceID: id, binding: binding, saveAttemptID: attempt); leases[id] = lease
        return Ticket(sourceID: id, attempt: attempt, revision: revisions[id, default: 0], activation: binding?.activationID, lease: lease)
    }
    func touch(_ id: UUID) { leases.removeValue(forKey: id)?.invalidate(); revisions[id, default: 0] += 1; attempts[id] = nil }
    func require(_ ticket: Ticket, binding: EmbySourceBinding?) throws {
        try ticket.lease.requireCurrent()
        guard attempts[ticket.sourceID] == ticket.attempt,
              revisions[ticket.sourceID, default: 0] == ticket.revision,
              ticket.activation == binding?.activationID else { throw SourceIdentityFailure.stale }
    }
}

/// Shared synchronous commit decision used by the app and fault-injection checks.
@MainActor
enum SourceBindingCommit {
    static func publish(candidate: MediaSource, credential: EmbyCredentialRecord?, current: [MediaSource],
                        selectedID: UUID?, ticket: SourceSaveFence.Ticket, fence: SourceSaveFence,
                        vault: any EmbyCredentialVault, snapshots: SourceSnapshotStorage,
                        explicitRecovery: Bool = false) throws -> SourceSnapshot {
        try Task.checkCancellation()
        guard candidate.id == ticket.sourceID, candidate.kind == .emby,
              candidate.embyBinding?.isValid == true else { throw SourceIdentityFailure.invalidIdentity }
        let original = current.first { $0.id == candidate.id }
        try fence.require(ticket, binding: original?.embyBinding)
        guard !explicitRecovery || credential != nil else { throw SourceIdentityFailure.unbound }
        if credential == nil {
            guard candidate.embyBinding == original?.embyBinding, original?.isAccessCurrent == true,
                  candidate.emby?.serverAddress == original?.emby?.serverAddress,
                  candidate.emby?.routeAuthorization == original?.emby?.routeAuthorization else { throw SourceIdentityFailure.unbound }
        }
        if let credential {
            guard credential.matches(candidate), let config = candidate.emby,
                  config.routeAuthorization?.matches(config, binding: credential.binding) == true,
                  credential.endpoint == config.routeAuthorization?.endpoint,
                  credential.routeAuthorizationID == config.routeAuthorization?.id else { throw SourceIdentityFailure.invalidIdentity }
            try vault.add(credential)
            guard try vault.read(slot: credential.slot) == credential else { throw SourceIdentityFailure.storage }
        }
        try fence.require(ticket, binding: original?.embyBinding)
        var sources = current
        if let index = sources.firstIndex(where: { $0.id == candidate.id }) { sources[index] = candidate }
        else { sources.append(candidate) }
        let snapshot = SourceSnapshot(sources: sources, selectedID: selectedID ?? candidate.id)
        let committed = try snapshots.commit(snapshot, guarding: candidate.id, explicitRecovery: explicitRecovery,
                                             allowOldRestore: original?.isAccessCurrent == true)
        fence.touch(candidate.id)
        return committed
    }
}

extension MediaSource {
    var recordNamespace: String? { kind == .emby ? embyBinding?.namespace : nil }
    var hasPersonalIdentity: Bool { kind != .emby || embyBinding?.identity != nil }
    var isAccessCurrent: Bool {
        guard kind == .emby else { return true }
        guard let binding = embyBinding, binding.isValid, let context = operationContext,
              context.sourceID == id, context.binding == binding, context.isCurrent,
              let server = emby?.serverID, !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if let identity = binding.identity { return identity.serverID == server && identity.userID == emby?.userID }
        return emby?.userID == nil
    }
    func requireCurrent() throws {
        guard kind == .emby else { return }
        guard isAccessCurrent, let operationContext else { throw SourceIdentityFailure.unbound }
        try operationContext.requireCurrent()
    }
    func mediaID(localID: String) -> MediaID {
        MediaID(sourceID: id, localID: localID, recordNamespace: kind == .emby ? recordNamespace ?? "unbound" : nil)
    }
    func matches(_ mediaID: MediaID) -> Bool {
        mediaID.sourceID == id && mediaID.recordNamespace == recordNamespace && isAccessCurrent
    }
    func permitsPersonalRecord(_ mediaID: MediaID) -> Bool { hasPersonalIdentity && matches(mediaID) }
    func withCurrentCommit<T>(_ body: () throws -> T) throws -> T {
        if kind != .emby { return try body() }
        try requireCurrent()
        guard let operationContext else { throw SourceIdentityFailure.unbound }
        return try operationContext.withCurrentCommit(body)
    }
}
