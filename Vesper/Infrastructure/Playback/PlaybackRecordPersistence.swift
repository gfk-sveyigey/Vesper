import Foundation
import Combine

@MainActor
final class PlaybackRecordPersistence {
    let archive: PlaybackRecordArchive
    var recoveryRequired: Bool { archive.recoveryRequired || !archive.value.migrationComplete }
    var legacyHistory: [PlaybackHistoryEntry] { archive.value.legacyHistory }
    var legacyProtected: Set<UUID> { archive.value.legacyProtected }
    var legacyPrivacyUnknown: Bool { archive.value.legacyPrivacyUnknown }
    var legacyCount: Int { archive.value.legacyUnattributedCount }
    private(set) var lastWriteFailed = false

    init(defaults: UserDefaults = .standard) {
        archive = PlaybackRecordArchive(storage: DefaultsIdentityStorage(defaults))
    }
    init(storage: any IdentityValueStorage) { archive = PlaybackRecordArchive(storage: storage) }
    func loadHistory() -> [PlaybackHistoryEntry] { archive.value.history }
    func loadLocalPlayedStates() -> [String: Bool] { archive.value.playedStates }

    @discardableResult
    private func commit(context: EmbyOperationContext?, _ change: (inout RecordEnvelope) -> Void) -> Bool {
        do { try archive.change(context: context, change); lastWriteFailed = false; return true }
        catch { lastWriteFailed = true; return false }
    }
    @discardableResult
    func saveHistory(_ entries: [PlaybackHistoryEntry], context: EmbyOperationContext? = nil) -> Bool {
        let old = archive.value.history
        let ids = Set(old.map(\.mediaID) + entries.map(\.mediaID))
        let changed = ids.filter { id in old.first { $0.mediaID == id } != entries.first { $0.mediaID == id } }
        guard changed.allSatisfy({ PlaybackRecordArchive.permits($0, context: $0.recordNamespace == nil ? nil : context) }) else { return false }
        return commit(context: context) { $0.history = entries }
    }
    @discardableResult
    func saveLocalPlayedStates(_ states: [String: Bool], context: EmbyOperationContext? = nil) -> Bool {
        let keys = Set(states.keys).union(archive.value.playedStates.keys)
        guard keys.filter({ states[$0] != archive.value.playedStates[$0] }).allSatisfy({ key in
            guard let id = Self.mediaID(from: key) else { return false }
            return PlaybackRecordArchive.permits(id, context: id.recordNamespace == nil ? nil : context)
        }) else { return false }
        return commit(context: context) { $0.playedStates = states }
    }
    @discardableResult
    func saveProgress(for id: MediaID, position: Double, duration: Double, context: EmbyOperationContext? = nil) -> Bool {
        guard PlaybackRecordArchive.permits(id, context: context), position.isFinite, duration.isFinite, duration > 0 else { return false }
        let key = Self.storageKey(for: id)
        return commit(context: context) { value in
            if position >= duration - min(2, duration * 0.05) {
                value.progress[key] = nil; value.durations[key] = nil
            } else { value.progress[key] = max(0, position); value.durations[key] = duration }
        }
    }
    func storedProgress(for id: MediaID) -> Double? { archive.value.progress[Self.storageKey(for: id)] }
    func savedProgress(for id: MediaID) -> Double { storedProgress(for: id) ?? 0 }
    func savedDuration(for id: MediaID) -> Double { archive.value.durations[Self.storageKey(for: id)] ?? 0 }
    @discardableResult
    func clearAllProgress() -> Bool {
        // Explicit user-wide action; background work only receives per-item leases.
        commit(context: nil) { $0.progress = [:]; $0.durations = [:]; $0.history = [] }
    }
    @discardableResult
    func clearProgress(for id: MediaID, context: EmbyOperationContext? = nil) -> Bool {
        guard PlaybackRecordArchive.permits(id, context: context) else { return false }
        return commit(context: context) { $0.progress[Self.storageKey(for: id)] = nil; $0.durations[Self.storageKey(for: id)] = nil }
    }
    @discardableResult
    func removePlaybackData(matching matches: (MediaID) -> Bool) -> Bool {
        commit(context: nil) { value in
            value.progress = value.progress.filter { Self.mediaID(from: $0.key).map { !matches($0) } ?? true }
            value.durations = value.durations.filter { Self.mediaID(from: $0.key).map { !matches($0) } ?? true }
            value.history.removeAll { matches($0.mediaID) }
            value.playedStates = value.playedStates.filter { Self.mediaID(from: $0.key).map { !matches($0) } ?? true }
        }
    }
    static func storageKey(for id: MediaID) -> String { RecordKeyCodec.encode(id) }
    static func mediaID(from key: String) -> MediaID? { RecordKeyCodec.decode(key) }
}

