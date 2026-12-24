import SwiftUI
import Speech
import Combine

enum PlaybackPreferences {
    static var preferredDecoder: PlaybackDecoder { PlaybackDecoder(rawValue: UserDefaults.standard.string(forKey: "player.decoder") ?? "hardware") ?? .hardware }
    static var backgroundEnabled: Bool { UserDefaults.standard.object(forKey: "player.background.enabled") as? Bool ?? true }
    static var backgroundMode: String { UserDefaults.standard.string(forKey: "player.background.mode") ?? "audio" }
    static var remembersProgress: Bool { UserDefaults.standard.object(forKey: "player.rememberProgress") as? Bool ?? true }
    static var showsRemainingDuration: Bool { UserDefaults.standard.object(forKey: "player.showsRemainingDuration") as? Bool ?? false }
    static let preciseSeekingKey = "player.preciseSeeking"
    static var preciseSeeking: Bool { UserDefaults.standard.bool(forKey: preciseSeekingKey) }
    static let headphoneSpatialAudioKey = "player.headphoneSpatialAudio"
    static var headphoneSpatialAudio: Bool {
        UserDefaults.standard.object(forKey: headphoneSpatialAudioKey) as? Bool ?? true
    }
    static let alwaysShowsMoreControlsKey = "player.alwaysShowsMoreControls"
}

enum PlaybackDecoder: String, CaseIterable, Identifiable {
    case hardware, software
    var id: Self { self }
    var title: String { self == .hardware ? "硬件解码" : "软件解码" }
}

struct PlaybackSettingsView: View {
    @ObservedObject var session: PlaybackSession
    @AppStorage("miniPlayer.enabled") private var miniPlayerEnabled = true
    @AppStorage("miniPlayer.alwaysVisible") private var miniPlayerAlwaysVisible = true
    @AppStorage("player.background.enabled") private var backgroundEnabled = true
    @AppStorage("player.background.mode") private var backgroundMode = "audio"
    @AppStorage("player.decoder") private var decoder = PlaybackDecoder.hardware
    @AppStorage("player.playbackRate") private var defaultRate = 1.0
    @AppStorage("player.rememberProgress") private var remembersProgress = true
    @AppStorage("player.showsRemainingDuration") private var showsRemainingDuration = false
    @AppStorage("player.gesture.skipSeconds") private var skipSeconds = 15.0
    @AppStorage(PlaybackPreferences.preciseSeekingKey) private var preciseSeeking = false
    @AppStorage(PlaybackPreferences.headphoneSpatialAudioKey) private var headphoneSpatialAudio = true
    @AppStorage(PlaybackPreferences.alwaysShowsMoreControlsKey) private var alwaysShowsMoreControls = false
    var body: some View {
        SettingsPage {
            Group {
                SettingsIntroCard(title: "播放设置", symbol: "play.circle", description: "设置默认解码方式，调整后台播放、迷你播放器、续播和播放速度。")
                SettingsSection {
                    SettingsPicker("优先解码方式", selection: $decoder) {
                        ForEach(PlaybackDecoder.allCases) { mode in
                            Text(LocalizedStringKey(mode.title)).tag(mode)
                        }
                    }
                }
                SettingsSection {
                    Toggle("后台播放", isOn: $backgroundEnabled)
                    SettingsPicker("后台播放方式", selection: $backgroundMode) {
                        Text("音频播放").tag("audio")
                        Text("画中画播放").tag("pip")
                    }
                    .pickerStyle(.menu)
                    .disabled(!backgroundEnabled)
                }
                SettingsSection {
                    Toggle("启用迷你播放器", isOn: $miniPlayerEnabled)
                    if #available(iOS 26.1, *) {
                        Toggle("常显迷你播放器", isOn: $miniPlayerAlwaysVisible)
                        .disabled(!miniPlayerEnabled)
                    }
                } footer: {
                    Text("关闭常显后，仅在有可播放内容时显示迷你播放器。")
                }
                SettingsSection {
                    Toggle("按进度续播", isOn: $remembersProgress)
                    Toggle("精准定位", isOn: $preciseSeeking)
                    Toggle("耳机空间音效", isOn: $headphoneSpatialAudio)
                    SettingsPicker("快进快退时长", selection: $skipSeconds) {
                        ForEach([5.0, 10, 15, 30], id: \.self) { seconds in
                            Text(verbatim: String(format: VesperLocalization.string("%d 秒"), Int(seconds))).tag(seconds)
                        }
                    }
                    .pickerStyle(.menu)
                    SettingsPicker("默认播放速度", selection: $defaultRate) {
                        ForEach([0.5, 0.75, 1, 1.25, 1.5, 2], id: \.self) { rate in
                            Text(verbatim: String(format: "%g×", Double(rate))).tag(rate)
                        }
                    }
                } footer: {
                    Text("将多声道音频处理为空间感耳机立体声；单声道和立体声保持不变，效果取决于当前播放引擎路径。")
                }
                SettingsSection {
                    Toggle("显示剩余时长", isOn: $showsRemainingDuration)
                } footer: {
                    Text("关闭时显示视频总时长；开启后显示剩余时长。")
                }
                SettingsSection {
                    Toggle("常显更多控制按钮", isOn: $alwaysShowsMoreControls)
                }
            }
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .background(VesperTheme.background)
        .navigationTitle("播放设置")
        .toolbarTitleDisplayMode(.inline)
        .onAppear { session.setBackgroundPreferences(enabled: backgroundEnabled, mode: backgroundMode) }
        .onChange(of: backgroundEnabled) { _, value in session.setBackgroundPreferences(enabled: value, mode: backgroundMode) }
        .onChange(of: backgroundMode) { _, value in session.setBackgroundPreferences(enabled: backgroundEnabled, mode: value) }
        .onChange(of: remembersProgress) { _, enabled in
            if !enabled { session.clearSavedProgress() }
        }
    }
}

