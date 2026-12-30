import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AVFoundation
import QuartzCore

/// An Observation tracking boundary: timeline changes invalidate this region only.
private struct PlayerTimelineRegion<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View { content() }
}

private struct PlayerTimelinePress: UIGestureRecognizerRepresentable {
    let onPress: (UIGestureRecognizer.State, CGFloat) -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0
        recognizer.allowableMovement = .greatestFiniteMagnitude
        return recognizer
    }

    func handleUIGestureRecognizerAction(_ recognizer: UILongPressGestureRecognizer, context: Context) {
        // Window coordinates stay stable while the progress bar scales under the finger.
        onPress(recognizer.state, recognizer.location(in: recognizer.view?.window).x)
    }
}

private enum PlayerPanel: String, Identifiable {
    case queue, customSleepTimer, gestures, danmaku, danmakuSearch, subtitles, subtitleSearch, synopsis, details, more
    var id: String { rawValue }
}

private struct PlayerVolumeGlyph: View {
    let level: Double
    let isMuted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var slash: Path {
        Path { path in
            path.move(to: CGPoint(x: 3, y: 2))
            path.addLine(to: CGPoint(x: 24, y: 20))
        }
    }

    var body: some View {
        let slashProgress: CGFloat = isMuted ? 1 : 0
        ZStack {
            ZStack(alignment: .leading) {
                Image(systemName: "speaker.fill")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 14, height: 22)
                    .offset(x: isMuted ? 5 : 0)

                ForEach(0..<3) { index in
                    let step = CGFloat(index)
                    let isLit = level > Double(index) / 3
                    let fadeOrder = isMuted ? 2 - index : index
                    Path { path in
                        let x = 15 + step * 4
                        let halfHeight = 3 + step * 2.5
                        path.move(to: CGPoint(x: x, y: 11 - halfHeight))
                        path.addQuadCurve(to: CGPoint(x: x, y: 11 + halfHeight),
                                          control: CGPoint(x: x + 3, y: 11))
                    }
                    .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .opacity(isLit ? 1 : 0.25)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isLit)
                    .opacity(isMuted ? 0 : 1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18).delay(Double(fadeOrder) * 0.035),
                               value: isMuted)
                }

                slash.trim(from: 0, to: slashProgress)
                    .stroke(style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .blendMode(.destinationOut)
            }
            .compositingGroup()

            slash.trim(from: 0, to: slashProgress)
                .stroke(style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        }
        .frame(width: 27, height: 22)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isMuted)
    }
}

struct PlayerScreen: View {
    @AppStorage("miniPlayer.enabled") private var miniPlayerEnabled = true
    @AppStorage(PlayerGesturePreferences.holdRateKey) private var holdRate = 2.0
    @State private var holdAnchorY: CGFloat = 0
    @ObservedObject var session: PlaybackSession
    @StateObject private var volume = PlayerSystemVolume()
    @StateObject private var airPlayAvailability = PlayerAirPlayAvailability()
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Namespace private var playbackOptionsGlass
    @AppStorage(PlaybackPreferences.alwaysShowsMoreControlsKey) private var alwaysShowsMoreControls = false
    @AppStorage(PlaybackDiagnostics.controlTopPortraitSpacingKey) private var topPortraitSpacing = PlaybackDiagnostics.defaultControlTopPortraitSpacing
    @AppStorage(PlaybackDiagnostics.controlTopLandscapeSpacingKey) private var topLandscapeSpacing = PlaybackDiagnostics.defaultControlTopLandscapeSpacing
    @AppStorage(PlaybackDiagnostics.controlBottomPortraitSpacingKey) private var bottomPortraitSpacing = PlaybackDiagnostics.defaultControlBottomPortraitSpacing
    @AppStorage(PlaybackDiagnostics.controlBottomLandscapeSpacingKey) private var bottomLandscapeSpacing = PlaybackDiagnostics.defaultControlBottomLandscapeSpacing
    @AppStorage(PlaybackDiagnostics.controlScrimOpacityKey) private var storedControlScrimOpacity = PlaybackDiagnostics.defaultControlScrimOpacity
    @AppStorage(PlaybackDiagnostics.controlGlassClearKey) private var controlGlassClear = false
    @State private var controlsVisible = false
    @State private var playbackLocked = false
    @State private var unlockVisible = false
    @State private var moreControlsExpanded = false
    @State private var isMoreControlsSwipe = false
    @State private var autoHideRevision = 0
    @State private var volumeExpanded = false
    @State private var volumeResetRevision = 0
    @State private var showsSystemVolume = false
    @State private var systemVolumeRevision = 0
    @State private var volumeDragStart: Float?
    @State private var menuPresented = false
    private enum ScrubSource { case timeline, surface }
    private struct ScrubHandoff {
        let id = UUID()
        let frameMarker: Double?
    }
    @State private var scrubSource: ScrubSource?
    @State private var scrubID: UUID?
    @State private var scrubImage: UIImage?
    @State private var scrubHandoff: ScrubHandoff?
    @State private var scrubTime: Double = 0
    @State private var scrubStart: Double = 0
    @State private var timelineDragOrigin: (x: CGFloat, width: CGFloat)?
    @State private var resumeAfterScrub = false
    @State private var loadingIndicatorVisible = false
    @State private var panel: PlayerPanel?
    private enum FileImport {
        case danmaku(PlayerDanmaku)
        case subtitle(MediaID)

        var types: [UTType] {
            switch self {
            case .danmaku: return [.xml]
            case .subtitle:
                return LocalSubtitle.formats.flatMap {
                    UTType.types(tag: $0, tagClass: .filenameExtension, conformingTo: nil)
                }
            }
        }
    }
    @State private var activeImport: FileImport?
    @State private var showingFileImporter = false
    @State private var gestureAction = PlayerGestureAction.none
    @State private var gestureStart: Double = 0
    @State private var regionsVisible = false
    @State private var originalBrightness: CGFloat?
    @State private var brightnessScreen: UIScreen?
    @State private var hudText = ""
    @State private var hudSymbol = ""
    @State private var hudDetail = ""
    @State private var hudRevision = 0
    @State private var hudDuration: Double = 1
    @State private var rotationError: String?
    @State private var showingNotice = false
    @State private var debugInfoVisible = false

    private var isScrubbing: Bool { scrubID != nil }
    private var showsMoreControls: Bool { alwaysShowsMoreControls || moreControlsExpanded }
    private let bottomButtonSize: CGFloat = 44
    private let bottomControlSpacing: CGFloat = 8
    private func edgeSpacing(_ stored: Int) -> CGFloat {
        CGFloat(min(max(stored, PlaybackDiagnostics.controlEdgeSpacingRange.lowerBound),
                    PlaybackDiagnostics.controlEdgeSpacingRange.upperBound))
    }
    private func topEdgeSpacing(landscape: Bool, safeTop: CGFloat) -> CGFloat {
        edgeSpacing(landscape ? topLandscapeSpacing : topPortraitSpacing) + (landscape ? 0 : safeTop)
    }
    private func bottomEdgeSpacing(landscape: Bool) -> CGFloat {
        edgeSpacing(landscape ? bottomLandscapeSpacing : bottomPortraitSpacing)
    }
    private var controlGlass: Glass { controlGlassClear ? .clear : .regular }
    private var controlScrimOpacity: Double {
        let range = PlaybackDiagnostics.controlScrimOpacityRange
        return Double(min(max(storedControlScrimOpacity, range.lowerBound), range.upperBound)) / 100
    }
    private var needsLoadingIndicator: Bool { (session.isLoading || session.isSeeking) && !isScrubbing }
    private var showsTransportControls: Bool {
        controlsVisible && !isScrubbing && session.errorMessage == nil && !session.isLoading
    }
    private var canAutoHide: Bool {
        controlsVisible && session.isPlaying && !session.isLoading && !session.isSeeking
            && !isScrubbing && !isMoreControlsSwipe && !showingFileImporter && !volumeExpanded && !showsSystemVolume && volumeDragStart == nil && !menuPresented && panel == nil && !voiceOver && session.errorMessage == nil
    }
    private var screen: UIScreen? { session.videoView?.window?.windowScene?.screen }
    private var canShowSystemVolume: Bool {
        scenePhase != .background && session.isPresented && panel == nil && !showingFileImporter
    }
    private var needsSystemVolumePolling: Bool {
        // Supplement volume notifications while the visible player may lack audio focus.
        canShowSystemVolume && (!session.isPlaying || scenePhase == .inactive)
    }

    var body: some View {
        observedPlayer
            .task { await session.monitorDownloadSpeed() }
            .task(id: needsSystemVolumePolling) {
                guard needsSystemVolumePolling else { return }
                while !Task.isCancelled {
                    volume.refreshSystemVolume()
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                }
            }
            .task(id: hudRevision) { await dismissHUDWhenReady() }
            .task(id: autoHideRevision) { await autoHideControlsWhenReady() }
            .task(id: volumeResetRevision) { await resetVolumeWhenReady() }
            .task(id: systemVolumeRevision) { await hideSystemVolumeWhenReady() }
            .task(id: scrubID) { await updateScrubPreview() }
            .task(id: needsLoadingIndicator) {
                loadingIndicatorVisible = false
                guard needsLoadingIndicator else { return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                if !Task.isCancelled && needsLoadingIndicator { loadingIndicatorVisible = true }
            }
            .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: activeImport?.types ?? [.data],
                          onCompletion: handleFileImport)
    }