@MainActor
final class PlaybackRecordStore: ObservableObject {
    struct PlayedEdit { let id: UUID; let played: Bool; var syncedAt: Date? }
    @Published private(set) var history: [PlaybackHistoryEntry]
    @Published private(set) var playedEdits: [MediaID: PlayedEdit] = [:]
    @Published private(set) var traktEpisodeStates: [MediaID: TraktEpisodePlaybackState] = [:]
    @Published private(set) var revision = 0
    private var localPlayedStates: [String: Bool]
    let persistence: PlaybackRecordPersistence
    init(persistence: PlaybackRecordPersistence = PlaybackRecordPersistence()) {
        self.persistence = persistence; history = persistence.loadHistory()
        localPlayedStates = persistence.loadLocalPlayedStates()
    }
    var legacyHistory: [PlaybackHistoryEntry] { persistence.legacyHistory }
    var legacyProtected: Set<UUID> { persistence.legacyProtected }
    var legacyPrivacyUnknown: Bool { persistence.legacyPrivacyUnknown }
    var legacyCount: Int { persistence.legacyCount }
    var recoveryRequired: Bool { persistence.recoveryRequired }
    func entry(for id: MediaID) -> PlaybackHistoryEntry? { history.first { $0.mediaID == id } }
    func localPlayed(for id: MediaID) -> Bool? { localPlayedStates[PlaybackRecordPersistence.storageKey(for: id)] }
    func setLocalPlayed(_ played: Bool?, for id: MediaID, context: EmbyOperationContext? = nil) {
        guard PlaybackRecordArchive.permits(id, context: context) else { return }
        var candidate = localPlayedStates; candidate[PlaybackRecordPersistence.storageKey(for: id)] = played
        guard persistence.saveLocalPlayedStates(candidate, context: context) else { return }
        localPlayedStates = candidate; changed()
    }
    func edit(for id: MediaID) -> PlayedEdit? { playedEdits[id] }
    func traktState(for id: MediaID) -> TraktEpisodePlaybackState? { traktEpisodeStates[id] }
    func applyTraktStates(_ states: [MediaID: TraktEpisodePlaybackState], replacing ids: Set<MediaID>, context: EmbyOperationContext? = nil) {
        guard ids.union(states.keys).allSatisfy({ PlaybackRecordArchive.permits($0, context: context) }) else { return }
        traktEpisodeStates = traktEpisodeStates.filter { !ids.contains($0.key) }
        for (id, state) in states { traktEpisodeStates[id] = state }
        for id in ids where playedEdits[id]?.syncedAt != nil { playedEdits[id] = nil }
        changed()
    }
    func updateTraktState(for id: MediaID, context: EmbyOperationContext? = nil, _ update: (inout TraktEpisodePlaybackState) -> Void) {
        guard PlaybackRecordArchive.permits(id, context: context), var state = traktEpisodeStates[id] else { return }
        update(&state); traktEpisodeStates[id] = state; changed()
    }
    func setEdit(_ edit: PlayedEdit?, for id: MediaID, context: EmbyOperationContext? = nil) {
        guard PlaybackRecordArchive.permits(id, context: context) else { return }
        playedEdits[id] = edit; changed()
    }
    func markEditSynced(_ id: MediaID, editID: UUID, at date: Date = Date(), context: EmbyOperationContext? = nil) {
        guard PlaybackRecordArchive.permits(id, context: context), var edit = playedEdits[id], edit.id == editID else { return }
        edit.syncedAt = date; playedEdits[id] = edit; changed()
    }
    func record(_ entry: PlaybackHistoryEntry, played: Bool, persistLocalMarker: Bool) {
        let context = entry.source.operationContext
        guard entry.source.permitsPersonalRecord(entry.mediaID) else { return }
        replaceHistory([entry] + history.filter { $0.mediaID != entry.mediaID }, context: context)
        if persistLocalMarker { setLocalPlayed(played, for: entry.mediaID, context: context) }
    }
    func restore(entry: PlaybackHistoryEntry?, edit: PlayedEdit?, for id: MediaID, context: EmbyOperationContext? = nil) {
        guard PlaybackRecordArchive.permits(id, context: context) else { return }
        var candidate = history.filter { $0.mediaID != id }; if let entry { candidate.insert(entry, at: 0) }
        guard persistence.saveHistory(candidate, context: context) else { return }
        history = candidate; playedEdits[id] = edit; changed()
    }
    func replaceHistory(_ entries: [PlaybackHistoryEntry], context: EmbyOperationContext? = nil) {
        guard persistence.saveHistory(entries, context: context) else { return }
        history = entries; changed()
    }
    func saveProgress(for id: MediaID, position: Double, duration: Double, context: EmbyOperationContext? = nil) {
        if persistence.saveProgress(for: id, position: position, duration: duration, context: context) { changed() }
    }
    func storedProgress(for id: MediaID) -> Double? { persistence.storedProgress(for: id) }
    func savedProgress(for id: MediaID) -> Double { persistence.savedProgress(for: id) }
    func savedDuration(for id: MediaID) -> Double { persistence.savedDuration(for: id) }
    func clearProgress(for id: MediaID, context: EmbyOperationContext? = nil) { if persistence.clearProgress(for: id, context: context) { changed() } }
    func clearAllProgress() {
        guard persistence.clearAllProgress() else { return }
        history = persistence.loadHistory(); changed()
    }
    func remove(matching matches: (MediaID) -> Bool) {
        // Only explicit local deletion calls this administrative boundary.
        guard persistence.removePlaybackData(matching: matches) else { return }
        history = persistence.loadHistory()
        localPlayedStates = persistence.loadLocalPlayedStates()
        traktEpisodeStates = traktEpisodeStates.filter { !matches($0.key) }; playedEdits = playedEdits.filter { !matches($0.key) }
        changed()
    }
    func removeHistoryEntry(for id: MediaID, removing: Bool, context: EmbyOperationContext? = nil) {
        guard PlaybackRecordArchive.permits(id, context: context), let index = history.firstIndex(where: { $0.mediaID == id }) else { return }
        let entry = history[index]; var candidate = history
        if removing { candidate.remove(at: index) }
        else { candidate[index] = PlaybackHistoryEntry(mediaID: entry.mediaID, title: entry.title, source: entry.source,
            watchedAt: entry.watchedAt, position: 0, duration: entry.duration, isPlayed: entry.isFullyWatched, hiddenFromHistory: entry.hiddenFromHistory) }
        replaceHistory(candidate, context: context)
    }
    func retire(_ context: EmbyOperationContext) {
        playedEdits = playedEdits.filter { $0.key.sourceID != context.sourceID }
        traktEpisodeStates = traktEpisodeStates.filter { $0.key.sourceID != context.sourceID }
        changed()
    }
    private func changed() { revision += 1 }
}
