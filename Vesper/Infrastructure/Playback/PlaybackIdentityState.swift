import Foundation

/// Current media/source/queue owned by PlaybackSession, without engine I/O.
/// Async work carries a snapshot of this state and cannot upgrade its source.
@MainActor
final class PlaybackIdentityState {
    struct Work {
        let generation: UUID
        let anchorID: MediaID
        let targetID: MediaID
        let source: MediaSource?
    }
    var willChange: (() -> Void)?
    var didChangeMedia: (() -> Void)?
    var currentItem: MediaItem? {
        willSet { willChange?() }
        didSet { if oldValue?.id != currentItem?.id { didChangeMedia?() } }
    }
    var source: MediaSource?
    var queue: [MediaItem] = [] { willSet { willChange?() } }
    var generation = UUID()
    private var continuation: SourcePlaybackCheckpoint?

    var canRestore: Bool {
        guard let currentItem else { return false }
        return source.map { $0.matches(currentItem.id) } ?? (currentItem.id.recordNamespace == nil)
    }
    func allows(_ generation: UUID) -> Bool { self.generation == generation && canRestore }
    func capture(target: MediaID? = nil) -> Work? {
        guard canRestore, let item = currentItem else { return nil }
        let target = target ?? item.id
        guard source.map({ $0.matches(target) }) ?? (target.recordNamespace == nil) else { return nil }
        return Work(generation: generation, anchorID: item.id, targetID: target, source: source)
    }
    func accepts(_ work: Work) -> Bool {
        guard allows(work.generation), currentItem?.id == work.anchorID else { return false }
        if let original = work.source {
            return original.matches(work.targetID) && source?.id == original.id
                && source?.recordNamespace == original.recordNamespace
                && source?.operationContext === original.operationContext
        }
        return source == nil && work.targetID.recordNamespace == nil
    }
    @discardableResult
    func publish(_ item: MediaItem, work: Work) -> Bool {
        guard item.id == work.targetID, accepts(work) else { return false }
        currentItem = item
        return true
    }
    func checkpoint(from old: MediaSource?, to next: MediaSource,
                    position: Double, rate: Float, playing: Bool, persist: () throws -> Void = {}) throws {
        continuation = nil
        guard let old, source?.id == old.id, let item = currentItem else { return }
        try old.requireCurrent()
        try persist()
        if old.recordNamespace == next.recordNamespace, old.hasPersonalIdentity {
            continuation = try SourcePlaybackCheckpoint(source: old, item: item, queue: queue,
                position: max(0, position.isFinite ? position : 0), rate: rate, playing: playing)
        }
    }
    /// State is fenced synchronously at the SourceLibrary activation boundary;
    /// the existing PlaybackSession still owns engine retirement and reloading.
    func retire(from old: MediaSource, to next: MediaSource?) -> SourcePlaybackCheckpoint? {
        let checkpoint = continuation
        continuation = nil
        guard source?.id == old.id else { return nil }
        generation = UUID(); currentItem = nil; source = nil; queue = []
        guard let next, let checkpoint, checkpoint.canResume(with: next) else { return nil }
        return checkpoint
    }
    @discardableResult
    func resume(_ checkpoint: SourcePlaybackCheckpoint, with source: MediaSource) -> Bool {
        guard currentItem == nil, self.source == nil, checkpoint.canResume(with: source) else { return false }
        self.source = source; currentItem = checkpoint.item; queue = checkpoint.queue
        return true
    }
}

@MainActor
struct PlaybackSubtitleDelayStore {
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    private func key(_ id: MediaID, source: MediaSource?) -> String? {
        if let source, source.kind == .emby {
            guard source.permitsPersonalRecord(id) else { return nil }
            return "player.subtitle.delay.v2." + RecordKeyCodec.encode(id)
        }
        guard id.recordNamespace == nil, source.map({ $0.matches(id) }) ?? true else { return nil }
        return "player.subtitle.delay.\(id.sourceID.uuidString).\(id.localID)"
    }
    func value(for id: MediaID, source: MediaSource?) -> Double {
        guard let key = key(id, source: source) else { return 0 }
        let value = defaults.double(forKey: key)
        return value.isFinite ? min(60, max(-60, value)) : 0
    }
    @discardableResult
    func save(_ value: Double, for id: MediaID, source: MediaSource?) -> Bool {
        guard value.isFinite, let key = key(id, source: source) else { return false }
        let write = {
            if value == 0 { defaults.removeObject(forKey: key) }
            else { defaults.set(value, forKey: key) }
        }
        do {
            if let source { try source.withCurrentCommit(write) } else { write() }
            return true
        } catch { return false }
    }
}