    private var observedPlayer: some View {
        playerWithPlaybackObservers
            .onChange(of: volume.value) { old, new in
                if new > 0.001 && old != new && session.isMuted { session.unmute() }
            }
            .onReceive(volume.externalChanges) { _ in
                guard canShowSystemVolume, !playbackLocked else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showsSystemVolume = true }
                systemVolumeRevision += 1
                autoHideRevision += 1
            }
            .onChange(of: volumeDragStart) { _, _ in
                autoHideRevision += 1
                if showsSystemVolume { systemVolumeRevision += 1 }
            }
            .onChange(of: voiceOver) { _, _ in revealControls() }
            .onChange(of: alwaysShowsMoreControls) { _, _ in setMoreControlsExpanded(false) }
            .onChange(of: panel) { _, _ in revealControls() }
            .onChange(of: scenePhase) { _, phase in
                guard phase != .active else { return }
                if phase == .background { showsSystemVolume = false }
                finishScrubbing(commit: false)
                clearScrubPreview()
            }
    }

    private var playerWithPlaybackObservers: some View {
        playerWithLifecycleObservers
            .onChange(of: suppressesInlineControls, initial: true) { _, suppresses in
                if suppresses { setControlsVisible(false) }
            }
            .onChange(of: session.isPlaying) { _, playing in
                if !playing { session.setTemporaryRate(nil) }
                autoHideRevision += 1
            }
            .onChange(of: session.isLoading) { _, _ in autoHideRevision += 1 }
            .onChange(of: session.isSeeking) { _, _ in autoHideRevision += 1 }
            .onChange(of: session.errorMessage) { _, message in
                if message != nil { regionsVisible = false; session.endHold(resume: false); setPlaybackLock(false); revealControls() }
            }
            .onChange(of: session.isPictureInPictureActive) { _, active in
                if active { regionsVisible = false; setPlaybackLock(false) }
            }
            .onChange(of: session.playbackNotice) { _, message in if message != nil { showingNotice = true; revealControls() } }
            .onChange(of: session.playbackTransitionNotice) { _, notice in
                guard let notice else { return }
                showHUD(notice.message, symbol: "arrow.triangle.2.circlepath", duration: 3)
            }
            .onChange(of: session.automaticSkipNotice) { _, notice in
                guard let notice else { return }
                showHUD(VesperLocalization.string(notice.kind == .intro ? "已跳过片头" : "已跳过片尾"),
                        symbol: notice.kind == .intro ? "forward.fill" : "forward.end.fill")
            }
    }

    private var playerWithLifecycleObservers: some View {
        presentedPlayer
        .onAppear {
            PlayerOrientationPolicy.update(true, scene: session.videoView?.window?.windowScene)
            session.playerDidAppear()
            airPlayAvailability.start()
            brightnessScreen = screen
            originalBrightness = screen?.brightness
            scrubTime = session.currentTime
            setControlsVisible(voiceOver || session.errorMessage != nil)
        }
        // Switching between hold speed and playback lock must not briefly unlock rotation.
        .onChange(of: playbackLocked || session.temporaryRate != nil) { _, locked in
            PlayerOrientationPolicy.setPlaybackLocked(locked, scene: session.videoView?.window?.windowScene)
        }
        .onDisappear {
            setPlaybackLock(false)
            session.endHold()
            PlayerOrientationPolicy.setPlaybackLocked(false, scene: session.videoView?.window?.windowScene)
            airPlayAvailability.stop()
            finishScrubbing(commit: false)
            clearScrubPreview()
            if let originalBrightness { brightnessScreen?.brightness = originalBrightness }
        }
        .onChange(of: session.currentItem?.id) { _, _ in
            regionsVisible = false
            resetScrubbing()
            scrubTime = 0
            showsSystemVolume = false
            setControlsVisible(voiceOver)
        }
    }

    @MainActor private func autoHideControlsWhenReady() async {
        guard canAutoHide else { return }
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        guard !Task.isCancelled, canAutoHide else { return }
        setControlsVisible(false)
    }

    @MainActor private func resetVolumeWhenReady() async {
        guard !controlsVisible else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        guard !Task.isCancelled, !controlsVisible else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { volumeExpanded = false; volumeDragStart = nil }
    }

    @MainActor private func hideSystemVolumeWhenReady() async {
        guard showsSystemVolume, volumeDragStart == nil else { return }
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        guard !Task.isCancelled, showsSystemVolume, volumeDragStart == nil else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showsSystemVolume = false }
        autoHideRevision += 1
    }

    private var presentedPlayer: some View {
        // Read the status-bar and lateral insets outside the full-screen viewport.
        GeometryReader { safeGeometry in
            GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let safeInsets = safeGeometry.safeAreaInsets
            let topControlInset = topEdgeSpacing(landscape: landscape, safeTop: safeInsets.top)
            ZStack {
                Color.black.ignoresSafeArea()
                videoLayers(viewportSize: geometry.size)
                DanmakuOverlay(session: session, document: session.danmaku)
                    .id(ObjectIdentifier(session.danmaku))
                if debugInfoVisible && !isScrubbing {
                    diagnosticOverlay
                        .padding(12)
                        .padding(safeGeometry.safeAreaInsets)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .allowsHitTesting(false)
                        .accessibilityElement(children: .contain)
                        .zIndex(10)
                }
                PlayerGestureSurface(tapped: handleTap, held: handleHold, panned: handlePan)
                    .allowsHitTesting(!regionsVisible)
                    .ignoresSafeArea()
                    .accessibilityHidden(true)
                Color.black.opacity(controlScrimOpacity)
                    .ignoresSafeArea()
                    .opacity(controlsVisible && !isScrubbing ? 1 : 0)
                    .allowsHitTesting(false)
                // Independent placement keeps the transport centered on the
                // actual video, regardless of header/title/progress height.
                transportControls(landscape: landscape)
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                    .opacity(showsTransportControls ? 1 : 0)
                    .allowsHitTesting(showsTransportControls && !isScrubbing)
                    .accessibilityHidden(!showsTransportControls || isScrubbing)
                peripheralControls(landscape: landscape, viewportWidth: geometry.size.width,
                                   safeInsets: safeInsets,
                                   topInset: topControlInset,
                                   bottomInset: bottomEdgeSpacing(landscape: landscape))
                    .allowsHitTesting(!playbackLocked)
                    .accessibilityHidden(playbackLocked)
                if needsLoadingIndicator && loadingIndicatorVisible {
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.large).tint(.white)
                            .accessibilityLabel("正在加载")
                        PlayerTimelineRegion { Text(verbatim: session.downloadSpeedText) }
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white)
                    }
                    .allowsHitTesting(false)
                }
                if (session.temporaryRate != nil || session.holdEffect != nil || !hudText.isEmpty) && scrubSource != .timeline {
                    VStack {
                        HStack(spacing: 8) {
                            if let rate = session.temporaryRate {
                                Image(systemName: "speedometer")
                                Text(verbatim: String(format: "%g×", Double(rate))).fontWeight(.semibold)
                            } else if let effect = session.holdEffect {
                                Image(systemName: effect == .mute ? "speaker.slash.fill" : "pause.fill")
                                Text(effect == .mute ? "静音" : "暂停").fontWeight(.semibold)
                            } else {
                                Image(systemName: hudSymbol)
                                Text(verbatim: hudText).fontWeight(.semibold).lineLimit(2)
                                if !hudDetail.isEmpty {
                                    Text(verbatim: hudDetail).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(controlGlass, in: Capsule())
                        .padding(.top, controlsVisible ? topControlInset + 50 : safeInsets.top + 8)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
                episodePreview(safeInsets: safeInsets, topInset: topControlInset)
                    .allowsHitTesting(!playbackLocked)
                    .accessibilityHidden(playbackLocked)
                if playbackLocked && (unlockVisible || voiceOver) {
                    unlockButton.padding(.trailing, safeInsets.trailing + 20)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if regionsVisible && !isScrubbing {
                    PlayerRegionGuide(size: geometry.size, insets: safeInsets, glass: controlGlass) { regionsVisible = false }
                        .zIndex(11)
                }
                if let message = session.errorMessage, !isScrubbing { errorContent(message) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(.white).tint(.white)
            }
            .ignoresSafeArea(.container)
        }
        .overlay(alignment: .topLeading) {
            PlayerVolumeBridge(volume: volume)
                .frame(width: 160, height: 44)
                .accessibilityHidden(true)
        }
        .background {
            PlayerInterfaceRefreshDriver(
                isActive: scenePhase == .active && session.isPresented && panel == nil
                    && (controlsVisible || showsSystemVolume || menuPresented || showingNotice || regionsVisible || !hudText.isEmpty)
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(!controlsVisible)
        .persistentSystemOverlays(controlsVisible ? .visible : .hidden)
        .interactiveDismissDisabled(true)
        .sheet(item: $panel, onDismiss: revealControls) { selected in
            panelContent(selected)
                .background {
                    // A full-height sheet may detach the presenting view.
                    // Keep its UI cadence request inside the visible sheet.
                    PlayerInterfaceRefreshDriver(
                        isActive: scenePhase == .active
                    )
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .environment(\.settingsIntroCardsHidden, true)
                .presentationDetents(selected == .customSleepTimer ? [.height(300)] : [.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(.dark)
                .onAppear {
                    if selected == .queue { PlayerQueueDiagnostic.write("sheet.appeared source=\(session.queueSource?.kind.rawValue ?? "none") count=\(session.queue.count)") }
                }
                .onDisappear {
                    if selected == .queue { PlayerQueueDiagnostic.write("sheet.disappeared") }
                }
        }
        .alert("播放器", isPresented: $showingNotice) {
            Button("好", role: .cancel) { session.playbackNotice = nil; rotationError = nil }
        } message: { Text(verbatim: rotationError ?? session.playbackNotice ?? "") }
    }

    @MainActor private func dismissHUDWhenReady() async {
        let delay: Duration = .seconds(hudDuration)
        do { try await Task.sleep(for: delay) } catch { return }
        guard !Task.isCancelled else { return }
        hudText = ""
    }

    private func topControls(availableWidth: CGFloat, landscape: Bool) -> some View {
        let showsButtons = controlsVisible && (landscape || !(volumeExpanded || showsSystemVolume))
        let showsVolume = controlsVisible || showsSystemVolume
        return ZStack(alignment: .trailing) {
            HStack(spacing: 10) {
                glassButton("关闭", symbol: "xmark", iconSize: 19) { session.stop() }
                HStack(spacing: 16) {
                    Button { revealControls(); session.startPictureInPicture() } label: {
                        Image(systemName: "pip.enter").font(.system(size: 17, weight: .medium))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .disabled(!session.isPictureInPicturePossible)
                    .accessibilityLabel("画中画")
                    PlayerAirPlayButton(isAvailable: airPlayAvailability.isAvailable)
                        .frame(width: 44, height: 44)
                        .accessibilityLabel("投屏")
                }
                .glassEffect(controlGlass.interactive(), in: Capsule())
                Spacer(minLength: 0)
            }
            .opacity(showsButtons ? 1 : 0)
            .allowsHitTesting(showsButtons)
            .accessibilityHidden(!showsButtons)
            volumeControl(width: min(240, availableWidth), landscape: landscape)
                .opacity(showsVolume ? 1 : 0)
                .allowsHitTesting(showsVolume)
                .accessibilityHidden(!showsVolume)
        }
        .frame(height: 44)
    }

    private func peripheralControls(landscape: Bool, viewportWidth: CGFloat,
                                    safeInsets: EdgeInsets, topInset: CGFloat, bottomInset: CGFloat) -> some View {
        let horizontalPadding: CGFloat = landscape ? 12 : 20
        let availableWidth = max(0, viewportWidth - safeInsets.leading - safeInsets.trailing - horizontalPadding * 2)
        return VStack {
            topControls(availableWidth: availableWidth, landscape: landscape)
                .opacity(isScrubbing ? 0 : 1)
                .allowsHitTesting(!isScrubbing)
                .accessibilityHidden(isScrubbing)
            Spacer(minLength: 0)
            // Keep the Menu mounted so it never loses its presentation anchor.
            bottomControls(landscape: landscape, availableWidth: availableWidth, bottomInset: bottomInset)
                .opacity(controlsVisible ? 1 : 0)
                .allowsHitTesting(controlsVisible)
                .accessibilityHidden(!controlsVisible)
        }
        .padding(.leading, safeInsets.leading + horizontalPadding)
        .padding(.trailing, safeInsets.trailing + horizontalPadding)
        .padding(.top, topInset)
        .padding(.bottom, bottomInset)
    }

    private var audioIsMuted: Bool { session.isMuted || volume.value <= 0.001 }
    private var displayedVolume: Double { audioIsMuted ? 0 : Double(volume.value) }
    private func toggleAudioMute() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            if audioIsMuted {
                session.unmute()
                if volume.value <= 0.001 { volume.set(0.1) }
            } else { session.toggleMute() }
        }
    }

    private func volumeControl(width: CGFloat, landscape: Bool) -> some View {
        let expanded = landscape || volumeExpanded || showsSystemVolume
        return Color.clear
            .frame(width: expanded ? max(44, width) : 44, height: 44)
            .overlay(alignment: .trailing) {
                Capsule().fill(.white.opacity(0.2))
                    .overlay {
                        Rectangle().fill(.white)
                            .scaleEffect(x: CGFloat(displayedVolume), y: 1, anchor: .leading)
                            .animation(reduceMotion || volumeDragStart != nil ? nil : .easeOut(duration: 0.18),
                                       value: displayedVolume)
                    }
                    .clipShape(Capsule())
                    .frame(width: max(0, width - 72), height: 8)
                    .padding(.trailing, 56)
                    .opacity(expanded ? 1 : 0)
            }
            .clipShape(Capsule())
            .allowsHitTesting(false)
            .glassEffect(controlGlass.interactive(), in: Capsule())
            .overlay(alignment: .trailing) {
                PlayerVolumeGlyph(level: Double(volume.value), isMuted: audioIsMuted)
                    .frame(width: 44, height: 44)
                    .allowsHitTesting(false)
            }
            .overlay {
                PlayerVolumeTouchSurface(expanded: expanded, tapped: { onIcon in
                    if showsSystemVolume {
                        if onIcon { toggleAudioMute() }
                        systemVolumeRevision += 1
                        return
                    }
                    revealControls()
                    if !expanded { volumeExpanded = true }
                    else if onIcon { toggleAudioMute() }
                    else if !landscape { volumeExpanded = false }
                }, dragged: { translation, phase in
                    guard expanded else { return }
                    if phase == .began {
                        volumeDragStart = volume.value
                    }
                    guard let start = volumeDragStart else { return }
                    session.unmute()
                    volume.set(start + Float(translation / max(width - 32, 1)))
                    if phase == .ended || phase == .cancelled || phase == .failed {
                        volumeDragStart = nil
                        volume.finishAdjustment(origin: "capsule")
                    }
                })
            }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: expanded)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("音量")
        .accessibilityValue(Text(verbatim: String(format: "%d%%", Int(displayedVolume * 100))))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if showsSystemVolume {
                toggleAudioMute()
                systemVolumeRevision += 1
                return
            }
            revealControls()
            if landscape { toggleAudioMute() } else { volumeExpanded.toggle() }
        }
        .accessibilityAction(named: Text(audioIsMuted ? "取消静音" : "静音")) { toggleAudioMute() }
        .accessibilityAdjustableAction { direction in
            session.unmute()
            volume.set(volume.value + (direction == .increment ? 0.05 : -0.05))
        }
    }

    private func episodePreview(safeInsets: EdgeInsets, topInset: CGFloat) -> some View {
        PlayerTimelineRegion {
            if scenePhase == .active, !isScrubbing, !regionsVisible, !menuPresented,
               panel == nil, !showingFileImporter, session.errorMessage == nil,
               let preview = session.nextEpisodePreview, let source = session.queueSource {
                PlayerEpisodePreviewCard(source: source, preview: preview, glass: controlGlass) {
                    session.playPreviewedEpisode(preview.item.id)
                } cancel: {
                    session.cancelEpisodeAdvance(to: preview.item.id)
                }
                .padding(.horizontal, 12)
                .padding(.trailing, safeInsets.trailing)
                .padding(.top, controlsVisible ? topInset + 52 : 0)
                .padding(.bottom, controlsVisible ? 0 : safeInsets.bottom + 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: controlsVisible ? .topTrailing : .bottomTrailing)
            }
        }
    }

    private func transportControls(landscape: Bool) -> some View {
        HStack(spacing: landscape ? 64 : 32) {
            glassButton("快退", symbol: skipSymbol(backward: true), size: 60, iconSize: 27) {
                session.seekManually(to: session.currentTime - PlayerGesturePreferences.skipInterval)
            }.disabled(!session.canSeek)
            glassButton(session.isPlaying ? "暂停" : "播放",
                        symbol: session.isPlaying ? "pause.fill" : "play.fill", size: 88, iconSize: 38) {
                session.togglePlayback()
            }.disabled(!session.canControl)
            glassButton("快进", symbol: skipSymbol(backward: false), size: 60, iconSize: 27) {
                session.seekManually(to: session.currentTime + PlayerGesturePreferences.skipInterval)
            }.disabled(!session.canSeek)
        }
        .fixedSize()
    }

    private func bottomControls(landscape: Bool, availableWidth: CGFloat, bottomInset: CGFloat) -> some View {
        // The timeline owns both gaps so a drag can start just outside the glass.
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    if let subtitle = session.playbackSubtitle, !subtitle.isEmpty {
                        Text(verbatim: subtitle).font(.caption).foregroundStyle(.white.opacity(0.8)).lineLimit(1)
                    }
                    Text(verbatim: session.currentItem?.title ?? VesperLocalization.string("未在播放"))
                        .font(landscape ? .headline : .title3.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                playbackOptions(expanded: landscape && !showsMoreControls)
            }
            .opacity(isScrubbing ? 0 : 1)
            .allowsHitTesting(!isScrubbing)
            .accessibilityHidden(isScrubbing)
            progressRow
                .scaleEffect(scrubSource == .timeline ? 1.06 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: scrubSource)
            bottomActions(landscape: landscape, availableWidth: availableWidth)
                .offset(y: showsMoreControls ? 0 : bottomInset)
                .allowsHitTesting(showsMoreControls && !isScrubbing)
                .accessibilityHidden(!showsMoreControls || isScrubbing)
        }
        // Keep the row mounted; translate the timeline by the space the row occupied.
        .offset(y: showsMoreControls ? 0 : bottomButtonSize + bottomControlSpacing)
    }

    private var progressRow: some View {
        PlayerTimelineRegion {
            GeometryReader { geometry in
                progressRowContent
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .background {
                        Color.clear
                            .glassEffect(controlGlass, in: Capsule())
                            .allowsHitTesting(false)
                    }
                    .padding(.vertical, bottomControlSpacing)
                    .contentShape(Rectangle())
                    .gesture(PlayerTimelinePress { phase, x in
                        switch phase {
                        case .began:
                            beginScrubbing(.timeline)
                            if scrubSource == .timeline {
                                timelineDragOrigin = (x, max(geometry.size.width, 1))
                            }
                        case .changed, .ended:
                            guard let origin = timelineDragOrigin, scrubSource == .timeline else { return }
                            let distance = x - origin.x
                            updateScrubbing(scrubStart + Double(distance / origin.width) * session.duration)
                            if phase == .ended { finishScrubbing(commit: scrubTime != scrubStart) }
                        case .cancelled, .failed:
                            if scrubSource == .timeline { finishScrubbing(commit: false) }
                        default: break
                        }
                    })
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("播放进度")
            .accessibilityValue(timeLabel(isScrubbing ? scrubTime : session.currentTime))
            .accessibilityAdjustableAction { direction in
                session.seekManually(to: session.currentTime + (direction == .increment ? PlayerGesturePreferences.skipInterval : -PlayerGesturePreferences.skipInterval))
                revealControls()
            }
        }
        .frame(height: 44 + 2 * bottomControlSpacing)
    }

    private var progressRowContent: some View {
        HStack(spacing: 10) {
            Text(timeLabel(isScrubbing ? scrubTime : session.currentTime))
                .frame(minWidth: 40, alignment: .leading)
            progressBar
            Text(timeLabel(PlaybackPreferences.showsRemainingDuration
                           ? max(0, session.duration - (isScrubbing ? scrubTime : session.currentTime))
                           : session.duration))
                .frame(minWidth: 40, alignment: .trailing)
        }
        .font(.caption.monospacedDigit())
    }

    private var progressBar: some View {
        let segments = progressBufferRanges.compactMap { range -> ClosedRange<CGFloat>? in
            guard range.lowerBound.isFinite, range.upperBound.isFinite else { return nil }
            let start = fraction(range.lowerBound)
            let end = fraction(range.upperBound)
            return start < end ? start...end : nil
        }
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25)).frame(height: 8)
                Capsule().fill(.white.opacity(0.35))
                    .frame(height: 8)
                    .mask { PlayerBufferMask(segments: segments) }
                Capsule().fill(.white)
                    .frame(height: 8)
                    .frame(maxWidth: .infinity)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: geometry.size.width * fraction(isScrubbing ? scrubTime : session.currentTime))
                    }
            }
            .frame(height: 44)
        }
        .frame(height: 44)
    }

    private func playbackOptions(expanded: Bool) -> some View {
        GlassEffectContainer(spacing: 16) {
            HStack(spacing: 16) {
                if expanded {
                    HStack(spacing: 16) {
                        playbackOptionButton("播放速度", symbol: "speedometer", menu: speedMenu)
                        playbackOptionButton("音频", symbol: "waveform", menu: audioMenu)
                        playbackOptionButton("字幕", symbol: "captions.bubble", menu: subtitleMenu)
                    }
                    .glassEffect(controlGlass.interactive(), in: Capsule())
                    .glassEffectID("player-options-origin", in: playbackOptionsGlass)
                    .glassEffectTransition(.matchedGeometry)
                }
                playbackOptionButton("播放选项", symbol: "ellipsis") {
                    if expanded { return UIMenu(children: [danmakuMenu(), introOutroMenu(), playbackModeMenu(), sleepTimerMenu()]) }
                    return UIMenu(children: [speedMenu(), audioMenu(), subtitleMenu(), danmakuMenu(), introOutroMenu(), playbackModeMenu(), sleepTimerMenu()])
                }
                .transaction { transaction in transaction.animation = nil }
                .glassEffect(controlGlass.interactive(), in: Circle())
                .glassEffectID(expanded ? "player-options-menu" : "player-options-origin", in: playbackOptionsGlass)
                .glassEffectTransition(.matchedGeometry)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86), value: expanded)
    }

    private func playbackModeMenu() -> UIMenu {
        UIMenu(title: VesperLocalization.string(session.playbackMode.title), image: UIImage(systemName: session.playbackMode.symbol),
               options: .singleSelection, children: PlaybackMode.allCases.map { mode in
            menuAction(VesperLocalization.string(mode.title), symbol: mode.symbol, selected: session.playbackMode == mode) {
                session.setPlaybackMode(mode)
            }
        })
    }

    private func sleepTimerMenu() -> UIMenu {
        let timer = session.sleepTimer
        let presets = [15, 30, 45, 60]
        let selectedMinutes: Int?
        let subtitle: String?
        switch timer {
        case .off:
            selectedMinutes = nil
            subtitle = nil
        case .endOfVideo:
            selectedMinutes = nil
            subtitle = VesperLocalization.string("当前视频结束后")
        case let .countdown(minutes, _):
            selectedMinutes = minutes
            let remaining = mediaTimeLabel((timer.remainingSeconds ?? 0).rounded(.up))
            subtitle = String(format: VesperLocalization.string("剩余 %@"), remaining)
        }

        var actions: [UIMenuElement] = []
        if timer != .off {
            actions.append(menuAction(VesperLocalization.string("取消定时"), symbol: "xmark.circle") {
                session.cancelSleepTimer()
            })
        }
        actions.append(menuAction(VesperLocalization.string("当前视频结束后"), selected: timer == .endOfVideo) {
            session.stopAtEndOfVideo()
        })
        actions.append(UIMenu(options: .displayInline, children: presets.map { minutes in
            menuAction(sleepTimerMinutesLabel(minutes), selected: selectedMinutes == minutes) {
                session.startSleepTimer(minutes: minutes)
            }
        }))
        let custom = menuAction(VesperLocalization.string("自定义时长…"),
                                selected: selectedMinutes.map { !presets.contains($0) } ?? false) {
            requestPanel(.customSleepTimer)
        }
        if let selectedMinutes, !presets.contains(selectedMinutes) {
            custom.subtitle = sleepTimerMinutesLabel(selectedMinutes)
        }
        actions.append(UIMenu(options: .displayInline, children: [custom]))
        return UIMenu(title: VesperLocalization.string("睡眠定时器"), subtitle: subtitle,
                      image: UIImage(systemName: "moon.zzz"), identifier: nil, options: [], children: actions)
    }

    private func danmakuMenu() -> UIMenu {
        UIMenu(title: VesperLocalization.string("弹幕"), image: UIImage(systemName: "text.bubble"),
               children: danmakuSourceActions())
    }

    private func introOutroMenu() -> UIMenu {
        UIMenu(title: VesperLocalization.string("片头片尾"), image: UIImage(systemName: "forward.end"), children: [
            menuAction(VesperLocalization.string("自动跳过片头"), selected: EmbySkipSettings.introEnabled) {
                UserDefaults.standard.set(!EmbySkipSettings.introEnabled, forKey: EmbySkipSettings.introKey)
            },
            menuAction(VesperLocalization.string("自动跳过片尾"), selected: EmbySkipSettings.outroEnabled) {
                UserDefaults.standard.set(!EmbySkipSettings.outroEnabled, forKey: EmbySkipSettings.outroKey)
            }
        ])
    }

    private func danmakuSourceActions() -> [UIMenuElement] {
        [
            menuAction(VesperLocalization.string("搜索弹幕"), symbol: "text.magnifyingglass") {
                requestPanel(.danmakuSearch)
            },
            menuAction(VesperLocalization.string("导入本地弹幕文件"), symbol: "doc.badge.plus",
                       enabled: !session.danmaku.isImporting) {
                requestFileImport(.danmaku(session.danmaku))
            }
        ]
    }

    private func handleFileImport(_ result: Result<URL, Error>) {
        guard let target = activeImport else { return }
        activeImport = nil
        switch target {
        case .danmaku(let document): handleDanmakuImport(result, document: document)
        case .subtitle(let itemID):
            Task { @MainActor in
                do {
                    try await session.importLocalSubtitle(result.get(), for: itemID)
                    showHUD(VesperLocalization.string("字幕已导入"), symbol: "captions.bubble")
                } catch is CancellationError { return }
                catch {
                    guard session.currentItem?.id == itemID, (error as NSError).code != CocoaError.userCancelled.rawValue else { return }
                    session.playbackNotice = VesperLocalization.string("无法导入字幕。请选择不超过 4 MB 的有效 SRT、ASS、SSA 或 VTT 文件。")
                }
            }
        }
    }

    private func handleDanmakuImport(_ result: Result<URL, Error>, document: PlayerDanmaku) {
        Task { @MainActor in
            do {
                try await document.importFile(result.get())
                guard session.danmaku === document else { return }
                showHUD(VesperLocalization.string("弹幕已导入"), symbol: "text.bubble")
            } catch {
                if (error as NSError).code != CocoaError.userCancelled.rawValue {
                    session.playbackNotice = VesperLocalization.string("弹幕导入失败：") + error.localizedDescription
                }
            }
        }
    }

    private func speedMenu() -> UIMenu {
        UIMenu(title: VesperLocalization.string("播放速度"), image: UIImage(systemName: "speedometer"), children:
            [Float(0.5), 0.75, 1, 1.25, 1.5, 2].map { rate in
                menuAction(String(format: "%g×", Double(rate)), selected: session.playbackRate == rate) { session.setPlaybackRate(rate) }
            }
        )
    }

    private func subtitleMenu() -> UIMenu {
        let restoring = session.subtitleRestoreStatus
        var actions = [menuAction(VesperLocalization.string("关闭字幕"),
                                  selected: session.subtitlesExplicitlyOff || (session.selectedSubtitleID == nil && restoring == .none)) {
            session.selectSubtitle(nil)
        }]
        actions += session.subtitleTracks.map { track in
            menuAction(track.name, selected: track.isSelected) { session.selectSubtitle(track.id) }
        }
        switch restoring {
        case .restoring: actions.append(menuAction(VesperLocalization.string("正在恢复字幕"), enabled: false) { })
        case .unavailable: actions.append(menuAction(VesperLocalization.string("未能恢复原字幕轨"), enabled: false) { })
        case .none:
            if session.subtitleTracks.isEmpty { actions.append(menuAction(VesperLocalization.string("无内嵌字幕"), enabled: false) { }) }
        }
        if let key = session.selectedImportedSubtitleKey {
            actions.append(menuAction(VesperLocalization.string("移除当前外挂字幕"), enabled: session.canControl) {
                session.removeImportedSubtitle(key: key)
            })
        }
        if let itemID = session.currentItem?.id {
            actions.append(menuAction(VesperLocalization.string("导入本地字幕"), enabled: session.canControl && !session.importingSubtitle) {
                requestFileImport(.subtitle(itemID))
            })
        }
        actions.append(menuAction(VesperLocalization.string("搜索字幕"), enabled: session.canControl) {
            requestPanel(.subtitleSearch)
        })
        actions.append(menuAction(VesperLocalization.string("字幕样式")) {
            requestPanel(.subtitles)
        })
        return UIMenu(title: VesperLocalization.string("字幕"), image: UIImage(systemName: "captions.bubble"), children: actions)
    }

    private func audioMenu() -> UIMenu {
        var actions = session.audioTracks.map { track in
            menuAction(track.name, selected: track.isSelected) { session.selectAudio(track.id) }
        }
        switch session.audioRestoreStatus {
        case .restoring: actions.append(menuAction(VesperLocalization.string("正在恢复音轨"), enabled: false) { })
        case .unavailable: actions.append(menuAction(VesperLocalization.string("未能恢复原音轨"), enabled: false) { })
        case .none:
            if actions.isEmpty { actions.append(menuAction(VesperLocalization.string("无可用音轨"), enabled: false) { }) }
        }
        return UIMenu(title: VesperLocalization.string("音频"), image: UIImage(systemName: "waveform"), children: actions)
    }

    private var diagnosticOverlay: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            VStack(alignment: .leading, spacing: 5) {
                Text("播放调试信息")
                    .font(.caption.weight(.semibold))
                let metrics = session.diagnosticMetrics
                if metrics.isEmpty {
                    Text(VesperLocalization.string("暂无调试数据"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(metrics) { metric in
                        HStack(spacing: 12) {
                            Text(verbatim: VesperLocalization.string(metric.title))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Text(verbatim: metric.value)
                                .monospacedDigit()
                        }
                        .font(.caption2)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: 320, alignment: .leading)
            .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 8))
            .foregroundStyle(.white)
        }
    }

    private func bottomActions(landscape: Bool, availableWidth: CGFloat) -> some View {
        let spacing = max(0, min(12, (availableWidth - 6 * bottomButtonSize) / 5))
        return HStack(spacing: 0) {
            HStack(spacing: spacing) {
                bottomAction("详细信息", symbol: "info.circle") { requestPanel(.details) }
                    .disabled(!session.canShowMediaDetails)
                bottomAction("显示调试信息", symbol: "ladybug") { debugInfoVisible.toggle() }
            }
            .glassEffect(controlGlass.interactive(), in: Capsule())
            Spacer(minLength: spacing)
            HStack(spacing: spacing) {
                HStack(spacing: spacing) {
                    playbackOptionButton("屏幕控制", symbol: "lock.rotation") {
                        UIMenu(children: [
                            menuAction(VesperLocalization.string(landscape ? "竖屏" : "横屏"), symbol: "rotate.right") {
                                requestRotation(!landscape)
                            },
                            menuAction(VesperLocalization.string("播放锁定"), symbol: "lock.fill") {
                                setPlaybackLock(true)
                            }
                        ])
                    }
                    playbackOptionButton("画面比例", symbol: "aspectratio", menu: aspectModeMenu)
                    bottomAction("播放列表", symbol: "list.bullet") { requestPanel(.queue) }
                        .disabled(session.queue.isEmpty)
                }
                .glassEffect(controlGlass.interactive(), in: Capsule())
                PlayerMenuButton(symbol: "gearshape", accessibilityTitle: VesperLocalization.string("更多设置"), makeMenu: moreSettingsMenu, visibilityChanged: menuVisibilityChanged)
                    .frame(width: bottomButtonSize, height: bottomButtonSize)
                    .glassEffect(controlGlass.interactive(), in: Circle())
            }
        }
    }

    private func bottomAction(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        PlayerActionButton(title: VesperLocalization.string(title), symbol: symbol) { revealControls(); action() }
            .frame(width: bottomButtonSize, height: bottomButtonSize)
    }

    private func playbackOptionButton(_ title: String, symbol: String, menu: @escaping () -> UIMenu) -> some View {
        PlayerMenuButton(symbol: symbol, accessibilityTitle: VesperLocalization.string(title), makeMenu: menu, visibilityChanged: menuVisibilityChanged)
            .frame(width: 44, height: 44)
    }

    private func aspectModeMenu() -> UIMenu {
        func group(_ modes: [VideoAspectMode]) -> UIMenu {
            UIMenu(options: .displayInline, children: modes.map { mode in
                let title: String = switch mode {
                case .automatic: VesperLocalization.string("自动")
                case .fill: VesperLocalization.string("填满屏幕")
                case .stretch: VesperLocalization.string("拉伸全屏")
                case .widescreen: "16:9"
                case .standard: "4:3"
                case .cinema: "21:9"
                case .square: "1:1"
                }
                return UIAction(title: title, state: session.aspectMode == mode ? .on : .off) { _ in
                    session.setAspectMode(mode)
                }
            })
        }
        return UIMenu(children: [group([.automatic, .fill, .stretch]),
                                 group([.widescreen, .standard, .cinema, .square])])
    }

    private func moreSettingsMenu() -> UIMenu {
        let decoding = UIMenu(title: VesperLocalization.string(session.currentDecoder.title), image: UIImage(systemName: "cpu"), children:
            PlaybackDecoder.allCases.map { decoder in
                UIAction(title: VesperLocalization.string(decoder.title), state: decoder == session.currentDecoder ? .on : .off) { _ in
                    session.setCurrentDecoder(decoder)
                }
            })
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: [decoding]),
            UIMenu(options: .displayInline, children: [
                menuAction(VesperLocalization.string("弹幕设置"), symbol: "text.bubble") { requestPanel(.danmaku) },
                menuAction(VesperLocalization.string("字幕样式"), symbol: "textformat.size") { requestPanel(.subtitles) },
                menuAction(VesperLocalization.string("播放手势"), symbol: "hand.draw") { requestPanel(.gestures) }
            ])
        ])
    }

    private func requestPanel(_ selected: PlayerPanel) {
        // Start presentation in the action callback, alongside menu dismissal.
        guard panel == nil, !showingFileImporter else { return }
        if selected == .details && !session.canShowMediaDetails { return }
        if selected == .queue {
            PlayerQueueDiagnostic.write("open.request source=\(session.queueSource?.kind.rawValue ?? "none") count=\(session.queue.count)")
        }
        panel = selected
    }

    private func requestFileImport(_ target: FileImport) {
        guard panel == nil, !showingFileImporter else { return }
        activeImport = target
        showingFileImporter = true
    }

    private func requestRotation(_ landscape: Bool) {
        guard !playbackLocked, session.temporaryRate == nil else { return }
        guard let scene = session.videoView?.window?.windowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscape : .portrait)) { error in
            Task { @MainActor in rotationError = error.localizedDescription; showingNotice = true; revealControls() }
        }
    }

    private func menuVisibilityChanged(_ presented: Bool) {
        menuPresented = presented
        if !controlsVisible { revealControls() }
        else { autoHideRevision += 1 }
    }

    private func menuAction(_ title: String, symbol: String? = nil, selected: Bool = false,
                            enabled: Bool = true, action: @escaping () -> Void) -> UIAction {
        UIAction(title: title, image: symbol.flatMap { UIImage(systemName: $0) },
                 attributes: enabled ? [] : .disabled, state: selected ? .on : .off) { _ in
            action()
            revealControls()
        }
    }

    private func glassButton(_ title: LocalizedStringKey, symbol: String, size: CGFloat = 44, iconSize: CGFloat? = nil,
                             action: @escaping () -> Void) -> some View {
        Button { revealControls(); action() } label: {
            Image(systemName: symbol)
                .font(.system(size: iconSize ?? (size >= 80 ? 36 : (size >= 54 ? 26 : 17)), weight: .medium))
                .frame(width: size, height: size).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(controlGlass.interactive(), in: Circle())
        .accessibilityLabel(Text(title))
    }

    private func errorContent(_ message: String) -> some View {
        VStack(spacing: 16) {
            Text("无法播放").font(.headline)
            Text(verbatim: message).font(.subheadline).multilineTextAlignment(.center)
            Button("重试") { session.retry(); revealControls() }.buttonStyle(.glass)
        }
        .padding(24).background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 30)
    }

    private func panelContent(_ selected: PlayerPanel) -> some View {
        NavigationStack {
            Group {
                switch selected {
                case .more:
                    SettingsPage {
                        SettingsSection {
                            SettingsPicker("优先解码方式", selection: Binding(get: { session.currentDecoder }, set: { session.setCurrentDecoder($0) })) {
                                ForEach(PlaybackDecoder.allCases) { decoder in Text(LocalizedStringKey(decoder.title)).tag(decoder) }
                            }
                        }
                        SettingsSection {
                            NavigationLink("弹幕设置") { PlayerDanmakuSettingsView(document: session.danmaku) }
                            NavigationLink("字幕样式") { PlayerSubtitleSettingsView(session: session) }
                            NavigationLink("播放手势") { PlayerGestureSettingsView() }
                        }
                    }.contentMargins(.top, 0, for: .scrollContent).navigationTitle("更多设置")
                case .customSleepTimer: PlayerCustomSleepTimerView(session: session) { panel = nil }
                case .gestures: PlayerGestureSettingsView()
                case .danmaku: PlayerDanmakuSettingsView(document: session.danmaku)
                case .danmakuSearch:
                    DanmakuAPISearchView(document: session.danmaku, item: session.currentItem,
                                         mediaSource: session.queueSource)
                        .id(ObjectIdentifier(session.danmaku))
                case .subtitles: PlayerSubtitleSettingsView(session: session)
                case .subtitleSearch:
                    if let item = session.currentItem {
                        SubtitleSearchView(session: session, item: item) { panel = nil }.id(item.id)
                    }
                case .synopsis: PlayerMediaInfoView(session: session, showsDetails: false)
                case .details: PlayerMediaInfoView(session: session, showsDetails: true)
                case .queue:
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(session.queue) { item in
                                Button { session.playQueued(item); panel = nil } label: {
                                    PlayerQueueRow(session: session, item: item)
                                        .padding(.vertical, 6)
                                        .padding(.horizontal, 16)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .contentMargins(.top, 0, for: .scrollContent)
                    .navigationTitle("播放列表")
                }
            }
            .toolbarTitleDisplayMode(.inline)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("关闭", systemImage: "xmark") { panel = nil }.labelStyle(.iconOnly)
            }
        }
    }

    @ViewBuilder
    private func videoLayers(viewportSize: CGSize) -> some View {
        let mode = session.inlineAspectMode
        let size = mode.fixedSize ?? session.videoSize
        if let view = session.videoView {
            PlayerVideoSurface(videoView: view, videoSize: size,
                               fillsScreen: mode.usesFullViewport, isActive: session.isPresented)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        if let scrubImage {
            let rect = VideoViewportLayout.contentRect(sourceSize: size ?? scrubImage.size,
                viewport: CGRect(origin: .zero, size: viewportSize), fillsScreen: mode.usesFullViewport)
            Image(uiImage: scrubImage)
                .resizable()
                .aspectRatio(mode.stretches && rect.height > 0 ? rect.width / rect.height : nil,
                             contentMode: mode == .fill ? .fill : .fit)
                .frame(width: rect.width, height: rect.height)
                .background(.black)
                .clipped()
                .frame(width: viewportSize.width, height: viewportSize.height)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .task(id: scrubHandoff?.id) { await waitForScrubHandoff() }
        }
    }

    private func beginScrubbing(_ source: ScrubSource) {
        guard session.canSeek, !isScrubbing else { return }
        clearScrubPreview()
        resumeAfterScrub = session.isPlaying
        scrubStart = session.currentTime
        scrubTime = scrubStart
        scrubSource = source
        scrubID = UUID()
        if resumeAfterScrub { session.pauseForScrubbing() }
        autoHideRevision += 1
    }
    private func updateScrubbing(_ target: Double) {
        scrubTime = min(session.duration, max(0, target))
    }
    private func updateScrubPreview() async {
        guard let id = scrubID else { return }
        var lastTarget: Double?
        var deferredInitialPreview = false
        while !Task.isCancelled && scrubID == id {
            let target = scrubTime
            if target != scrubStart, lastTarget != target {
                if !deferredInitialPreview {
                    do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                    guard !Task.isCancelled, scrubID == id else { return }
                    deferredInitialPreview = true
                    continue
                }
                lastTarget = target
                let image = await session.scrubPreview(at: target)
                guard !Task.isCancelled, scrubID == id else { return }
                if scrubTime == target, let image { scrubImage = image }
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
    }
    private func waitForScrubHandoff() async {
        guard let handoff = scrubHandoff else { return }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        let unreportedFrameGrace = clock.now.advanced(by: .milliseconds(150))
        while !Task.isCancelled, scrubHandoff?.id == handoff.id, clock.now < deadline {
            if !session.isSeeking {
                let marker = session.renderedFrameMarker
                if let initial = handoff.frameMarker, let marker {
                    if !session.isLoading && marker != initial { break }
                } else if !session.isLoading, clock.now >= unreportedFrameGrace { break }
            }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
        }
        if !Task.isCancelled, scrubHandoff?.id == handoff.id { clearScrubPreview() }
    }
    private func clearScrubPreview() {
        scrubHandoff = nil
        scrubImage = nil
    }
    private func resetScrubbing(keepPreview: Bool = false) {
        scrubID = nil
        scrubSource = nil
        timelineDragOrigin = nil
        if !keepPreview { clearScrubPreview() }
        autoHideRevision += 1
    }
    private func finishScrubbing(commit: Bool = true) {
        guard isScrubbing else { return }
        let shouldSeek = commit && session.canSeek
        let keepPreview = shouldSeek && scrubImage != nil
        if keepPreview { scrubHandoff = ScrubHandoff(frameMarker: session.renderedFrameMarker) }
        resetScrubbing(keepPreview: keepPreview)
        if shouldSeek {
            session.seekManually(to: scrubTime, resume: resumeAfterScrub)
        } else if resumeAfterScrub {
            session.resumeAfterCancelledScrub()
        }
    }

    private var suppressesInlineControls: Bool {
        !miniPlayerEnabled && scenePhase == .active && session.isPictureInPictureActive
    }

    private func handleHold(_ action: PlayerGestureAction, _ fingers: Int, _ y: CGFloat,
                            _ phase: UIGestureRecognizer.State) {
        switch phase {
        case .began:
            guard !suppressesInlineControls, !regionsVisible, !controlsVisible, !menuPresented,
                  panel == nil, !isScrubbing, scenePhase == .active else { return }
            guard !playbackLocked || action == .playbackLock else { return }
            switch action {
            case .holdSpeed:
                holdAnchorY = y
                session.setTemporaryRate(Float(holdRate))
            case .holdMute: session.beginHold(.mute)
            case .holdPause: session.beginHold(.pause)
            default: performGestureAction(action)
            }
        case .changed:
            guard action == .holdSpeed, let rate = session.temporaryRate else { return }
            // Consume whole steps only. At a limit, reverse without retracing excess travel.
            let step: CGFloat = 28
            let steps = Int((holdAnchorY - y) / step)
            guard steps != 0 else { return }
            session.setTemporaryRate(rate + Float(steps) * 0.25)
            if session.temporaryRate != rate {
                holdAnchorY -= CGFloat(steps) * step
                UISelectionFeedbackGenerator().selectionChanged()
            } else {
                holdAnchorY = y
            }
        case .ended, .cancelled, .failed:
            session.endHold()
        default: break
        }
    }

    private func handleTap(_ action: PlayerGestureAction, _ fingers: Int, _ double: Bool) {
        guard !suppressesInlineControls, !menuPresented, panel == nil else { return }
        guard !regionsVisible else { return }
        if action == .playbackLock {
            performGestureAction(action)
            return
        }
        if playbackLocked {
            if !double && fingers == 1 { unlockVisible.toggle() }
            return
        }
        if controlsVisible {
            // The visible overlay keeps playback gestures off the video surface.
            if !double && fingers == 1 { setControlsVisible(false) }
            return
        }
        performGestureAction(action)
    }

    private var unlockButton: some View {
        glassButton("解除播放锁定", symbol: "lock.fill", size: 48) {
            setPlaybackLock(false)
            revealControls()
        }
        .task(id: voiceOver) {
            guard !voiceOver else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled else { return }
            unlockVisible = false
        }
    }

    private func setPlaybackLock(_ locked: Bool) {
        guard playbackLocked != locked else { return }
        if locked {
            guard !suppressesInlineControls, !isScrubbing, session.errorMessage == nil,
                  !session.isPictureInPictureActive, panel == nil else { return }
            session.endHold()
            gestureAction = .none
            volumeExpanded = false
            showsSystemVolume = false
            regionsVisible = false
            setControlsVisible(false)
        }
        playbackLocked = locked
        unlockVisible = locked
    }

    private func gestureActionLabel(_ action: PlayerGestureAction) -> String {
        switch action {
        case .controls: return "显隐控制层"
        case .play: return "播放"
        case .pause: return "暂停"
        case .showRegions: return "显示区域划分"
        case .previousEpisode: return "上一集"
        case .nextEpisode: return "下一集"
        case .playlist: return "播放列表"
        case .synopsis: return "视频简介"
        case .details: return "详细信息"
        case .debugInfo: return "显隐调试信息"
        case .rotate: return "切换屏幕方向"
        case .fill: return "切换填充方式"
        case .fitScreen: return "完整显示"
        case .landscape: return "横屏"
        case .portrait: return "竖屏"
        case .pictureInPicture: return "画中画"
        case .close: return "退出播放"
        case .speedUp: return "加快播放速度"
        case .speedDown: return "减慢播放速度"
        case .moreSettings: return "更多设置"
        case .subtitles: return "字幕样式"
        case .danmaku: return "弹幕设置"
        case .gestures: return "播放手势"
        default: return "播放"
        }
    }

    private func performGestureAction(_ action: PlayerGestureAction, paired: Bool = false) {
        guard !playbackLocked || action == .playbackLock else { return }
        if action == .previousEpisode && !session.hasPrevious { return }
        if action == .nextEpisode && !session.hasNext { return }
        if action != .showRegions && action != .none && action != .controls && action != .playbackLock && ![.backward, .forward, .brightnessUp, .brightnessDown, .volumeUp, .volumeDown, .speedUp, .speedDown].contains(action) {
            switch action {
            case .playback, .play, .pause:
                let pauses = action == .pause || (action == .playback && session.isPlaying)
                showHUD(VesperLocalization.string(pauses ? "暂停" : "播放"),
                        symbol: pauses ? "pause.fill" : "play.fill")
            case .fill:
                showHUD(VesperLocalization.string(paired || session.aspectMode != .fill ? "填满屏幕" : "完整显示"), symbol: "aspectratio")
            case .mute:
                showHUD(VesperLocalization.string(audioIsMuted ? "取消静音" : "静音"), symbol: "checkmark")
            default:
                showHUD(VesperLocalization.string(gestureActionLabel(action)), symbol: "checkmark")
            }
        }
        switch action {
        case .none, .holdSpeed, .holdMute, .holdPause: break
        case .playbackLock:
            setPlaybackLock(!playbackLocked)
            if !playbackLocked { revealControls() }
        case .controls: setControlsVisible(!controlsVisible)
        case .playback: session.togglePlayback()
        case .play: if !session.isPlaying { session.togglePlayback() }
        case .pause: session.pause()
        case .backward, .forward:
            guard session.canSeek else { return }
            let start = session.currentTime
            let target = min(session.duration, max(0, start + PlayerGesturePreferences.skipInterval * (action == .backward ? -1 : 1)))
            session.seekManually(to: target); showSeekHUD(from: start, to: target)
        case .brightnessUp, .brightnessDown:
            if originalBrightness == nil { brightnessScreen = screen; originalBrightness = screen?.brightness }
            let value = min(1, max(0, Double(screen?.brightness ?? 0.5) + (action == .brightnessUp ? 0.1 : -0.1)))
            screen?.brightness = value
            showHUD(String(format: VesperLocalization.string("亮度 %d%%"), Int(value * 100)), symbol: "sun.max.fill")
        case .volumeUp, .volumeDown:
            session.unmute(); volume.set(volume.value + (action == .volumeUp ? 0.1 : -0.1))
            showHUD(String(format: VesperLocalization.string("音量 %d%%"), Int(volume.value * 100)), symbol: "speaker.wave.2.fill")
        case .mute: toggleAudioMute()
        case .showRegions: regionsVisible = true
        case .previousEpisode: session.previous()
        case .nextEpisode: session.next()
        case .playlist: requestPanel(.queue)
        case .synopsis: requestPanel(.synopsis)
        case .details: requestPanel(.details)
        case .debugInfo: debugInfoVisible.toggle()
        case .rotate: requestRotation(!PlayerOrientationPolicy.isLandscape)
        case .fill: session.setAspectMode(paired || session.aspectMode != .fill ? .fill : .automatic)
        case .fitScreen: session.setAspectMode(.automatic)
        case .landscape: requestRotation(true)
        case .portrait: requestRotation(false)
        case .pictureInPicture: session.startPictureInPicture()
        case .close: session.stop()
        case .speedUp, .speedDown:
            let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]
            let index = rates.firstIndex(of: session.playbackRate) ?? 2
            session.setPlaybackRate(rates[min(rates.count - 1, max(0, index + (action == .speedUp ? 1 : -1)))])
            let format = VesperLocalization.string(action == .speedUp ? "加快至 %g×" : "减慢至 %g×")
            showHUD(String(format: format, Double(session.playbackRate)), symbol: "speedometer")
        case .moreSettings: revealControls(); requestPanel(.more)
        case .subtitles: requestPanel(.subtitles)
        case .danmaku: requestPanel(.danmaku)
        case .gestures: requestPanel(.gestures)
        }
    }

    private func handlePan(_ action: PlayerGestureAction, _ fingers: Int, _ kind: PlayerGestureKind,
                           _ delta: CGFloat, _ phase: UIGestureRecognizer.State) {
        if phase == .began {
            isMoreControlsSwipe = controlsVisible && !alwaysShowsMoreControls && !regionsVisible
                && !menuPresented && panel == nil && !isScrubbing && fingers == 1
                && (kind == .up || kind == .down)
            if isMoreControlsSwipe {
                autoHideRevision += 1
                return
            }
            guard !regionsVisible, !controlsVisible, !menuPresented, panel == nil else { gestureAction = .none; return }
            gestureAction = action
            if playbackLocked && gestureAction != .playbackLock { gestureAction = .none; return }
            gestureStart = 0
            switch gestureAction {
            case .brightnessUp, .brightnessDown:
                if originalBrightness == nil { brightnessScreen = screen; originalBrightness = screen?.brightness }
                gestureStart = Double(screen?.brightness ?? 0.5)
            case .volumeUp, .volumeDown: gestureStart = Double(volume.value)
            case .backward, .forward: beginScrubbing(.surface)
            default: break
            }
        }
        if isMoreControlsSwipe {
            if [.ended, .cancelled, .failed].contains(phase) {
                isMoreControlsSwipe = false
                if phase == .ended && delta > 0 { setMoreControlsExpanded(kind == .up) }
                else { autoHideRevision += 1 }
            }
            return
        }
        let amount = Double(delta)
        switch gestureAction {
        case .brightnessUp, .brightnessDown:
            let value = min(1, max(0, gestureStart + amount * (gestureAction == .brightnessUp ? 1.5 : -1.5)))
            screen?.brightness = value
            showHUD(String(format: VesperLocalization.string("亮度 %d%%"), Int(value * 100)), symbol: "sun.max.fill")
        case .volumeUp, .volumeDown:
            let value = min(1, max(0, gestureStart + amount * (gestureAction == .volumeUp ? 1.5 : -1.5)))
            session.unmute(); volume.set(Float(value))
            showHUD(String(format: VesperLocalization.string("音量 %d%%"), Int(value * 100)), symbol: "speaker.wave.2.fill")
        case .backward, .forward:
            if scrubSource == .surface {
                // A full-width swipe seeks 2.5 minutes; the destination clamps at media bounds.
                // Double-tap skip duration remains a separate preference.
                let seekSpan: Double = 150
                updateScrubbing(scrubStart + amount * seekSpan * (gestureAction == .backward ? -1 : 1))
                showSeekHUD(from: scrubStart, to: scrubTime)
            }
        default: break
        }
        if [.ended, .cancelled, .failed].contains(phase) {
            if [.volumeUp, .volumeDown].contains(gestureAction) { volume.finishAdjustment(origin: "gesture") }
            if (gestureAction == .backward || gestureAction == .forward) && scrubSource == .surface { finishScrubbing(commit: phase == .ended) }
            else if phase == .ended && ![.brightnessUp, .brightnessDown, .volumeUp, .volumeDown].contains(gestureAction) {
                let paired = PlayerGesturePair.containing(kind).map { PlayerGesturePreferences.pairEnabled($0, fingers) } ?? false
                performGestureAction(gestureAction, paired: paired)
            }
            gestureAction = .none; autoHideRevision += 1
        }
    }

    private func showHUD(_ text: String, symbol: String, detail: String = "", duration: Double = 1) {
        hudText = text; hudSymbol = symbol; hudDetail = detail; hudDuration = duration; hudRevision += 1
    }
    private func showSeekHUD(from start: Double, to target: Double) {
        let delta = Int((target - start).rounded())
        showHUD(String(format: VesperLocalization.string("%+d 秒"), delta),
                symbol: delta < 0 ? "backward.fill" : "forward.fill",
                detail: "\(timeLabel(target)) / \(timeLabel(session.duration))")
    }
    private func skipSymbol(backward: Bool) -> String {
        "\(backward ? "gobackward" : "goforward").\(Int(PlayerGesturePreferences.skipInterval))"
    }
    private var progressBufferRanges: [ClosedRange<Double>] {
        if !session.bufferedRanges.isEmpty { return session.bufferedRanges }
        guard session.bufferedTime > session.currentTime else { return [] }
        return [session.currentTime...session.bufferedTime]
    }

    private func fraction(_ time: Double) -> CGFloat {
        guard time.isFinite, session.duration.isFinite, session.duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, time / session.duration)))
    }
    private func revealControls() { setControlsVisible(true) }
    private func setMoreControlsExpanded(_ expanded: Bool) {
        autoHideRevision += 1
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) {
            moreControlsExpanded = expanded
        }
    }
    private func setControlsVisible(_ visible: Bool) {
        guard !visible || (!suppressesInlineControls && !playbackLocked) else { return }
        autoHideRevision += 1
        volumeResetRevision += 1
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            controlsVisible = visible
            if !visible { moreControlsExpanded = false }
        }
        if !visible {
            volumeDragStart = nil
            isMoreControlsSwipe = false
        }
    }
    private func timeLabel(_ seconds: TimeInterval) -> String {
        let value = Int(max(0, seconds.isFinite ? seconds : 0))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

private struct PlayerRegionGuide: View {
    let size: CGSize
    let insets: EdgeInsets
    let glass: Glass
    let close: () -> Void
    @State private var guide: GestureRegionGuide?
    @State private var selection: GestureRegionGuide.Page = .horizontal

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.74)
            if let guide {
                TabView(selection: $selection) {
                    ForEach(guide.pages, id: \.self) { page in
                        let bands = guide.bands.filter { $0.page == page }
                        Group {
                            if bands.isEmpty {
                                Text("暂无已设置动作的手势").multilineTextAlignment(.center).padding()
                            } else if page == .single {
                                singleRegion(bands[0].rows[0])
                            } else {
                                grid(bands, vertical: page == .vertical)
                            }
                        }
                        .frame(width: size.width, height: size.height)
                        .contentShape(Rectangle())
                        .onTapGesture { close() }
                        .tag(page)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
                toolbar(guide.pages)
                    .padding(.top, insets.top + 6)
                    .padding(.horizontal, 12)
            }
        }
        .frame(width: size.width, height: size.height)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { close() }
        .onChange(of: size.width > size.height, initial: true) { _, _ in
            let updated = GestureRegionGuide(size: size)
            if !updated.pages.contains(selection) { selection = updated.pages.first ?? .single }
            guide = updated
        }
    }

    @ViewBuilder
    private func toolbar(_ pages: [GestureRegionGuide.Page]) -> some View {
        if pages.count == 1, let page = pages.first {
            Text(page.title).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 20).frame(minHeight: 36)
                .glassEffect(glass, in: Capsule())
                .accessibilityAddTraits(.isHeader)
                .onTapGesture { close() }
        } else {
            Picker("区域划分", selection: $selection) {
                ForEach(pages, id: \.self) { page in Text(page.title).tag(page) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: pages.count == 2 ? 270 : 360)
            .glassEffect(glass, in: Capsule())
        }
    }

    private func singleRegion(_ rows: [GestureRegionGuide.Row]) -> some View {
        let columns = size.width > size.height ? AnyLayout(HStackLayout(alignment: .top, spacing: 32))
                                               : AnyLayout(VStackLayout(spacing: 24))
        return ScrollView {
            columns {
                ForEach(1...2, id: \.self) { fingers in
                    let matches = rows.filter { $0.fingers == fingers }
                    if !matches.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            fingerLabel(fingers).accessibilityAddTraits(.isHeader)
                            ForEach(matches.indices, id: \.self) { index in
                                HStack(spacing: 12) {
                                    Text(matches[index].gesture).foregroundStyle(.white.opacity(0.8))
                                    Spacer(minLength: 0)
                                    Text(matches[index].action).fontWeight(.semibold).multilineTextAlignment(.trailing)
                                }
                                .font(.subheadline)
                                .accessibilityElement(children: .combine)
                            }
                        }
                        .frame(maxWidth: 420, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .padding(.top, 56).padding(insets)
    }

    private func grid(_ bands: [GestureRegionGuide.Band], vertical: Bool) -> some View {
        // With a very short first row in portrait there is no room beside the bar.
        // Reserve the bar above the diagram instead of clipping that row's actions.
        let reserveBar = vertical && size.width <= size.height && bands.contains {
            size.height * $0.edges[1] < insets.top + 96
        }
        let stack = vertical ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return stack {
            ForEach(bands, id: \.shape) { band in
                strip(band, columns: bands.count, reserveBar: reserveBar)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(band.shape.count == 2 ? "双区域" : "三区域")
                    .overlay(alignment: .topLeading) {
                        if band.shape.count == 3 && bands.count == 2 {
                            if vertical { Color.white.opacity(0.45).frame(width: 1) }
                            else { Color.white.opacity(0.45).frame(height: 1) }
                        }
                    }
            }
        }
        .padding(.top, vertical && !reserveBar ? 0 : insets.top + 56)
        .padding(.bottom, vertical ? 0 : insets.bottom)
        .padding(.leading, vertical ? insets.leading : 0)
        .padding(.trailing, vertical ? insets.trailing : 0)
    }

    private func strip(_ band: GestureRegionGuide.Band, columns: Int, reserveBar: Bool) -> some View {
        GeometryReader { proxy in
            let vertical = band.shape.vertical
            let width = proxy.size.width
            let height = proxy.size.height
            // Keep the boundary at the real touch coordinate. On short landscape rows,
            // put the first cell beside the centered page control rather than under it.
            let beside = vertical && height * band.edges[1] < insets.top + 96 && size.width > size.height
            let topInset = vertical && !reserveBar ? insets.top + (beside ? 0 : 52) : 0
            let showTitle = !beside && (vertical ? height * band.edges[1] : height) - topInset >= 90
            ZStack(alignment: .topLeading) {
                if showTitle {
                    Text(band.shape.count == 2 ? "双区域" : "三区域")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.black.opacity(0.7), in: Capsule())
                        .frame(maxWidth: .infinity)
                        .padding(.top, topInset + 3)
                        .accessibilityHidden(true)
                        .zIndex(1)
                }
                ForEach(band.rows.indices, id: \.self) { index in
                    let start = band.edges[index]
                    let fraction = band.edges[index + 1] - start
                    let first = index == 0
                    let last = index == band.shape.count - 1
                    let besideBar = beside && first
                    let rightColumn = columns == 2 && band.shape.count == 3
                    let sidePadding = min(max(0, width - 60), (columns == 1 ? width / 2 : 0) + 188)
                    cell(band.rows[index])
                        .padding(.leading, besideBar && rightColumn ? sidePadding : (!vertical && first ? insets.leading : 0))
                        .padding(.trailing, besideBar && !rightColumn ? sidePadding : (!vertical && last ? insets.trailing : 0))
                        .padding(.top, !vertical || first ? topInset + (showTitle ? 28 : 0) : 0)
                        .padding(.bottom, vertical && last ? insets.bottom : 0)
                        .frame(width: vertical ? width : width * fraction, height: vertical ? height * fraction : height)
                        .offset(x: vertical ? 0 : width * start, y: vertical ? height * start : 0)
                }
                Path { path in
                    for edge in band.edges.dropFirst().dropLast() {
                        path.move(to: CGPoint(x: vertical ? 0 : width * edge, y: vertical ? height * edge : 0))
                        path.addLine(to: CGPoint(x: vertical ? width : width * edge, y: vertical ? height * edge : height))
                    }
                }
                .stroke(.white.opacity(0.8), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                .allowsHitTesting(false)
            }
        }
    }

    private func fingerLabel(_ fingers: Int) -> some View {
        Text(fingers == 1 ? "单指" : "双指")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(.white.opacity(0.16), in: Capsule())
    }

    private func cell(_ rows: [GestureRegionGuide.Row]) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    VStack(spacing: 3) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 4) {
                                fingerLabel(row.fingers)
                                Text(row.gesture)
                            }
                            VStack(spacing: 3) {
                                fingerLabel(row.fingers)
                                Text(row.gesture)
                            }
                        }
                        .font(.caption).foregroundStyle(.white.opacity(0.85))
                        Text(row.action).font(.subheadline.weight(.semibold))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(5)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
    }
}

