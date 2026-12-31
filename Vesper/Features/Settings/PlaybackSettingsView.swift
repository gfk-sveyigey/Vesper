import SwiftUI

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

struct SubtitleSettingsView: View {
    @AppStorage(SubtitleProvider.orderKey) private var providerOrder = ""
    @FocusState private var focusedProvider: SubtitleProvider?
    @State private var expanded: SubtitleProvider?
    @State private var editMode: EditMode = .inactive
    private var providers: [SubtitleProvider] { SubtitleProvider.ordered(providerOrder) }

    var body: some View {
        SettingsPage {
            SettingsIntroCard(title: "字幕设置", symbol: "captions.bubble", description: "管理在线字幕源。字幕样式与同步可在播放界面调整。")
            SettingsSection("字幕源搜索顺序") {
                ForEach(providers, id: \.self) { provider in
                    SubtitleProviderSettings(provider: provider, expanded: $expanded, focusedProvider: $focusedProvider,
                                             sorting: editMode.isEditing)
                }
                .onMove { offsets, destination in
                    var updated = providers
                    updated.move(fromOffsets: offsets, toOffset: destination)
                    providerOrder = updated.map(\.rawValue).joined(separator: "|")
                }
            } footer: {
                Text("按顺序搜索已启用且已保存 API Key 的字幕源。点按网站名称设置密钥，点按「编辑」调整顺序。")
            }
        }
        .keyboardDismissToolbar()
        .navigationTitle("字幕设置")
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                EditButton().environment(\.editMode, $editMode)
            }
        }
        .environment(\.editMode, $editMode)
        .onChange(of: editMode) { _, mode in
            if mode.isEditing { expanded = nil }
        }
    }
}

