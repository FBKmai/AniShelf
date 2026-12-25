import Foundation
import Observation

// The base contract cannot distinguish active transfers or opt in to the removal ledger.
// Require those capabilities explicitly rather than silently discarding saved progress.
protocol LibraryScreenServicing: LibraryServicing {
    var covers: CoverCache { get }
    func works(sort: LibrarySort, filter: LibraryFilter) async throws -> [LibraryWorkDTO]
    func removeAsset(assetID: UUID, keepProgress: Bool) async throws
    func removeWork(workID: UUID, keepProgress: Bool) async throws
}

extension LibraryService: LibraryScreenServicing {}

extension LibraryEpisodeDTO {
    var playableAsset: OfflineAssetDescriptor? {
        guard let asset, !asset.isMissing, asset.isPlayableOffline else { return nil }
        return asset
    }

    var watchedFraction: Double {
        guard let progress else { return 0 }
        if progress.isCompleted { return 1 }
        guard progress.durationSeconds.isFinite, progress.durationSeconds > 0,
              progress.positionSeconds.isFinite else { return 0 }
        return min(1, max(0, progress.positionSeconds / progress.durationSeconds))
    }
}

struct LibraryWatchStatus {
    let fraction: Double
    let next: LibraryEpisodeDTO?

    init(work: LibraryWorkDTO, episodes: [LibraryEpisodeDTO]) {
        let count = max(work.knownEpisodeCount, episodes.count)
        fraction = count == 0 ? 0 : episodes.reduce(0) { $0 + $1.watchedFraction } / Double(count)

        // Episode IDs alone are not unique across sources and routes.
        let playable = episodes.filter { $0.playableAsset != nil }
        let last = playable.filter { $0.progress != nil }.max {
            ($0.progress?.lastPlayedAt ?? .distantPast) < ($1.progress?.lastPlayedAt ?? .distantPast)
        } ?? playable.first { $0.episodeID == work.lastWatchedEpisodeID }
        if let last, last.progress?.isCompleted == true {
            let following = playable.drop { $0.id != last.id }.dropFirst()
            next = following.first {
                $0.sourceID == last.sourceID && $0.routeID == last.routeID && $0.progress?.isCompleted != true
            } ?? playable.first { $0.progress?.isCompleted != true } ?? last
        } else {
            next = last
        }
    }
}

enum LibrarySection: String, CaseIterable, Identifiable {
    case offline = "离线番库"
    case watchlist = "追番收藏"
    var id: String { rawValue }
}

/// One instance per scene, shared by the library tab and its ShellRoute.work destination.
@MainActor
@Observable
final class LibraryViewModel {
    struct Listing: Hashable {
        let filter: LibraryFilter
        let sort: LibrarySort
        let revision: Int
    }

    private let service: any LibraryScreenServicing
    private let playback: PlaybackSession
    private let sources: SourceRegistry?
    private let resolver: (any MediaResolving)?
    var history: LocalHistory { playback.history }
    let watchlist: WatchlistStore
    let covers: CoverCache
    var section: LibrarySection = .offline
    var keyword = ""
    var filter: LibraryFilter = .all
    var sort: LibrarySort = .recentlyWatched
    private(set) var works: [LibraryWorkDTO] = []
    private(set) var storage: StorageSummaryDTO?
    private(set) var storageUnavailable = false
    private(set) var watchStatus: [UUID: LibraryWatchStatus] = [:]
    private(set) var revision = 0
    private(set) var loadError: String?
    private(set) var listingError: String?
    private(set) var isDeleting = false
    private(set) var startingEpisodeID: UUID?
    private var results: [LibraryWorkDTO] = []
    private var loadedListing: Listing?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    init(service: any LibraryScreenServicing, playback: PlaybackSession, sources: SourceRegistry? = nil,
         resolver: (any MediaResolving)? = nil, watchlist: WatchlistStore? = nil) {
        self.sources = sources
        self.resolver = resolver
        self.service = service
        self.playback = playback
        self.watchlist = watchlist ?? WatchlistStore()
        covers = service.covers
    }

    var isBusy: Bool { isDeleting || startingEpisodeID != nil || resumingStream != nil }
    var listing: Listing { Listing(filter: filter, sort: sort, revision: revision) }
    private var usesCatalog: Bool { filter == .all && sort == .recentlyWatched }
    var isFiltering: Bool { !usesCatalog && loadedListing != listing }