private struct PlayerEpisodePreviewCard: View {
    let source: MediaSource
    let preview: PlaybackSession.EpisodePreview
    let glass: Glass
    let play: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: play) {
                HStack(spacing: 10) {
                    MediaThumbnail(source: source, item: preview.item, aspectRatio: 16.0 / 9.0,
                                   imageOrientation: .landscape, cornerRadius: 8, usesMediaCardBackdrop: false)
                        .frame(width: 80, height: 45)
                        .overlay {
                            Image(systemName: "play.fill").font(.caption)
                                .padding(7).background(.black.opacity(0.55), in: Circle())
                        }
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: String(format: VesperLocalization.string("下一集 · %d 秒后播放"), preview.seconds))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(verbatim: preview.item.title).font(.subheadline.weight(.semibold))
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .accessibilityHint("立即播放下一集")
            Button(action: cancel) {
                Image(systemName: "xmark").font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("取消自动连播")
        }
        .buttonStyle(.plain)
        .padding(.leading, 8).padding(.vertical, 8)
        .frame(maxWidth: 340)
        .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 16))
        .glassEffect(glass, in: RoundedRectangle(cornerRadius: 16))
    }
}

private func sleepTimerMinutesLabel(_ minutes: Int) -> String {
    String(format: VesperLocalization.string("%d 分钟"), minutes)
}

