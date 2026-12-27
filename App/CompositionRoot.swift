import Foundation
import OSLog
import SwiftData
import Synchronization

@MainActor
final class CompositionRoot {
    let router = SceneRouter()
    let playback: PlaybackSession
    let http = SiteHTTPClient()
    let network = NetworkMonitor()
    let vault: any SessionVault
    let webPool = WebSessionPool.shared
    let bridge: CookieBridge
    let challenges = ChallengeCoordinator()
    let sessions: AccountSessions
    let access: SiteAccess
    let database: ModelContainer
    let repository: SwiftDataLibraryRepository
    let jobs: DownloadJobStore
    let accounts: SiteAccountStore
    let catalog: RuleCatalog
    let matcher = AnimeMatcher()
    let sources: SourceRegistry
    let resolver: MediaResolver
    let hls = RoutedHLSDownloads()
    let files: DirectFileDownloadEngine
    let downloads: DownloadCoordinator
    let assets: OfflineAssetStore
    let covers: CoverCache
    let storage: StorageManager
    let library: LibraryService
    let playbackPreferences: PlaybackPreferencesStore
    let watchlist: WatchlistStore
    let libraryModel: LibraryViewModel
    let searchModel: SearchViewModel
    private(set) var detailModel: AnimeDetailViewModel
    let downloadsModel: DownloadsViewModel
    let settingsModel: SettingsViewModel
    let testing: Bool

    private static let preferencesKey = "downloadConfiguration.v1"
    private var pending: [ChallengeRequest] = []
    private var listener: Task<Void, Never>?
    private var lastRules: [DeclarativeRule]?

