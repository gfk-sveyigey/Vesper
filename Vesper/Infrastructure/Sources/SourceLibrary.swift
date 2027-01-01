import Foundation
import Combine

@MainActor
final class SourceLibrary: ObservableObject {
    enum ContentState: Equatable {
        case unselected, loading, loaded([MediaItem]), failed(SourceFailure)
    }
    private struct Snapshot: Codable {
        var sources: [MediaSource]
        var selectedID: UUID?
    }
    @Published private(set) var sources: [MediaSource]
    @Published private(set) var protectedSourceIDs: Set<UUID> = []
    @Published private(set) var isPrivacyModeEnabled = false

    var canUsePrivacyMode: Bool { AppLock.shared.protectsSources }

    func refreshProtectionScope() {
        guard !canUsePrivacyMode else { return }
        protectedSourceIDs.removeAll()
        defaults.removeObject(forKey: Self.protectedSourceIDsKey)
        isPrivacyModeEnabled = false
    }

    var visibleSources: [MediaSource] {
        sources.filter { !canUsePrivacyMode || isPrivacyModeEnabled || !isProtected($0) }
    }

    func isProtected(_ source: MediaSource) -> Bool { canUsePrivacyMode && protectedSourceIDs.contains(source.id) }

    func setProtected(_ protected: Bool, for source: MediaSource) {
        guard canUsePrivacyMode else { return }
        if protected { protectedSourceIDs.insert(source.id) }
        else { protectedSourceIDs.remove(source.id) }
        defaults.set(protectedSourceIDs.map(\.uuidString), forKey: Self.protectedSourceIDsKey)
        if !isPrivacyModeEnabled, selectedID == source.id, protected {
            selectedID = visibleSources.first?.id
            reload()
        }
    }

    func setPrivacyMode(_ enabled: Bool) {
        guard AppLock.shared.protectsSources || !enabled else { return }
        guard enabled != isPrivacyModeEnabled else { return }
        isPrivacyModeEnabled = enabled
        if !enabled {
            for id in protectedSourceIDs {
                connectionChecks.removeValue(forKey: id)?.cancel()
                connectionGenerations[id] = nil
            }
        }
        if !enabled, let selectedID, protectedSourceIDs.contains(selectedID) {
            self.selectedID = visibleSources.first?.id
            content = .unselected
            embyHome = nil
            persist()
            reload()
        }
    }

    func testProtectedRouteLatencies() {
        guard isPrivacyModeEnabled else { return }
        for source in visibleSources where protectedSourceIDs.contains(source.id) && source.kind == .emby {
            verifyEmbyConnection(source.id)
        }
    }

    func moveSources(from offsets: IndexSet, to destination: Int) {
        let visible = visibleSources
        guard !offsets.isEmpty, offsets.allSatisfy({ visible.indices.contains($0) }),
              (0...visible.count).contains(destination) else { return }
        let moved = offsets.map { visible[$0] }
        var ordered = visible.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        ordered.insert(contentsOf: moved, at: destination - offsets.filter { $0 < destination }.count)
        var iterator = ordered.makeIterator()
        sources = sources.map { source in
            !canUsePrivacyMode || isPrivacyModeEnabled || !isProtected(source) ? iterator.next()! : source
        }
        persist()
    }
    @Published private(set) var selectedID: UUID?
    @Published private(set) var refreshGeneration = 0
    @Published private(set) var content: ContentState = .unselected
    @Published private(set) var storageFailed = false
    enum ConnectionStatus: Equatable { case normal, checking, verified, failed }
    @Published private var connectionStatuses: [UUID: [String: ConnectionStatus]] = [:]
    @Published private(set) var routeLatencies: [UUID: Int] = [:]
    var isTestingRouteLatency: Bool { !connectionChecks.isEmpty }
    private var connectionChecks: [UUID: Task<Void, Never>] = [:]
    private var connectionGenerations: [UUID: UUID] = [:]

    func connectionStatus(for source: MediaSource, address: String? = nil) -> ConnectionStatus {
        guard let configuration = source.emby else { return .normal }
        return connectionStatuses[source.id]?[EmbyRouteOptions.key(address ?? configuration.serverAddress)] ?? .normal
    }

