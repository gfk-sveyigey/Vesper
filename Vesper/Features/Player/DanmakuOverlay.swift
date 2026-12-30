import SwiftUI
import UIKit
import CryptoKit
import UniformTypeIdentifiers

@MainActor
final class PlayerDanmaku: ObservableObject {
    @Published var comments: [DanmakuComment] = [] { didSet { revision += 1 } }
    @Published private(set) var revision = 0
    @Published var filename: String?
    @Published var offset: Double = 0
    @Published private(set) var isImporting = false

    private struct Match: Codable {
        let sourceID: UUID
        let endpoint: String
        let workID: String
        let episodeID: String
        let anchor: Int?

        @MainActor var service: DanmakuAPISource? {
            DanmakuAPISources.shared.sources.first {
                $0.enabled && $0.id == sourceID && PlayerDanmaku.digest($0.address) == endpoint
            }
        }
    }

    private static func digest(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }

    private var itemKey: String?
    private var seasonKey: String?
    private var episodeNumber: Int?
    private var metadataTask: Task<Void, Never>?
    private var automaticTask: Task<Void, Never>?
    private var manualChoice: Match?
    private var retired = false
    private var defaults: UserDefaults { .standard }
    private var enabled: Bool {
        (defaults.object(forKey: "danmaku.enabled") as? Bool ?? true) &&
        (defaults.object(forKey: "danmaku.autoMatch") as? Bool ?? true)
    }

    func retire() {
        retired = true
        metadataTask?.cancel()
        automaticTask?.cancel()
    }

    func prepare(item: MediaItem, source: MediaSource?, details: Task<EmbyDetailMetadata?, Never>?) {
        guard let source, source.id == item.id.sourceID, !retired else { return }
        let scope = AppCacheStore.scope(for: source)
        let key = "danmaku.item.v1." + Self.digest("\(scope)|\(item.id.localID)")
        if let itemKey, itemKey != key {
            automaticTask?.cancel()
            automaticTask = nil
            seasonKey = nil
            episodeNumber = nil
            manualChoice = nil
            comments = []; filename = nil; offset = 0
        }
        if itemKey == key, seasonKey != nil || details == nil { return }
        itemKey = key
        metadataTask?.cancel()
        if let details {
            metadataTask = Task { [weak self] in
                guard let info = await details.value, !Task.isCancelled, let self, !self.retired,
                      let series = info.item.embySeriesID ?? info.series?.id.localID ?? item.embySeriesID,
                      !series.isEmpty, let season = info.seasonNumber, season > 0,
                      let number = info.episodeNumber, (1...99999).contains(number) else { return }
                self.episodeNumber = number
                self.seasonKey = "danmaku.season.v1." + Self.digest("\(scope)|\(series)|\(season)")
                if let choice = self.manualChoice { self.saveSeason(choice) }
                else { self.restore() }
            }
        }
        restore()
    }

    private func saveSeason(_ choice: Match) {
        guard let seasonKey, let episodeNumber else { return }
        let anchor = Match(sourceID: choice.sourceID, endpoint: choice.endpoint, workID: choice.workID,
                           episodeID: choice.episodeID, anchor: episodeNumber)
        if let bytes = try? JSONEncoder().encode(anchor) { defaults.set(bytes, forKey: seasonKey) }
    }

    func select(_ episode: DanmakuAPIItem, work: DanmakuAPIItem, source: DanmakuAPISource,
                comments: [DanmakuComment]) {
        guard !retired else { return }
        automaticTask?.cancel()
        let choice = Match(sourceID: source.id, endpoint: Self.digest(source.address), workID: work.id,
                           episodeID: episode.id, anchor: nil)
        manualChoice = choice
        if let itemKey, let bytes = try? JSONEncoder().encode(choice) {
            defaults.set(bytes, forKey: itemKey)
            saveSeason(choice)
        }
        display(comments, source: source, episode: episode)
    }

    private func display(_ rows: [DanmakuComment], source: DanmakuAPISource, episode: DanmakuAPIItem) {
        comments = rows
        filename = episode.title == episode.id ? source.name : "\(source.name) · \(episode.title)"
        offset = 0
    }

    func remove() {
        automaticTask?.cancel()
        manualChoice = nil
        // An explicit exclusion must win over the season rule on the next visit.
        if let itemKey { defaults.set(false, forKey: itemKey) }
        comments = []; filename = nil; offset = 0
    }

    func visibilityChanged(_ visible: Bool) {
        if visible { restore() }
        else { automaticTask?.cancel(); automaticTask = nil }
    }