    init(process: ProcessInfo = .processInfo) throws {
        let isolated = process.arguments.contains("-uitesting") || process.environment["XCTestConfigurationFilePath"] != nil
        testing = isolated
        let paths: LibraryPaths
        if isolated {
            let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            paths = LibraryPaths(library: folder)
            vault = InMemoryCredentialVault()
        } else {
            paths = LibraryPaths()
            vault = KeychainCredentialVault()
        }
        database = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: isolated)
        repository = SwiftDataLibraryRepository(modelContainer: database)
        jobs = DownloadJobStore(modelContainer: database)
        accounts = SiteAccountStore(modelContainer: database)
        catalog = RuleCatalog(directory: paths.support.appending(path: "Rules"))
        bridge = CookieBridge(pool: webPool)
        let transport: any SiteHTTPClientProtocol
        if isolated { transport = OfflineTestClient() } else { transport = http }
        let profile = ConfiguredGiriProfile(catalog: catalog, client: transport)
        sessions = AccountSessions(catalog: catalog, store: accounts, profiles: [profile], vault: vault,
                                   bridge: bridge) { [vault, accounts] scope, cookies in
            guard let id = UUID(uuidString: scope.accountID),
                  try await accounts.credentialScope(id: id) == scope else { throw AppError.cancelled }
            let previous = try await vault.loadSession(for: scope)
            let generation = previous?.snapshot.generation ?? 0
            guard generation < Int.max else { throw AppError.persistenceFailed(reason: "会话版本异常") }
            let snapshot = SessionSnapshot(scope: scope, generation: generation + 1, cookies: cookies,
                bearerToken: previous?.snapshot.bearerToken, expiresAt: cookies.compactMap(\.expiresDate).min(),
                validatedAt: Date())
            try await vault.saveSession(StoredSession(snapshot: snapshot, refreshToken: previous?.refreshToken), for: scope)
        }
        access = SiteAccess(sessions: sessions, challenges: challenges)
        sources = SourceRegistry(catalog: catalog, client: transport, matcher: matcher, access: access)
        resolver = MediaResolver(registry: sources, validator: MediaValidator(client: transport))
        assets = OfflineAssetStore(paths: paths)
        storage = StorageManager(store: assets)
        covers = CoverCache(paths: paths, client: transport)
        // LibraryService owns the reconciler and its removal lock. Never run a second
        // reconciler alongside the lazy first read of the library.
        library = LibraryService(repository: repository, covers: covers)
        playbackPreferences = PlaybackPreferencesStore(defaults: isolated ? nil : .standard)
        watchlist = WatchlistStore(fileURL: isolated ? nil : paths.support.appending(path: "Watchlist.v1.json"))
        let history = LocalHistory(
            defaults: isolated ? nil : .standard,
            fileURL: isolated ? nil : paths.support.appending(path: "WatchHistory.v1.json")
        )
        playback = PlaybackSession(
            library: library,
            assetRoot: paths.support,
            cookieBridge: bridge,
            history: history,
            preferencesStore: playbackPreferences,
            covers: covers,
            enableSystemMediaIntegration: !isolated
        ) {
            [sources, resolver] episode in
            guard let source = await sources.provider(for: episode.sourceID) else {
                throw AppError.sourceUnavailable(sourceID: episode.sourceID, reason: "来源已停用")
            }
            let detail = try await source.detail(reference: SourceAnimeReference(sourceID: episode.sourceID,
                sourceAnimeID: episode.sourceAnimeID, detailURL: nil))
            guard let ref = detail.routes.first(where: { $0.id == episode.routeID })?.episodes.first(where: {
                $0.id == [episode.sourceID, episode.sourceAnimeID, episode.routeID, episode.episodeID]
            }) else { throw AppError.ruleOutdated(sourceID: episode.sourceID) }
            return try await resolver.resolve(episode: ref, intent: .preview)
        }
        let preferences = isolated ? nil : UserDefaults.standard.data(forKey: Self.preferencesKey)
        let configuration = preferences.flatMap { try? JSONDecoder().decode(DownloadConfiguration.self, from: $0) }
            ?? DownloadConfiguration()
        files = DirectFileDownloadEngine(configuration: isolated ? .ephemeral : nil, root: paths.support)
        let engines: [any TransferEngine] = isolated ? [] : [hls, files]
        downloads = DownloadCoordinator(resolver: resolver, repository: repository, engines: engines,
            configuration: configuration, sessions: access,
            scopeForSource: { [access] in access.downloadScope(for: $0) }, registry: sources,
            failureStore: .init(directory: paths.support.appending(path: "DownloadFailures", directoryHint: .isDirectory)),
            network: { [network] in
                if isolated { return AsyncStream { $0.finish() } }
                return await network.updates()
            })
        libraryModel = LibraryViewModel(
            service: library,
            playback: playback,
            sources: sources,
            resolver: resolver,
            watchlist: watchlist
        )
        searchModel = SearchViewModel(router: router, search: sources, history: history)
        detailModel = AnimeDetailViewModel(
            search: searchModel,
            sources: sources,
            resolver: resolver,
            downloads: downloads,
            library: library,
            playback: playback,
            watchlist: watchlist
        )
        downloadsModel = DownloadsViewModel(coordinator: downloads, library: library, playback: playback, sources: sources)
        settingsModel = SettingsViewModel(
            sessions: sessions,
            library: library,
            downloads: configuration,
            playbackPreferences: playbackPreferences,
            history: history
        ) { value in
            guard !isolated, let data = try? JSONEncoder().encode(value) else { return }
            UserDefaults.standard.set(data, forKey: Self.preferencesKey)
        }
        guard !isolated else { return }
        DeviceLog.shared.record(.launch)
        listener = Task { [weak self, challenges] in
            for await request in await challenges.requests() {
                guard let self, !Task.isCancelled else { return }
                self.pending.append(request)
                self.presentNextChallenge()
            }
        }
        Task { [weak self] in
            guard let self else { return }
            await self.refreshRules()
            do { try await self.library.reconcileAssets() }
            catch { Logger().error("Library reconciliation failed; retry on the next library read") }
            do { try await self.downloads.reconcileOnLaunch() }
            catch { self.downloadsModel.notice = "无法恢复下载，请解锁设备后重新打开下载中心。" }
        }
    }

    deinit { listener?.cancel() }

    func refreshRules() async {
        let rules = try? await catalog.rules()
        await sources.refresh()
        await access.refreshDownloadScopes()
        guard !Task.isCancelled else { return }
        defer { lastRules = rules }
        guard lastRules != nil, lastRules != rules else { return }
        // Detail caches by anime ID, which can survive a domain or account-origin change.
        detailModel.cancelPlaybackRequest()
        detailModel = AnimeDetailViewModel(
            search: searchModel,
            sources: sources,
            resolver: resolver,
            downloads: downloads,
            library: library,
            playback: playback,
            watchlist: watchlist
        )
        if !router.searchQuery.isEmpty { searchModel.synchronizeQuery(force: true) }
    }

    func presentNextChallenge() {
        guard router.activeChallenge == nil, !pending.isEmpty else { return }
        router.activeChallenge = pending.removeFirst()
    }
}

