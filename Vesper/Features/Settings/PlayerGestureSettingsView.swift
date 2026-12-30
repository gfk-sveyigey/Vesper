import SwiftUI
import UIKit

struct PlayerGestureSettingsView: View {
    @State private var selected: GestureSettingsEntry?
    @AppStorage(PlayerGesturePreferences.holdRateKey) private var holdRate = 2.0
    @State private var revision = 0
    @State private var confirmingReset = false
    @State private var showingRegions = false
    @State private var showingPairs = false

    var body: some View {
        let _ = revision
        let entries = gestureEntries
        return SettingsPage {
            SettingsIntroCard(title: "播放手势", symbol: "hand.draw", description: "为单指和双指手势分配操作，自定义触发区域与成对手势。")
            SettingsSection {
                settingsEntry("区域范围设置", symbol: "rectangle.split.3x1", destination: .regions)
                settingsEntry("组合手势设置", symbol: "arrow.up.arrow.down", destination: .pairs)
            }
            SettingsSection {
                GesturePicker("长按默认倍速", selection: $holdRate, groups: [PlayerGesturePreferences.holdRates]) { rate in
                    Text(verbatim: String(format: "%g×", rate))
                }
            } footer: {
                Text("长按倍速时，上滑加速，下滑减速，松手恢复原速。")
            }
            ForEach(1...2, id: \.self) { fingers in
                SettingsSection(fingers == 1 ? "单指" : "双指") {
                    ForEach(entries.filter { $0.fingers == fingers }) { entry in
                        Button { selected = entry } label: {
                            HStack(spacing: 8) {
                                GestureSummary(entry: entry)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 28)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("gestureSettings.\(entry.id)")
                    }
                }
            }
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .background(VesperTheme.background)
        .navigationTitle("播放手势")
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("恢复默认", systemImage: "arrow.counterclockwise") { confirmingReset = true }
                    .labelStyle(.iconOnly)
                    .tint(nil)
            }
        }
        .alert("恢复默认手势？", isPresented: $confirmingReset) {
            Button("恢复默认", role: .destructive) { PlayerGesturePreferences.reset(); revision += 1 }
            Button("取消", role: .cancel) { }
        }
        .sheet(item: $selected, onDismiss: { revision += 1 }) { entry in
            GestureEditor(entry: entry)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showingRegions) {
            NavigationStack { GestureRegionSettingsView() }
                .presentationDetents([.custom(GestureRegionsDetent.self)])
                .presentationDragIndicator(.visible)
                .onAppear { logSheet(.regions, event: "presented") }
        }
        .sheet(isPresented: $showingPairs, onDismiss: { revision += 1 }) {
            NavigationStack { GesturePairSettingsView(changed: { revision += 1 }) }
                .presentationDetents([.custom(GesturePairsDetent.self)])
                .presentationDragIndicator(.visible)
                .onAppear { logSheet(.pairs, event: "presented") }
        }
    }

