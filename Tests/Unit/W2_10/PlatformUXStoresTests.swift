import Foundation
import SwiftUI
import XCTest
@testable import AniShelf

private actor StubDownloadCoordinator: DownloadCoordinating {
    let initialQueue: [DownloadJobSnapshot]
    private(set) var resumedIDs: [UUID] = []
    private(set) var retriedIDs: [UUID] = []

    init(queue: [DownloadJobSnapshot]) {
        self.initialQueue = queue
    }

    func snapshots() async -> AsyncStream<[DownloadJobSnapshot]> {
        let queue = initialQueue
        return AsyncStream { continuation in
            continuation.yield(queue)
            continuation.finish()
        }
    }

    func enqueue(_ request: DownloadRequest) async throws {}
    func pause(jobID: UUID) async throws {}
    func resume(jobID: UUID) async throws { resumedIDs.append(jobID) }
    func retry(jobID: UUID) async throws { retriedIDs.append(jobID) }
    func cancel(jobID: UUID) async throws {}
    func remove(jobID: UUID) async throws {}
    func restore() async throws {}
    func handleBackgroundEvents(identifier: String) async {}
}

private actor StubLibraryService: LibraryServicing {
    func works() async throws -> [LibraryWorkDTO] { [] }
    func episodes(workID: UUID) async throws -> [LibraryEpisodeDTO] { [] }
    func setFavorite(_ favorite: Bool, workID: UUID) async throws {}
    func save(progress: PlaybackProgressDTO) async throws {}
    func storageSummary() async throws -> StorageSummaryDTO {
        StorageSummaryDTO(totalOfflineBytes: 0, coverCacheBytes: 0, availableDiskBytes: 0, workSizes: [:])
    }
    func removeAsset(assetID: UUID) async throws {}
    func removeWork(workID: UUID) async throws {}
    func reconcileAssets() async throws {}
}

private struct StubMediaResolver: MediaResolving {
    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket {
        throw AppError.unsupportedMedia(reason: "stub")
    }
}

private struct StubLongSeriesSource: SourceProvider {
    let descriptor: SourceDescriptor
    let detailValue: SourceAnimeDetail

    func search(query: String, cursor: SearchCursor?) async throws -> SearchPage {
        SearchPage(sourceID: descriptor.id, items: [], nextCursor: nil, totalCount: 0)
    }

    func detail(reference: SourceAnimeReference) async throws -> SourceAnimeDetail {
        detailValue
    }

    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket {
        throw AppError.unsupportedMedia(reason: "stub")
    }
}

final class PlatformUXStoresTests: XCTestCase {
    @MainActor
    func testPlaybackPreferencesStoreDefaultsClampingPersistenceAndReset() throws {
        let suiteName = "AniShelf.PlaybackPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PlaybackPreferencesStore(defaults: defaults)
        XCTAssertEqual(store.preferences, PlaybackPreferences())
        XCTAssertEqual(store.preferences.defaultPlaybackRate, 1.0)
        XCTAssertTrue(store.preferences.autoPlayNext)
        XCTAssertEqual(store.preferences.doubleTapSeekSeconds, 10)
        XCTAssertEqual(store.preferences.longPressBoostRate, 2.0)
        XCTAssertTrue(store.preferences.gesturesEnabled)
        XCTAssertEqual(store.preferences.aspectMode, .fit)
        XCTAssertFalse(store.preferences.autoStartPiP)
        XCTAssertFalse(store.preferences.allowBackgroundAudio)
        XCTAssertTrue(store.preferences.miniPlayerEnabled)
        XCTAssertFalse(store.preferences.showStatsOverlay)

        // Verify clamping of out-of-range inputs.
        store.preferences.defaultPlaybackRate = 9.0
        XCTAssertEqual(store.preferences.defaultPlaybackRate, 3.0)
        store.preferences.defaultPlaybackRate = 0.1
        XCTAssertEqual(store.preferences.defaultPlaybackRate, 0.5)
        store.preferences.defaultPlaybackRate = .nan
        XCTAssertEqual(store.preferences.defaultPlaybackRate, 1.0)

        store.preferences.defaultPlaybackRate = 2.5
        store.preferences.doubleTapSeekSeconds = 99
        XCTAssertEqual(store.preferences.doubleTapSeekSeconds, 30)
        store.preferences.longPressBoostRate = 5.0
        XCTAssertEqual(store.preferences.longPressBoostRate, 3.0)
        store.preferences.aspectMode = .ratio16x9
        store.preferences.autoStartPiP = true
        store.preferences.allowBackgroundAudio = true

        // Reload from UserDefaults and verify roundtrip persistence.
        let reloaded = PlaybackPreferencesStore(defaults: defaults)
        XCTAssertEqual(reloaded.preferences.defaultPlaybackRate, 2.5)
        XCTAssertEqual(reloaded.preferences.doubleTapSeekSeconds, 30)
        XCTAssertEqual(reloaded.preferences.longPressBoostRate, 3.0)
        XCTAssertEqual(reloaded.preferences.aspectMode, .ratio16x9)
        XCTAssertTrue(reloaded.preferences.autoStartPiP)
        XCTAssertTrue(reloaded.preferences.allowBackgroundAudio)

        reloaded.resetToDefaults()
        XCTAssertEqual(reloaded.preferences, PlaybackPreferences())
        XCTAssertEqual(PlaybackPreferencesStore(defaults: defaults).preferences, PlaybackPreferences())

        // In-memory mode (`defaults == nil`) never leaks to UserDefaults.
        let isolated = PlaybackPreferencesStore(defaults: nil)
        isolated.preferences.defaultPlaybackRate = 1.75
        XCTAssertEqual(isolated.preferences.defaultPlaybackRate, 1.75)
        XCTAssertEqual(PlaybackPreferencesStore(defaults: nil).preferences.defaultPlaybackRate, 1.0)
    }

