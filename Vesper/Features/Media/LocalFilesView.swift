import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LocalDirectoryRoute: Hashable {
    let path: String
}

struct LocalFilesView<SourceMenu: View>: View {
    let source: MediaSource
    var directory = ""
    @Binding var path: NavigationPath
    var onVerticalOffsetChange: (CGFloat) -> Void = { _ in }
    var onVerticalScrollPhaseChange: (ScrollPhase, CGFloat) -> Void = { _, _ in }
    var onTopPullChange: (CGFloat) -> Void = { _ in }
    @ViewBuilder let sourceMenu: (Bool, @escaping () -> Void) -> SourceMenu
    @EnvironmentObject private var library: SourceLibrary
    @EnvironmentObject private var playback: PlaybackSession
    @EnvironmentObject private var incomingVideos: IncomingVideoReceiver
    @ObservedObject private var layout = MediaLayoutSettings.shared
    private var localDeviceBrowser = DeviceMediaBrowserPreferences(sourceKind: .local)
    private var photosDeviceBrowser = DeviceMediaBrowserPreferences(sourceKind: .photos)
    private var deviceBrowser: DeviceMediaBrowserPreferences {
        source.kind == .photos ? photosDeviceBrowser : localDeviceBrowser
    }
    @State private var entries: [LocalFileEntry] = []
    @State private var loading = true
    @State private var reloadGeneration = 0
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var isShowingError = false
    @State private var isNaming = false
    @State private var name = ""
    @State private var renameEntry: LocalFileEntry?
    @State private var deleteEntry: LocalFileEntry?
    @State private var movingEntry: LocalFileEntry?
    @State private var rootScrollPosition = ScrollPosition(edge: .top)

