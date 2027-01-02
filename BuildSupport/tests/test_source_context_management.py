from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]


class SourceContextManagementTests(unittest.TestCase):
    def test_source_removal_clears_device_records_and_preserves_emby_records(self):
        sources = (ROOT / "Vesper/Features/Sources/SourcesView.swift").read_text()
        playback = (ROOT / "Vesper/Infrastructure/Playback/PlaybackSession.swift").read_text()
        emby = (ROOT / "Vesper/Infrastructure/Playback/EmbyPlaybackSession.swift").read_text()
        trakt = (ROOT / "Vesper/Infrastructure/Services/TraktAccountStore.swift").read_text()
        self.assertIn("playback.removeLocalPlaybackData(sourceID: id)", sources)
        source_removal = sources.split("private func removeSource(", 1)[1].split("private func togglePrivacyMode", 1)[0]
        self.assertIn('?.kind != .emby {', source_removal)
        self.assertIn('if !library.remove(id)', source_removal)
        removal = playback.split("func removeLocalPlaybackData(", 1)[1].split("/// Called after", 1)[0]
        self.assertIn("stop(savePlaybackRecord: false)", removal)
        self.assertIn("removePlaybackData { $0.sourceID == sourceID }", removal)
        self.assertIn("traktReporter.finish(reportStop: savePlaybackRecord)", playback)
        self.assertIn("tearDownPlayer(reportStop: savePlaybackRecord)", playback)
        self.assertIn("retiringEmbySession?.finish(reportStop: reportStop)", playback)
        self.assertIn('if started, reportStop { enqueue(action: "stopped") }', emby)
        self.assertIn("if reportStop, let action = state.finish(),", trakt)

    def test_emby_save_discovers_only_after_authorized_commit(self):
        source = (ROOT / "Vesper/Infrastructure/Sources/SourceLibrary.swift").read_text()
        save = source.split("func saveEmby(", 1)[1].split("private func publishEmby", 1)[0]
        verification, discovery = save.split("if validated.fetchAlternateAddresses == true", 1)
        self.assertIn("try await accounts.prepareAuthentication(", verification)
        self.assertIn("try publishEmby(", verification)
        self.assertIn("validated.serverAddress = original.emby!.serverAddress", verification)
        self.assertNotIn("authenticationClient", save)
        self.assertIn("try? await refreshEmbyRoutes(sourceID)", discovery)
        refresh = source.split("func refreshEmbyRoutes(", 1)[1].split("private func commitRouteMetadata", 1)[0]
        self.assertIn("try await repository.alternateRoutes(for: source)", refresh)
        self.assertIn("try saveFence.require(", refresh)
        self.assertIn("try commitRouteMetadata(updated, source: source)", refresh)

    def test_icon_and_route_actions_use_independent_sheets(self):
        sources = (ROOT / "Vesper/Features/Sources/SourcesView.swift").read_text()
        self.assertIn('sourceManagement = .icon(source)', sources)
        self.assertIn('sourceManagement = .routes(source)', sources)
        self.assertIn("SourceIconEditSheet(source: source)", sources)
        self.assertIn("SourceRouteManagementSheet(source: source)", sources)
        self.assertNotIn("entry: .icon", sources)
        self.assertNotIn("entry: .routes", sources)

    def test_route_edits_preserve_active_until_explicit_saved_switch(self):
        source = (ROOT / "Vesper/Infrastructure/Sources/SourceLibrary.swift").read_text()
        update = source.split("func updateEmbyRoutes", 1)[1].split("func switchEmbyRoute", 1)[0]
        self.assertIn("+ [configuration.serverAddress]", update)
        self.assertNotIn("configuration.serverAddress =", update)
        self.assertIn("try commitRouteMetadata(updated, source: sources[index])", update)
        metadata_commit = source.split("private func commitRouteMetadata", 1)[1].split("private func blockUncertainStorage", 1)[0]
        self.assertIn("try snapshots.commit(", metadata_commit)
        self.assertIn("catch SourceIdentityFailure.uncertain", metadata_commit)
        self.assertIn("blockUncertainStorage(for: source)", metadata_commit)
        self.assertNotIn("verifyEmbyConnection(id)", update)
        switch = source.split("func switchEmbyRoute", 1)[1].split("func refreshEmbyRoutes", 1)[0]
        self.assertIn("prepareRouteAuthorization", switch)
        self.assertIn("binding.renewingActivation()", switch)
        self.assertIn("try publishEmby(", switch)
        for file in ["Sources/SourcesView.swift", "Media/MediaView.swift"]:
            ui = (ROOT / "Vesper/Features" / file).read_text()
            self.assertIn("EmbyEndpointAuthorizationSheet", ui)
            self.assertIn("consent: consent", ui)

    def test_route_switch_menus_share_icon_and_reserve_unselected_checkmark_space(self):
        sources = (ROOT / "Vesper/Features/Sources/SourcesView.swift").read_text()
        media = (ROOT / "Vesper/Features/Media/MediaView.swift").read_text()
        self.assertIn('Menu("切换线路", systemImage: "arrow.left.arrow.right")', sources)
        self.assertIn('Text("切换线路") } icon: { menuSymbol("arrow.left.arrow.right")', media)
        self.assertIn('menuSymbol("checkmark", visible: isSelected)\n                    .frame(width: 20, height: 20)', media)
        source_menu = sources.split('Menu("切换线路"', 1)[1].split("Button(\"移除来源\"", 1)[0]
        self.assertIn('routeMenuIcon(isSelected: key == EmbyRouteOptions.key(configuration.serverAddress))', source_menu)
        route_icon = sources.split('private func routeMenuIcon(', 1)[1].split('private func removeSource(', 1)[0]
        self.assertIn('if isSelected { return Image(systemName: "checkmark") }', route_icon)
        self.assertIn('Image(uiImage: Self.emptyRouteMenuIcon).renderingMode(.original)', route_icon)

    def test_emby_home_failure_does_not_restore_disk_cache(self):
        source = (ROOT / "Vesper/Infrastructure/Sources/SourceLibrary.swift").read_text()
        loader = source.split("private func loadEmbyMediaGroups", 1)[1].split("private func prepareCarousel", 1)[0]
        failure = loader.rsplit("} catch {", 1)[1]
        self.assertIn("embyHome = nil", failure)
        self.assertIn("content = .failed", failure)
        self.assertNotIn("cache.items", failure)
        self.assertIn('cache.save(libraries, scope: scope, key: "libraries:media-only"', loader)
        self.assertIn('key: "latest:titles:', loader)
        self.assertIn('key: "featured:titles"', loader)

    def test_emby_cache_is_preview_only_and_refresh_failure_is_reported(self):
        source = (ROOT / "Vesper/Infrastructure/Sources/SourceLibrary.swift").read_text()
        loader = source.split("private func loadEmbyMediaGroups", 1)[1].split("private func prepareCarousel", 1)[0]
        media = (ROOT / "Vesper/Features/Media/MediaView.swift").read_text()
        self.assertIn('cache.items(scope: scope, key: "libraries:media-only")', loader)
        self.assertIn('key: "latest:titles:', loader)
        self.assertIn('if group.isLoading && group.items.isEmpty', media)
        self.assertIn('if groupLoadFailed { throw EmbyError.invalidResponse }', loader)

    def test_carousel_artwork_is_published_as_one_stable_batch(self):
        source = (ROOT / "Vesper/Infrastructure/Sources/SourceLibrary.swift").read_text()
        loader = source.split("private func loadEmbyMediaGroups", 1)[1].split("func reload()", 1)[0]
        prepare = source.split("private func prepareCarousel", 1)[1].split("func reload()", 1)[0]
        self.assertIn("prepareCarouselArtwork(items, source: source)", prepare)
        self.assertIn("home.featured = items.filter { artwork[$0.id]?.poster != nil }", prepare)
        self.assertIn("home.featuredArtwork = artwork", prepare)
        self.assertNotIn("onArtworkReady:", loader + prepare)


if __name__ == "__main__":
    unittest.main()