    /// Feedback only: verification never blocks or rolls back the selected route.
    func verifyEmbyConnection(_ id: UUID) {
        if canUsePrivacyMode, !isPrivacyModeEnabled,
           let source = sources.first(where: { $0.id == id }), isProtected(source) { return }
        guard let source = sources.first(where: { $0.id == id }), source.isAccessCurrent, let configuration = source.emby else { return }
        connectionChecks[id]?.cancel()
        connectionStatuses[id] = connectionStatuses[id]?.mapValues { $0 == .checking ? .normal : $0 }
        let generation = UUID()
        connectionGenerations[id] = generation
        let key = EmbyRouteOptions.key(configuration.serverAddress)
        connectionStatuses[id, default: [:]][key] = .checking
        routeLatencies[id] = nil
        let accounts = self.accounts
        connectionChecks[id] = Task { [weak self] in
            let result: ConnectionStatus
            do {
                try await accounts.verifyConnection(for: source) { duration in
                    guard let self, !Task.isCancelled, self.connectionGenerations[id] == generation else { return }
                    let components = duration.components
                    self.routeLatencies[id] = max(1, Int(components.seconds * 1_000
                        + components.attoseconds / 1_000_000_000_000_000))
                }
                result = .verified
            } catch {
                result = .failed
            }
            guard let self, !Task.isCancelled, self.connectionGenerations[id] == generation,
                  source.isAccessCurrent,
                  self.sources.first(where: { $0.id == id })?.emby?.serverAddress == configuration.serverAddress else { return }
            self.connectionChecks[id] = nil
            self.connectionStatuses[id, default: [:]][key] = result
        }
    }

    private let snapshots: SourceSnapshotStorage
    private let accounts: EmbyAccountStore
    private let repository: EmbyRepository
    private let cache: AppCacheStore
    private let saveFence = SourceSaveFence()
    private var sourceStorageBlocked = false
    var willCommitSourceChange: ((MediaSource?, MediaSource) throws -> Void)?
    var didCommitSourceChange: ((MediaSource?, MediaSource?) -> Void)?
    private let defaults: UserDefaults
    var catalog: any MediaSourceCatalogService { MediaSourceServices.catalog }
    var seriesCatalog: any SeriesMediaCatalogService { MediaSourceServices.seriesCatalog }
    var artwork: any MediaSourceArtworkService { MediaSourceServices.artwork }

    private let adapter: any SourceAdapter
    private var request: Task<Void, Never>?
    private var generation = UUID()
    private static let storageKey = "sources.snapshot.v1"
    private static let protectedSourceIDsKey = "sources.protectedIDs.v1"
    struct EmbyHome {
        let scope: String
        var groups: [EmbyMediaGroup]
        var featured: [MediaItem]
        var featuredArtwork: [MediaID: EmbyFeaturedArtwork]? = nil
    }

    @Published private(set) var embyHome: EmbyHome?
    @Published private(set) var isLoadingEmbyHome = false
    private struct EmbyResumeSnapshot {
        let scope: String
        let entries: [EmbyResumeEntry]
        let totalCount: Int?
    }
    @Published private var embyResumeSnapshot: EmbyResumeSnapshot?
    private var embyResumeRequest: Task<Void, Never>?
    private static var didRunColdStartRouteTest = false

    var selectedSource: MediaSource? { sources.first { $0.id == selectedID } }