    @MainActor
    func testWatchlistStoreLifecyclePersistenceAndSecurityValidation() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fileURL = folder.appending(path: "Watchlist.v1.json")

        let store = WatchlistStore(fileURL: fileURL)
        let safeCover = URL(string: "https://images.example.org/poster.jpg")
        let queryCover = URL(string: "https://images.example.org/poster.jpg?width=300")
        let insecureDetail = URL(string: "http://example.org/show/1")

        let validItem = WatchlistItem(
            canonicalID: "canon-1",
            sourceID: "lzizy",
            sourceAnimeID: "101",
            detailURL: insecureDetail,
            title: "星海旅人",
            coverURL: safeCover,
            year: 2026,
            seasonNumber: 1,
            remarks: "更新至第12集",
            status: .watching
        )
        XCTAssertTrue(store.toggle(validItem))
        XCTAssertTrue(store.contains(sourceID: "lzizy", sourceAnimeID: "101"))
        XCTAssertTrue(store.contains(canonicalID: "canon-1"))
        XCTAssertEqual(store.item(sourceID: "lzizy", sourceAnimeID: "101")?.coverURL, safeCover)
        // Non-HTTPS detailURL must be stripped by PersistenceMetadata.cover.
        XCTAssertNil(store.item(sourceID: "lzizy", sourceAnimeID: "101")?.detailURL)

        store.setStatus(.completed, sourceID: "lzizy", sourceAnimeID: "101")
        XCTAssertEqual(store.item(sourceID: "lzizy", sourceAnimeID: "101")?.status, .completed)

        // Query-bearing coverURL must be stripped; URL-as-title must be rejected outright.
        let queryItem = WatchlistItem(
            canonicalID: "canon-2",
            sourceID: "lzizy",
            sourceAnimeID: "102",
            title: "第二部",
            coverURL: queryCover
        )
        store.upsert(queryItem)
        XCTAssertNil(store.item(sourceID: "lzizy", sourceAnimeID: "102")?.coverURL)

        let updated = store.items.map(\.updatedAt)
        store.refreshPoster(for: queryItem.reference, url: safeCover)
        store.refreshPoster(for: queryItem.reference, url: queryCover)
        XCTAssertEqual(store.item(sourceID: "lzizy", sourceAnimeID: "102")?.coverURL, safeCover)
        XCTAssertEqual(store.items.map(\.updatedAt), updated)

        let rejected = WatchlistItem(
            canonicalID: "canon-bad",
            sourceID: "lzizy",
            sourceAnimeID: "999",
            title: "https://example.org/evil"
        )
        XCTAssertFalse(store.toggle(rejected))
        XCTAssertFalse(store.contains(sourceID: "lzizy", sourceAnimeID: "999"))