@MainActor
final class LiveCaptionModels: ObservableObject {
    static let shared = LiveCaptionModels()

    @Published private(set) var supported: [Locale] = []
    @Published private(set) var installed: [Locale] = []
    @Published private(set) var busy: Locale?
    @Published private(set) var downloadProgress: Progress?
    @Published private(set) var failed = false
    private var revision = 0

    static func name(for locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    func refresh() async {
        revision += 1
        let token = revision
        let available = SpeechTranscriber.isAvailable
        let all = available ? await SpeechTranscriber.supportedLocales : []
        let downloaded = available ? await SpeechTranscriber.installedLocales : []
        guard token == revision else { return }
        supported = all.sorted { Self.name(for: $0).localizedStandardCompare(Self.name(for: $1)) == .orderedAscending }
        installed = supported.filter { downloaded.contains($0) }
    }

    func download(_ locale: Locale) async {
        guard busy == nil, !installed.contains(locale) else { return }
        busy = locale
        failed = false
        defer {
            downloadProgress = nil
            busy = nil
        }
        do {
            let module = SpeechTranscriber(locale: locale, preset: .timeIndexedProgressiveTranscription)
            let added = try await AssetInventory.reserve(locale: locale)
            do {
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                    downloadProgress = request.progress
                    try await request.downloadAndInstall()
                }
            } catch {
                if added { await AssetInventory.release(reservedLocale: locale) }
                throw error
            }
        } catch { failed = true }
        await refresh()
    }
}

struct SubtitleSettingsView: View {
    @ObservedObject private var models = LiveCaptionModels.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        SettingsPage {
            SettingsIntroCard(title: "字幕设置", symbol: "captions.bubble",
                              description: "下载语言模型，在播放时离线生成实时字幕。")
            SettingsSection("实时字幕") {
                NavigationLink {
                    LiveCaptionModelSettingsView()
                } label: {
                    HStack {
                        Label("语言模型", systemImage: "waveform")
                        Spacer()
                        HStack(spacing: 4) {
                            Text(models.installed.count, format: .number)
                            Text("已下载")
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            if let locale = models.busy {
                LiveCaptionDownloadStatus(locale: locale, progress: models.downloadProgress)
            }
            Text("其他字幕设置请在播放界面打开。").font(.footnote).foregroundStyle(.secondary)
        }
        .navigationTitle("字幕设置")
        .toolbarTitleDisplayMode(.inline)
        .task(id: scenePhase) {
            if scenePhase == .active { await models.refresh() }
        }
    }
}

private struct LiveCaptionDownloadStatus: View {
    let locale: Locale
    let progress: Progress?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: LiveCaptionModels.name(for: locale))
            if let progress {
                ProgressView(progress)
            } else {
                ProgressView()
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}

private struct LiveCaptionModelSettingsView: View {
    @ObservedObject private var models = LiveCaptionModels.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        SettingsPage {
            SettingsSection("实时字幕") {
                if models.supported.isEmpty {
                    Text("没有可用的语言模型").foregroundStyle(.secondary)
                }
                ForEach(models.supported, id: \.identifier) { locale in
                    let installed = models.installed.contains(locale)
                    HStack {
                        VStack(alignment: .leading) {
                            Text(verbatim: LiveCaptionModels.name(for: locale))
                            if installed { Text("已下载").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if models.busy == locale {
                            if let progress = models.downloadProgress {
                                ProgressView(progress).frame(width: 100)
                            } else {
                                ProgressView()
                            }
                        } else if !installed {
                            Button("下载模型") {
                                Task { await models.download(locale) }
                            }.disabled(models.busy != nil)
                        }
                    }
                }
                if models.failed { Text("无法管理语言模型，请重试。").foregroundStyle(.secondary) }
            } footer: {
                Text("可以离开此页面。切到后台或退出 App 后，下载可能中断；模型文件由系统管理。")
            }
        }
        .navigationTitle("语言模型")
        .toolbarTitleDisplayMode(.inline)
        .task(id: scenePhase) {
            if scenePhase == .active { await models.refresh() }
        }
    }
}

struct PlayerSubtitleSettingsView: View {
    @ObservedObject var session: PlaybackSession
    var body: some View {
        SettingsPage {
            SettingsIntroCard(title: "字幕设置", symbol: "captions.bubble", description: "调整当前内核支持的字幕显示与同步选项。")
            SettingsSection("Aether 字幕") {
                Slider(value: Binding(get: { session.subtitleSize }, set: { session.setSubtitleSize($0) }), in: 14...40, step: 1)
                LabeledContent("字幕字号", value: String(format: "%.0f", session.subtitleSize))
            } footer: {
                Text("字号仅用于支持样式覆盖的原生文本字幕，软件路径或图片字幕可能不生效。当前引擎没有跨播放路径通用的字幕延迟接口，暂不提供延迟调整。")
            }
        }
        .navigationTitle("字幕设置")
        .toolbarTitleDisplayMode(.inline)
    }
}

struct DanmakuSettingsView: View {
    var body: some View {
        SettingsPage {
            SettingsIntroCard(title: "弹幕设置", symbol: "text.bubble",
                              description: "调整弹幕字号、速度、透明度和显示区域，管理屏蔽规则与在线 API。")
            DanmakuPreferenceSections(showsSourceManagement: true)
        }
        .navigationTitle("弹幕设置")
        .toolbarTitleDisplayMode(.inline)
    }
}
