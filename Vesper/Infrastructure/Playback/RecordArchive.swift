import Foundation
import CryptoKit
import CoreFoundation

enum RecordKeyCodec {
    static func encode(_ id: MediaID) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(id) else { preconditionFailure("MediaID must encode") }
        return "r2:" + bytes.base64EncodedString()
    }
    static func decode(_ key: String) -> MediaID? {
        guard key.hasPrefix("r2:"), let bytes = Data(base64Encoded: String(key.dropFirst(3))) else { return nil }
        return try? JSONDecoder().decode(MediaID.self, from: bytes)
    }
    static func legacy(_ key: String) -> MediaID? {
        guard let colon = key.firstIndex(of: ":"), let uuid = UUID(uuidString: String(key[..<colon])) else { return nil }
        return MediaID(sourceID: uuid, localID: String(key[key.index(after: colon)...]))
    }
}

struct LegacyRecordInput: Codable {
    let bytes: Data?
    let digest: String?
    let byteCount: Int?
    let state: String
    init(_ bytes: Data?, unreadable: Bool = false) {
        self.bytes = bytes
        byteCount = bytes?.count
        digest = bytes.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        state = unreadable ? "unreadable" : bytes == nil ? "absent" : "present"
    }
}

struct RecordEnvelope: Codable {
    var schemaVersion = 2
    var history: [PlaybackHistoryEntry] = []
    var progress: [String: Double] = [:]
    var durations: [String: Double] = [:]
    var playedStates: [String: Bool] = [:]
    var namespaceOwnership: [String: EmbyIdentity] = [:]
    var legacy: [String: LegacyRecordInput] = [:]
    var legacyHistory: [PlaybackHistoryEntry] = []
    var legacyProtected: Set<UUID> = []
    var legacyPrivacyUnknown = false
    var legacyUnattributedCount = 0
    var migrationComplete = false

    func validate() throws {
        guard schemaVersion == 2, Set(history.map(\.mediaID)).count == history.count,
              progress.values.allSatisfy({ $0.isFinite && $0 >= 0 }),
              durations.values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw SourceIdentityFailure.corrupt }
        for input in legacy.values {
            let checked = LegacyRecordInput(input.bytes, unreadable: input.state == "unreadable")
            guard ["absent", "present", "unreadable"].contains(input.state), checked.digest == input.digest,
                  input.byteCount == input.bytes?.count else { throw SourceIdentityFailure.corrupt }
        }
        for entry in history {
            guard entry.mediaID.sourceID == entry.source.id,
                  entry.position.isFinite, entry.position >= 0, entry.duration.isFinite, entry.duration >= 0,
                  entry.mediaID.recordNamespace == entry.source.recordNamespace,
                  entry.source.kind != .emby || (entry.source.embyBinding?.isValid == true && entry.source.embyBinding?.identity != nil && entry.source.embyBinding?.identity?.namespace == entry.mediaID.recordNamespace && entry.source.embyBinding?.identity?.serverID == entry.source.emby?.serverID && entry.source.embyBinding?.identity?.userID == entry.source.emby?.userID && namespaceOwnership[entry.mediaID.recordNamespace ?? ""] == entry.source.embyBinding?.identity) else { throw SourceIdentityFailure.corrupt }
        }
        for key in Array(progress.keys) + Array(durations.keys) + Array(playedStates.keys) {
            guard let id = RecordKeyCodec.decode(key) else { throw SourceIdentityFailure.corrupt }
            if let namespace = id.recordNamespace {
                guard let identity = namespaceOwnership[namespace], identity.namespace == namespace else { throw SourceIdentityFailure.corrupt }
            }
        }
        for (namespace, owner) in namespaceOwnership {
            guard (try? EmbyIdentity(serverID: owner.serverID, userID: owner.userID)) != nil,
                  namespace == owner.namespace else { throw SourceIdentityFailure.corrupt }
        }
    }
}

/// This is the production migration and commit boundary, also used by the harness.
@MainActor
final class PlaybackRecordArchive {
    static let key = "player.records.v2"
    static let stagedKey = "player.records.v2.staged"
    static let legacyKeys = ["sources.snapshot.v1", "player.history.v1", "player.savedProgress",
                             "player.savedDurations", "player.localPlayedStates.v1", "sources.protectedIDs.v1"]
    private let storage: any IdentityValueStorage
    private(set) var value: RecordEnvelope
    private(set) var recoveryRequired = false

    init(storage: any IdentityValueStorage) {
        self.storage = storage
        value = RecordEnvelope()
        do {
            if let existing = try storage.read(Self.key) {
                let decoded = try JSONDecoder().decode(RecordEnvelope.self, from: existing)
                try decoded.validate()
                value = decoded
            } else {
                var inputs: [String: Data] = [:]
                for key in Self.legacyKeys { inputs[key] = try storage.read(key) }
                let migrated = Self.migrate(inputs)
                try Self.publish(migrated, storage: storage)
                value = migrated
            }
        } catch { recoveryRequired = true }
    }

