"""Structural guards, not a substitute for on-device animation testing."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
ROOT = Path(__file__).resolve().parents[2]
class PlayerPresentationTests(unittest.TestCase):
    def test_hold_speed_pins_orientation_without_locking_controls(self):
        player = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        self.assertIn('.onChange(of: playbackLocked || session.temporaryRate != nil)', player)
        self.assertIn('PlayerOrientationPolicy.setPlaybackLocked(locked, scene:', player)
        self.assertIn('PlayerOrientationPolicy.setPlaybackLocked(false, scene:', player)
        self.assertIn('guard !playbackLocked, session.temporaryRate == nil else { return }', player)
        hold = player.split('private func handleHold(', 1)[1].split('private func handleTap(', 1)[0]
        self.assertNotIn('setPlaybackLock(true)', hold)

    def test_emby_input_columns_share_layout(self):
        editor = (ROOT / 'Vesper/Features/Sources/EmbySourceEditor.swift').read_text()
        self.assertIn('.navigationTitle(Text(verbatim: "Emby"))', editor)
        for title in ('名称', '备注', '用户', '密码', '域名', '端口', '路径'):
            self.assertRegex(editor, rf'EmbyInputRow\("{title}"(?:, showsSeparator: true)?\)')
        self.assertIn('width: stacked ? nil : labelWidth', editor)
        self.assertIn('.multilineTextAlignment(.leading)', editor)
        self.assertIn('HStackLayout(alignment: .center, spacing: 12)', editor)
        self.assertIn('.frame(minHeight: stacked ? 56 : 42)', editor)
        identity = editor.split('private var identityFields:', 1)[1].split('private var settingsForm:', 1)[0]
        self.assertIn('EmbyInputRow("名称", showsSeparator: true)', identity)
        self.assertIn('.padding(.vertical, 2)', identity)
        self.assertIn('compactWidth: CGFloat = 40', editor)
        for prompt in ('名称（可选）', '备注（可选）', '用户', '线路名称（可选）', '域名（必填）', '端口（可选）', '路径（可选）'):
            self.assertIn(f'TextField("{prompt}"', editor)
        self.assertIn('SecureField("密码"', editor)
        self.assertIn('Divider()', editor)
        self.assertNotIn('Divider().padding(.leading', editor)

    def test_keyboard_dismiss_is_scoped_to_non_search_forms(self):
        root = ROOT / 'Vesper/Features'
        shared = (root / 'Settings/SettingsComponents.swift').read_text()
        self.assertIn('keyboard.chevron.compact.down', shared)
        self.assertIn('UIResponder.resignFirstResponder', shared)
        modifier = shared.split('private struct KeyboardDismissBarModifier', 1)[1].split('extension View', 1)[0]
        self.assertIn('.safeAreaInset(edge: .bottom, spacing: 8)', modifier)
        self.assertIn('.glassEffect(.regular.interactive(), in: .circle)', modifier)
        self.assertIn('.tint(.primary)', modifier)
        self.assertNotIn('.buttonStyle(.bordered)', modifier)
        self.assertIn('keyboardWillShowNotification', modifier)
        self.assertIn('keyboardWillHideNotification', modifier)
        self.assertNotIn('ToolbarItemGroup(placement: .keyboard)', modifier)
        for path, count in [('Settings/PlaybackSettingsView', 2), ('Settings/DebugSettingsView', 1),
                            ('Settings/SettingsView', 1), ('Settings/EmbySkipDatabasesView', 1),
                            ('Sources/EmbySourceEditor', 2), ('Sources/EmbyIconLibraryViews', 1),
                            ('Player/DanmakuOverlay', 1), ('Player/DanmakuAPISettingsView', 1),
                            ('Player/SubtitleSearch', 0)]:
            self.assertEqual((root / (path + '.swift')).read_text().count('.keyboardDismissToolbar()'), count, path)
        for path in ('Media/LocalFilesView.swift', 'Settings/PlaybackSettingsView.swift'):
            self.assertIn('.alertKeyboardDismissToolbar(isPresented:', (root / path).read_text())

    def test_playback_lock_defaults_and_escape_path(self):
        player = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        interaction = (ROOT / 'Vesper/Features/Player/PlayerInteraction.swift').read_text()
        mapping = interaction.split('static func action(_ kind:', 1)[1].split('static var skipInterval', 1)[0]
        self.assertLess(mapping.index('if let saved'), mapping.index('if kind == .tap { return .playbackLock }'))
        self.assertIn('return kind == .doubleTap ? .close : .none', mapping)
        self.assertIn('lockedOrientation ?? .allButUpsideDown', interaction)
        menu = player.split('playbackOptionButton("屏幕控制"', 1)[1].split('bottomAction(', 1)[0]
        self.assertIn('symbol: "lock.rotation"', menu)
        self.assertIn('requestRotation(!landscape)', menu)
        rotation = player.split('private func requestRotation(', 1)[1].split('private func menuVisibilityChanged', 1)[0]
        self.assertIn('scene.requestGeometryUpdate', rotation)
        self.assertNotIn('menuPresented', rotation)
        self.assertNotIn('pendingRotation', player)
        self.assertIn('setPlaybackLock(true)', menu)
        self.assertIn('if !double && fingers == 1 { unlockVisible.toggle() }', player)
        self.assertIn('glassButton("解除播放锁定"', player)
        self.assertIn('guard !playbackLocked || action == .playbackLock', player)
        self.assertIn('if playbackLocked && gestureAction != .playbackLock', player)
        self.assertIn('if active { regionsVisible = false; setPlaybackLock(false) }', player)

    def test_subtitle_menu_exposes_engine_specific_style_panel(self):
        player = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        settings = (ROOT / 'Vesper/Features/Settings/PlaybackSettingsView.swift').read_text()
        subtitle_menu = player.split('private func subtitleMenu()', 1)[1].split('private func audioMenu()', 1)[0]
        self.assertIn('字幕样式', subtitle_menu)
        self.assertIn('requestPanel(.subtitles)', subtitle_menu)
        style = settings.split('struct PlayerSubtitleSettingsView:', 1)[1].split('struct DanmakuSettingsView:', 1)[0]
        self.assertIn('.navigationTitle("字幕样式")', style)
        self.assertIn('.navigationTitle("字幕设置")', settings.split('struct PlayerSubtitleSettingsView:', 1)[0])
        request = player.split('private func requestPanel(', 1)[1].split('private func requestRotation', 1)[0]
        self.assertIn('panel = selected', request)
        self.assertIn('settings(pinPreview: pinPreview).clipped()', style)
        self.assertNotIn('.safeAreaInset(edge: .top', style)
        self.assertIn('session.setSubtitleSize($0)', settings)

    def test_player_panel_and_file_actions_do_not_wait_for_menu_animation(self):
        player = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        for token in ('pendingPanel', 'pendingImport', 'performMenuNavigation'):
            self.assertNotIn(token, player)
        requests = player.split('private func requestPanel(', 1)[1].split('private func requestRotation', 1)[0]
        self.assertNotIn('menuPresented', requests)
        self.assertNotIn('Task', requests)
        self.assertEqual(requests.count('guard panel == nil, !showingFileImporter'), 2)
        self.assertIn('if selected == .details && !session.canShowMediaDetails', requests)
        self.assertLess(requests.index('activeImport = target'), requests.index('showingFileImporter = true'))
        self.assertIn('requestFileImport(.danmaku(session.danmaku))', player)

    def test_detail_anchor_and_menu_groups(self):
        source = (ROOT / 'Vesper/Features/Media/EmbySeriesDetailView.swift').read_text()
        toolbar = source.split('private var detailToolbar:', 1)[1].split('private func toggleFavorite()', 1)[0]
        self.assertEqual(toolbar.count('.glassEffectID("tracks"'), 1)
        self.assertEqual(toolbar.count('.glassEffectID("primary"'), 1)
        self.assertIn('.glassEffectTransition(.matchedGeometry)', toolbar)
        self.assertIn('if !hasScrolled {', toolbar)
        self.assertIn('HStack(spacing: 0) {', toolbar)
        self.assertIn('.offset(x: -56)', toolbar)
        self.assertNotIn('DetailActionFan', source)
        self.assertIn('@State private var hasScrolled = false', source)
        self.assertIn('Image(systemName: hasScrolled ? "ellipsis"', toolbar)
        self.assertIn('.contentTransition(.symbolEffect(.replace))', toolbar)
        self.assertIn('.animation(reduceMotion ? nil : .snappy(duration: 0.3), value: hasScrolled)', toolbar)
        self.assertIn('Section { favoriteButton }', toolbar)
        self.assertIn('versionMenu(inMenu: true)', toolbar)
        # Toolbar icons must not turn into menu text while collapsing.
        self.assertIn('versionMenu().frame(width: 44', toolbar)
        self.assertNotIn('if hasScrolled { Label', source)
        self.assertIn('.glassEffect(.regular, in: .circle)', toolbar)
    def test_progress_time_format_and_remaining_preference(self):
        player = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        settings = (ROOT / 'Vesper/Features/Settings/PlaybackSettingsView.swift').read_text()
        time_label = player.split('private func timeLabel', 1)[1].split('\n}', 1)[0]
        self.assertIn('String(format: "%d:%02d", value / 60, value % 60)', time_label)
        self.assertNotIn('value / 3600', time_label)
        self.assertIn('Text(timeLabel(PlaybackPreferences.showsRemainingDuration', player)
        self.assertIn('max(0, session.duration - (isScrubbing ? scrubTime : session.currentTime))', player)
        self.assertIn('@AppStorage("player.showsRemainingDuration")', settings)
        self.assertIn('Toggle("显示剩余时长", isOn: $showsRemainingDuration)', settings)
    def test_progress_glass_group_and_scrub_controls(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        bottom = source.split('private func bottomControls', 1)[1].split('private var progressBar', 1)[0]
        self.assertIn('progressRow', bottom)
        self.assertIn('.frame(height: 44)', bottom)
        self.assertIn('.glassEffect(controlGlass, in: Capsule())', bottom)
        self.assertIn('.scaleEffect(scrubSource == .timeline ? 1.06 : 1)', bottom)
        row = bottom.split('private var progressRow:', 1)[1]
        self.assertRegex(row, r'\.contentShape\(Rectangle\(\)\)\s*\.gesture\(PlayerTimelinePress')
        self.assertIn(".frame(height: 44)", row)
        self.assertIn('VStack(alignment: .leading, spacing: 0)', bottom)
        self.assertIn('.frame(height: 44 + 2 * bottomControlSpacing)', row)
        padding = row.index('.padding(.vertical, bottomControlSpacing)')
        self.assertLess(row.index('.glassEffect('), padding)
        self.assertLess(padding, row.index('.contentShape(Rectangle())'))
        self.assertIn('recognizer.allowableMovement = .greatestFiniteMagnitude', source)
        self.assertNotIn('Text(timeLabel(scrubTime))', bottom)
        progress_content = bottom.split('private var progressRowContent:', 1)[1].split('private var progressBar:', 1)[0]
        self.assertNotIn('.animation(.easeInOut(duration: 0.18), value: isScrubbing)', progress_content)
        self.assertIn('recognizer.minimumPressDuration = 0', source)
        layer = source.split('bottomControls(landscape: landscape, availableWidth:', 1)[1].split('}', 1)[0]
        self.assertIn('.opacity(controlsVisible ? 1 : 0)', layer)
        self.assertIn('.opacity(controlsVisible && !isScrubbing ? 1 : 0)', source)
        self.assertIn('.allowsHitTesting(controlsVisible)', layer)
        self.assertIn('.accessibilityHidden(!controlsVisible)', layer)
        self.assertNotIn('scrubShowsControls', layer)
        self.assertNotIn('usesCompactProgress', source)
        self.assertNotIn('progressCapsule', source)
        self.assertIn('beginScrubbing(.surface)', source)
        self.assertNotIn('showsOtherControls', bottom)
        self.assertIn('bottomActions(landscape: landscape, availableWidth: availableWidth)', bottom)
        self.assertIn('.opacity(isScrubbing ? 0 : 1)', bottom)
        self.assertIn('.allowsHitTesting(showsMoreControls && !isScrubbing)', bottom)
        self.assertNotIn('if isScrubbing && !controlsVisible {', source)
        self.assertIn('finishScrubbing(commit: false)', source)
        self.assertIn('phase == .ended', source)

    def test_scrubbing_hides_other_player_controls_without_hiding_timeline(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        self.assertIn('controlsVisible && !isScrubbing && session.errorMessage', source)
        peripheral = source.split('private func peripheralControls(', 1)[1].split('private var audioIsMuted', 1)[0]
        self.assertIn('.opacity(isScrubbing ? 0 : 1)', peripheral)
        self.assertIn('.allowsHitTesting(!isScrubbing)', peripheral)

    def test_more_controls_share_button_size_and_slide_with_the_timeline(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        settings = (ROOT / 'Vesper/Features/Settings/PlaybackSettingsView.swift').read_text()
        actions = source.split('private func bottomActions(', 1)[1].split('private func playbackOptionButton(', 1)[0]
        left_group = actions.split('.glassEffect', 1)[0]
        self.assertIn('bottomAction("详细信息"', left_group)
        self.assertIn('bottomAction("显示调试信息"', left_group)
        self.assertNotIn('视频简介', actions)
        self.assertIn('bottomButtonSize: CGFloat = 44', source)
        self.assertIn('Toggle("常显更多控制按钮"', settings)
        self.assertIn('private var alwaysShowsMoreControls = false', settings)
        self.assertIn('private var alwaysShowsMoreControls = false', source)
        self.assertIn('alwaysShowsMoreControls || moreControlsExpanded', source)
        self.assertIn('.offset(y: showsMoreControls ? 0 : bottomButtonSize + bottomControlSpacing)', source)
        self.assertIn('.allowsHitTesting(showsMoreControls && !isScrubbing)', source)
        self.assertIn('controlsVisible && !alwaysShowsMoreControls', source)
        self.assertIn('setMoreControlsExpanded(kind == .up)', source)
        self.assertIn('if !visible { moreControlsExpanded = false }', source)
        swipe_animation = source.split('private func setMoreControlsExpanded(', 1)[1].split('private func setControlsVisible(', 1)[0]
        self.assertIn('withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24))', swipe_animation)

    def test_playback_options_morph_into_the_menu_whenever_more_controls_are_visible(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        self.assertIn('playbackOptions(expanded: landscape && !showsMoreControls)', source)
        options = source.split('private func playbackOptions(', 1)[1].split('private func danmakuMenu(', 1)[0]
        self.assertIn('UIMenu(title: VesperLocalization.string(session.playbackMode.title)', options)
        self.assertIn('GlassEffectContainer', options)
        self.assertIn('.glassEffectID("player-options-origin", in: playbackOptionsGlass)', options)
        self.assertIn('.glassEffectID(expanded ? "player-options-menu" : "player-options-origin", in: playbackOptionsGlass)', options)
        self.assertEqual(options.count('.glassEffectTransition(.matchedGeometry)'), 2)
        self.assertIn('if expanded { return UIMenu(children: [danmakuMenu(), introOutroMenu(), playbackModeMenu(), sleepTimerMenu()]) }', options)
        self.assertIn('return UIMenu(children: [speedMenu(), audioMenu(), subtitleMenu(), danmakuMenu(), introOutroMenu(), playbackModeMenu(), sleepTimerMenu()])', options)

    def test_sleep_timer_menu_only_presents_custom_duration(self):
        screen = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        menu = screen.split('private func sleepTimerMenu()', 1)[1].split('private func danmakuMenu()', 1)[0]
        self.assertIn('let presets = [15, 30, 45, 60]', menu)
        self.assertIn('timer.remainingSeconds', menu)
        self.assertIn('selected: selectedMinutes == minutes', menu)
        self.assertIn('session.stopAtEndOfVideo()', menu)
        self.assertIn('session.cancelSleepTimer()', menu)
        self.assertIn('session.startSleepTimer(minutes: minutes)', menu)
        self.assertEqual(menu.count('requestPanel('), 1)
        self.assertIn('requestPanel(.customSleepTimer)', menu)
        self.assertIn('selected == .customSleepTimer ? [.height(300)]', screen)
        self.assertIn('session.startSleepTimer(minutes: customMinutes)', screen)

    def test_sleep_timer_is_session_owned_and_cancelled_on_stop(self):
        source = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        timer = source.split('func startSleepTimer(', 1)[1].split('func togglePlayback()', 1)[0]
        self.assertLess(timer.index('cancelSleepTimer()'), timer.index('sleepTimerTask = Task'))
        self.assertIn('sleepTimerTask?.cancel()', timer)
        self.assertIn('guard !Task.isCancelled', timer)
        self.assertIn('ContinuousClock.now >= deadline', timer)
        stop = source.split('private func stop(savePlaybackRecord:', 1)[1].split('private func tearDownPlayer', 1)[0]
        self.assertIn('cancelSleepTimer()', stop)
        active = source.split('func handleScenePhase(', 1)[1].split('case .active:', 1)[1].split('@unknown default', 1)[0]
        self.assertLess(active.index('stopIfSleepTimerExpired()'), active.index('restoreReleasedAetherSession('))

    def test_end_of_video_timer_prevents_credits_skip_preload_and_autoplay(self):
        source = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        self.assertIn('if sleepTimer == .endOfVideo, currentItem?.id != item.id { cancelSleepTimer() }', source)
        self.assertIn('EmbySkipSettings.outroEnabled, !skippedCredits, sleepTimer != .endOfVideo', source)
        preload = source.split('private func prepareNextEpisodeIfNeeded()', 1)[1].split('nextPreparation = Task', 1)[0]
        self.assertIn('guard sleepTimer != .endOfVideo else { return }', preload)
        advance = source.split('private func advanceAfterPlaybackEnd()', 1)[1].split('private func endEpisodeHandoff', 1)[0]
        self.assertLess(advance.index('if sleepTimer == .endOfVideo'), advance.index('stop()'))
        self.assertLess(advance.index('stop()'), advance.index('playNext('))

    def test_playback_gesture_hud_uses_the_requested_action_symbol(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        action = source.split('private func performGestureAction(', 1)[1]
        hud = action.split('case .playback, .play, .pause:', 1)[1].split('case .mute:', 1)[0]
        self.assertIn('action == .pause || (action == .playback && session.isPlaying)', hud)
        self.assertIn('pauses ? "暂停" : "播放"', hud)
        self.assertIn('pauses ? "pause.fill" : "play.fill"', hud)

    def test_player_edge_spacing_is_four_independent_values(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        settings = (ROOT / 'Vesper/Features/Settings/DebugSettingsView.swift').read_text()
        peripheral = source.split('private func peripheralControls(', 1)[1].split('private var audioIsMuted', 1)[0]
        diagnostics = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackCore.swift').read_text()
        keys = [
            ('controlTopPortraitSpacingKey', '竖屏顶部间距', 'topPortraitSpacing'),
            ('controlTopLandscapeSpacingKey', '横屏顶部间距', 'topLandscapeSpacing'),
            ('controlBottomPortraitSpacingKey', '竖屏底部间距', 'bottomPortraitSpacing'),
            ('controlBottomLandscapeSpacingKey', '横屏底部间距', 'bottomLandscapeSpacing'),
        ]
        for key, label, property_name in keys:
            self.assertIn(key, diagnostics)
            self.assertIn(f'@AppStorage(PlaybackDiagnostics.{key}) private var {property_name}', settings)
            self.assertIn(f'@AppStorage(PlaybackDiagnostics.{key}) private var {property_name}', source)
            self.assertIn(f'controlEdgeSpacingStepper("{label}"', settings)
        self.assertIn('defaultControlTopPortraitSpacing = 0', diagnostics)
        self.assertIn('defaultControlTopLandscapeSpacing = 24', diagnostics)
        self.assertIn('defaultControlBottomPortraitSpacing = 35', diagnostics)
        self.assertIn('defaultControlBottomLandscapeSpacing = 24', diagnostics)
        self.assertIn('topLandscapeSpacing : topPortraitSpacing', source)
        self.assertIn('bottomLandscapeSpacing : bottomPortraitSpacing', source)
        self.assertIn('.padding(.top, topInset)', peripheral)
        self.assertIn('.padding(.bottom, bottomInset)', peripheral)
        self.assertIn('bottomControls(landscape: landscape, availableWidth: availableWidth,', peripheral)
        self.assertNotIn('controlEdgeSpacingKey', diagnostics)

    def test_debug_interface_layout_is_split_into_scoped_groups(self):
        source = (ROOT / 'Vesper/Features/Settings/DebugSettingsView.swift').read_text()
        self.assertIn('DebugSettingsSection(title: "播放器控制区")', source)
        self.assertIn('DebugSettingsSection(title: "媒体卡片布局")', source)
        self.assertIn('DebugSettingsSection(title: "媒体列表布局")', source)
        self.assertIn('DebugSettingsSection(title: "来源列表布局")', source)
        self.assertIn('layout.reset(Self.mediaCardMetrics)', source)
        self.assertIn('layout.reset(Self.browserListMetrics)', source)
        self.assertIn('layout.reset(Self.sourceListMetrics)', source)
        self.assertIn('layout.reset(Self.headerMetrics)', source)
        self.assertIn('layout.reset(Self.carouselBlurMetrics)', source)
        self.assertNotIn('interfaceMetrics', source)

    def test_player_backdrop_and_glass_are_configurable(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        settings = (ROOT / 'Vesper/Features/Settings/DebugSettingsView.swift').read_text()
        diagnostics = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackCore.swift').read_text()
        self.assertIn('defaultControlScrimOpacity = 25', diagnostics)
        self.assertIn('controlScrimOpacityRange = 0...100', diagnostics)
        for text in (source, settings):
            self.assertIn('@AppStorage(PlaybackDiagnostics.controlScrimOpacityKey)', text)
            self.assertIn('@AppStorage(PlaybackDiagnostics.controlGlassClearKey) private var controlGlassClear = false', text)
        self.assertIn('Color.black.opacity(controlScrimOpacity)', source)
        self.assertNotIn('LinearGradient', source)
        self.assertIn('controlGlassClear ? .clear : .regular', source)
        self.assertIn('.glassEffect(controlGlass.interactive(), in: Circle())', source)
        self.assertNotIn('.glassEffect(.regular', source)

    def test_scrub_preview_does_not_seek_or_change_control_visibility(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        scrubbing = source.split('private func beginScrubbing(', 1)[1].split('private func handleTap(', 1)[0]
        preview, finish = scrubbing.split('private func finishScrubbing(', 1)
        self.assertIn('await session.scrubPreview(at: target)', preview)
        self.assertIn('if scrubTime == target, let image { scrubImage = image }', preview)
        self.assertNotIn('session.seek', preview)
        self.assertEqual(finish.count('session.seekManually('), 1)
        self.assertIn('session.resumeAfterCancelledScrub()', finish)
        self.assertNotIn('revealControls()', scrubbing)
        self.assertNotIn('setControlsVisible(', scrubbing)
        self.assertIn('Task.sleep(for: .milliseconds(250))', source)

    def test_scrub_preview_covers_video_and_waits_for_the_new_picture(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        layers = source.split('private func videoLayers(', 1)[1].split('private func beginScrubbing(', 1)[0]
        handoff = source.split('private func waitForScrubHandoff()', 1)[1].split('private func handleTap(', 1)[0]
        self.assertLess(layers.index('PlayerVideoSurface('), layers.index('Image(uiImage: scrubImage)'))
        self.assertIn('VideoViewportLayout.contentRect(', layers)
        self.assertIn('aspectRatio(mode.stretches && rect.height > 0 ? rect.width / rect.height : nil', layers)
        self.assertIn('contentMode: mode == .fill ? .fill : .fit', layers)
        self.assertIn('sourceSize: size ?? scrubImage.size', layers)
        self.assertNotIn('scrubPreviewImage', source)
        self.assertIn('shouldSeek && scrubImage != nil', handoff)
        self.assertIn('if !session.isSeeking {', handoff)
        self.assertIn('!session.isLoading && marker != initial', handoff)
        self.assertIn('clock.now < deadline', handoff)
        self.assertIn('if !keepPreview { clearScrubPreview() }', handoff)



    def test_timeline_drag_is_relative_to_starting_playback_position(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        gesture = source.split('.gesture(PlayerTimelinePress', 1)[1].split('.accessibilityAdjustableAction', 1)[0]
        self.assertIn('recognizer.location(in: recognizer.view?.window).x', source)
        self.assertIn('timelineDragOrigin = (x, max(geometry.size.width, 1))', gesture)
        self.assertIn('let distance = x - origin.x', gesture)
        self.assertIn('updateScrubbing(scrubStart + Double(distance / origin.width) * session.duration)', gesture)
        self.assertIn('finishScrubbing(commit: scrubTime != scrubStart)', gesture)
        self.assertNotIn('updateScrubbing(Double(x /', gesture)
        preview = source.split('private func updateScrubPreview()', 1)[1].split('private func waitForScrubHandoff()', 1)[0]
        self.assertIn('target != scrubStart', preview)
        self.assertIn('Task.sleep(for: .milliseconds(120))', preview)
        self.assertIn('var deferredInitialPreview = false', preview)
        self.assertLess(preview.index('Task.sleep(for: .milliseconds(120))'), preview.index('session.scrubPreview(at: target)'))
        self.assertIn('session.pauseForScrubbing()', source)

    def test_surface_seek_uses_a_two_and_a_half_minute_full_width_sweep(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        pan = source.split('private func handlePan(', 1)[1]
        seek = pan.split('let amount = Double(delta)', 1)[1].split('default: break', 1)[0]
        self.assertIn('let seekSpan: Double = 150', seek)
        self.assertIn('scrubStart + amount * seekSpan', seek)
        self.assertIn('updateScrubbing(_ target: Double)', source)

    def test_precise_seek_preference_applies_to_manual_jumps(self):
        settings = (ROOT / 'Vesper/Features/Settings/PlaybackSettingsView.swift').read_text()
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        aether = (ROOT / 'Vesper/Infrastructure/Playback/AetherDriver.swift').read_text()
        self.assertIn('private var preciseSeeking = false', settings)
        self.assertIn('Toggle("精准定位", isOn: $preciseSeeking)', settings)
        self.assertIn('fast: !PlaybackPreferences.preciseSeeking', session)
        self.assertIn('resume: Bool? = nil, fast: Bool = false', session)
        self.assertIn('exact: !fast', aether)

    def test_scrub_previews_request_the_source_video_width(self):
        aether = (ROOT / 'Vesper/Infrastructure/Playback/AetherDriver.swift').read_text()
        aether_preview = aether.split('public func scrubPreview(', 1)[1].split('public func shutdown(', 1)[0]
        self.assertIn('Int(engine.sourceVideoWidth)', aether_preview)
        self.assertIn('thumbnail(at: seconds, maxWidth: previewWidth)', aether_preview)
        self.assertIn('refined: false, maxWidth: previewWidth', aether_preview)
        self.assertIn('sourceWidth > 0 ? sourceWidth : 1920', aether_preview)

    def test_sources_are_tunable_transparent_rows(self):
        source = (ROOT / 'Vesper/Features/Sources/SourcesView.swift').read_text()
        media = (ROOT / 'Vesper/Features/Media/MediaView.swift').read_text()
        settings = (ROOT / 'Vesper/Features/Media/MediaView.swift').read_text()
        row = source.split('private struct SourceListRow', 1)[1]
        self.assertIn('.frame(height: rowHeight, alignment: .center)', row)
        self.assertIn('private var iconSide:', row)
        self.assertIn('rowHeight - iconTop - iconBottom', row)
        self.assertIn('VesperTheme.accent(accent)', row)
        self.assertNotIn('.background(Color(uiColor: .secondarySystemBackground)', row)
        for metric in ['sourceListRowHeight', 'sourceListIconTop', 'sourceListIconLeading',
                       'sourceListIconBottom', 'sourceListIconTrailing']:
            self.assertIn(metric, media)
            self.assertIn('.' + metric, settings)
        self.assertIn('sourceSummary(for: source)', row)
        self.assertIn('movieCount', row)
        self.assertIn('seriesCount', row)
        self.assertIn('lastPlayed', row)
    def test_rotation_sync_lifecycle(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        controller = source.split('final class PlayerVideoSurfaceController', 1)[1]
        self.assertIn('CADisplayLink(target: RotationGeometryTick', controller)
        self.assertIn('link.add(to: .main, forMode: .common)', controller)
        self.assertIn('weak var owner: PlayerVideoSurfaceController?', controller)
        self.assertIn('override func viewDidDisappear', controller)
        self.assertIn('return isVideo || !descendants.isEmpty ? [layer] + descendants : []', controller)
        self.assertLess(controller.index('let visible = layer.presentation()'), controller.index('// Capture presentation geometry'))
        self.assertIn('guard let self, self.rotationRevision == revision', controller)

    def test_video_render_area_tracks_centered_content_bounds(self):
        contracts = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackDriverModels.swift').read_text()
        player = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        layout = contracts.split('public enum VideoViewportLayout', 1)[1].split('public struct EngineConfiguration', 1)[0]
        controller = player.split('final class PlayerVideoSurfaceController', 1)[1]

        self.assertIn('min(viewport.width / sourceSize.width, viewport.height / sourceSize.height)', layout)
        self.assertIn('viewport.midX - size.width / 2', layout)
        self.assertIn('guard !fillsScreen', layout)
        self.assertIn('let size = mode.fixedSize ?? session.videoSize', player)
        self.assertIn('PlayerVideoSurface(videoView: view, videoSize: size', player)
        self.assertEqual(player.count('fillsScreen: mode.usesFullViewport'), 2)
        self.assertIn('renderingView.centerXAnchor.constraint(equalTo: view.centerXAnchor)', controller)
        self.assertIn('renderingView.centerYAnchor.constraint(equalTo: view.centerYAnchor)', controller)
        self.assertIn('VideoViewportLayout.contentRect(', controller)
        self.assertIn('info.hasVideo, info.width > 0, info.height > 0', session)

    def test_aspect_mode_menu_driver_and_pip(self):
        player = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        driver = (ROOT / 'Vesper/Infrastructure/Playback/AetherDriver.swift').read_text()
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        self.assertIn('group([.automatic, .fill, .stretch])', player)
        self.assertIn('group([.widescreen, .standard, .cinema, .square])', player)
        self.assertIn('state: session.aspectMode == mode ? .on : .off', player)
        self.assertIn('if mode.stretches { engine?.videoGravity = .resize }', driver)
        self.assertIn('mode == .fill ? .resizeAspectFill : .resizeAspect', driver)
        self.assertIn('pipActive ? .automatic : configuration.aspectMode', driver)
        self.assertIn('isPictureInPictureActive ? .automatic : aspectMode', session)
        self.assertNotIn('setFillPictureArea', driver)
        self.assertNotIn('PictureAreaScanner', driver)

    @unittest.skipUnless(shutil.which('swiftc'), 'Swift compiler required')
    def test_aspect_mode_geometry(self):
        contracts = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackDriverModels.swift').read_text()
        code = 'import Foundation\n#if canImport(CoreGraphics)\nimport CoreGraphics\n#endif\n' + contracts[contracts.index('enum VideoAspectMode:'):contracts.index('struct VesperSubtitleStyle:')]
        code += """