        // Reload from disk and verify persistence.
        let reloaded = WatchlistStore(fileURL: fileURL)
        XCTAssertEqual(reloaded.items.count, 2)
        XCTAssertEqual(reloaded.item(sourceID: "lzizy", sourceAnimeID: "101")?.status, .completed)

        XCTAssertFalse(reloaded.toggle(validItem))
        XCTAssertFalse(reloaded.contains(sourceID: "lzizy", sourceAnimeID: "101"))
        reloaded.clearAll()
        XCTAssertTrue(reloaded.items.isEmpty)
        XCTAssertTrue(WatchlistStore(fileURL: fileURL).items.isEmpty)
    }

    @MainActor
    func testLocalHistoryJSONPersistenceLegacyMigrationCapAndEpisodeProgress() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fileURL = folder.appending(path: "WatchHistory.v1.json")

        let suiteName = "AniShelf.HistoryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Seed legacy UserDefaults entry (`recentStreams.v1`) before first JSON load.
        let legacyEntry = RecentStream(
            sourceID: "lzizy",
            sourceAnimeID: "legacy-1",
            title: "旧记录番剧",
            routeID: "main",
            episodeID: "ep-1",
            episodeTitle: "第1集",
            position: 120,
            duration: 1440,
            watchedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        defaults.set(try JSONEncoder().encode([legacyEntry]), forKey: "recentStreams.v1")

        let history = LocalHistory(defaults: defaults, fileURL: fileURL)
        XCTAssertEqual(history.streams.count, 1)
        XCTAssertEqual(history.streams.first?.title, "旧记录番剧")
        let migratedProgress = try XCTUnwrap(
            history.progress(sourceID: "lzizy", sourceAnimeID: "legacy-1", routeID: "main", episodeID: "ep-1")
        )
        XCTAssertEqual(migratedProgress.position, 120)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        // Record multiple episodes for one anime and verify per-episode progress lookup.
        let workID = UUID()
        let ep1 = LibraryEpisodeDTO(
            id: UUID(), workID: workID, sourceID: "lzizy", sourceAnimeID: "show-1",
            routeID: "r1", routeName: "线路1", episodeID: "1", title: "第1集",
            episodeNumber: 1, asset: nil, progress: nil
        )
        let ep2 = LibraryEpisodeDTO(
            id: UUID(), workID: workID, sourceID: "lzizy", sourceAnimeID: "show-1",
            routeID: "r1", routeName: "线路1", episodeID: "2", title: "第2集",
            episodeNumber: 2, asset: nil, progress: nil
        )
        history.record(ep1, title: "连载番剧", position: 1435, duration: 1440)
        history.record(ep2, title: "连载番剧", position: 300, duration: 1440)

        let p1 = try XCTUnwrap(history.progress(sourceID: "lzizy", sourceAnimeID: "show-1", routeID: "r1", episodeID: "1"))
        let p2 = try XCTUnwrap(history.progress(sourceID: "lzizy", sourceAnimeID: "show-1", routeID: "r1", episodeID: "2"))
        XCTAssertTrue(p1.isCompleted)
        XCTAssertFalse(p2.isCompleted)
        XCTAssertEqual(p2.position, 300)

        // Verify 200-work cap.
        for index in 1...210 {
            let episode = LibraryEpisodeDTO(
                id: UUID(), workID: UUID(), sourceID: "lzizy", sourceAnimeID: "anime-\(index)",
                routeID: "r1", routeName: "线路1", episodeID: "1", title: "第1集",
                episodeNumber: 1, asset: nil, progress: nil
            )
            history.record(episode, title: "番剧 \(index)", position: 60, duration: 1200)
        }
        XCTAssertEqual(history.streams.count, 200)
        XCTAssertEqual(history.streams.first?.sourceAnimeID, "anime-210")

        // Reload from JSON and verify clearAllStreams.
        let reloaded = LocalHistory(defaults: nil, fileURL: fileURL)
        XCTAssertEqual(reloaded.streams.count, 200)
        XCTAssertNotNil(reloaded.progress(sourceID: "lzizy", sourceAnimeID: "show-1", routeID: "r1", episodeID: "2"))

        reloaded.clearAllStreams()
        XCTAssertTrue(reloaded.streams.isEmpty)
        XCTAssertTrue(reloaded.episodeProgress.isEmpty)
        XCTAssertTrue(LocalHistory(defaults: nil, fileURL: fileURL).streams.isEmpty)
    }

    @MainActor
    func testSceneRouterMiniPlayerLifecycleAndSourceDetailRouteContinuity() {
        let router = SceneRouter()
        router.openPlayer(episodeID: "ep-3", sourceID: "lzizy", routeID: "main")
        XCTAssertTrue(router.isPlayerPresented)
        XCTAssertFalse(router.isMiniPlayerVisible)

        router.minimizePlayer()
        XCTAssertFalse(router.isPlayerPresented)
        XCTAssertTrue(router.isMiniPlayerVisible)
        XCTAssertEqual(router.selectedEpisodeID, "ep-3")
        XCTAssertEqual(router.selectedSourceID, "lzizy")
        XCTAssertEqual(router.selectedRouteID, "main")

        router.expandPlayer()
        XCTAssertTrue(router.isPlayerPresented)
        XCTAssertFalse(router.isMiniPlayerVisible)

        router.dismissPlayer()
        XCTAssertFalse(router.isPlayerPresented)
        XCTAssertFalse(router.isMiniPlayerVisible)

        let ref = SourceAnimeReference(sourceID: "lzizy", sourceAnimeID: "42", detailURL: nil)
        let route = ShellRoute.sourceDetail(ref, canonicalID: "canon-42", title: "星海")
        router.selectTab(.library)
        router.openDetail(route)
        XCTAssertEqual(router.navigationPath, [route])
        XCTAssertEqual(router.selectedSourceID, "lzizy")
        XCTAssertEqual(router.selectedAggregatedGroupID, "canon-42")

        for mode in [DuoLayoutMode.regularSplit, .halfFoldedVerticalSplit, .compactSingleColumn] {
            router.handleLayoutChange(mode)
            XCTAssertEqual(router.path(for: .library), [route])
        }
    }

    @MainActor
    func testDownloadsViewModelGroupingWorkSummariesAndBatchActions() async {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        func makeJob(
            canonical: String,
            title: String,
            ep: Double,
            state: DownloadState,
            progress: Double
        ) -> DownloadJobSnapshot {
            DownloadJobSnapshot(
                id: UUID(),
                canonicalAnimeID: canonical,
                animeTitle: title,
                sourceID: "lzizy",
                sourceName: "量子",
                routeID: "main",
                routeName: "直链",
                episodeID: String(Int(ep)),
                episodeTitle: "第\(Int(ep))集",
                episodeNumber: ep,
                state: state,
                progress: progress,
                downloadedBytes: 100,
                expectedBytes: 200,
                retryCount: 0,
                errorMessage: state == .failed ? "timeout" : nil,
                updatedAt: now,
                createdAt: now.addingTimeInterval(ep),
                assetType: .directMP4
            )
        }

        let pausedJob = makeJob(canonical: "work-a", title: "番剧A", ep: 1, state: .paused, progress: 0.4)
        let completedJob = makeJob(canonical: "work-a", title: "番剧A", ep: 2, state: .completed, progress: 1.0)
        let failedJob = makeJob(canonical: "work-b", title: "番剧B", ep: 1, state: .failed, progress: 0.2)
        let missingJob = makeJob(canonical: "work-b", title: "番剧B", ep: 2, state: .missing, progress: 0.0)

        let coordinator = StubDownloadCoordinator(queue: [pausedJob, completedJob, failedJob, missingJob])
        let model = DownloadsViewModel(
            coordinator: coordinator,
            library: StubLibraryService(),
            playback: PlaybackSession(),
            sources: SourceRegistry()
        )
        await model.observe()

        XCTAssertEqual(model.groupingMode, .byStatus)
        model.groupingMode = .byWork
        XCTAssertEqual(model.groupingMode, .byWork)

        XCTAssertEqual(model.resumableIDs, [pausedJob.id])
        XCTAssertEqual(Set(model.retryableIDs), Set([failedJob.id, missingJob.id]))

        let summaries = model.workSummaries
        XCTAssertEqual(summaries.count, 2)
        let summaryA = try? XCTUnwrap(summaries.first { $0.id == "work-a" })
        XCTAssertEqual(summaryA?.completedCount, 1)
        XCTAssertEqual(summaryA?.totalCount, 2)
        XCTAssertEqual(summaryA?.aggregateProgress ?? -1, 0.7, accuracy: 0.001)

        await model.resumeAll()
        await model.retryAllFailed()
        let resumed = await coordinator.resumedIDs
        let retried = await coordinator.retriedIDs
        XCTAssertEqual(resumed, [pausedJob.id])
        XCTAssertEqual(Set(retried), Set([failedJob.id, missingJob.id]))
    }

    @MainActor
    func testAnimeDetailViewModelEpisodeSortingAnd50EpisodeChunking() async throws {
        let baseURL = try XCTUnwrap(URL(string: "https://example.org"))
        let ref = SourceAnimeReference(sourceID: "lzizy", sourceAnimeID: "long-1", detailURL: nil)
        let episodes = (1...120).map { number in
            SourceEpisodeReference(
                sourceID: "lzizy",
                sourceAnimeID: "long-1",
                routeID: "main",
                episodeID: String(number),
                episodeNumber: Double(number),
                title: "第\(number)集",
                rawURL: "https://example.org/ep/\(number).m3u8",
                isDirectMedia: true
            )
        }
        let route = AnimeRoute(id: "main", name: "直链", subtitleTag: nil, isWebShareOnly: false, episodes: episodes)
        let detail = SourceAnimeDetail(
            reference: ref,
            title: "百集长番",
            alternateTitles: [],
            synopsis: nil,
            coverURL: nil,
            year: 2026,
            seasonNumber: 1,
            workKind: .tv,
            routes: [route]
        )
        let descriptor = SourceDescriptor(
            id: "lzizy",
            displayName: "测试站",
            baseURL: baseURL,
            imageBaseURL: nil,
            apiBaseURL: nil,
            allowedHosts: ["example.org"],
            capabilities: [.search, .detail, .directMedia, .onlinePlay, .offlineHLS],
            isEnabled: true,
            priority: 10,
            isBuiltIn: true,
            ruleVersion: "1",
            supportsConfigurableDomain: false
        )
        let registry = SourceRegistry()
        await registry.register(StubLongSeriesSource(descriptor: descriptor, detailValue: detail))

        let router = SceneRouter()
        let history = LocalHistory(defaults: nil, fileURL: nil)
        let ep75 = LibraryEpisodeDTO(
            id: UUID(), workID: UUID(), sourceID: "lzizy", sourceAnimeID: "long-1",
            routeID: "main", routeName: "直链", episodeID: "75", title: "第75集",
            episodeNumber: 75, asset: nil, progress: nil
        )
        history.record(ep75, title: "百集长番", position: 420, duration: 1440)

        let playback = PlaybackSession(history: history)
        let searchModel = SearchViewModel(router: router, search: registry, history: history)
        let watchlist = WatchlistStore(fileURL: nil)
        let detailModel = AnimeDetailViewModel(
            search: searchModel,
            sources: registry,
            resolver: StubMediaResolver(),
            downloads: StubDownloadCoordinator(queue: []),
            library: StubLibraryService(),
            playback: playback,
            watchlist: watchlist
        )

        let target = AnimeDetailViewModel.StandaloneTarget(reference: ref, canonicalID: "canon-long", title: "百集长番")
        await detailModel.observeStandalone(target)

        XCTAssertEqual(detailModel.episodeChunks.map(\.label), ["1-50", "51-100", "101-120"])
        // Auto-selects chunk containing last-watched episode 75 (index 74 -> chunk 1).
        XCTAssertEqual(detailModel.selectedChunkIndex, 1)
        XCTAssertEqual(detailModel.visibleEpisodes.count, 50)
        XCTAssertEqual(detailModel.visibleEpisodes.first?.episodeID, "51")
        XCTAssertEqual(detailModel.primaryPlayAction?.episode.episodeID, "75")
        XCTAssertEqual(detailModel.primaryPlayAction?.title, "继续观看 · 第75集")

        // Flip to descending order: chunk labels invert and episode 75 moves to index 45 -> chunk 0.
        detailModel.episodeSortAscending = false
        XCTAssertEqual(detailModel.episodeChunks.map(\.label), ["120-71", "70-21", "20-1"])
        XCTAssertEqual(detailModel.selectedChunkIndex, 0)
        XCTAssertEqual(detailModel.visibleEpisodes.first?.episodeID, "120")

        // Toggle watchlist from standalone detail.
        XCTAssertFalse(detailModel.isInWatchlist)
        detailModel.toggleWatchlist()
        XCTAssertTrue(detailModel.isInWatchlist)
        XCTAssertTrue(watchlist.contains(sourceID: "lzizy", sourceAnimeID: "long-1"))
    }
}