    private func restore() {
        guard enabled, !retired, comments.isEmpty, automaticTask == nil, let itemKey else { return }
        let key: String
        if defaults.object(forKey: itemKey) != nil { key = itemKey }
        else if let seasonKey { key = seasonKey }
        else { return }
        guard let bytes = defaults.data(forKey: key),
              let match = try? JSONDecoder().decode(Match.self, from: bytes), let service = match.service else { return }
        let target = episodeNumber
        automaticTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.automaticTask = nil } }
            do {
                let episode: DanmakuAPIItem
                if let anchor = match.anchor {
                    guard let target, !Task.isCancelled else { return }
                    let list = try await DanmakuAPI.episodes(source: service, id: match.workID)
                    guard let found = DanmakuEpisodeMatch.resolve(list, anchorID: match.episodeID,
                                                                 anchorNumber: anchor, target: target) else { return }
                    episode = found
                } else {
                    episode = DanmakuAPIItem(id: match.episodeID, title: match.episodeID)
                }
                guard !Task.isCancelled, self?.enabled == true, match.service != nil else { return }
                let rows = try await DanmakuAPI.comments(source: service, id: episode.id)
                guard !Task.isCancelled, let self, self.enabled, !self.retired, self.comments.isEmpty,
                      let current = match.service else { return }
                self.display(rows, source: current, episode: episode)
            } catch {
                // Background matching is optional; manual search remains available.
                return
            }
        }
    }

    func importFile(_ url: URL) async throws {
        guard !isImporting else { return }
        isImporting = true
        defer { isImporting = false }
        let parsed = try await Task.detached(priority: .userInitiated) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: 16 * 1024 * 1024 + 1) ?? Data()
            return try DanmakuXMLParser.parse(data)
        }.value
        try Task.checkCancellation()
        automaticTask?.cancel()
        manualChoice = nil
        comments = parsed; filename = url.lastPathComponent; offset = 0
    }
}

struct DanmakuOverlay: View {
    @ObservedObject var session: PlaybackSession
    @ObservedObject var document: PlayerDanmaku
    private var preferences = DanmakuPreferences()
    @State private var positions: [DanmakuPlacement] = []
    @State private var anchor = Date()
    private var size: CGFloat { CGFloat(min(40, max(14, preferences.fontSize))) }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if preferences.enabled && !positions.isEmpty && !session.isPictureInPictureActive {
                    // An empty overlay must not start a separate animation clock when
                    // playback begins. Active comments follow the scene's UI cadence.
                    TimelineView(.animation(paused: !session.isPlaying || session.isSeeking || session.isLoading)) { timeline in
                        Canvas { context, bounds in
                            guard preferences.enabled, !session.isPictureInPictureActive else { return }
                            let elapsed = session.isPlaying && !session.isSeeking && !session.isLoading
                                ? min(0.5, max(0, timeline.date.timeIntervalSince(anchor))) * Double(session.effectiveRate) : 0
                            let time = session.currentTime + elapsed - document.offset
                            // Binary search bounds the work to the short active window, not the entire file.
                            var low = 0, high = positions.count
                            while low < high {
                                let mid = (low + high) / 2
                                if positions[mid].comment.time < time - 20 { low = mid + 1 } else { high = mid }
                            }
                            for entry in positions[low...] {
                                let age = time - entry.comment.time
                                if age < 0 { break }
                                guard age < entry.lifetime else { continue }
                                let c = preferences.colored ? entry.comment.color : 0xFFFFFF
                                let color = Color(red: Double((c >> 16) & 255) / 255, green: Double((c >> 8) & 255) / 255, blue: Double(c & 255) / 255)
                                let label = Text(entry.comment.text).font(.system(size: size, weight: preferences.bold ? .bold : .regular)).foregroundColor(color)
                                let x = entry.scrolling
                                    ? bounds.width - CGFloat(age / entry.lifetime) * (bounds.width + CGFloat(entry.width)) + CGFloat(entry.width) / 2
                                    : bounds.width / 2
                                var shaded = context
                                if preferences.shadow {
                                    shaded.addFilter(.shadow(color: .black.opacity(0.95), radius: 1, x: 1, y: 1))
                                }
                                shaded.draw(label, at: CGPoint(x: x, y: CGFloat(entry.y)))
                            }
                        }
                    }
                }
            }
            .task(id: "\(geometry.size.width)-\(geometry.size.height)-\(preferences.layoutKey)-\(document.revision)") {
                layout(in: geometry.size)
            }
        }
        .opacity(min(1, max(0.1, preferences.opacity)))
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: preferences.enabled && preferences.autoMatch) { _, value in document.visibilityChanged(value) }
        .onChange(of: session.currentTime) { _, _ in anchor = Date() }
        .onChange(of: session.isPlaying) { _, _ in anchor = Date() }
    }

    private func layout(in bounds: CGSize) {
        positions = DanmakuLayout.build(comments: document.comments, width: Double(bounds.width),
                                        height: Double(bounds.height), options: preferences.options) { text in
            Double((text as NSString).size(withAttributes: [
                .font: UIFont.systemFont(ofSize: size, weight: preferences.bold ? .bold : .regular)
            ]).width)
        }
    }
}

struct PlayerDanmakuSettingsView: View {
    @ObservedObject var document: PlayerDanmaku
    var body: some View {
        SettingsPage {
            SettingsIntroCard(title: "弹幕设置", symbol: "text.bubble", description: "调整当前弹幕的时间偏移与显示偏好。")
            SettingsSection("当前视频弹幕") {
                if let filename = document.filename {
                    Text(filename)
                    Text(String(format: VesperLocalization.string("%lld 条弹幕"), document.comments.count)).foregroundStyle(.secondary)
                    Stepper(value: $document.offset, in: -600...600, step: 0.5) {
                        Text(String(format: VesperLocalization.string("时间偏移：%.1f 秒"), document.offset))
                    }
                    Button("移除当前弹幕", role: .destructive) {
                        document.remove()
                    }
                } else {
                    Text("尚未加载弹幕").foregroundStyle(.secondary)
                }
            } footer: {
                Text("正偏移表示延后显示。移除后，此视频不再自动加载弹幕。画中画不显示弹幕。")
            }
            DanmakuPreferenceSections()
        }
        .keyboardDismissToolbar()
        .navigationTitle("弹幕设置")
        .toolbarTitleDisplayMode(.inline)
    }
}