    init(defaults: UserDefaults = .standard, adapter: any SourceAdapter = DeviceSourceAdapter(),
         accounts: EmbyAccountStore = .shared, repository: EmbyRepository = .shared,
         storage: (any IdentityValueStorage)? = nil, cache: AppCacheStore = .shared) {
        self.defaults = defaults
        self.adapter = adapter
        self.accounts = accounts; self.repository = repository; self.cache = cache
        let storage = storage ?? DefaultsIdentityStorage(defaults)
        snapshots = SourceSnapshotStorage(storage: storage)
        _ = PlaybackRecordPersistence(storage: storage) // Freeze v1 before publishing any new sources.
        var loaded: [MediaSource] = []
        var selected: UUID?
        do {
            if let current = try snapshots.load() { loaded = current.sources; selected = current.selectedID }
            else if let bytes = try storage.read(Self.storageKey) {
                let legacy = try JSONDecoder().decode(Snapshot.self, from: bytes)
                guard Set(legacy.sources.map(\.id)).count == legacy.sources.count else { throw SourceIdentityFailure.corrupt }
                loaded = legacy.sources.map { source in var value = source; value.embyBinding = nil; return value }
                selected = legacy.selectedID
            }
        } catch { sourceStorageBlocked = true; storageFailed = true }
        sources = accounts.restore(loaded)
        protectedSourceIDs = Set((defaults.stringArray(forKey: Self.protectedSourceIDsKey) ?? [])
            .compactMap(UUID.init(uuidString:)))
        selectedID = selected
        if let id = selectedID, protectedSourceIDs.contains(id) { selectedID = visibleSources.first?.id }
        if !sources.contains(where: { $0.id == selectedID }) { selectedID = nil }
        reload()
        if !Self.didRunColdStartRouteTest {
            Self.didRunColdStartRouteTest = true
            testRouteLatencies()
        }
    }

    func testRouteLatencies() {
        for source in visibleSources where source.kind == .emby {
            verifyEmbyConnection(source.id)
        }
    }

    func addDeviceSource(kind: MediaSource.Kind, name: String, bookmark: Data? = nil) {
        guard kind == .local || kind == .photos, !sources.contains(where: { $0.kind == kind }) else { return }
        let source = MediaSource(id: UUID(), name: name, kind: kind, folderBookmark: bookmark)
        sources.append(source)
        if selectedID == nil { selectedID = source.id; reload() }
        persist()
    }

    /// Register imported files without changing the user's selected source.
    func registerImportedVideos(name: String) {
        if let index = sources.firstIndex(where: { $0.kind == .local }) {
            sources[index].folderBookmark = nil
        } else {
            sources.append(MediaSource(id: UUID(), name: name, kind: .local))
        }
        persist()
        reload()
    }

    func select(_ id: UUID) {
        guard visibleSources.contains(where: { $0.id == id }) else { return }
        let didSwitchSource = selectedID != id
        selectedID = id
        if didSwitchSource { verifyEmbyConnection(id) }
        persist()
        reload()
    }

    func embyConfiguration(for id: UUID) -> EmbySourceConfiguration? {
        guard let source = sources.first(where: { $0.id == id }), var configuration = source.emby else { return nil }
        configuration.customHeaders = accounts.customHeaders(for: source)
        return configuration
    }