    var body: some View {
        Group {
            if directory.isEmpty {
                VesperRootScrollView(title: "媒体", showsLoading: loading && entries.isEmpty,
                                     scrollPosition: $rootScrollPosition,
                                     onVerticalOffsetChange: onVerticalOffsetChange,
                                     onVerticalScrollPhaseChange: onVerticalScrollPhaseChange,
                                     onTopPullChange: onTopPullChange) { files } actions: {
                    sourceMenu(busy, createFolder)
                }
            } else {
                ScrollView { files.padding(.top, 12).padding(.bottom, 20) }
                    .overlay {
                        if loading && entries.isEmpty { VesperPageLoadingOverlay() }
                    }
                    .navigationTitle(String(directory.split(separator: "/").last ?? ""))
                    .vesperNavigationStyle(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            HStack(spacing: 8) {
                                if source.kind == .local || source.kind == .photos {
                                    deviceBrowser.sortMenuButton(
                                        iconSize: source.kind == .local ? nil : CGFloat(layout[.mediaToolbarIconSize])
                                    )
                                }
                                Menu {
                                    Section { deviceBrowser.layoutMenuItems }
                                    Button("新建文件夹", systemImage: "folder.badge.plus", action: createFolder)
                                        .disabled(busy)
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(source.kind == .local ? nil : .system(
                                            size: CGFloat(layout[.mediaToolbarIconSize]), weight: .medium
                                        ))
                                        .frame(width: source.kind == .local ? nil : 44,
                                               height: source.kind == .local ? nil : 44)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.primary)
                                .glassEffect(.regular.interactive(), in: .circle)
                                .accessibilityLabel("更多操作")
                            }
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }
            }
        }
        .task(id: source.id) { await reload() }
        .refreshable { await reload() }
        .onChange(of: library.content) { _, content in
            if case .loaded = content { Task { await reload() } }
        }
        .alert(renameEntry == nil ? "新建文件夹" : "重命名", isPresented: $isNaming) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) { renameEntry = nil }
            Button("保存") { submitName() }
        } message: {
            if renameEntry?.isDirectory == false { Text("请输入完整文件名，包括扩展名。") }
        }
        .alert("删除项目？", isPresented: Binding(
            get: { deleteEntry != nil }, set: { if !$0 { deleteEntry = nil } }
        )) {
            if let entry = deleteEntry {
                Button("删除", role: .destructive) {
                    deleteEntry = nil
                    perform(affecting: entry, removesMedia: true) { root in
                        try await LocalFileStore.shared.delete(root: root, entry: entry)
                    }
                }
            }
            Button("取消", role: .cancel) { deleteEntry = nil }
        } message: {
            if deleteEntry?.isDirectory == true {
                Text("删除后无法恢复；删除文件夹会同时删除其中的所有文件。")
            } else {
                Text("删除后无法恢复。")
            }
        }
        .sheet(item: $movingEntry, onDismiss: { Task { await reload() } }) { entry in
            LocalMoveView(source: source, entry: entry, initialDirectory: directory) {
                stopPlayback(affectedBy: entry)
                library.reload()
            }
        }
        .alert("文件操作失败", isPresented: $isShowingError) {
            Button("好", role: .cancel) { }
        } message: { Text(verbatim: errorMessage ?? "") }
    }

    private var files: some View {
        let sorted = deviceBrowser.sorted(entries, name: \.name, dateAdded: \.dateAdded,
                                          identifier: \.path, folder: \.isDirectory)
        return LazyVStack(spacing: 12) {
            if !loading && entries.isEmpty {
                VesperCenteredEmptyContent(message: "来源中暂无媒体", symbol: AppSection.media.symbol)
            }
            DeviceMediaCollection(displayLayout: deviceBrowser.displayLayout, items: sorted, columnSpacing: 12, rowSpacing: 16) { entry in
                Group {
                    if entry.isDirectory {
                        NavigationLink(value: LocalDirectoryRoute(path: entry.path)) {
                            row(entry)
                        }
                        .contextMenu { fileActions(entry) }
                    } else {
                        Button {
                            let queue = sorted.filter { !$0.isDirectory && isVideo($0) }.map(mediaItem)
                            playback.play(mediaItem(entry), in: source, queue: queue)
                        } label: { row(entry) }
                        .modifier(LocalVideoContextMenu(source: source, item: mediaItem(entry), playback: playback,
                                                       isGrid: deviceBrowser.displayLayout == .grid) { fileActions(entry) })
                        .disabled(!isVideo(entry))
                    }
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }
        }
        .padding(.horizontal, 20)
    }

    private func isVideo(_ entry: LocalFileEntry) -> Bool {
        VideoImporter.isVideoType(URL(fileURLWithPath: entry.name))
    }

    @ViewBuilder
    private func row(_ entry: LocalFileEntry) -> some View {
        if deviceBrowser.displayLayout == .grid {
            gridCard(entry)
        } else if entry.isDirectory {
            MediaLibraryListRowLayout(layout: layout) { _ in
                RoundedRectangle(cornerRadius: 12)
                    .fill(VesperTheme.mediaCardBackground)
                    .overlay {
                        Image(systemName: "folder.fill")
                            .font(.title2)
                            .foregroundStyle(.tint)
                    }
                    .mediaArtworkBorder()
                    .accessibilityHidden(true)
            } details: {
                Text(verbatim: entry.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                LocalFolderListMetadata(source: source, entry: entry, reloadGeneration: reloadGeneration)
            }
        } else if isVideo(entry) {
            MediaLibraryListRow(source: source, item: mediaItem(entry), playback: playback)
        } else {
            HStack(spacing: 12) {
                Image(systemName: "doc")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)
                Text(verbatim: entry.name)
                    .font(.headline)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    private func gridCard(_ entry: LocalFileEntry) -> some View {
        let video = !entry.isDirectory && isVideo(entry)
        let showsFilename = !entry.isDirectory && !video
        let item = mediaItem(entry)
        let aspectRatio: CGFloat = 2.0 / 3.0
        let artworkRequest = MediaGridCardArtworkRequest(
            identity: "\(source.id)|\(entry.path)|\(layout.thumbnailHeight ?? 0)",
            load: {
                guard video else { return nil }
                return await MediaThumbnailLoader.shared.load(item, source: source, aspectRatio: aspectRatio,
                                                              imageOrientation: .portrait)
            }
        )
        return MediaGridCard(
            artworkRequest: artworkRequest,
            showsStatusInfo: video && playback.resumePosition(for: item) > 0,
            style: MediaGridCardStyle(
                imageAspectRatio: aspectRatio,
                fixedImageHeight: layout.thumbnailHeight,
                imageCornerRadius: 12,
                artworkBackground: VesperTheme.mediaCardBackground,
                showsTitle: showsFilename,
                showsMetadata: false
            ),
            overlays: {
                if entry.isDirectory {
                    MediaGridCardOverlay(
                        alignment: .center,
                        insets: EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12)
                    ) {
                        VStack(spacing: 12) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 48)).foregroundStyle(.tint)
                            Text(verbatim: entry.name)
                                .font(.headline).foregroundStyle(.primary)
                                .lineLimit(2).truncationMode(.tail)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                        }
                    }
                } else if !video {
                    MediaGridCardOverlay(alignment: .center) {
                        Image(systemName: "doc")
                            .font(.largeTitle).foregroundStyle(.secondary)
                    }
                }
            },
            placeholder: { state in
                if video, case .unavailable = state {
                    MediaCardBackdrop(showsMissingArtwork: true)
                } else if video, case .failed(_) = state {
                    MediaCardBackdrop(showsMissingArtwork: true)
                } else {
                    MediaCardBackdrop()
                }
            },
            statusInfo: {
                ThumbnailPlaybackProgress(session: playback, source: source, item: item)
            },
            title: {
                if showsFilename { Text(verbatim: entry.name) }
            }
        )
        .modifier(DeviceMediaCardBackground(enabled: video))
        .contentShape(Rectangle())
        .accessibilityLabel(Text(verbatim: entry.name))
    }

    @ViewBuilder
    private func fileActions(_ entry: LocalFileEntry) -> some View {
        Section {
            Button("重命名", systemImage: "pencil") {
                renameEntry = entry
                name = entry.name
                isNaming = true
            }
            Button("移动", systemImage: "folder") { movingEntry = entry }
            Button("删除", systemImage: "trash", role: .destructive) { deleteEntry = entry }
        }
    }

    private func mediaItem(_ entry: LocalFileEntry) -> MediaItem {
        MediaItem(id: MediaID(sourceID: source.id, localID: entry.path),
                  title: (entry.name as NSString).deletingPathExtension, resource: nil, dateAdded: entry.dateAdded)
    }

    private func createFolder() {
        renameEntry = nil
        name = ""
        isNaming = true
    }

    private func submitName() {
        let proposedName = name
        let entry = renameEntry
        renameEntry = nil
        perform(affecting: entry) { root in
            if let entry {
                try await LocalFileStore.shared.rename(root: root, entry: entry, name: proposedName)
            } else {
                try await LocalFileStore.shared.createFolder(root: root, directory: directory, name: proposedName)
            }
        }
    }

    private func perform(affecting entry: LocalFileEntry?, removesMedia: Bool = false, operation: @escaping (URL) async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await operation(source.localFolderURL())
                if let entry {
                    stopPlayback(affectedBy: entry)
                    if removesMedia {
                        playback.removePlaybackData(sourceID: source.id, path: entry.path, includingDescendants: entry.isDirectory)
                    }
                }
                library.reload()
                await reload()
            } catch { showError(error) }
        }
    }

    private func stopPlayback(affectedBy entry: LocalFileEntry) {
        guard let current = playback.currentItem?.id, current.sourceID == source.id,
              current.localID == entry.path || current.localID.hasPrefix(entry.path + "/") else { return }
        playback.stop()
    }

    private func reload() async {
        reloadGeneration += 1
        let generation = reloadGeneration
        loading = true
        defer { if generation == reloadGeneration { loading = false } }
        do {
            let result = try await LocalFileStore.shared.entries(root: source.localFolderURL(), directory: directory)
            guard !Task.isCancelled, generation == reloadGeneration else { return }
            entries = result
        } catch {
            guard !Task.isCancelled, generation == reloadGeneration else { return }
            showError(error)
        }
    }

    private func showError(_ error: Error) {
        errorMessage = error.localizedDescription
        isShowingError = true
    }
}