private struct OfflineTestClient: SiteHTTPClientProtocol {
    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        throw AppError.networkUnavailable
    }
}

/// AccountSessions owns the authoritative SessionBroker per account. A second broker
/// would retain a stale password generation after a settings edit or logout.
@MainActor
final class SiteAccess: SessionProviding {
    private let sessions: AccountSessions
    private let challenges: ChallengeCoordinator
    private nonisolated let downloadScopes = Mutex<[String: SessionScope]>([:])
    private var pending: [UUID: SessionScope] = [:]
    private var forwarding: Set<SessionScope> = []
    private var refreshing = 0

    init(sessions: AccountSessions, challenges: ChallengeCoordinator) {
        self.sessions = sessions
        self.challenges = challenges
    }

    nonisolated func downloadScope(for sourceID: String) -> SessionScope? {
        downloadScopes.withLock { $0[sourceID] }
    }

    func refreshDownloadScopes() async {
        refreshing += 1
        let version = refreshing
        var scopes: [String: SessionScope] = [:]
        do {
            let rules = try await sessions.catalog.rules()
            let accounts = try await sessions.store.accounts()
            for rule in rules where rule.enabled && sessions.profile(for: rule.id) != nil {
                let origin = try rule.accountOrigin()
                let rows = accounts.filter { $0.sourceID == rule.id && $0.origin == origin }
                if rows.count == 1, let row = rows.first, row.autoReloginEnabled && row.savePasswordEnabled {
                    scopes[rule.id] = row.credentialScope
                }
            }
        } catch { scopes.removeAll() }
        guard version == refreshing else { return }
        downloadScopes.withLock { $0 = scopes }
    }

    func scope(for descriptor: SourceDescriptor) async throws -> SessionScope? {
        guard let rule = try await sessions.catalog.rules().first(where: { $0.id == descriptor.id }),
              rule.enabled, URL(string: rule.baseURL) == descriptor.baseURL else { throw AppError.cancelled }
        let origin = try rule.accountOrigin()
        let rows = try await sessions.store.accounts().filter { $0.sourceID == descriptor.id && $0.origin == origin }
        guard rows.count <= 1 else { throw AppError.permissionDenied(sourceID: descriptor.id) }
        return rows.first?.credentialScope
    }

    func snapshot(for scope: SessionScope?) async throws -> SessionSnapshot? {
        guard let scope else { return nil }
        do { return try await session(for: scope) }
        catch AppError.loginRequired { return nil }
    }

    func session(for scope: SessionScope) async throws -> SessionSnapshot {
        do { return try await sessions.session(for: scope) }
        catch AppError.verificationRequired(let id, let url) {
            forwardVerification(scope)
            throw AppError.verificationRequired(sourceID: id, url: url)
        }
    }

    func refresh(for scope: SessionScope, failedGeneration: Int) async throws -> SessionSnapshot {
        do { return try await sessions.refresh(for: scope, failedGeneration: failedGeneration) }
        catch AppError.verificationRequired(let id, let url) {
            forwardVerification(scope)
            throw AppError.verificationRequired(sourceID: id, url: url)
        }
    }