    func saveEmby(_ id: UUID?, configuration: EmbySourceConfiguration, password: String?) async throws {
        guard !sourceStorageBlocked else { throw SourceIdentityFailure.corrupt }
        let original = id.flatMap { id in sources.first { $0.id == id && $0.kind == .emby } }
        guard id == nil || original != nil else { throw SourceIdentityFailure.stale }
        let sourceID = id ?? UUID()
        let ticket = saveFence.begin(sourceID, binding: original?.embyBinding)
        let checkSave = {
            try self.saveFence.require(ticket, binding: self.sources.first { $0.id == sourceID }?.embyBinding)
            try Task.checkCancellation()
        }
        var candidate = original ?? MediaSource(id: sourceID, name: configuration.title, kind: .emby)
        var validated = configuration
        let preferredAddress = configuration.serverAddress
        validated.serverAddress = configuration.primaryRoute
        candidate.emby = validated
        let accounts = self.accounts
        let serverName: String?
        let credential: EmbyCredentialRecord?
        if let password {
            let (auth, account) = try await accounts.prepareAuthentication(source: candidate, username: validated.username, password: password)
            try checkSave()
            validated.serverID = auth.serverID; validated.userID = auth.userID
            let identity = try auth.userID.map { try EmbyIdentity(serverID: auth.serverID, userID: $0) }
            let binding = EmbySourceBinding(identity: identity)
            candidate.embyBinding = binding; candidate.operationContext = nil
            credential = EmbyCredentialRecord(sourceID: sourceID, binding: binding, token: account.token,
                                              deviceID: account.deviceID, customHeaders: account.customHeaders)
            serverName = auth.serverName
        } else {
            guard original?.isAccessCurrent == true, validated.username == original?.emby?.username else { throw EmbyError.authentication }
            serverName = try await accounts.verifyConnection(for: candidate)
            try checkSave()
            credential = nil
        }
        if validated.title.isEmpty {
            validated.title = serverName.flatMap { $0.isEmpty ? nil : $0 } ?? URLComponents(string: validated.primaryRoute)?.host ?? "Emby"
        }
        if validated.fetchAlternateAddresses == true {
            do {
                let client: EmbyAPIClient
                if let credential {
                    client = try accounts.authenticationClient(configuration: validated, token: credential.token,
                                                               deviceID: credential.deviceID)
                } else { client = try accounts.client(for: candidate) }
                let routes = try await EmbyRepository.alternateRoutes(client: client, primaryRoute: validated.primaryRoute)
                try checkSave()
                validated.mergeServerRoutes(routes)
            } catch is CancellationError { throw CancellationError() }
            catch { try checkSave() } // Optional discovery never authorizes a stale save.
        }
        try checkSave()
        if (original == nil || original?.emby?.serverID == validated.serverID),
           let preferred = validated.backupRoutes.first(where: { EmbyRouteOptions.key($0) == EmbyRouteOptions.key(preferredAddress) }) {
            validated.primaryRouteAddress = validated.primaryRoute; validated.serverAddress = preferred
        }
        validated.customHeaders = [:]
        candidate.name = validated.title; candidate.emby = validated
        if credential != nil { try willCommitSourceChange?(original, candidate) }
        let snapshot: SourceSnapshot
        do {
            snapshot = try SourceBindingCommit.publish(candidate: candidate, credential: credential, current: sources,
                selectedID: selectedID, ticket: ticket, fence: saveFence, vault: accounts, snapshots: snapshots)
        } catch SourceIdentityFailure.uncertain {
            accounts.authority.invalidate(sourceID); sourceStorageBlocked = true; storageFailed = true
            didCommitSourceChange?(original, nil)
            throw SourceIdentityFailure.uncertain
        }
        if let binding = candidate.embyBinding, credential != nil {
            candidate.operationContext = try accounts.authority.activate(sourceID: sourceID, binding: binding)
        }
        sources = snapshot.sources.map { $0.id == sourceID ? candidate : $0 }
        selectedID = snapshot.selectedID
        storageFailed = false
        connectionChecks.removeValue(forKey: sourceID)?.cancel(); connectionGenerations[sourceID] = nil
        connectionStatuses[sourceID] = nil; routeLatencies[sourceID] = nil
        if credential != nil { didCommitSourceChange?(original, candidate) }
        if selectedID == sourceID { reload() }
    }

    func updateEmbyIcon(_ id: UUID, iconData: Data?) {
        saveFence.touch(id)
        guard let index = sources.firstIndex(where: { $0.id == id }),
              var configuration = sources[index].emby else { return }
        configuration.iconData = iconData
        sources[index].emby = configuration
        persist()
    }