private struct PlayerCustomSleepTimerView: View {
    @ObservedObject var session: PlaybackSession
    let close: () -> Void
    @State private var customMinutes = 30

    var body: some View {
        Picker("自定义时长", selection: $customMinutes) {
            ForEach(PlaybackSession.SleepTimer.minuteRange, id: \.self) { minutes in
                Text(verbatim: sleepTimerMinutesLabel(minutes)).tag(minutes)
            }
        }
        .pickerStyle(.wheel)
        .navigationTitle("自定义时长")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("开始计时") {
                    session.startSleepTimer(minutes: customMinutes)
                    close()
                }
            }
        }
        .onAppear {
            if case let .countdown(minutes, _) = session.sleepTimer { customMinutes = minutes }
        }
    }
}

private struct PlayerMediaInfoView: View {
    @ObservedObject var session: PlaybackSession
    let showsDetails: Bool
    @State private var details: PlaybackVideoDetails?
    @State private var loading = true
    private func detailGroup(_ field: PlaybackDetailField) -> Int {
        if ["音轨数量", "音频语言", "音频码率", "音频编码", "采样率", "声道数", "音频位深", "声道布局"].contains(field.label) { return 2 }
        if ["容器格式", "总码率", "创建时间", "修改时间"].contains(field.label) { return 0 }
        return 1
    }
    private func detailLabel(_ label: String) -> String {
        switch label {
        case "视频编码", "音频编码": return "编码格式"
        case "视频码率", "音频码率": return "码率"
        case "音频语言": return "语言"
        case "音频位深", "视频位深": return "位深"
        case "视频轨道数量": return "轨道数量"
        case "容器格式": return "封装格式"
        default: return label
        }
    }
    private func detailFields(_ details: PlaybackVideoDetails, group: Int) -> some View {
        ForEach(Array(details.technical.filter { detailGroup($0) == group }.enumerated()), id: \.offset) { _, field in
            LabeledContent { Text(verbatim: field.value).textSelection(.enabled) } label: { Text(LocalizedStringKey(detailLabel(field.label))) }
        }
    }
    var body: some View {
        SettingsPage {
            if loading { ProgressView() }
            if showsDetails {
                if let details {
                    SettingsSection("文件信息") {
                        if !details.fileName.isEmpty {
                            LabeledContent("文件名") { Text(verbatim: details.fileName).textSelection(.enabled) }
                        }
                        LabeledContent("来源") { Text(verbatim: details.sourceName) }
                        if let bytes = details.byteCount {
                            LabeledContent("文件大小") { Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) }
                        }
                        if let duration = details.duration {
                            LabeledContent("时长") { Text(verbatim: mediaTimeLabel(duration)) }
                        }
                        detailFields(details, group: 0)
                    }
                    SettingsSection("视频信息") {
                        if let dimensions = details.dimensions { LabeledContent("分辨率") { Text(verbatim: dimensions) } }
                        detailFields(details, group: 1)
                    }
                    SettingsSection("音频信息") { detailFields(details, group: 2) }
                } else if !loading { Text("无法读取视频信息").foregroundStyle(.secondary) }
            } else if !loading {
                SettingsSection {
                    if let synopsis = details?.synopsis { Text(verbatim: synopsis).textSelection(.enabled) }
                    else { Text("暂无视频简介").foregroundStyle(.secondary) }
                }
            }
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .navigationTitle(showsDetails ? "详细信息" : "视频简介")
        .toolbarTitleDisplayMode(.inline)
        .task(id: "\(session.currentItem?.id.localID ?? "")|\(session.currentDecoder.rawValue)") {
            loading = true
            details = nil
            let result = await session.mediaDetails(showsDetails: showsDetails)
            guard !Task.isCancelled else { return }
            details = result
            loading = false
        }
    }
}