private struct LocalVideoContextMenu<Actions: View>: ViewModifier {
    let source: MediaSource
    let item: MediaItem
    let playback: PlaybackSession
    let isGrid: Bool
    @ViewBuilder let actions: () -> Actions

    @ViewBuilder
    func body(content: Content) -> some View {
        if isGrid {
            content.modifier(MediaThumbnailMenu(source: source, item: item, playback: playback, actions: actions))
        } else {
            content.contextMenu { actions() }
        }
    }
}

private struct LocalFolderListMetadata: View {
    let source: MediaSource
    let entry: LocalFileEntry
    let reloadGeneration: Int
    @Environment(\.locale) private var locale
    @State private var itemCount: Int?

    var body: some View {
        HStack(spacing: 6) {
            if let itemCount {
                let count = itemCount.formatted(.number.locale(locale))
                let label = itemCount == 1
                    ? VesperLocalization.string("1 个项目")
                    : String(format: VesperLocalization.string("%@ 个项目"), count)
                Text(verbatim: label)
            }
            if let date = entry.dateAdded {
                if itemCount != nil { Text("·").accessibilityHidden(true) }
                Text(date, format: .dateTime.year().month().day())
                    .accessibilityLabel("添加日期")
                    .accessibilityValue(Text(date, format: .dateTime.year().month().day()))
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .task(id: reloadGeneration) {
            let count = try? await LocalFileStore.shared.folderItemCount(root: source.localFolderURL(), directory: entry.path)
            if !Task.isCancelled { itemCount = count }
        }
    }
}

private struct LocalMoveView: View {
    let source: MediaSource
    let entry: LocalFileEntry
    let initialDirectory: String
    let onMoved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var directory = ""
    @State private var folders: [LocalFileEntry] = []
    @State private var busy = false
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var isShowingError = false

    private var canMoveHere: Bool {
        directory != initialDirectory && directory != entry.path && !directory.hasPrefix(entry.path + "/")
    }

    var body: some View {
        NavigationStack {
            SettingsPage {
                SettingsSection {
                    Text(verbatim: directory.isEmpty ? source.name : directory)
                        .font(.footnote).foregroundStyle(.secondary)
                    if !directory.isEmpty {
                        Button("上一级", systemImage: "arrow.up") {
                            directory = directory.split(separator: "/").dropLast().joined(separator: "/")
                        }
                    }
                    ForEach(folders) { folder in
                        Button { directory = folder.path } label: {
                            Label { Text(verbatim: folder.name) } icon: { Image(systemName: "folder") }
                        }
                    }
                    if loading { ProgressView() }
                }
            }
            .navigationTitle("移动")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly).disabled(busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("移到此处") { move() }.disabled(busy || loading || !canMoveHere)
                }
            }
            .disabled(busy)
            .task(id: directory) { await loadFolders() }
            .alert("文件操作失败", isPresented: $isShowingError) {
                Button("好", role: .cancel) { }
            } message: { Text(verbatim: errorMessage ?? "") }
        }
        .interactiveDismissDisabled(busy)
    }