/// Keep the provider name at full opacity; only the disclosure indicator responds to a press.
private struct SubtitleDisclosureStyle: ButtonStyle {
    let expanded: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label
            Spacer(minLength: 0)
            Image(systemName: "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(expanded ? 180 : 0))
                .opacity(configuration.isPressed ? 0.5 : 1)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct SubtitleProviderSettings: View {
    let provider: SubtitleProvider
    @Binding var expanded: SubtitleProvider?
    let sorting: Bool
    @AppStorage private var enabled: Bool
    @State private var key = ""
    @State private var saved = ""
    @State private var loaded = false
    @State private var failed = false
    let focusedProvider: FocusState<SubtitleProvider?>.Binding
    private var focused: Bool { focusedProvider.wrappedValue == provider }
    @Environment(\.dynamicTypeSize) private var typeSize

    init(provider: SubtitleProvider, expanded: Binding<SubtitleProvider?>,
         focusedProvider: FocusState<SubtitleProvider?>.Binding, sorting: Bool) {
        self.provider = provider
        _expanded = expanded
        self.focusedProvider = focusedProvider
        self.sorting = sorting
        _enabled = AppStorage(wrappedValue: provider == .open, provider.preference)
    }

    private var isExpanded: Bool { expanded == provider }
    private var status: LocalizedStringKey {
        if key != saved { return "更改未保存" }
        return saved.isEmpty ? "未设置 API Key" : "已保存 API Key"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if sorting {
                Text(verbatim: provider.rawValue).font(.body)
            } else {
                HStack(spacing: 12) {
                    Button {
                        expanded = isExpanded ? nil : provider
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: provider.rawValue).font(.body)
                            Text(status).font(.subheadline).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(SubtitleDisclosureStyle(expanded: isExpanded))
                    .accessibilityHint(isExpanded ? Text("收起") : Text("展开"))
                    Toggle(isOn: $enabled) { Text(verbatim: provider.rawValue) }
                        .toggleStyle(.switch).labelsHidden().fixedSize()
                        .onChange(of: enabled) { _, on in
                            if on && saved.isEmpty { expanded = provider }
                        }
                }
                if isExpanded {
                    HStack(spacing: 10) {
                        Image(systemName: "key.fill")
                            .font(.subheadline)
                            .foregroundStyle(focused ? Color.accentColor : Color.secondary)
                            .accessibilityHidden(true)
                        SecureField("API Key", text: $key)
                            .accessibilityLabel(Text(verbatim: "API Key"))
                            .textFieldStyle(.plain)
                            .font(.body)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused(focusedProvider, equals: provider)
                            .submitLabel(.done)
                            .onChange(of: key) { _, _ in failed = false }
                            .onSubmit { save() }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(failed ? Color.red : focused ? Color.accentColor : Color.clear, lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { focusedProvider.wrappedValue = provider }
                    if failed { Label("请检查 API Key", systemImage: "exclamationmark.circle").foregroundStyle(.red) }
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
                    layout {
                        Link(destination: provider.registration) {
                            Label("获取 API Key", systemImage: "arrow.up.right.square")
                                .frame(minHeight: 44)
                        }
                        if !typeSize.isAccessibilitySize { Spacer(minLength: 8) }
                        Button(action: save) {
                            Text("保存").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }
                        .disabled(key == saved)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .onAppear {
            guard !loaded else { return }
            saved = SubtitleKey(provider: provider).read()
            key = saved
            loaded = true
        }
    }

    private func save() {
        guard key != saved else { return }
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try SubtitleKey(provider: provider).save(value)
            saved = value
            key = value
            failed = false
            focusedProvider.wrappedValue = nil
            expanded = nil
        } catch { failed = true }
    }
}

struct PlayerSubtitleSettingsView: View {
    @ObservedObject var session: PlaybackSession
    @State private var portrait = false
    @State private var previewImage: UIImage?
    @State private var lastOpacity = 0.6
    @State private var editingDelay = false
    @State private var delayText = ""
    @Environment(\.dynamicTypeSize) private var typeSize

    private var delayValue: Double? {
        let normalized = delayText.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: "−", with: "-")
        guard let value = Double(normalized), (-60...60).contains(value) else { return nil }
        return value
    }

    private var backgroundEnabled: Binding<Bool> {
        Binding(get: { session.subtitleStyle.opacity > 0 }, set: { enabled in
            if !enabled { lastOpacity = session.subtitleStyle.opacity }
            setting(\.opacity).wrappedValue = enabled ? lastOpacity : 0
        })
    }
    private func setting<T>(_ path: WritableKeyPath<VesperSubtitleStyle, T>) -> Binding<T> {
        Binding(get: { session.subtitleStyle[keyPath: path] }, set: { value in
            var style = session.subtitleStyle
            style[keyPath: path] = value
            session.setSubtitleStyle(style)
        })
    }

    private func color(_ path: WritableKeyPath<VesperSubtitleStyle, Int>) -> Binding<Color> {
        let rgb = setting(path)
        return Binding(get: { Color(uiColor: VesperSubtitleStyle.rgb(rgb.wrappedValue)) }, set: { value in
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            guard UIColor(value).getRed(&r, green: &g, blue: &b, alpha: nil) else { return }
            func byte(_ v: CGFloat) -> Int { Int((min(1, max(0, v)) * 255).rounded()) }
            rgb.wrappedValue = (byte(r) << 16) | (byte(g) << 8) | byte(b)
        })
    }

    private func slider(_ title: LocalizedStringKey, _ value: Binding<Double>, _ range: ClosedRange<Double>,
                        percent: Bool = false) -> some View {
        VStack {
            LabeledContent(title, value: String(format: "%.0f", value.wrappedValue) + (percent ? "%" : ""))
            Slider(value: value, in: range, step: 1) { Text(title) }
        }
    }

    private var timing: some View {
        SettingsSection("时间同步") {
            let delay = Binding(get: { session.subtitleDelay }, set: { session.setSubtitleDelay($0) })
            let value = String(format: "%+.1f s", session.subtitleDelay)
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
            layout {
                Button {
                    delayText = String(format: "%.1f", session.subtitleDelay)
                    editingDelay = true
                } label: {
                    LabeledContent("字幕延迟") { Text(verbatim: value).monospacedDigit().foregroundStyle(.tint) }
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                Stepper("字幕延迟", value: delay, in: -60...60, step: 0.1)
                    .labelsHidden().accessibilityValue(Text(verbatim: value))
            }
            if session.subtitleDelay != 0 { Button("重置延迟") { session.setSubtitleDelay(0) } }
        } footer: {
            Text("负值提前，正值延后。仅为当前影片保存。")
        }
    }

    private var previewStyle: VesperSubtitleStyle {
        let size = session.videoView?.superview?.bounds.size ?? .zero
        let viewport = portrait == (size.height > size.width) ? size : CGSize(width: size.height, height: size.width)
        return session.subtitleStyle.fitted(to: session.subtitleVideoSize, viewport: viewport, mode: session.inlineAspectMode)
    }

    private var preview: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.15), Color(white: 0.72)], startPoint: .leading, endPoint: .trailing)
            if let previewImage {
                GeometryReader { box in
                    Image(uiImage: previewImage).resizable().scaledToFill()
                        .frame(width: box.size.width, height: box.size.height)
                }
            }
            SubtitlePreview(style: previewStyle,
                            portrait: portrait)
        }
        .frame(height: max(116, session.subtitleStyle.size * 3 + session.subtitleStyle.lineSpacing + 16))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .ignore).accessibilityLabel("字幕预览")
    }