    func logout(scope: SessionScope) async throws {
        try await sessions.logout(scope: scope)
        await refreshDownloadScopes()
    }

    // Only unattended failures are forwarded. Interactive probes already have their
    // own scoped sheet in AccountEditorView. Preserve the original waiter and scope.
    private func forwardVerification(_ scope: SessionScope) {
        let context = sessions.context(for: scope)
        guard context.needsVerification, !pending.values.contains(scope), forwarding.insert(scope).inserted else { return }
        Task {
            defer { forwarding.remove(scope) }
            let stream = await context.challenges.requests()
            // After a cancelled verification the breaker still rejects login but emits
            // no further requests. Do not leave an observer waiting for a future editor.
            let observer = Task {
                for await request in stream {
                    guard !Task.isCancelled, context.needsVerification else { return }
                    do {
                        try await present(request, scope: scope)
                        context.needsVerification = false
                        context.failure = nil
                        await context.challenges.complete(id: request.id, result: .success(()))
                    } catch {
                        await context.challenges.complete(id: request.id, result: .failure(.cancelled))
                    }
                    return
                }
            }
            // Limit only the wait for the broker event, never the user's time in WebKit.
            let timeout = Task {
                try await Task.sleep(for: .seconds(5))
                if !pending.values.contains(scope) { observer.cancel() }
            }
            await observer.value
            timeout.cancel()
        }
    }

    func requestChallenge(_ descriptor: SourceDescriptor, url: URL, scope: SessionScope?) {
        guard HostValidator.sameOrigin(url, descriptor.baseURL) else { return }
        let request = ChallengeRequest(id: UUID(), sourceID: descriptor.id, sourceName: descriptor.displayName,
            challengeURL: url, reason: "请完成站点验证后重试。")
        Task {
            do {
                let target = try await challengeScope(for: request)
                guard scope == nil || target == scope else { return }
                try await present(request, scope: target)
            } catch { return }
        }
    }

    private func present(_ request: ChallengeRequest, scope: SessionScope) async throws {
        guard !pending.values.contains(scope), WebOrigin.permits(request.challengeURL, for: scope) else {
            throw AppError.cancelled
        }
        pending[request.id] = scope
        defer { pending[request.id] = nil }
        try await challenges.requestVerification(request)
    }

    /// Download links have no account ID. Resolve only an unambiguous current origin,
    /// and persist a guest scope before opening WebKit so logout can clean it later.
    func challengeScope(for request: ChallengeRequest) async throws -> SessionScope {
        guard request.sourceID != LziSource.defaultDescriptor.id else { throw AppError.cancelled }
        try sessions.beginEditing()
        defer { sessions.endEditing() }
        guard let rule = try await sessions.catalog.rules().first(where: { $0.id == request.sourceID }),
              rule.enabled, let base = URL(string: rule.baseURL), HostValidator.sameOrigin(base, request.challengeURL)
        else { throw AppError.cancelled }
        let origin = try rule.accountOrigin()
        let rows = try await sessions.store.accounts().filter { $0.sourceID == rule.id && $0.origin == origin }
        guard rows.count <= 1 else { throw AppError.cancelled }
        if let expected = pending[request.id], rows.first?.credentialScope != expected { throw AppError.cancelled }
        if let row = rows.first { return row.credentialScope }
        let guest = SiteAccountDTO(id: UUID(), sourceID: rule.id, displayName: rule.displayName, origin: origin,
            username: "", authMethod: sessions.profile(for: rule.id)?.method ?? .webView, savePasswordEnabled: false,
            autoReloginEnabled: false, allowLockedBackgroundRelogin: false, sessionStatus: .guest, lastVerifiedAt: nil)
        try await sessions.store.save(guest)
        return guest.credentialScope
    }

    func acceptWeb(_ scope: SessionScope, cookies: [StoredCookieDTO]) async throws {
        try sessions.beginEditing()
        defer { sessions.endEditing() }
        try await sessions.checkOrigin(scope)
        try await sessions.updateNative(scope, cookies)
    }
}
