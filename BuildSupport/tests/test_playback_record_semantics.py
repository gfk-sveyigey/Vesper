from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]


class PlaybackRecordSemanticsTests(unittest.TestCase):
    def test_local_resume_precedes_watched_flag_even_for_protected_sources(self):
        source = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        start = source.split("let startPosition: Double", 1)[1].split("configuration.position = startPosition", 1)[0]
        local = start.index("else if source?.kind == .local")
        watched = start.index("else if self.effectivePlayed(for: item)")
        self.assertLess(start.index("if let position"), local)
        self.assertLess(start.index("automaticAdvance || !PlaybackPreferences.remembersProgress"), local)
        self.assertIn("startPosition = self.savedProgress(for: item)", start[local:watched])
        self.assertNotIn("protected", start.lower())

    def test_mark_unplayed_does_not_clear_resume_progress(self):
        source = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        change = source.split("func setPlayed(_ played:", 1)[1].split("private func submitPlayed", 1)[0]
        self.assertNotIn("clearSavedProgress", change)
        self.assertNotIn("shouldClearProgress", change)

    def test_emby_mark_unplayed_suppresses_stale_detail_resume_position(self):
        detail = (ROOT / "Vesper/Features/Media/EmbySeriesDetailView.swift").read_text()
        self.assertIn('let clearsEmbyProgress = !played && source.kind == .emby && source.emby?.userID != nil', detail)
        self.assertIn('if hasClearedServerProgress(for: item) { return 0 }', detail)
        self.assertIn('(item.id == series.id && clearedServerProgress) || clearedServerProgressIDs.contains(item.id)', detail)
        self.assertIn('setPlayed(!played, for: item)', detail)
        self.assertIn('setPlayed(!played, for: selected.item)', detail)

    def test_queued_manual_seeks_preserve_the_initial_playback_intent(self):
        source = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        seek = source.split("func seek(to time:", 1)[1].split("// Keep at most one seek", 1)[0]
        completion = source.split("private func performPendingSeek()", 1)[1].split("private func didSeekToEpisodeEnd", 1)[0]
        self.assertIn("private var seekResumeIntent: Bool?", source)
        self.assertIn("seekResumeIntent = isPlaying", seek)
        self.assertIn("resume ?? seekResumeIntent ?? isPlaying", seek)
        self.assertIn("if self.pendingSeek != nil { self.performPendingSeek() }", completion)
        self.assertIn("self.seekResumeIntent = nil", completion)

    def test_clear_progress_deletes_history_but_persists_local_watched_state(self):
        persistence = (ROOT / "Vesper/Infrastructure/Playback/PlaybackRecordPersistence.swift").read_text()
        source = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        clear = source.split("func clearProgress(for item:", 1)[1].split("@Published private var favoriteStates", 1)[0]
        self.assertIn("clearSavedProgress(for: item, removeFromHistory: true, context: source.operationContext)", clear)
        self.assertIn("func setLocalPlayed(_ played: Bool?, for id: MediaID, context:", persistence)
        self.assertIn("persistLocalMarker: source.kind != .emby", source)
        self.assertIn('"player.localPlayedStates.v1"', (ROOT / "Vesper/Infrastructure/Playback/RecordArchive.swift").read_text())

    def test_emby_clear_progress_maps_to_mark_unplayed(self):
        source = (ROOT / "Vesper/Infrastructure/Sources/EmbyIntegration.swift").read_text()
        clear = source.split("    func clearProgress(for item: MediaItem, source: MediaSource) async throws {", 1)[1].split("    private func userActionClient", 1)[0]
        self.assertIn("setPlayed(false, for: item, source: source)", clear)
        self.assertNotIn("PlaybackPositionTicks", clear)

    def test_emby_home_reload_refreshes_continue_watching_data(self):
        library = (ROOT / "Vesper/Infrastructure/Sources/SourceLibrary.swift").read_text()
        media = (ROOT / "Vesper/Features/Media/MediaView.swift").read_text()
        reload = library.split("func reload()", 1)[1].split("private func persist()", 1)[0]
        self.assertIn("reloadEmbyContinueWatching(for: source)", reload)
        self.assertIn('client.get("Users/\\(userID)/Items/Resume"',
                      (ROOT / "Vesper/Infrastructure/Sources/EmbyIntegration.swift").read_text())
        self.assertIn("library.continueWatching(for: source)", media)
        self.assertGreaterEqual(media.count(".id(library.refreshGeneration)"), 2)

    def test_emby_resume_entries_include_episode_context_without_detail_lookups(self):
        integration = (ROOT / "Vesper/Infrastructure/Sources/EmbyIntegration.swift").read_text()
        models = (ROOT / "Vesper/Infrastructure/Sources/Adapters/Emby/EmbyMediaModels.swift").read_text()
        card = (ROOT / "Vesper/Features/Media/RecentEmbyPlaybackCard.swift").read_text()
        resume = integration.split("func resumablePlayback", 1)[1].split("func latestMedia(", 1)[0]
        self.assertIn('seriesName: row["SeriesName"] as? String', resume)
        self.assertIn('seasonName: row["SeasonName"] as? String', resume)
        self.assertIn('seasonNumber: row["ParentIndexNumber"] as? Int', resume)
        self.assertIn('episodeNumber: row["IndexNumber"] as? Int', resume)
        for field in ("seriesName", "seasonName", "seasonNumber", "episodeNumber"):
            self.assertIn(f"let {field}:", models)
        self.assertIn('VesperLocalization.localized("第\\(season)季")', card)
        self.assertIn('VesperLocalization.localized("第\\(episode)集")', card)
        self.assertNotIn("detailMetadata(for:", card)
        self.assertNotIn("seriesSeasonCount(for:", card)

    def test_multi_season_continue_and_replay_titles_include_season_number(self):
        detail = (ROOT / "Vesper/Features/Media/EmbySeriesDetailView.swift").read_text()
        title = detail.split("private var playButtonTitle:", 1)[1].split("private static func playbackActionTitle", 1)[0]
        self.assertIn("if seriesSeasonCount > 1", title)
        self.assertIn('"重新播放 S%@E%@" : "继续播放 S%@E%@"', title)
        self.assertIn("selectedEpisode.season", title)
        self.assertIn("selectedEpisode.number", title)

    def test_continue_watching_header_uses_server_count_and_opens_paginated_browser(self):
        integration = (ROOT / "Vesper/Infrastructure/Sources/EmbyIntegration.swift").read_text()
        media = (ROOT / "Vesper/Features/Media/MediaView.swift").read_text()
        resume = integration.split("func resumablePlayback", 1)[1].split("func latestMedia(", 1)[0]
        browser = media.split("private struct EmbySeriesBrowserView", 1)[1].split("struct VesperEmptyContent", 1)[0]
        self.assertIn('response["TotalRecordCount"]', resume)
        self.assertIn("startIndex + values.count", resume)
        self.assertIn("groupTitleLink(.resume(source), totalCount: library.continueWatchingCount(for: source))", media)
        self.assertIn("startIndex: offset, limit: pageSize", browser)
        self.assertIn("offset = page.nextIndex", browser)

    def test_clearing_resume_progress_removes_the_continue_watching_snapshot_entry(self):
        library = (ROOT / "Vesper/Infrastructure/Sources/SourceLibrary.swift").read_text()
        media = (ROOT / "Vesper/Features/Media/MediaView.swift").read_text()
        clear = library.split("func didClearContinueWatchingProgress", 1)[1].split(
            "private func reloadEmbyContinueWatching", 1)[0]
        self.assertIn("snapshot.scope == AppCacheStore.scope(for: source)", clear)
        self.assertIn("snapshot.entries.filter { $0.id != itemID }", clear)
        action = media.split('clear: { item in', 1)[1].split('setPlayed:', 1)[0]
        self.assertLess(action.index('try await playback.clearProgress'), action.index('library.didClearContinueWatchingProgress'))

    def test_outgoing_video_is_recorded_before_source_changes_and_teardown(self):
        source = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        play = source.split("func play(_ item:", 1)[1].split("private func trackPreference", 1)[0]
        external = source.split("func playExternal(", 1)[1].split("func setCurrentDecoder", 1)[0]
        load = source.split("private func load(_ item:", 1)[1].split("func togglePlayback", 1)[0]
        stop = source.split("private func stop(savePlaybackRecord:", 1)[1].split("private func tearDownPlayer", 1)[0]
        for body, boundary in [(play, "self.source = source"), (external, "externalFile = file"),
                               (stop, "tearDownPlayer(")]:
            self.assertLess(body.index("recordPlaybackHistory(finalizing: true)"), body.index(boundary))
        self.assertLess(load.index("recordPlaybackHistory(finalizing: currentItem?.id != item.id)"),
                        load.index("tearDownPlayer("))

    def test_skipping_credits_marks_current_video_before_either_transition(self):
        source = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        skip = source.split("if EmbySkipSettings.outroEnabled, !skippedCredits", 1)[1]
        self.assertLess(skip.index("recordPlaybackHistory(skippingCredits: true)"), skip.index("if let source, let nextQueueItem = automaticNextItem"))
        record = source.split("private func recordPlaybackHistory(", 1)[1].split("private func saveProgress", 1)[0]
        self.assertIn("currentTime >= duration * 0.9", record)
        self.assertIn("priorPlayed || reachedWatchedThreshold || skippingCredits", record)

    def test_emby_episode_end_reports_completion_before_advancing(self):
        source = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        sync = source.split("private func syncCoreState()", 1)[1]
        completion = [
            "currentTime = duration; saveProgress(); recordPlaybackHistory()",
            "embySession?.update(position: currentTime",
            "traktReporter.update(",
            "if state.phase == .ended {\n            embySession?.finish()",
            "if advanceAfterPlaybackEnd() { return }",
            'if awaitingSourceAuthentication || (!isSeeking && currentItem?.embyItemType == "Episode" && !hasNext) {\n                stop()\n                return',
            "if applySkipMarkers()",
        ]
        order = [sync.index(step) for step in completion]
        self.assertEqual(order, sorted(order))

        advance = source.split("private func advanceAfterPlaybackEnd()", 1)[1].split("private func endEpisodeHandoff", 1)[0]
        target = source.split("private var automaticNextItem:", 1)[1].split("var hasPrevious", 1)[0]
        self.assertIn("let nextQueueItem = automaticNextItem", advance)
        self.assertIn('currentItem.embyItemType == "Episode"', target)
        self.assertIn('nextQueueItem.embyItemType == "Episode"', target)
        self.assertIn("nextQueueItem.id.sourceID == source.id", target)
        self.assertIn("!appIsInBackground || PlaybackPreferences.backgroundEnabled", advance)
        self.assertIn("playNext(nextQueueItem, source: source, automaticAdvance: true)", advance)


if __name__ == "__main__":
    unittest.main()
