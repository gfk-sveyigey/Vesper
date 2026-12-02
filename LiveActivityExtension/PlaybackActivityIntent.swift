import AppIntents

struct PlaybackActivityIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "播放控制"

    @Parameter(title: "操作")
    var action: String

    @MainActor static var handleAction: ((String) -> Void)?

    init() {}

    init(_ action: String) {
        self.action = action
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        Self.handleAction?(action)
        return .result()
    }
}