    func updateEmbyRoutes(_ id: UUID, routes: [EmbyRouteDraft]) throws {
        saveFence.touch(id)
        guard let index = sources.firstIndex(where: { $0.id == id }),
              var configuration = sources[index].emby,
              let primary = routes.first,
              routes.allSatisfy({ isValidEmbyRoute($0.address) }) else {
            throw EmbyError.invalidAddress
        }
        let oldAddress = configuration.serverAddress
        let oldAddressKey = EmbyRouteOptions.key(oldAddress)
        let activeRoute = routes.first(where: { EmbyRouteOptions.key($0.address) == oldAddressKey })
            ?? (oldAddressKey == EmbyRouteOptions.key(configuration.primaryRoute) ? routes.first : nil)
        guard let activeRoute else { throw EmbyError.invalidAddress }
        configuration.primaryRouteAddress = primary.address
        configuration.serverAddress = activeRoute.address
        configuration.alternateAddresses = EmbyRouteOptions.unique(routes.map(\.address))
        configuration.serverRouteAddresses = routes.filter(\.fromServer).map(\.address)
        configuration.alternateRouteNames = Dictionary(
            routes.filter { !$0.name.isEmpty }.map { (EmbyRouteOptions.key($0.address), $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        sources[index].emby = configuration
        persist()
        if oldAddressKey != EmbyRouteOptions.key(configuration.serverAddress) {
            verifyEmbyConnection(id)
            if selectedID == id { reload() }
        }
    }

    private func isValidEmbyRoute(_ address: String) -> Bool {
        (try? EmbyAPIClient(configuration: .init(title: "", note: "", serverAddress: address, username: ""),
                            token: nil, deviceID: "route-validation")) != nil
    }

    /// Route selection is immediate; verification only updates its status icon.
    func switchEmbyRoute(_ id: UUID, address: String) {
        saveFence.touch(id)
        guard let index = sources.firstIndex(where: { $0.id == id && $0.kind == .emby }),
              var configuration = sources[index].emby else { return }
        guard EmbyRouteOptions.key(address) != EmbyRouteOptions.key(configuration.serverAddress) else {
            verifyEmbyConnection(id)
            return
        }
        let orderedRoutes = [configuration.primaryRoute] + configuration.backupRoutes
        configuration.primaryRouteAddress = configuration.primaryRoute
        configuration.serverAddress = address
        configuration.alternateAddresses = EmbyRouteOptions.unique(orderedRoutes)
        sources[index].emby = configuration
        verifyEmbyConnection(id)
        persist()
        if selectedID == id { reload() }
    }

    func refreshEmbyRoutes(_ id: UUID) async throws {
        guard let source = sources.first(where: { $0.id == id }),
              let original = source.emby else { return }
        let ticket = saveFence.begin(id, binding: source.embyBinding)
        try await accounts.verifyConnection(for: source)
        let routes = try await repository.alternateRoutes(for: source)
        try Task.checkCancellation()
        try source.requireCurrent()
        try saveFence.require(ticket, binding: sources.first { $0.id == id }?.embyBinding)

        guard let index = sources.firstIndex(where: { $0.id == id }),
              var configuration = sources[index].emby,
              configuration.primaryRoute == original.primaryRoute,
              configuration.serverID == original.serverID,
              configuration.userID == original.userID else { return }
        let oldAddress = configuration.serverAddress
        configuration.replaceServerRoutes(routes)
        saveFence.touch(id)
        sources[index].emby = configuration
        persist()
        if oldAddress != configuration.serverAddress {
            verifyEmbyConnection(id)
            if selectedID == id { reload() }
        }
    }

    func remove(_ id: UUID) {
        saveFence.touch(id)
        routeLatencies[id] = nil
        connectionChecks.removeValue(forKey: id)?.cancel()
        connectionGenerations[id] = nil
        connectionStatuses[id] = nil
        if let source = sources.first(where: { $0.id == id }), source.kind == .emby {
            accounts.logout(source: source)
        }
        let removed = sources.first { $0.id == id }
        didCommitSourceChange?(removed, nil)
        sources.removeAll { $0.id == id }
        protectedSourceIDs.remove(id)
        defaults.set(protectedSourceIDs.map(\.uuidString), forKey: Self.protectedSourceIDsKey)
        if selectedID == id { selectedID = nil; reload() }
        persist()
    }

    private func loadEmbyMediaGroups(fullRendering: Bool) {
        request?.cancel()
        generation = UUID()
        let token = generation
        guard let source = selectedSource, source.kind == .emby else { return }
        let scope = AppCacheStore.scope(for: source)
        var previous = embyHome?.scope == scope ? embyHome : nil
        isLoadingEmbyHome = true
        embyHome = fullRendering ? nil : previous
        content = embyHome == nil ? .loading : .loaded([])

        request = Task { [weak self] in
            guard let self else { return }
            defer {
                if generation == token { isLoadingEmbyHome = false }
            }
            let repository = self.repository
            let cache = self.cache
            let cacheGeneration = await cache.libraryGeneration
            var displayedHome = previous
            if !fullRendering, displayedHome == nil,
               let cachedLibraries = await cache.items(scope: scope, key: "libraries:media-only") {
                var cachedGroups = [EmbyMediaGroup(id: EmbyMediaGroup.librariesID,
                                                    title: "我的媒体", items: cachedLibraries)]
                for cachedLibrary in cachedLibraries {
                    let cachedItems = await cache.items(
                        scope: scope, key: "latest:titles:\(cachedLibrary.id.localID)"
                    )
                    cachedGroups.append(EmbyMediaGroup(
                        id: cachedLibrary.id.localID, title: cachedLibrary.title,
                        items: cachedItems ?? [], isLoading: cachedItems == nil
                    ))
                }
                let cachedFeatured = await cache.items(scope: scope, key: "featured:titles")
                    ?? EmbyMediaGroup.featured(in: cachedGroups)
                guard !Task.isCancelled, source.isAccessCurrent, generation == token else { return }
                displayedHome = EmbyHome(scope: scope, groups: cachedGroups, featured: cachedFeatured)
                embyHome = displayedHome
                content = .loaded([])
            }
            do {
                let libraries = try await repository.mediaLibraries(for: source)
                try Task.checkCancellation()
                guard source.isAccessCurrent, generation == token else { return }

                var groups = [EmbyMediaGroup(id: EmbyMediaGroup.librariesID, title: "我的媒体", items: libraries)]
                groups += libraries.map { library in
                    let cached = displayedHome?.groups.first { $0.id == library.id.localID }
                    return EmbyMediaGroup(id: library.id.localID, title: library.title,
                                          items: cached?.items ?? [], isLoading: true)
                }
                if !fullRendering {
                    embyHome = EmbyHome(scope: scope, groups: groups, featured: displayedHome?.featured ?? [],
                                        featuredArtwork: displayedHome?.featuredArtwork)
                    content = .loaded([])
                    isLoadingEmbyHome = false
                }
                await cache.save(libraries, scope: scope, key: "libraries:media-only", generation: cacheGeneration, context: source.operationContext)
                var groupLoadFailed = false
                await withTaskGroup(of: (Int, EmbyMediaGroup, Bool).self) { tasks in
                    for (index, library) in libraries.enumerated() {
                        tasks.addTask {
                            var group = EmbyMediaGroup(id: library.id.localID, title: library.title, items: [])
                            do {
                                let result = try await repository.latestMediaGroup(for: source, libraryID: library.id.localID)
                                try Task.checkCancellation()
                                group.items = result.items
                                group.totalCount = result.totalCount
                                group.isLoading = false
                                await cache.save(group.items, scope: scope,
                                                 key: "latest:titles:\(library.id.localID)",
                                                 generation: cacheGeneration, context: source.operationContext)
                                return (index + 1, group, false)
                            } catch {
                                return (index + 1, group, true)
                            }
                        }
                    }
                    for await (index, group, failed) in tasks {
                        guard !Task.isCancelled, source.isAccessCurrent, generation == token else {
                            tasks.cancelAll()
                            break
                        }
                        groupLoadFailed = groupLoadFailed || failed
                        groups[index] = group
                        if !fullRendering { embyHome?.groups[index] = group }
                    }
                }
                try Task.checkCancellation()
                if groupLoadFailed { throw EmbyError.invalidResponse }

                let sampledFeatured = EmbyMediaGroup.featured(in: groups)
                await cache.save(sampledFeatured, scope: scope, key: "featured:titles", generation: cacheGeneration, context: source.operationContext)
                async let carouselPreparation = prepareCarousel(sampledFeatured, source: source, token: token, publish: !fullRendering)

                if fullRendering {
                    try Task.checkCancellation()
                    let featuredArtwork = await carouselPreparation
                    try Task.checkCancellation()
                    guard source.isAccessCurrent, generation == token else { return }
                    embyHome = EmbyHome(scope: scope, groups: groups,
                                        featured: sampledFeatured.filter { featuredArtwork[$0.id] != nil },
                                        featuredArtwork: featuredArtwork)
                    content = .loaded([])
                } else {
                    _ = await carouselPreparation
                }
            } catch {
                guard !Task.isCancelled, source.isAccessCurrent, generation == token else { return }
                embyHome = nil
                content = .failed(.message(error.localizedDescription))
                isLoadingEmbyHome = false
            }
        }
    }

    private func prepareCarousel(
        _ items: [MediaItem], source: MediaSource, token: UUID, publish: Bool
    ) async -> [MediaID: EmbyFeaturedArtwork] {
        let artwork = await MediaThumbnailLoader.shared.prepareCarouselArtwork(items, source: source)
        if publish, !Task.isCancelled, source.isAccessCurrent, generation == token, var home = embyHome {
            // Publish carousel membership and prepared images together. Incremental insertion
            // while the carousel is scrolling invalidates its layout on every finished image.
            home.featured = items.filter { artwork[$0.id]?.poster != nil }
            home.featuredArtwork = artwork
            embyHome = home
        }
        return artwork
    }

    func reload() {
        refreshGeneration += 1
        if let source = selectedSource, source.kind == .emby {
            guard source.isAccessCurrent else {
                request?.cancel(); embyResumeRequest?.cancel(); embyResumeSnapshot = nil; embyHome = nil
                content = .failed(.message(VesperLocalization.string("需要重新验证账号"))); return
            }
            reloadEmbyContinueWatching(for: source)
            loadEmbyMediaGroups(fullRendering: defaults.bool(forKey: EmbyBrowsingSettings.fullRenderingKey))
            return
        }
        embyResumeRequest?.cancel()
        embyResumeRequest = nil
        embyResumeSnapshot = nil
        request?.cancel()
        let token = UUID()
        generation = token
        isLoadingEmbyHome = false
        embyHome = nil
        guard let source = selectedSource else { content = .unselected; return }
        content = .loading
        let adapter = adapter
        request = Task { [weak self] in
            do {
                let items = try await adapter.media(in: source)
                guard !Task.isCancelled, source.isAccessCurrent, let self, self.generation == token else { return }
                self.content = .loaded(items)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, source.isAccessCurrent, let self, self.generation == token else { return }
                self.content = .failed(error as? SourceFailure ?? .message(error.localizedDescription))
            }
        }
    }

    func continueWatching(for source: MediaSource) -> [EmbyResumeEntry] {
        guard let snapshot = embyResumeSnapshot,
              snapshot.scope == AppCacheStore.scope(for: source) else { return [] }
        return snapshot.entries
    }

    func continueWatchingCount(for source: MediaSource) -> Int? {
        guard let snapshot = embyResumeSnapshot,
              snapshot.scope == AppCacheStore.scope(for: source) else { return nil }
        return snapshot.totalCount
    }

    func didClearContinueWatchingProgress(for itemID: MediaID, source: MediaSource) {
        guard source.matches(itemID), let snapshot = embyResumeSnapshot,
              snapshot.scope == AppCacheStore.scope(for: source),
              snapshot.entries.contains(where: { $0.id == itemID }) else { return }
        embyResumeSnapshot = EmbyResumeSnapshot(
            scope: snapshot.scope,
            entries: snapshot.entries.filter { $0.id != itemID },
            totalCount: snapshot.totalCount.map { max(0, $0 - 1) }
        )
    }

    private func reloadEmbyContinueWatching(for source: MediaSource) {
        embyResumeRequest?.cancel()
        let scope = AppCacheStore.scope(for: source)
        if embyResumeSnapshot?.scope != scope { embyResumeSnapshot = nil }
        embyResumeRequest = Task { [weak self] in
            guard let self, let result = try? await self.repository.resumablePlayback(for: source),
                  !Task.isCancelled, source.isAccessCurrent, let selectedSource = self.selectedSource,
                  AppCacheStore.scope(for: selectedSource) == scope else { return }
            self.embyResumeSnapshot = EmbyResumeSnapshot(scope: scope, entries: result.entries,
                                                         totalCount: result.totalCount ?? (result.hasMore ? nil : result.entries.count))
        }
    }

    private func persist() {
        guard !sourceStorageBlocked else { storageFailed = true; return }
        do {
            try snapshots.commit(SourceSnapshot(sources: sources, selectedID: selectedID))
            storageFailed = false
        } catch SourceIdentityFailure.uncertain {
            sourceStorageBlocked = true; storageFailed = true
            for source in sources where source.kind == .emby {
                accounts.authority.invalidate(source.id)
                didCommitSourceChange?(source, nil)
            }
        } catch { storageFailed = true }
    }
}
