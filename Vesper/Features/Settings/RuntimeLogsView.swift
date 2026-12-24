import SwiftUI
import UIKit
import Photos
import LocalAuthentication

struct RuntimeLogsView: View {
    @ObservedObject private var store: RuntimeLogEntries
    @AppStorage("runtimeLogs.retentionDays") private var retentionDays = 7
    @State private var shareFile: SharedLogFile?
    @State private var isPreparingExport = false
    @State private var isShowingClearConfirmation = false
    @State private var isShowingExportError = false

    init() { store = AppLog.runtimeEntries }

    var body: some View {
        SettingsPage {
            Group {
                SettingsIntroCard(title: "运行日志", symbol: "doc.text", description: "查看运行日志、设置保留时间，导出或清空日志以便排查问题。")

                if let error = store.storageError { Text(LocalizedStringKey(error)).foregroundStyle(.red) }
                SettingsSection {
                    SettingsPicker(selection: $retentionDays) {
                        Text("无限制").tag(0)
                        ForEach([1, 3, 7, 14, 30, 90], id: \.self) { days in
                            Text(String(format: VesperLocalization.string("%d 天"), locale: VesperLocalization.locale(for: UserDefaults.standard.string(forKey: "language.code") ?? "system"), arguments: [days])).tag(days)
                        }
                    } label: { Text("保留时间") }
                    .pickerStyle(.menu)
                }
                SettingsSection {
                    if store.isLoading && store.entries.isEmpty {
                        ProgressView()
                    } else if store.entries.isEmpty {
                        ContentUnavailableView("暂无运行日志", systemImage: "doc.text")
                    } else {
                        ForEach(store.entries) { entry in
                            Text(entry.message)
                                .font(.system(.footnote, design: .monospaced))
                                .contextMenu {
                                    Button("复制日志", systemImage: "doc.on.doc") {
                                        UIPasteboard.general.string = entry.message
                                    }
                                }
                        }
                    }
                }
            }
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .background(VesperTheme.background)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    isPreparingExport = true
                    store.prepareExportFile { result in
                        isPreparingExport = false
                        switch result {
                        case .success(let url): shareFile = SharedLogFile(url: url)
                        case .failure: isShowingExportError = true
                        }
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("导出日志")
                .tint(nil)
                .disabled(store.entries.isEmpty || isPreparingExport || shareFile != nil)
                Button(role: .destructive) { isShowingClearConfirmation = true } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("清空日志")
                .tint(nil)
                .disabled(store.entries.isEmpty)
            }
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.height > 0 &&
                geometry.visibleRect.maxY >= geometry.contentSize.height - 80
        } action: { _, isNearBottom in
            if isNearBottom { store.loadOlder() }
        }
        .onAppear { store.showHistory() }
        .onDisappear { store.hideHistory() }
        .onChange(of: retentionDays) { _, _ in store.setRetention(days: retentionDays) }
        .alert("确定清空所有日志？", isPresented: $isShowingClearConfirmation) {
            Button("清空日志", role: .destructive) { store.clear() }
            Button("取消", role: .cancel) { }
        }
        .alert("导出失败", isPresented: $isShowingExportError) {
            Button("好", role: .cancel) { }
        } message: {
            Text("无法准备日志文件，请稍后重试。")
        }
        .background {
            RuntimeLogSharePresenter(file: shareFile) {
                if let shareFile { store.discardExportFile(shareFile.url) }
                shareFile = nil
            } onError: {
                if let shareFile { store.discardExportFile(shareFile.url) }
                shareFile = nil
                isShowingExportError = true
            }
            .frame(width: 0, height: 0)
        }
    }
}

private struct SharedLogFile: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// Present directly from the current UIKit hierarchy, without a SwiftUI sheet.
private struct RuntimeLogSharePresenter: UIViewControllerRepresentable {
    let file: SharedLogFile?
    let onFinished: () -> Void
    let onError: () -> Void

    func makeUIViewController(context: Context) -> PresenterController { PresenterController() }

    func updateUIViewController(_ presenter: PresenterController, context: Context) {
        guard let file else { return }
        presenter.share(file.url, onFinished: onFinished, onError: onError)
    }

    final class PresenterController: UIViewController {
        private var isPresentingShare = false

        func share(_ url: URL, onFinished: @escaping () -> Void, onError: @escaping () -> Void) {
            guard !isPresentingShare else { return }
            isPresentingShare = true
            // Present after SwiftUI finishes this view update.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.view.window != nil else {
                    self.isPresentingShare = false
                    onError()
                    return
                }
                var top: UIViewController = self
                while let parent = top.parent { top = parent }
                while let presented = top.presentedViewController { top = presented }
                guard !top.isBeingDismissed, !top.isBeingPresented else {
                    self.isPresentingShare = false
                    onError()
                    return
                }
                let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                controller.completionWithItemsHandler = { [weak self] _, _, _, error in
                    Task { @MainActor in
                        self?.isPresentingShare = false
                        if error != nil { onError() } else { onFinished() }
                    }
                }
                if let popover = controller.popoverPresentationController {
                    popover.sourceView = top.view
                    popover.sourceRect = CGRect(x: top.view.bounds.maxX - 44,
                                                y: top.view.safeAreaInsets.top, width: 44, height: 44)
                }
                top.present(controller, animated: true)
            }
        }
    }
}