private struct PlayerQueueRow: View {
    @ObservedObject var session: PlaybackSession
    let item: MediaItem
    @State private var info = PlaybackQueueInfo()
    private func time(_ seconds: Double) -> String {
        mediaTimeLabel(seconds)
    }
    var body: some View {
        HStack(spacing: 14) {
            if let source = session.queueSource {
                MediaThumbnail(source: source, item: item, aspectRatio: 16.0 / 9.0,
                               imageOrientation: .landscape, logsQueueDiagnostics: true,
                               usesMediaCardBackdrop: false)
                    .frame(width: 104, height: 58.5)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: (item.title as NSString).deletingPathExtension)
                    .font(.headline).lineLimit(2).foregroundStyle(.primary)
                HStack(spacing: 4) {
                    let progress = session.progress(for: item)
                    Text(verbatim: progress > 0 ? "\(time(progress)) / \(time(info.duration))" : time(info.duration))
                    if let bytes = info.byteCount { Text(verbatim: "· " + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)) }
                }
                if let dimensions = info.dimensions { Text(verbatim: dimensions) }
            }
            .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if item.id == session.currentItem?.id { Image(systemName: "waveform").foregroundStyle(.tint) }
        }
        .contentShape(Rectangle())
        .task(id: item.id) {
            PlayerQueueDiagnostic.write("row.begin item=\(item.id.localID)")
            let result = await session.queueInfo(for: item)
            if !Task.isCancelled {
                info = result
                PlayerQueueDiagnostic.write("row.ready item=\(item.id.localID) duration=\(result.duration) bytes=\(result.byteCount ?? 0) dimensions=\(result.dimensions ?? "unknown")")
            }
        }
    }
}