let original = CGSize(width: 1920, height: 1080)
for viewport in [CGRect(x: 0, y: 0, width: 390, height: 844), CGRect(x: 0, y: 0, width: 844, height: 390)] {
    for mode in VideoAspectMode.allCases {
        let rect = VideoViewportLayout.contentRect(sourceSize: mode.fixedSize ?? original, viewport: viewport, fillsScreen: mode.usesFullViewport)
        precondition(abs(rect.midX - viewport.midX) < 0.001 && abs(rect.midY - viewport.midY) < 0.001)
        precondition(rect.width <= viewport.width + 0.001 && rect.height <= viewport.height + 0.001)
        if mode == .stretch || mode == .fill { precondition(rect == viewport) }
        else {
            let ratio: CGFloat = switch mode {
            case .standard: 4.0 / 3
            case .cinema: 21.0 / 9
            case .square: 1
            default: 16.0 / 9
            }
            precondition(abs(rect.width / rect.height - ratio) < 0.001)
        }
    }
}
"""
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'main.swift'
            path.write_text(code)
            executable = Path(directory) / 'test'
            subprocess.run(['swiftc', str(path), '-o', str(executable)], check=True)
            subprocess.run([str(executable)], check=True)

    def test_hidden_pip_surface_keeps_full_host_layout(self):
        navigation = (ROOT / "Vesper/Features/Navigation/AppNavigationView.swift").read_text()
        self.assertIn("PlayerVideoSurface(videoView: view, videoSize: nil, fillsScreen: false)", navigation)

    def test_pip_minimizes_only_with_mini_player_and_foreground_return(self):
        session = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        did_start = session.split("func pictureInPictureControllerDidStartPictureInPicture", 1)[1].split(
            "func pictureInPictureControllerDidStopPictureInPicture", 1
        )[0]
        active = session.split("func handleScenePhase(", 1)[1].split("@unknown default", 1)[0]
        self.assertIn('UserDefaults.standard.object(forKey: "miniPlayer.enabled")', session)
        self.assertIn("if miniPlayerEnabled, !appIsInBackground, !appIsInactive", did_start)
        self.assertIn("if isPictureInPictureActive {\n                if miniPlayerEnabled { isPresented = false }", active)

        self.assertIn("else { restoreInlinePlaybackAfterBackground() }", active)
        self.assertIn("returnFromBackgroundPiP = true", active.split("case .background:", 1)[1])
        self.assertIn("if restoreInlinePlaybackAfterBackground() { return }", did_start)
        restore = session.split("private func restoreInlinePlaybackAfterBackground()", 1)[1].split(
            "private func finishPictureInPicture()", 1
        )[0]
        self.assertIn("guard returnFromBackgroundPiP, !appIsInBackground, !appIsInactive", restore)
        self.assertIn("!awaitingSourceAuthentication, !miniPlayerEnabled, isPictureInPictureActive", restore)
        self.assertIn("core.stopPiP()", restore)

    def test_long_press_speed_is_an_override_not_a_saved_playback_rate(self):
        screen = (ROOT / "Vesper/Features/Player/PlayerScreen.swift").read_text()
        driver = (ROOT / "Vesper/Infrastructure/Playback/AetherDriver.swift").read_text()
        session = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        settings = (ROOT / "Vesper/Features/Settings/PlayerGestureSettingsView.swift").read_text()
        hold = screen.split("private func handleHold(", 1)[1].split("private func handleTap(", 1)[0]
        self.assertNotIn("holdEnabled", hold)
        self.assertNotIn("fingers == 1", hold)
        self.assertIn("case .holdSpeed:", hold)
        self.assertIn("guard action == .holdSpeed", hold)
        self.assertIn("case .ended, .cancelled, .failed:", hold)
        self.assertIn("session.endHold()", hold)
        self.assertNotIn("session.setPlaybackRate(", hold)
        self.assertLess(settings.index('settingsEntry("组合手势设置"'), settings.index('GesturePicker("长按默认倍速"'))
        self.assertNotIn('Toggle("长按倍速"', settings)
        self.assertIn("min(driver.maximumPlaybackRate, max(0.5, rate))", session)
        self.assertIn("appIsInBackground = true\n            endHold()", session)
        self.assertIn("engine?.setRate(temporaryRate ?? configuration.rate)", driver)
        self.assertIn("engine?.setRate(rate ?? configuration.rate)", driver)

    def test_hold_effects_preserve_user_state(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        hold = session.split('func beginHold(', 1)[1].split('func togglePlayback()', 1)[0]
        self.assertIn('guard isPlaying else { return }', hold)
        self.assertIn('guard let effect = holdEffect else { return }', hold)
        self.assertIn('!appIsInBackground || PlaybackPreferences.backgroundEnabled', hold)
        self.assertIn('value.muted = isMuted || holdEffect == .mute', session)
        self.assertNotIn('isMuted =', hold)
        for name in ['pause()', 'pauseForScrubbing()', 'tearDownPlayer(']:
            self.assertIn('holdEffect = nil', session.split('func ' + name, 1)[1].split('\n    }', 1)[0])

    def test_per_gesture_sheet_and_hold_anchor(self):
        settings = (ROOT / 'Vesper/Features/Settings/PlayerGestureSettingsView.swift').read_text()
        surface = (ROOT / 'Vesper/Features/Player/PlayerInteraction.swift').read_text()
        self.assertIn('.sheet(item: $selected, onDismiss: { revision += 1 })', settings)
        editor = settings.split('private struct GestureEditor:', 1)[1].split('private enum GestureSettingsSheet', 1)[0]
        self.assertNotIn('.confirmationAction', editor)
        self.assertEqual(editor.count('GesturePicker('), 4)
        picker = settings.split('private struct GesturePicker<', 1)[1].split('private struct GestureEditor:', 1)[0]
        self.assertIn('let color = VesperTheme.accent(accent)', picker)
        self.assertIn('let current = option(selection)', picker)
        self.assertIn('.foregroundStyle(color)', picker)
        self.assertIn('.accessibilityValue(current)', picker)
        self.assertNotIn('Picker(', picker)
        self.assertIn('Menu {', picker)
        self.assertIn('Toggle(isOn: Binding(', picker)
        self.assertIn('get: { selection == value }', picker)
        self.assertIn('if isOn { selection = value }', picker)
        self.assertNotIn('Image(systemName: "checkmark")', picker)
        self.assertIn('.toggleStyle(.automatic)', picker)
        self.assertIn('.tint(.primary)', picker)
        self.assertIn('Section { choices(values) }', picker)
        self.assertIn('GestureSummary(entry: entry)', settings)
        for profile in ['shared', 'landscape', 'portrait']:
            self.assertIn('actions(config.' + profile + ')', settings)
        self.assertIn('.frame(height: 150)', settings)
        self.assertIn('Toggle("横竖屏使用相同设置"', settings)
        for profile in ['shared', 'portrait', 'landscape']:
            self.assertIn('layout: $configuration.' + profile, settings)
        self.assertIn('if count > 1 {\n                GesturePicker("划分方向"', settings)
        self.assertIn('PlayerGestureAction.choiceGroups(for: entry.kind)', settings)
        self.assertIn('selection: $holdRate, groups: [PlayerGesturePreferences.holdRates]', settings)
        self.assertIn('entry.configuration.unified ? .medium : .large', editor)
        self.assertIn('withAnimation { detent = unified ? .medium : .large }', editor)
        summary = settings.split('private struct GestureSummary:', 1)[1].split('private func actions(', 1)[0]
        self.assertNotIn('ViewThatFits', summary)
        self.assertEqual(summary.count('actions(config.shared)'), 1)
        self.assertLess(summary.index('Text(entry.pair?.title'), summary.index('if config.unified'))
        self.assertIn('layout.vertical ? "上：" : "左："', settings)
        self.assertIn('layout.vertical ? "下：" : "右："', settings)
        hold = surface.split('@objc private func hold(', 1)[1].split('@objc private func pan(', 1)[0]
        self.assertIn('if sender.state == .began, sender.numberOfTouches == fingers', hold)
        self.assertEqual(hold.count('PlayerGesturePreferences.resolve('), 1)
        self.assertIn('held?(heldAction, fingers, point.y, phase)', hold)

    def test_region_guide_groups_and_uses_full_gesture_axis(self):
        screen = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        interaction = (ROOT / 'Vesper/Features/Player/PlayerInteraction.swift').read_text()
        guide = screen.split('private struct PlayerRegionGuide:', 1)[1].split('private struct PlayerEpisodePreviewCard:', 1)[0]
        self.assertNotIn('regionRevision', screen)
        self.assertNotIn('Task.sleep', guide)
        self.assertNotIn('Button(action: close)', guide)
        self.assertNotIn('hand.point.up.fill', guide)
        self.assertIn('.onTapGesture { close() }', guide)
        self.assertIn('.accessibilityAction(.escape)', guide)
        self.assertIn('TabView(selection: $selection)', guide)
        self.assertIn('.tabViewStyle(.page(indexDisplayMode: .never))', guide)
        self.assertIn('Picker("区域划分", selection: $selection)', guide)
        self.assertIn('if pages.count == 1, let page = pages.first', guide)
        self.assertIn('Text(fingers == 1 ? "单指" : "双指")', guide)
        self.assertIn('singleRegion(', guide)
        self.assertIn('size.width > size.height, initial: true', guide)
        self.assertIn('width * edge', guide)
        self.assertIn('height * edge', guide)
        self.assertNotIn('guard layout.count > 1', interaction)
        self.assertIn('if let pair, kind != pair.positive { continue }', interaction)
        self.assertIn('guard action != .none else { continue }', interaction)

    @unittest.skipUnless(shutil.which('swiftc'), 'Swift compiler required')
    def test_gesture_profiles_and_region_resolution(self):
        source = (ROOT / 'Vesper/Features/Player/PlayerInteraction.swift').read_text()
        code = 'import Foundation\n#if canImport(CoreGraphics)\nimport CoreGraphics\n#endif\ntypealias LocalizedStringKey = String\n'
        code += source[source.index('enum PlayerGestureRegion:'):source.index('/// Only the unobstructed')]
        code += '''
let prefs = UserDefaults.standard
let P = PlayerGesturePreferences.self
P.reset()
let retired = try JSONDecoder().decode([PlayerGestureAction].self, from: Data(#"["fillScreen","fitScreen","pause"]"#.utf8))
precondition(retired == [.none, .fitScreen, .pause])
precondition(PlayerGesturePairAction.fill.action(positive: true) == .fill)
precondition(PlayerGesturePairAction.fill.action(positive: false) == .fitScreen)
let wide = CGSize(width: 900, height: 300)
let tall = CGSize(width: 300, height: 900)
let initial = GestureRegionGuide(size: wide).bands
precondition(initial.map { $0.shape.count } == [1, 2, 3])
precondition(GestureRegionGuide(size: wide).pages == [.horizontal, .single])
precondition(initial[0].edges == [0, 1])
let single = initial[0].rows[0]
precondition(single.filter { $0.fingers == 1 }.map { $0.action } == ["显隐控制层", "长按倍速", "调整播放进度"])
precondition(single.filter { $0.fingers == 2 }.map { $0.action } == ["播放锁定", "退出播放", "调整播放速度", "调整填充方式"])
precondition(initial[1].rows.map { $0.count } == [1, 1])
var config = P.configuration(.longPress, 1)
precondition(config.unified && config.shared.actions[.center] == .holdSpeed)
precondition(P.configuration(.longPress, 2).shared.actions[.center] == PlayerGestureAction.none)
for kind in PlayerGestureKind.allCases {
    let choices = PlayerGestureAction.choiceGroups(for: kind).flatMap { $0 }
    precondition(Set(choices).count == choices.count)
    precondition(choices.count == PlayerGestureAction.allCases.count - (kind == .longPress ? 0 : 3))
    for action in [PlayerGestureAction.holdSpeed, .holdMute, .holdPause] {
        precondition(choices.contains(action) == (kind == .longPress))
    }
}
prefs.set(false, forKey: "player.gesture.holdEnabled")
prefs.set("playbackLock", forKey: "player.gesture.1.center.longPress")
precondition(P.configuration(.longPress, 1).shared.actions[.center] == .playbackLock)
config.shared.count = 3
config.shared.actions[.center] = .holdPause
config.setUnified(false)
precondition(config.landscape == config.shared && config.portrait == config.shared)
config.portrait.count = 2
config.portrait.vertical = true
config.portrait.actions[.left] = .holdMute
config.setUnified(true)
precondition(config.layout(for: tall).count == 3)
config.setUnified(false)
P.save(config, kind: .longPress, fingers: 1)
precondition(P.configuration(.longPress, 1) == config)
prefs.set(0.7, forKey: "player.gesture.vertical.split2")
let horizontalGuide = GestureRegionGuide(size: wide).bands.filter { $0.page == .horizontal }
precondition(horizontalGuide.count == 2 && horizontalGuide[1].rows.map { $0.count } == [2, 2, 2])
let verticalGuide = GestureRegionGuide(size: tall).bands.filter { $0.shape.vertical }
precondition(verticalGuide.count == 1 && verticalGuide[0].edges == [0, 0.7, 1])
precondition(P.resolve(at: CGPoint(x: 290, y: 600), size: tall, kind: .longPress, fingers: 1) == .holdMute)
precondition(P.resolve(at: CGPoint(x: 0, y: 700), size: tall, kind: .longPress, fingers: 1) == .holdSpeed)
precondition(P.resolve(at: CGPoint(x: 450, y: 0), size: wide, kind: .longPress, fingers: 1) == .holdPause)
precondition(P.resolve(at: CGPoint(x: 180, y: 0), size: tall, kind: .down, fingers: 1) == .volumeDown)
var pair = P.configuration(.up, 1)
pair.shared.pairs[.left] = .episodes
P.save(pair, kind: .up, fingers: 1)
precondition(P.resolve(at: .zero, size: tall, kind: .down, fingers: 1) == .previousEpisode)
precondition(P.resolve(at: .zero, size: tall, kind: .up, fingers: 1) == .nextEpisode)
precondition(GestureRegionGuide(size: tall).pages == [.horizontal, .vertical, .single])
P.reset()
// Split all pairs and assign every available gesture, including two-finger pinches.
for fingers in 1...2 {
    for pair in PlayerGesturePair.allCases {
        prefs.set(false, forKey: "player.gesture.paired.\\(fingers).\\(pair.rawValue)")
    }
    for kind in PlayerGestureKind.allCases where !kind.needsTwoFingers || fingers == 2 {
        let layout = GestureLayout(count: 1, actions: [.center: .play])
        P.save(GestureConfiguration(layout), kind: kind, fingers: fingers)
    }
}
let allSingle = GestureRegionGuide(size: tall)
precondition(allSingle.pages == [.single])
let allRows = allSingle.bands[0].rows[0]
precondition(allRows.filter { $0.fingers == 1 }.count == 7)
precondition(allRows.filter { $0.fingers == 2 }.count == 9)
let split = GestureLayout(count: 3, vertical: true, actions: [.left: .holdMute, .right: .holdPause])
P.save(GestureConfiguration(split), kind: .longPress, fingers: 2)
let custom = GestureRegionGuide(size: tall)
precondition(custom.pages == [.vertical, .single])
precondition(custom.bands[1].rows.map { $0.count } == [1, 0, 1])
precondition(custom.bands[1].rows[0][0].fingers == 2)
precondition(custom.bands[1].rows[2][0].action == "长按暂停")
P.reset()
'''
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'main.swift'
            path.write_text(code)
            binary = Path(directory) / 'vesper-gesture-checks'
            subprocess.run(['swiftc', str(path), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)

    def test_episode_gestures_follow_the_selected_queue_order(self):
        interaction = (ROOT / "Vesper/Features/Player/PlayerInteraction.swift").read_text()
        session = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        self.assertIn("case .episodes: positive ? .nextEpisode : .previousEpisode", interaction)
        previous = session.split("private var previousQueueItem", 1)[1].split("var hasPrevious", 1)[0]
        self.assertIn("!awaitingSourceAuthentication, !hasDeferredProtectedPlayerRestoration", previous)
        self.assertIn("adjacentItem(forward: false)", previous)
        self.assertIn("playbackMode.adjacentIndex(to: index, count: queue.count, forward: forward)", previous)
        self.assertIn("return queue[target]", previous)

    def test_now_playing_preserves_seek_intent_until_playback_resumes(self):
        session = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        publication = session.split("private func updateNowPlaying(force:", 1)[1].split("var info:", 1)[0]
        self.assertIn("playingForSystem = seekResumeIntent ?? (awaitingSeekPlayback ||", publication)
        self.assertIn("playingForSystem ? effectiveRate : 0", publication)
        self.assertIn("seekResumeDeadline = next.resume && self.core.requestedAutoplay", session)
        self.assertIn("seekResumeIntent = isPlaying || awaitingSeekPlayback", session)

    def test_landscape_player_resets_orientation_after_cover_dismissal_only_once(self):
        navigation = (ROOT / "Vesper/Features/Navigation/AppNavigationView.swift").read_text()
        interaction = (ROOT / "Vesper/Features/Player/PlayerInteraction.swift").read_text()
        presentation = navigation.split(".onChange(of: playback.isPresented)", 1)[1].split(
            ".onChange(of: library.isPrivacyModeEnabled)", 1
        )[0]
        cover = navigation.split(".fullScreenCover(isPresented: $playback.isPresented", 1)[1].split(
            "private var accessoryContent", 1
        )[0]
        policy = interaction.split("static func update(_ enabled: Bool", 1)[1].split("private static func refresh", 1)[0]
        self.assertIn("if presented { PlayerOrientationPolicy.update(true) }", presentation)
        self.assertNotIn("PlayerOrientationPolicy.update(false)", presentation)
        self.assertIn("onDismiss: {\n                PlayerOrientationPolicy.update(false)", cover)
        self.assertIn("if !enabled, policyChanged, scene.effectiveGeometry.interfaceOrientation.isLandscape", policy)
