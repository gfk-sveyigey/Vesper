from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class PlaybackRefreshDiagnosticsTests(unittest.TestCase):
    def test_pip_controller_detachment_finishes_active_pip(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        configure = session.split('private func configurePictureInPicture()', 1)[1].split('func playerDidAppear()', 1)[0]
        self.assertLess(configure.index('pipController?.delegate = nil'), configure.index('pipController = candidate'))
        self.assertLess(configure.index('if isPictureInPictureActive { finishPictureInPicture() }'),
                        configure.index('guard let candidate else { return }'))
        stopped = session.split('func pictureInPictureControllerDidStopPictureInPicture', 1)[1].split(
            'private func finishPictureInPicture()', 1)[0]
        self.assertIn('finishPictureInPicture()', stopped)
        self.assertNotIn('isPictureInPictureActive = state.pipActive', session)

    def test_playback_failure_uses_bounded_server_fallback(self):
        core = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackCore.swift').read_text()
        poll = core.split('private func poll(generation:', 1)[1].split('func waitUntilRetired()', 1)[0]
        self.assertIn('await self.openServerFallback(generation: generation)', poll)
        self.assertNotIn('await self.open(', poll)
        fallback = core.split('private func openServerFallback', 1)[1].split('private static func match', 1)[0]
        self.assertIn('serverAttemptCount < 2, let server = transcodingProvider', fallback)
        self.assertIn('forceVideoTranscode: serverAttemptCount == 2', fallback)
        self.assertIn('snapshot.phase = .failed(', fallback)

    def test_released_aether_pipeline_reloads_on_foreground(self):
        core = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackCore.swift').read_text()
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        self.assertIn('aetherBackgroundRecoveryPending', core)
        self.assertIn('self.snapshot.requiresForegroundReload = true', core)
        self.assertIn('等待前台重载', core)
        self.assertIn('var requestedAutoplay: Bool { configuration.autoplay }', core)
        recovery = session.split('private func restoreReleasedAetherSession', 1)[1].split('private func recordPlaybackHistory', 1)[0]
        self.assertIn('core.snapshot.requiresForegroundReload', recovery)
        self.assertIn('restoreReleasedAetherSession(resume: core.requestedAutoplay)', session)

    def test_seek_to_episode_end_records_and_advances_without_engine_ended_state(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        seek = session.split('private func performPendingSeek()', 1)[1].split('func didSeekToEpisodeEnd', 1)[0]
        self.assertLess(seek.index('self.isSeeking = false'), seek.index('self.didSeekToEpisodeEnd(next.time)'))
        self.assertLess(seek.index('self.recordPlaybackHistory(finalizing: true)'),
                        seek.index('self.advanceAfterEpisodeEnd()'))
        self.assertIn('return position >= duration - 0.5', session)
        advance = session.split('private func advanceAfterEpisodeEnd()', 1)[1].split('private func endEpisodeHandoff()', 1)[0]
        self.assertIn('playNext(nextQueueItem, source: source, automaticEpisodeAdvance: true)', advance)

    def test_next_episode_resume_lookup_overlaps_source_prewarm(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        prepare = session.split('private func prepareNextEpisodeIfNeeded()', 1)[1].split('func next()', 1)[0]
        self.assertLess(prepare.index('resumePositionTask = Task'), prepare.index('AetherSourcePrewarm.prepare'))
        self.assertIn('resumePosition: preparedResumePosition', prepare)
        self.assertLess(prepare.index('await resumePositionTask.value'), prepare.index('self.preparedNext ='))
        load = session.split('private func load(_ item:', 1)[1].split('func togglePlayback()', 1)[0]
        self.assertIn('warmed.progressPriority == EmbyProgressPriority.sources', load)
        self.assertIn('startPosition = warmed.resumePosition', load)

    def test_next_episode_preload_includes_skip_markers_before_becoming_ready(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        prepare = session.split('private func prepareNextEpisodeIfNeeded()', 1)[1].split('func next()', 1)[0]
        self.assertLess(prepare.index('skipMarkersTask = Task'), prepare.index('self.preparedNext ='))
        self.assertLess(prepare.index('await skipMarkersTask.value'), prepare.index('self.preparedNext ='))
        self.assertLess(prepare.index('try await driver.load'), prepare.index('self.preparedNext ='))
        self.assertLess(prepare.index('await skipMarkersTask.value'), prepare.index('self.preparedNext ='))
        self.assertIn('configuration.autoplay = false', prepare)
        self.assertIn('configuration.muted = true', prepare)
        self.assertIn('configuration.preloadCacheLimitBytes = sessionCacheLimit', prepare)
        load = session.split('private func load(_ item:', 1)[1].split('func togglePlayback()', 1)[0]
        self.assertIn('self.skipMarkers = warmed.skipMarkers', load)
        self.assertIn('self.skipLookupIdentity == warmed.skipIdentity', load)
        self.assertIn('core.adoptPreparedDriver(preparedDriver', load)
        cleanup = session.split('private func cancelNextPreparation', 1)[1].split('private func refreshSkipMarkers', 1)[0]
        self.assertIn('await driver.shutdown()', cleanup)
        identity = session.split('private func skipMarkerIdentity', 1)[1].split('private var nextEpisodePreloadPosition', 1)[0]
        self.assertIn('EmbySkipSettings.introEnabled', identity)
        self.assertIn('EmbySkipSettings.outroEnabled', identity)
        self.assertIn('enum EmbyProgressSource: String, CaseIterable, Identifiable, Equatable',
                      (ROOT / 'Vesper/Infrastructure/Services/TraktAccountStore.swift').read_text())

    def test_automatic_episode_advance_starts_at_zero_and_skips_intro_afterward(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        load = session.split('private func load(_ item:', 1)[1].split('func togglePlayback()', 1)[0]
        self.assertIn('self.effectivePlayed(for: item) || automaticEpisodeAdvance', load)
        self.assertIn('startPosition = 0', load)
        skip = session.split('private func applySkipMarkers()', 1)[1].split('private func prepareNextEpisodeIfNeeded()', 1)[0]
        self.assertIn('playNext(nextQueueItem, source: source, automaticEpisodeAdvance: true)', skip)

    def test_core_adopts_prepared_driver_without_reopening_media(self):
        core = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackCore.swift').read_text()
        adopt = core.split('func adoptPreparedDriver', 1)[1].split('func setAppBackgrounded', 1)[0]
        self.assertNotIn('candidate.load(', adopt)
        self.assertIn('candidate.configure(configuration)', adopt)
        self.assertIn('driver = candidate', adopt)
        self.assertIn('candidate.seek(to: configuration.position)', adopt)

    def test_series_player_queue_keeps_episodes_before_the_selected_episode(self):
        series = (ROOT / 'Vesper/Features/Media/EmbySeriesDetailView.swift').read_text()
        queue = series.split('private func playbackQueue(startingWith item:', 1)[1].split('private var detailToolbar', 1)[0]
        self.assertIn(r'var queue = episodes.map(\.item)', queue)
        self.assertIn('queue[index] = item', queue)
        self.assertNotIn('episodes.dropFirst(index + 1)', series)
        self.assertIn('queue: playbackQueue(startingWith: playable, episodes: episodes)', series)


    def test_subtitle_selection_survives_async_track_acknowledgement(self):
        core = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackCore.swift').read_text()
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        self.assertIn('subtitleIntent = .track(track)', core)
        self.assertIn('target?.selected == true', core)
        self.assertIn('core.carriedTrackIntents()', session)
        self.assertIn('let subtitleTarget = core.restoringSubtitleID', session)


    def test_timeline_does_not_broadcast_through_shared_session(self):
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        screen = (ROOT / 'Vesper/Features/Player/PlayerScreen.swift').read_text()
        self.assertIn('@MainActor @Observable', session)
        self.assertIn('let timeline = PlaybackTimelineState()', session)
        for field in ('currentTime', 'bufferedTime', 'bufferedRanges', 'downloadBytesPerSecond'):
            self.assertNotIn('@Published private(set) var ' + field, session)
        row = screen.split('private var progressRow:', 1)[1].split('private var progressRowContent:', 1)[0]
        self.assertRegex(row, r'PlayerTimelineRegion \{\s*GeometryReader \{ geometry in\s*progressRowContent')
        self.assertIn('PlayerTimelineRegion { Text(verbatim: session.downloadSpeedText) }', screen)
        self.assertIn('lastNowPlayingPosition', session)

    def test_removed_refresh_and_image_cache_debug_overrides_stay_removed(self):
        sources = [
            path.read_text()
            for path in (ROOT / 'Vesper').rglob('*.swift')
        ]
        combined = "\n".join(sources)
        self.assertNotIn('ImageCacheDebugSettings', combined)
        self.assertNotIn('ignoringLocalCache', combined)
        self.assertNotIn('throttleHiddenPausedPolling', combined)
        self.assertNotIn('detachHiddenVideoSurface', combined)
        self.assertIn('Task.sleep(for: .milliseconds(150))', combined)

    def test_unchanged_engine_snapshots_do_not_publish_ui_updates(self):
        core = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackCore.swift').read_text()
        poll = core.split('private func poll(generation:', 1)[1].split('func waitUntilRetired()', 1)[0]
        self.assertIn('needsStateNotification(from: previous, to: self.snapshot)', poll)
        self.assertIn('old.phase != new.phase', core)
        self.assertIn('old.subtitles != new.subtitles', core)
        session = (ROOT / 'Vesper/Infrastructure/Playback/PlaybackSession.swift').read_text()
        self.assertIn('if abs(currentTime - nextTime) > 0.01 { currentTime = nextTime }', session)


if __name__ == '__main__':
    unittest.main()
