import SwiftUI
import UIKit

@main
struct VesperApp: App {
    @UIApplicationDelegateAdaptor(VesperAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var incomingVideos = IncomingVideoReceiver.shared
    @AppStorage("appearance.mode") private var appearanceMode = "system"
    @AppStorage("appearance.accent") private var accent = "vesper"
    @AppStorage("language.code") private var languageCode = "system"
    @State private var isShowingLaunchScreen = true
    private let launchUsesClassicIcon = UIApplication.shared.alternateIconName == "ClassicIcon"

    init() {
        AppLog.installEngineLogging()
        AetherDriver.prepareSubtitleWorkspace()
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        FileDeliveryLog.write("App 启动，build=\(build)，文件接收模式=SwiftUI原生")
        let opensInPlace = Bundle.main.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool ?? false
        FileDeliveryLog.write("安装包文件交付配置，openInPlace=\(opensInPlace)")

    }

    var body: some Scene {
        WindowGroup {
            AppNavigationView()
                .scrollIndicators(.hidden)
                .environmentObject(incomingVideos)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active {
                        FileDeliveryLog.write("SwiftUI Scene 已激活，文件接收模式=SwiftUI原生")
                        Task { await incomingVideos.receiveSharedBatches() }
                        Task { await AppCacheStore.shared.pruneSubtitles() }
                    }
                }
                .tint(VesperTheme.accent(accent))
                .preferredColorScheme(VesperTheme.colorScheme(appearanceMode))
                .environment(\.locale, VesperLocalization.locale(for: languageCode))
                .overlay {
                    if isShowingLaunchScreen {
                        VesperLaunchScreen(useClassicIcon: launchUsesClassicIcon)
                            .transition(.opacity)
                            .zIndex(200)
                    }
                }
                .task {
                    try? await Task.sleep(for: .milliseconds(900))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.24)) {
                        isShowingLaunchScreen = false
                    }
                }
        }
    }
}


private struct VesperLaunchScreen: View {
    let useClassicIcon: Bool

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground).ignoresSafeArea()
            if useClassicIcon {
                Image("ClassicAppIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 176, height: 176)
                    .clipShape(RoundedRectangle(cornerRadius: 38, style: .continuous))
                    .accessibilityLabel("Vesper")
            } else {
                VesperLaunchVMark()
                    .frame(width: 148, height: 148)
                    .accessibilityLabel("Vesper")
            }
        }
    }
}

private struct VesperLaunchVMark: View {
    @State private var progress = 0.0

    var body: some View {
        Image("VesperAppIcon")
            .resizable()
            .scaledToFit()
            .mask {
                VesperVShape()
                    .trim(from: 0, to: progress)
                    .stroke(style: StrokeStyle(lineWidth: 72, lineCap: .round, lineJoin: .round))
            }
            .onAppear {
                withAnimation(.easeInOut(duration: 0.72)) {
                    progress = 1
                }
            }
    }
}

private struct VesperVShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.minY + rect.height * 0.12))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY - rect.height * 0.12))
        path.addLine(to: CGPoint(x: rect.maxX - rect.width * 0.12, y: rect.minY + rect.height * 0.12))
        return path
    }
}
