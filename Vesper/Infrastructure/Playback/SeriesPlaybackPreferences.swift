import Foundation
import CryptoKit

/// Persist only user choices. A missing track on one episode must never rewrite the series default.
@MainActor
struct SeriesPlaybackPreferences {
    private let key: String
    private let context: EmbyOperationContext

    init?(source: MediaSource?, seriesID: String?) {
        guard let source, source.kind == .emby, source.isAccessCurrent, source.hasPersonalIdentity,
              let context = source.operationContext, let seriesID, !seriesID.isEmpty else { return nil }
        self.context = context
        key = "player.series.v2." + Self.digest(MediaSourceCacheIdentity.scope(for: source) + "|" + seriesID)
    }

    init?(source: MediaSource?, episode: MediaItem?) {
        guard let source, let episode, episode.embyItemType == "Episode", source.matches(episode.id) else { return nil }
        self.init(source: source, seriesID: episode.embySeriesID)
    }

    private nonisolated static func digest(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    struct Track: Codable {
        let language: String
        let script: String?
        let titleHash: String?
        let codec: String?
        let channels: Int?

        @MainActor init(_ track: EngineTrack) {
            language = EmbyTrackPreferences.normalized(track.language ?? "")
            script = PlaybackCore.chineseScript(track)
            let title = (track.sourceTitle ?? track.name).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            titleHash = title.isEmpty ? nil : SeriesPlaybackPreferences.digest(title)
            codec = track.codec?.lowercased()
            channels = track.channels
        }

        @MainActor init(_ stream: EmbyMediaStreamDetails) {
            self.init(EngineTrack(id: "", name: stream.title ?? stream.displayTitle ?? "",
                                  language: stream.language, codec: stream.codec, channels: stream.channels))
        }

        private func score(_ other: Track) -> Int? {
            guard language == other.language, script == nil || script == other.script else { return nil }
            let sameTitle = titleHash != nil && titleHash == other.titleHash
            guard sameTitle || (!language.isEmpty && language != "und") else { return nil }
            var score = sameTitle ? 8 : 0
            if channels != nil && channels == other.channels { score += 2 }
            if codec != nil && codec == other.codec { score += 1 }
            return score
        }

        @MainActor func match(_ streams: [EmbyMediaStreamDetails], type: String) -> Int? {
            var best: Int?, highest = -1
            for stream in streams where stream.type == type {
                guard let score = score(Track(stream)) else { continue }
                if score > highest { highest = score; best = stream.id }
                else if score == highest { best = nil }
            }
            return best
        }
    }

    struct Choices: Codable {
        var rate: Float?
        var format: EmbyVersionMatcher.Format?
        var audio: Track?
        var subtitle: Track?
        var subtitlesOff = false

        var needsStreamMetadata: Bool { format != nil || audio != nil || subtitle != nil }

        func version(in versions: [EmbyMediaVersionDetails]) -> EmbyMediaVersionDetails? {
            guard let format, let index = EmbyVersionMatcher.bestIndex(current: format,
                candidates: versions.map(EmbyVersionMatcher.format)) else { return nil }
            return versions[index]
        }

        @MainActor func selection(_ streams: [EmbyMediaStreamDetails], type: String) -> Int? {
            if type == "Subtitle" && subtitlesOff { return nil }
            let preference = type == "Audio" ? audio : subtitle
            return preference?.match(streams, type: type) ?? EmbyTrackPreferences.selection(streams, type: type)
        }
    }

    var choices: Choices {
        guard context.isCurrent, let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode(Choices.self, from: data) else { return Choices() }
        return saved
    }

    func update(_ change: (inout Choices) -> Void) {
        var value = choices
        change(&value)
        if let data = try? JSONEncoder().encode(value) { try? context.withCurrentCommit { UserDefaults.standard.set(data, forKey: key) } }
    }
}