/// UIKit owns the orientation transition; do not apply a separate SwiftUI
/// rotation or recreate the engine's rendering surface during it.
struct PlayerVideoSurface: UIViewControllerRepresentable {
    let videoView: UIView
    let videoSize: CGSize?
    let fillsScreen: Bool
    var isActive = true

    func makeUIViewController(context: Context) -> PlayerVideoSurfaceController {
        PlayerVideoSurfaceController()
    }
    func updateUIViewController(_ controller: PlayerVideoSurfaceController, context: Context) {
        controller.updateLayout(videoSize: videoSize, fillsScreen: fillsScreen)
        controller.mount(isActive ? videoView : nil)
    }
    static func dismantleUIViewController(_ controller: PlayerVideoSurfaceController, coordinator: ()) {
        controller.mount(nil)
    }
}

final class PlayerVideoSurfaceController: UIViewController {
    private weak var renderingView: UIView?
    private var mountingConstraints: [NSLayoutConstraint] = []
    private var renderingWidthConstraint: NSLayoutConstraint?
    private var renderingHeightConstraint: NSLayoutConstraint?
    private var videoSize: CGSize?
    private var fillsScreen = false
    private var rotationDisplayLink: CADisplayLink?
    private var rotationRevision = 0
    private typealias LayerGeometry = (layer: CALayer, bounds: CGRect, position: CGPoint)
    private var rotationFrames: [LayerGeometry] = []
    private var rotationStarted: CFTimeInterval = 0
    private var rotationDuration: TimeInterval = 0
    private var rotationTiming = CAMediaTimingFunction(name: .easeInEaseOut)
    private static let boundsAnimation = "vesper.videoRotation.bounds"
    private static let positionAnimation = "vesper.videoRotation.position"