    private static func publish(_ candidate: RecordEnvelope, storage: any IdentityValueStorage) throws {
        try candidate.validate()
        let bytes = try JSONEncoder().encode(candidate)
        try storage.write(bytes, key: stagedKey)
        guard try storage.read(stagedKey) == bytes else { throw SourceIdentityFailure.storage }
        let old = try storage.read(key)
        do {
            try storage.write(bytes, key: key)
            guard try storage.read(key) == bytes else { throw SourceIdentityFailure.storage }
        } catch {
            let actual: Data?
            do { actual = try storage.read(key) } catch { throw SourceIdentityFailure.uncertain }
            if actual == bytes { return }
            if actual == old { throw SourceIdentityFailure.storage }
            throw SourceIdentityFailure.uncertain
        }
    }

    func change(context: EmbyOperationContext? = nil, _ body: (inout RecordEnvelope) throws -> Void) throws {
        guard !recoveryRequired else { throw SourceIdentityFailure.corrupt }
        var candidate = value
        try body(&candidate)
        if let identity = context?.binding.identity { candidate.namespaceOwnership[identity.namespace] = identity }
        let commit = {
            try Self.publish(candidate, storage: self.storage)
            self.value = candidate
        }
        do {
            if let context { try context.withCurrentCommit(commit) } else { try commit() }
        } catch SourceIdentityFailure.uncertain {
            recoveryRequired = true
            throw SourceIdentityFailure.uncertain
        }
    }

    static func permits(_ id: MediaID, context: EmbyOperationContext?) -> Bool {
        if id.recordNamespace == nil { return context == nil }
        return context?.matches(id, personal: true) == true
    }

    static func migrate(_ inputs: [String: Data]) -> RecordEnvelope {
        struct LegacySources: Decodable { let sources: [MediaSource] }
        var result = RecordEnvelope()
        for key in legacyKeys { result.legacy[key] = LegacyRecordInput(inputs[key]) }
        var healthy = true
        var devices: [UUID: MediaSource.Kind] = [:]
        if let bytes = inputs["sources.snapshot.v1"] {
            if let sourceList = try? JSONDecoder().decode(LegacySources.self, from: bytes) {
                let groups = Dictionary(grouping: sourceList.sources, by: \.id)
                for (id, sources) in groups where sources.count == 1 && sources[0].kind != .emby { devices[id] = sources[0].kind }
            } else { result.legacy["sources.snapshot.v1"] = LegacyRecordInput(bytes, unreadable: true); healthy = false }
        }
        if let bytes = inputs["sources.protectedIDs.v1"] {
            if let strings = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String],
               strings.allSatisfy({ UUID(uuidString: $0) != nil }) {
                result.legacyProtected = Set(strings.compactMap(UUID.init(uuidString:)))
            } else {
                result.legacyPrivacyUnknown = true; healthy = false
                result.legacy["sources.protectedIDs.v1"] = LegacyRecordInput(bytes, unreadable: true)
            }
        }
        if let bytes = inputs["player.history.v1"] {
            if let entries = try? JSONDecoder().decode([PlaybackHistoryEntry].self, from: bytes) {
                let counts = Dictionary(grouping: entries, by: \.mediaID).mapValues(\.count)
                // A reused UUID with conflicting source evidence cannot authorize
                // even a device progress dictionary whose own key has no kind.
                for entry in entries where devices[entry.mediaID.sourceID] != nil {
                    if entry.source.id != entry.mediaID.sourceID || devices[entry.mediaID.sourceID] != entry.source.kind {
                        devices[entry.mediaID.sourceID] = nil
                    }
                }
                for entry in entries {
                    if entry.mediaID.recordNamespace == nil, devices[entry.source.id] == entry.source.kind,
                       entry.source.id == entry.mediaID.sourceID, counts[entry.mediaID] == 1,
                       entry.position.isFinite, entry.position >= 0, entry.duration.isFinite, entry.duration >= 0 { result.history.append(entry) }
                    else { result.legacyHistory.append(entry) }
                }
            } else { result.legacy["player.history.v1"] = LegacyRecordInput(bytes, unreadable: true); healthy = false }
        }
        for key in ["player.savedProgress", "player.savedDurations", "player.localPlayedStates.v1"] {
            guard let bytes = inputs[key] else { continue }
            guard let dictionary = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any] else {
                result.legacy[key] = LegacyRecordInput(bytes, unreadable: true); healthy = false; continue
            }
            for (oldKey, raw) in dictionary {
                guard let id = RecordKeyCodec.legacy(oldKey), devices[id.sourceID] != nil else {
                    result.legacyUnattributedCount += 1; continue
                }
                let newKey = RecordKeyCodec.encode(id)
                let number = raw as? NSNumber
                let isBoolean = number.map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
                if key == "player.localPlayedStates.v1", isBoolean, let bool = raw as? Bool { result.playedStates[newKey] = bool }
                else if key != "player.localPlayedStates.v1", !isBoolean, let number = number?.doubleValue, number.isFinite, number >= 0 {
                    if key == "player.savedProgress" { result.progress[newKey] = number }
                    else if key == "player.savedDurations" { result.durations[newKey] = number }
                } else { result.legacyUnattributedCount += 1; healthy = false }
            }
        }
        result.migrationComplete = healthy
        return result
    }
}