    var visibleWorks: [LibraryWorkDTO] {
        let items = usesCatalog ? works : results
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return items }
        return items.filter { work in
            work.title.localizedStandardContains(query)
                || work.alternateTitles.contains { $0.localizedStandardContains(query) }
                || work.sourceIDs.contains { $0.localizedStandardContains(query) }
        }
    }

    func size(of work: LibraryWorkDTO) -> Int64 {
        storage?.workSizes[work.id] ?? work.totalSizeBytes
    }

    // The two panes can appear simultaneously. Do not cancel a shared read on a fold or push.
    func refresh() async {
        guard !isDeleting else { return }
        if let refreshTask { return await refreshTask.value }
        let task = Task {
            await self.reloadCatalog()
            self.refreshTask = nil
        }
        refreshTask = task
        await task.value
    }

    private func reloadCatalog() async {
        await playback.waitForPendingWrites()
        do {
            let catalog = try await service.works()
            works = catalog
            loadError = nil
            revision += 1
            let ids = Set(catalog.map(\.id))
            watchStatus = watchStatus.filter { ids.contains($0.key) }
            // Keep filesystem accounting and resume metadata off the first poster render.
            var status: [UUID: LibraryWatchStatus] = [:]
            for work in catalog where work.lastWatchedAt != nil || work.lastWatchedEpisodeID != nil {
                if let rows = try? await episodes(for: work.id) {
                    status[work.id] = LibraryWatchStatus(work: work, episodes: rows)
                }
            }
            watchStatus = status
            storage = try? await service.storageSummary()
            storageUnavailable = storage == nil
        } catch {
            loadError = "无法读取本地番库，请下拉刷新。"
        }
    }

    // Only a sort/filter change or a new catalog needs a service query. Typing stays local.
    func loadListing() async {
        let request = listing
        listingError = nil
        guard revision > 0, !usesCatalog, loadedListing != request else { return }
        do {
            let rows = try await service.works(sort: request.sort, filter: request.filter)
            guard !Task.isCancelled, request == listing else { return }
            results = rows
            loadedListing = request
        } catch {
            guard !Task.isCancelled, request == listing else { return }
            listingError = "无法读取筛选结果，请重试。"
        }
    }

    func episodes(for workID: UUID) async throws -> [LibraryEpisodeDTO] {
        try await service.episodes(workID: workID)
    }

    private(set) var resumingStream: [String]?

    func resumeStream(_ entry: RecentStream, router: SceneRouter) async throws {
        guard !isBusy, let sources, let resolver else { return }
        resumingStream = entry.id
        defer { resumingStream = nil }
        guard let source = await sources.provider(for: entry.sourceID), source.descriptor.isEnabled else {
            throw AppError.sourceUnavailable(sourceID: entry.sourceID, reason: "Disabled")
        }
        let reference = SourceAnimeReference(sourceID: entry.sourceID, sourceAnimeID: entry.sourceAnimeID, detailURL: nil)
        let detail = try await source.detail(reference: reference)
        guard let route = detail.routes.first(where: { $0.id == entry.routeID }),
              let episode = route.episodes.first(where: { $0.id == entry.id + [entry.routeID, entry.episodeID] }) else {
            throw AppError.ruleOutdated(sourceID: entry.sourceID)
        }
        let ticket = try await resolver.resolve(episode: episode, intent: .preview)
        guard !Task.isCancelled, router.selectedTab == .library, !router.isPlayerPresented else { return }
        try await playback.play(ticket: ticket, detail: detail, route: route)
        router.openPlayer(episodeID: episode.episodeID, sourceID: episode.sourceID, routeID: episode.routeID)
    }

    func play(_ episode: LibraryEpisodeDTO, router: SceneRouter) async throws {
        guard !isBusy, let asset = episode.playableAsset else { return }
        startingEpisodeID = episode.id
        defer { startingEpisodeID = nil }
        let replay = episode.progress?.isCompleted == true
        let position: Double? = replay ? 0 : episode.progress?.positionSeconds
        let sameItem = playback.isOfflineAsset && playback.currentEpisode?.asset?.id == asset.id
        try await playback.play(asset: asset, resumeAt: position)
        // PlaybackSession reuses the paused AVPlayerItem when reopening the same asset.
        if sameItem {
            if replay { await playback.seek(to: 0) }
            playback.resume()
        }
        router.selectedWorkID = episode.workID
        router.openPlayer(episodeID: episode.episodeID, sourceID: episode.sourceID, routeID: episode.routeID)
    }

    func openOnlineDetail(reference: SourceAnimeReference, canonicalID: String, title: String, router: SceneRouter) {
        router.openDetail(.sourceDetail(reference, canonicalID: canonicalID, title: title))
    }

    func isInWatchlist(work: LibraryWorkDTO) -> Bool {
        work.isFavorite || watchlist.contains(canonicalID: work.canonicalID)
    }

    func toggleFavorite(for work: LibraryWorkDTO, firstEpisode: LibraryEpisodeDTO?) async {
        let targetFavorite = !isInWatchlist(work: work)
        try? await service.setFavorite(targetFavorite, workID: work.id)
        if let episode = firstEpisode {
            if targetFavorite {
                watchlist.upsert(WatchlistItem(
                    canonicalID: work.canonicalID,
                    sourceID: episode.sourceID,
                    sourceAnimeID: episode.sourceAnimeID,
                    detailURL: nil,
                    title: work.title,
                    coverURL: work.coverRemoteURL,
                    status: .watching
                ))
            } else {
                watchlist.remove(sourceID: episode.sourceID, sourceAnimeID: episode.sourceAnimeID)
            }
        } else if !targetFavorite, let existing = watchlist.item(canonicalID: work.canonicalID) {
            watchlist.remove(sourceID: existing.sourceID, sourceAnimeID: existing.sourceAnimeID)
        }
        await refresh()
    }

    func remove(workID: UUID, assetID: UUID?, keepProgress: Bool) async throws {
        guard !isBusy else { throw CancellationError() }
        isDeleting = true
        defer { isDeleting = false }
        await refreshTask?.value
        if let current = playback.currentEpisode, current.workID == workID,
           assetID == nil || current.asset?.id == assetID {
            playback.stop()
        }
        await playback.waitForPendingWrites()
        if let assetID {
            try await service.removeAsset(assetID: assetID, keepProgress: keepProgress)
        } else {
            try await service.removeWork(workID: workID, keepProgress: keepProgress)
        }
        // Do not join a pre-deletion snapshot or leave a removed asset in the resume bar.
        watchStatus[workID] = nil
        await reloadCatalog()
    }
}