    override func loadView() {
        let host = UIView()
        host.backgroundColor = .black
        host.clipsToBounds = true
        view = host
    }

    func updateLayout(videoSize: CGSize?, fillsScreen: Bool) {
        self.videoSize = videoSize
        self.fillsScreen = fillsScreen
        updateRenderingSize(for: view.bounds.size)
    }

    func mount(_ renderingView: UIView?) {
        loadViewIfNeeded()
        if self.renderingView === renderingView, renderingView == nil || renderingView?.superview === view { return }
        stopRotationSynchronization()
        NSLayoutConstraint.deactivate(mountingConstraints)
        mountingConstraints = []
        renderingWidthConstraint = nil
        renderingHeightConstraint = nil
        if self.renderingView?.superview === view { self.renderingView?.removeFromSuperview() }
        self.renderingView = renderingView
        guard let renderingView else { return }
        renderingView.removeFromSuperview()
        renderingView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(renderingView)
        // Keep the active video content centered in the full-screen host.
        let width = renderingView.widthAnchor.constraint(equalToConstant: view.bounds.width)
        let height = renderingView.heightAnchor.constraint(equalToConstant: view.bounds.height)
        renderingWidthConstraint = width
        renderingHeightConstraint = height
        mountingConstraints = [
            renderingView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            renderingView.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            width,
            height
        ]
        NSLayoutConstraint.activate(mountingConstraints)
        updateRenderingSize(for: view.bounds.size)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard let renderingView, renderingView.superview === view,
              view.window != nil, coordinator.isAnimated, !UIAccessibility.isReduceMotionEnabled else { return }
        let frames = videoGeometryLayers(in: renderingView.layer).map { layer in
            let visible = layer.presentation() ?? layer
            return (layer: layer, bounds: visible.bounds, position: visible.position)
        }
        // Capture presentation geometry before cancelling an in-flight turn.
        stopRotationSynchronization()
        let revision = rotationRevision
        rotationFrames = frames
        // Aether disables implicit actions when laying out its video layers.
        // UIKit animates the hosting view, but those layers otherwise
        // jump straight to the final bounds/position, moving the visible video
        // centre mid-rotation. Supply only the missing geometry animation,
        // using the same transition coordinator and retaining live playback.
        coordinator.animate(alongsideTransition: { [weak self] context in
            guard let self, self.rotationRevision == revision else { return }
            self.rotationStarted = CACurrentMediaTime()
            self.rotationDuration = context.transitionDuration
            self.rotationTiming = self.timingFunction(context.completionCurve)
            let link = CADisplayLink(target: RotationGeometryTick(owner: self), selector: #selector(RotationGeometryTick.tick(_:)))
            self.rotationDisplayLink = link
            link.add(to: .main, forMode: .common)
            self.updateRenderingSize(for: size)
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            self.synchronizeVideoGeometry()
        }, completion: { [weak self] _ in
            guard let self, self.rotationRevision == revision else { return }
            self.stopRotationSynchronization()
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
        })
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateRenderingSize(for: view.bounds.size)
        // SwiftUI may deliver the new viewport bounds after the coordinator's
        // animation block. Synchronize that later layout to the same clock.
        synchronizeVideoGeometry()
    }

    private func updateRenderingSize(for viewportSize: CGSize) {
        guard let renderingWidthConstraint, let renderingHeightConstraint,
              viewportSize.width > 0, viewportSize.height > 0 else { return }
        let rect = VideoViewportLayout.contentRect(
            sourceSize: videoSize,
            viewport: CGRect(origin: .zero, size: viewportSize),
            fillsScreen: fillsScreen
        )
        renderingWidthConstraint.constant = rect.width
        renderingHeightConstraint.constant = rect.height
    }

    private func synchronizeVideoGeometry() {
        guard rotationDuration > 0, CACurrentMediaTime() - rotationStarted < rotationDuration,
              let renderingView, renderingView.superview === view else { return }
        renderingView.layoutIfNeeded()
        // Engine layout can run independently of the host's layout callback.
        // Check each display tick, including intermediate container layers.
        // Animating only the final drawable leaves its parent free to jump.
        for frame in rotationFrames {
            guard contains(frame.layer, in: renderingView.layer) else { continue }
            let boundsKey = Self.boundsAnimation
            let positionKey = Self.positionAnimation
            let previousBounds = (frame.layer.animation(forKey: boundsKey) as? CABasicAnimation)?.toValue as? NSValue
            if frame.bounds != frame.layer.bounds, previousBounds?.cgRectValue != frame.layer.bounds {
                let animation = CABasicAnimation(keyPath: "bounds")
                animation.fromValue = NSValue(cgRect: frame.bounds)
                animation.toValue = NSValue(cgRect: frame.layer.bounds)
                configure(animation, for: frame.layer)
                frame.layer.add(animation, forKey: boundsKey)
            }
            let previousPosition = (frame.layer.animation(forKey: positionKey) as? CABasicAnimation)?.toValue as? NSValue
            if frame.position != frame.layer.position, previousPosition?.cgPointValue != frame.layer.position {
                let animation = CABasicAnimation(keyPath: "position")
                animation.fromValue = NSValue(cgPoint: frame.position)
                animation.toValue = NSValue(cgPoint: frame.layer.position)
                configure(animation, for: frame.layer)
                frame.layer.add(animation, forKey: positionKey)
            }
        }
    }

    private func configure(_ animation: CABasicAnimation, for layer: CALayer) {
        animation.duration = rotationDuration
        animation.beginTime = layer.convertTime(rotationStarted, from: nil)
        animation.timingFunction = rotationTiming
    }

    private func videoGeometryLayers(in root: CALayer) -> [CALayer] {
        func branch(_ layer: CALayer) -> [CALayer] {
            let descendants = (layer.sublayers ?? []).flatMap { branch($0) }
            let isVideo = layer is AVPlayerLayer || layer is AVSampleBufferDisplayLayer
                || layer is CAMetalLayer || layer is CAEAGLLayer
            return isVideo || !descendants.isEmpty ? [layer] + descendants : []
        }
        // The outer rendering view is already animated by UIKit constraints.
        // Include every internal ancestor of a drawable, not just the leaf.
        if root is AVPlayerLayer || root is AVSampleBufferDisplayLayer
            || root is CAMetalLayer || root is CAEAGLLayer {
            return branch(root)
        }
        return (root.sublayers ?? []).flatMap { branch($0) }
    }

    fileprivate func rotationGeometryTick(_ link: CADisplayLink) {
        guard rotationDuration > 0, CACurrentMediaTime() - rotationStarted < rotationDuration else {
            if rotationDisplayLink === link { stopRotationSynchronization() }
            else { link.invalidate() }
            return
        }
        synchronizeVideoGeometry()
    }

    private func stopRotationSynchronization() {
        // Also cancel coordinator callbacks queued for an unmounted surface.
        rotationRevision += 1
        rotationDisplayLink?.invalidate()
        rotationDisplayLink = nil
        rotationDuration = 0
        for frame in rotationFrames {
            frame.layer.removeAnimation(forKey: Self.boundsAnimation)
            frame.layer.removeAnimation(forKey: Self.positionAnimation)
        }
        rotationFrames = []
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopRotationSynchronization()
    }

    /// A display link must not retain the player controller after dismissal.
    @MainActor private final class RotationGeometryTick: NSObject {
        weak var owner: PlayerVideoSurfaceController?
        init(owner: PlayerVideoSurfaceController) { self.owner = owner }
        @objc func tick(_ link: CADisplayLink) {
            guard let owner else { link.invalidate(); return }
            owner.rotationGeometryTick(link)
        }
    }
    private func contains(_ layer: CALayer, in root: CALayer) -> Bool {
        var candidate: CALayer? = layer
        while let current = candidate {
            if current === root { return true }
            candidate = current.superlayer
        }
        return false
    }
    private func timingFunction(_ curve: UIView.AnimationCurve) -> CAMediaTimingFunction {
        switch curve {
        case .easeIn: CAMediaTimingFunction(name: .easeIn)
        case .easeOut: CAMediaTimingFunction(name: .easeOut)
        case .linear: CAMediaTimingFunction(name: .linear)
        default: CAMediaTimingFunction(name: .easeInEaseOut)
        }
    }
}

private struct PlayerBufferMask: Shape {
    let segments: [ClosedRange<CGFloat>]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width.isFinite, rect.height.isFinite, !rect.isEmpty else { return path }
        for segment in segments where segment.lowerBound < segment.upperBound {
            let x = rect.minX + rect.width * segment.lowerBound
            let width = rect.width * (segment.upperBound - segment.lowerBound)
            path.addRect(CGRect(x: x, y: rect.minY, width: width, height: rect.height))
        }
        return path
    }
}