    var body: some View {
        GeometryReader { area in
            let pinPreview = area.size.height >= 480 && !typeSize.isAccessibilitySize
            VStack(spacing: 0) {
                if pinPreview { preview.padding(.horizontal, 20).padding(.vertical, 8) }
                settings(pinPreview: pinPreview).clipped()
            }
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .onAppear {
            if let bounds = session.videoView?.superview?.bounds, !bounds.isEmpty { portrait = bounds.height > bounds.width }
        }
        .task(id: session.currentItem?.id) {
            previewImage = nil
            guard session.currentItem != nil else { return }
            let image = await session.scrubPreview(at: session.currentTime)
            if !Task.isCancelled { previewImage = image }
        }
        .alertKeyboardDismissToolbar(isPresented: editingDelay)
        .alert("字幕延迟", isPresented: $editingDelay) {
            TextField("字幕延迟", text: $delayText).keyboardType(.numbersAndPunctuation)
            Button("取消", role: .cancel) {}
            Button("完成") { if let delayValue { session.setSubtitleDelay(delayValue) } }.disabled(delayValue == nil)
        } message: { Text("输入秒数（-60 至 60）") }
        .navigationTitle("字幕样式")
        .toolbarTitleDisplayMode(.inline)
    }

    private func settings(pinPreview: Bool) -> some View {
        SettingsPage {
            if !pinPreview {
                preview.listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
            }
            SettingsSection("文字") {
                slider("字幕字号", Binding(get: { session.subtitleStyle.size }, set: { session.setSubtitleSize($0) }), 12...48)
                SettingsPicker("字体", selection: setting(\.face)) {
                    Text("默认").tag(VesperSubtitleStyle.Face.system)
                    Text("圆体").tag(VesperSubtitleStyle.Face.rounded)
                    Text("衬线").tag(VesperSubtitleStyle.Face.serif)
                    Text("等宽").tag(VesperSubtitleStyle.Face.mono)
                }
                Toggle("粗体", isOn: setting(\.bold))
                ColorPicker("字幕颜色", selection: color(\.color), supportsOpacity: false)
            }
            SettingsSection("文字效果") {
                Stepper(value: setting(\.outline), in: 0...10) {
                    LabeledContent("描边宽度", value: "\(Int(session.subtitleStyle.outline))%")
                }
                Toggle("文字阴影", isOn: setting(\.shadow))
                Stepper(value: setting(\.lineSpacing), in: 0...16) {
                    LabeledContent("行距", value: String(Int(session.subtitleStyle.lineSpacing)))
                }
            }
            SettingsSection {
                Toggle("字幕背景", isOn: backgroundEnabled)
                if backgroundEnabled.wrappedValue {
                    ColorPicker("背景颜色", selection: color(\.background), supportsOpacity: false)
                    slider("不透明度", Binding(get: { session.subtitleStyle.opacity * 100 },
                                           set: { setting(\.opacity).wrappedValue = $0 / 100 }), 1...100, percent: true)
                }
            }
            SettingsSection("底部位置") {
                Picker("底部位置", selection: $portrait) {
                    Text("横屏").tag(false)
                    Text("竖屏").tag(true)
                }.pickerStyle(.segmented)
                slider("底部位置", setting(portrait ? \.portrait : \.landscape), 0...50, percent: true)
            }
            timing
            SettingsSection {
                Button("恢复默认样式") { lastOpacity = 0.6; session.setSubtitleStyle(.init()) }
            } footer: {
                Text("样式适用于 Vesper 绘制的文字字幕。系统渲染的字幕不支持自定义延迟。")
            }
        }
    }
}

private struct SubtitlePreview: UIViewRepresentable {
    let style: VesperSubtitleStyle
    let portrait: Bool

    final class Preview: UIView {
        var style = VesperSubtitleStyle()
        var portrait = false
        override func draw(_ rect: CGRect) {
            let sample = VesperLocalization.string("每一次出发，") + "\n" + VesperLocalization.string("都能遇见新风景。")
            style.draw(sample, in: bounds, portraitLayout: portrait)
        }
    }

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.isOpaque = false
        view.contentMode = .redraw
        return view
    }

    func updateUIView(_ view: Preview, context: Context) {
        guard view.style != style || view.portrait != portrait else { return }
        view.style = style
        view.portrait = portrait
        view.setNeedsDisplay()
    }
}

struct DanmakuSettingsView: View {
    var body: some View {
        SettingsPage {
            SettingsIntroCard(title: "弹幕设置", symbol: "text.bubble",
                              description: "调整弹幕字号、速度、透明度和显示区域，管理屏蔽规则与在线 API。")
            DanmakuPreferenceSections(showsSourceManagement: true)
        }
        .keyboardDismissToolbar()
        .navigationTitle("弹幕设置")
        .toolbarTitleDisplayMode(.inline)
    }
}