    private func settingsEntry(_ title: LocalizedStringKey, symbol: String, destination: GestureSettingsSheet) -> some View {
        Button {
            logSheet(destination, event: "tapped")
            switch destination {
            case .regions: showingRegions = true
            case .pairs: showingPairs = true
            }
        } label: {
            HStack(spacing: 12) {
                Label {
                    Text(title).foregroundStyle(.primary)
                } icon: {
                    Image(systemName: symbol).foregroundStyle(.tint)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("gestureSettings.\(destination.rawValue)")
    }

    private func logSheet(_ destination: GestureSettingsSheet, event: String) {
        AppLog.runtimeEntries.append("\(ISO8601DateFormatter().string(from: Date())) [GestureSettings] \(destination.rawValue) \(event)")
    }

    // Flatten the dynamic groups so identity includes both finger count and
    // paired/independent mode, rather than relying on nested lazy ForEach IDs.
    private var gestureEntries: [GestureSettingsEntry] {
        var entries: [GestureSettingsEntry] = []
        for fingers in 1...2 {
            // Preserve the position of each pair when its two directions are edited separately.
            for kind in PlayerGestureKind.allCases where !kind.needsTwoFingers || fingers == 2 {
                if let pair = PlayerGesturePair.containing(kind), PlayerGesturePreferences.pairEnabled(pair, fingers) {
                    guard kind == pair.positive else { continue }
                    entries.append(GestureSettingsEntry(fingers: fingers, kind: kind, pair: pair))
                } else {
                    entries.append(GestureSettingsEntry(fingers: fingers, kind: kind, pair: nil))
                }
            }
        }
        return entries
    }
}

/// Render the closed value explicitly so menu updates can't replace its foreground color.
private struct GesturePicker<Value: Hashable>: View {
    @AppStorage("appearance.accent") private var accent = "vesper"
    private let title: LocalizedStringKey
    @Binding private var selection: Value
    private let groups: [[Value]]
    private let option: (Value) -> Text

    init(_ title: LocalizedStringKey, selection: Binding<Value>, groups: [[Value]], option: @escaping (Value) -> Text) {
        self.title = title
        _selection = selection
        self.groups = groups
        self.option = option
    }

    var body: some View {
        let color = VesperTheme.accent(accent)
        let current = option(selection)
        HStack(spacing: 8) {
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            Spacer(minLength: 4)
            Menu {
                if groups.count == 1, let values = groups.first {
                    choices(values)
                } else {
                    ForEach(groups, id: \.self) { values in
                        Section { choices(values) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    current
                    Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.medium))
                }
                .foregroundStyle(color)
                .frame(minHeight: 24)
                .contentShape(Rectangle())
            }
            .menuOrder(.fixed)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .tint(color)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
            .accessibilityLabel(Text(title))
            .accessibilityValue(current)
        }
        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
    }

    private func choices(_ values: [Value]) -> some View {
        ForEach(values, id: \.self) { value in
            let selected = selection == value
            Button {
                selection = value
            } label: {
                if selected {
                    Label { option(value) } icon: { Image(systemName: "checkmark") }
                } else {
                    option(value)
                }
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

private struct GestureEditor: View {
    let entry: GestureSettingsEntry
    @State private var configuration: GestureConfiguration
    @State private var detent: PresentationDetent
    @AppStorage("appearance.accent") private var accent = "vesper"

    init(entry: GestureSettingsEntry) {
        self.entry = entry
        _configuration = State(initialValue: entry.configuration)
        _detent = State(initialValue: entry.configuration.unified ? .medium : .large)
    }

    var body: some View {
        NavigationStack { editor }
            .presentationDetents([.medium, .large], selection: $detent)
            .onChange(of: configuration.unified) { _, unified in
                withAnimation { detent = unified ? .medium : .large }
            }
    }

    private var editor: some View {
        SettingsPage {
            SettingsSection {
                Toggle("横竖屏使用相同设置", isOn: Binding(
                    get: { configuration.unified }, set: { configuration.setUnified($0) }
                ))
            } footer: {
                if !configuration.unified { Text("重新开启后将使用原来的统一设置。") }
            }
            if configuration.unified {
                group("统一设置", layout: $configuration.shared)
            } else {
                group("横屏", layout: $configuration.landscape)
                group("竖屏", layout: $configuration.portrait)
            }
        }
        .navigationTitle(Text(entry.fingers == 1 ? "单指" : "双指") + Text(" ") + Text(entry.pair?.title ?? entry.kind.title))
        .toolbarTitleDisplayMode(.inline)
        .tint(VesperTheme.accent(accent))
        .onChange(of: configuration) { _, value in
            PlayerGesturePreferences.save(value, kind: entry.kind, fingers: entry.fingers)
        }
    }

    private func group(_ title: LocalizedStringKey, layout: Binding<GestureLayout>) -> some View {
        let count = layout.wrappedValue.count
        return SettingsSection(title) {
            GesturePicker("区域划分", selection: layout.count, groups: [[1, 2, 3]]) { value in
                let name: LocalizedStringKey = value == 1 ? "单区域" : (value == 2 ? "双区域" : "三区域")
                return Text(name)
            }
            if count > 1 {
                GesturePicker("划分方向", selection: layout.vertical, groups: [[false, true]]) { vertical in
                    let name: LocalizedStringKey = vertical ? "上下划分" : "左右划分"
                    return Text(name)
                }
            }
            ForEach(PlayerGesturePreferences.regions(for: count)) { region in
                let label: LocalizedStringKey = count == 1 ? "全部区域" : region.title(vertical: layout.wrappedValue.vertical)
                if entry.pair != nil {
                    GesturePicker(label, selection: Binding<PlayerGesturePairAction>(
                        get: { layout.wrappedValue.pairs[region] ?? .none },
                        set: { layout.wrappedValue.pairs[region] = $0 }
                    ), groups: [PlayerGesturePairAction.allCases]) { Text($0.title) }
                } else {
                    GesturePicker(label, selection: Binding<PlayerGestureAction>(
                        get: { layout.wrappedValue.actions[region] ?? .none },
                        set: { layout.wrappedValue.actions[region] = $0 }
                    ), groups: PlayerGestureAction.choiceGroups(for: entry.kind)) { Text($0.title) }
                }
            }
        }
    }
}

private enum GestureSettingsSheet: String, Identifiable {
    case regions, pairs
    var id: Self { self }
}

private struct GestureSettingsEntry: Identifiable {
    let fingers: Int
    let kind: PlayerGestureKind
    let pair: PlayerGesturePair?
    let configuration: GestureConfiguration

    init(fingers: Int, kind: PlayerGestureKind, pair: PlayerGesturePair?) {
        self.fingers = fingers
        self.kind = kind
        self.pair = pair
        configuration = PlayerGesturePreferences.configuration(kind, fingers)
    }

    var id: String {
        if let pair { return "\(fingers).pair.\(pair.rawValue)" }
        return "\(fingers).single.\(kind.rawValue)"
    }
}

private struct GestureSummary: View {
    let entry: GestureSettingsEntry

    var body: some View {
        let config = entry.configuration
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.pair?.title ?? entry.kind.title)
            VStack(alignment: .leading, spacing: 2) {
                if config.unified {
                    actions(config.shared)
                } else {
                    Text("横屏").fontWeight(.semibold) + Text(verbatim: "  ") + actions(config.landscape)
                    Text("竖屏").fontWeight(.semibold) + Text(verbatim: "  ") + actions(config.portrait)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.leading)
    }

    private func actions(_ layout: GestureLayout) -> Text {
        var summary = Text(verbatim: "")
        for (index, region) in PlayerGesturePreferences.regions(for: layout.count).enumerated() {
            if index > 0 { summary = summary + Text(verbatim: " · ") }
            if layout.count > 1 {
                let prefix: LocalizedStringKey
                switch region {
                case .left: prefix = layout.vertical ? "上：" : "左："
                case .center: prefix = "中："
                case .right: prefix = layout.vertical ? "下：" : "右："
                }
                summary = summary + Text(prefix)
            }
            let title = entry.pair == nil ? (layout.actions[region] ?? .none).title : (layout.pairs[region] ?? .none).title
            summary = summary + Text(title)
        }
        return summary
    }
}

private struct GesturePairSettingsView: View {
    let changed: () -> Void
    @State private var revision = 0
    var body: some View {
        SettingsPage {

            ForEach(1...2, id: \.self) { fingers in
                SettingsSection(fingers == 1 ? "单指" : "双指") {
                    ForEach(PlayerGesturePair.allCases.filter { !($0.needsTwoFingers && fingers == 1) }) { pair in
                        Toggle(pair.title, isOn: Binding {
                            let _ = revision
                            return PlayerGesturePreferences.pairEnabled(pair, fingers)
                        } set: { value in
                            UserDefaults.standard.set(value, forKey: "player.gesture.paired.\(fingers).\(pair.rawValue)")
                            revision += 1
                            changed()
                        })
                    }
                }
            }
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden).background(VesperTheme.background)
        .navigationTitle("组合手势设置").toolbarTitleDisplayMode(.inline)
    }
}

private struct GestureRegionSettingsView: View {
    @AppStorage("player.gesture.split2") private var split2 = 0.5
    @AppStorage("player.gesture.split3.first") private var splitFirst = 1.0 / 3
    @AppStorage("player.gesture.split3.second") private var splitSecond = 2.0 / 3

    @AppStorage("player.gesture.vertical.split2") private var vertical2 = 0.5
    @AppStorage("player.gesture.vertical.split3.first") private var verticalFirst = 1.0 / 3
    @AppStorage("player.gesture.vertical.split3.second") private var verticalSecond = 2.0 / 3
    @State private var vertical = false

    var body: some View {
        let two = vertical ? $vertical2 : $split2
        let first = vertical ? $verticalFirst : $splitFirst
        let second = vertical ? $verticalSecond : $splitSecond
        SettingsPage {
            Picker("划分方向", selection: $vertical) {
                Text("左右划分").tag(false); Text("上下划分").tag(true)
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            SettingsSection {
                let stack = vertical ? AnyLayout(HStackLayout(spacing: 1)) : AnyLayout(VStackLayout(spacing: 1))
                stack {
                    preview([0, two.wrappedValue, 1])
                    preview([0, first.wrappedValue, second.wrappedValue, 1])
                }
                .frame(height: 150)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .accessibilityLabel("区域划分预览")
                .listRowInsets(EdgeInsets())
            }
            SettingsSection("双区域") {
                GestureRangeSlider(lower: two, upper: .constant(1), singleHandle: true, vertical: vertical)
            }
            SettingsSection("三区域") {
                GestureRangeSlider(lower: first, upper: second, vertical: vertical)
            }
        }
        .navigationTitle("区域范围设置").toolbarTitleDisplayMode(.inline)
    }

    private func preview(_ edges: [Double]) -> some View {
        GeometryReader { geometry in
            let stack = vertical ? AnyLayout(VStackLayout(spacing: 1)) : AnyLayout(HStackLayout(spacing: 1))
            stack {
                ForEach(0..<(edges.count - 1), id: \.self) { index in
                    let fraction = edges[index + 1] - edges[index]
                    let size = geometry.size
                    Text(verbatim: "\(Int((fraction * 100).rounded()))%")
                        .font(Font.headline.monospacedDigit())
                        .minimumScaleFactor(0.6)
                        .frame(width: vertical ? size.width : max(0, size.width * CGFloat(fraction) - 1),
                               height: vertical ? max(0, size.height * CGFloat(fraction) - 1) : size.height)
                        .background(Color.accentColor.opacity(0.18))
                }
            }
        }
    }
}

/// Both variants use UISlider's native track and thumb appearance. The two
/// handles share the same bounds, and hit-testing selects the nearest handle.
private struct GestureRangeSlider: UIViewRepresentable {
    @AppStorage("appearance.accent") private var accent = "vesper"
    @Binding var lower: Double
    @Binding var upper: Double
    var singleHandle = false
    var vertical: Bool
    func makeUIView(context: Context) -> RangeView { RangeView() }
    func updateUIView(_ view: RangeView, context: Context) {
        view.tintColor = UIColor(VesperTheme.accent(accent))
        view.single = singleHandle
        view.lower.accessibilityLabel = VesperLocalization.string(vertical ? "上方区域边界" : "左侧区域边界")
        view.upper.accessibilityLabel = VesperLocalization.string(vertical ? "下方区域边界" : "右侧区域边界")
        view.lower.setValue(Float(lower), animated: false)
        view.upper.setValue(Float(upper), animated: false)
        view.changed = { first, second in lower = first; if !singleHandle { upper = second } }
        view.applyStyle()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: RangeView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 240, height: 44)
    }
    final class RangeView: UIView {
        let lower = UISlider()
        let upper = UISlider()
        var single = false
        var changed: ((Double, Double) -> Void)?
        override init(frame: CGRect) {
            super.init(frame: frame)
            addSubview(upper); addSubview(lower)
            for slider in [lower, upper] {
                slider.minimumValue = 0; slider.maximumValue = 1
                slider.addTarget(self, action: #selector(valueChanged(_:)), for: .valueChanged)
            }
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layoutSubviews() { super.layoutSubviews(); lower.frame = bounds; upper.frame = bounds }
        func applyStyle() {
            upper.isHidden = single
            upper.minimumTrackTintColor = tintColor
            upper.maximumTrackTintColor = tintColor
            lower.minimumTrackTintColor = tintColor
            lower.maximumTrackTintColor = single ? tintColor : .clear
            lower.accessibilityValue = "\(Int((lower.value * 100).rounded()))%"
            upper.accessibilityValue = "\(Int((upper.value * 100).rounded()))%"
        }
        @objc private func valueChanged(_ sender: UISlider) {
            if sender === lower { lower.value = min(single ? 0.85 : upper.value - 0.15, max(0.15, lower.value)) }
            else { upper.value = min(0.85, max(lower.value + 0.15, upper.value)) }
            applyStyle()
            changed?(Double(lower.value), Double(upper.value))
        }
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard self.point(inside: point, with: event) else { return nil }
            if single { return lower }
            let first = lower.thumbRect(forBounds: lower.bounds, trackRect: lower.trackRect(forBounds: lower.bounds), value: lower.value).midX
            let second = upper.thumbRect(forBounds: upper.bounds, trackRect: upper.trackRect(forBounds: upper.bounds), value: upper.value).midX
            return abs(point.x - first) <= abs(point.x - second) ? lower : upper
        }
    }
}

private struct GestureRegionsDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? {
        min(context.maxDetentValue, context.dynamicTypeSize.isAccessibilitySize ? 760 : 580)
    }
}

private struct GesturePairsDetent: CustomPresentationDetent {
    static func height(in context: Context) -> CGFloat? {
        min(context.maxDetentValue, context.dynamicTypeSize.isAccessibilitySize ? 700 : 500)
    }
}