    private func loadFolders() async {
        loading = true
        folders = []
        defer { loading = false }
        do {
            let result = try await LocalFileStore.shared.entries(root: source.localFolderURL(), directory: directory)
            guard !Task.isCancelled else { return }
            folders = result.filter { $0.isDirectory && $0.path != entry.path && !$0.path.hasPrefix(entry.path + "/") }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            isShowingError = true
        }
    }

    private func move() {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await LocalFileStore.shared.move(root: source.localFolderURL(), entry: entry, directory: directory)
                onMoved()
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isShowingError = true
            }
        }
    }
}

/// Use the documented delegate and retain copy-mode delivery for file providers.
struct VideoDocumentPicker: UIViewControllerRepresentable {
    let onPick: ([IncomingFileAccess]) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        FileDeliveryLog.write("原生文档选择器已创建，delegate 已绑定")
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {
        context.coordinator.onPick = onPick
        context.coordinator.onCancel = onCancel
    }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPick: ([IncomingFileAccess]) -> Void
        var onCancel: () -> Void

        init(onPick: @escaping ([IncomingFileAccess]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            FileDeliveryLog.write("原生文档选择回调，文件数量=\(urls.count)")
            guard !urls.isEmpty else {
                onCancel()
                return
            }
            onPick(urls.map { IncomingFileAccess(url: $0) })
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            FileDeliveryLog.write("原生文档选择器已取消")
            onCancel()
        }
    }
}
