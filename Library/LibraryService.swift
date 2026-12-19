import Foundation

enum LibrarySort: Sendable {
    case recentlyWatched, recentlyDownloaded, name, storage, unfinishedFirst
}

enum LibraryFilter: Sendable {
    case all, offline, downloading, unfinished, completed, missing
}

actor LibraryService: LibraryServicing {
    private let repository: any LibraryRepositoryProtocol
    private let store: OfflineAssetStore
    private let reconciler: LibraryReconciler
    nonisolated let covers: CoverCache
    private var coverLoads: [UUID: Task<Void, Never>] = [:]
    private var started = false
    private var maintaining = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(repository: any LibraryRepositoryProtocol, covers: CoverCache = CoverCache()) {
        self.repository = repository
        self.covers = covers
        let store = OfflineAssetStore(paths: covers.paths)
        self.store = store
        reconciler = LibraryReconciler(repository: repository, store: store, covers: covers)
    }

    // Actor isolation alone does not serialize transactions across repository awaits. Only one
    // operation may own the durable removal slot, including a retry during lazy startup.
    private func acquire() async {
        if maintaining { await withCheckedContinuation { waiters.append($0) } }
        else { maintaining = true }
    }

    private func release() {
        if waiters.isEmpty { maintaining = false }
        else { waiters.removeFirst().resume() }
    }

    private func startIfNeeded() async throws {
        guard !started || maintaining else { return }
        await acquire()
        defer { release() }
        if !started {
            try await reconciler.reconcile()
            started = true
        }
    }

    func reconcileAssets() async throws {
        await acquire()
        defer { release() }
        started = false
        try await reconciler.reconcile()
        started = true
    }

    func works() async throws -> [LibraryWorkDTO] { try await works(sort: .recentlyWatched, filter: .all) }

    func works(sort: LibrarySort = .recentlyWatched, filter: LibraryFilter = .all) async throws -> [LibraryWorkDTO] {
        try await startIfNeeded()
        let ledger = try LibraryLedger.load(store.paths)
        let active: Set<String>
        if filter == .downloading {
            active = Set(try await repository.jobs().filter { $0.state.isUnfinishedTransfer }.map(\.canonicalAnimeID))
        } else { active = [] }
        let sizes = sort == .storage ? try await storageSummary().workSizes : [:]
        var result: [LibraryWorkDTO] = []
        var unfinished = Set<UUID>()
        for work in try await repository.works() {
            let rows = try await checkedEpisodes(workID: work.id, ledger: ledger)
            let assets = rows.compactMap(\.asset)
            let available = assets.filter { !$0.isMissing }
            let missing = assets.contains(where: \.isMissing)
            let completed = !rows.isEmpty && rows.count >= work.knownEpisodeCount && rows.allSatisfy { $0.progress?.isCompleted == true }
            let latest = rows.compactMap(\.progress).max { $0.lastPlayedAt < $1.lastPlayedAt }
            let inProgress = !completed && (latest != nil || work.lastWatchedAt != nil)
            if inProgress { unfinished.insert(work.id) }
            let include: Bool = switch filter {
            case .all: true
            case .offline: available.contains(where: \.isPlayableOffline)
            case .downloading: active.contains(work.canonicalID)
            case .unfinished: inProgress
            case .completed: completed
            case .missing: missing
            }
            guard include else { continue }
            let path = try await covers.localPath(for: work)
            if path == nil, let url = work.coverRemoteURL { warmCover(work.id, url: url) }
            let last = rows.first { $0.progress != nil && $0.progress == latest }
            result.append(LibraryWorkDTO(
                id: work.id, canonicalID: work.canonicalID, title: work.title, alternateTitles: work.alternateTitles,
                synopsis: work.synopsis, coverLocalPath: path ?? work.coverLocalPath, coverRemoteURL: work.coverRemoteURL,
                sourceIDs: work.sourceIDs, downloadedEpisodeCount: available.count, knownEpisodeCount: work.knownEpisodeCount,
                totalSizeBytes: sizes[work.id] ?? available.reduce(0) { $0 + $1.sizeBytes },
                lastWatchedEpisodeID: last?.episodeID ?? work.lastWatchedEpisodeID,
                lastWatchedTitle: last?.title ?? work.lastWatchedTitle, lastWatchedAt: latest?.lastPlayedAt ?? work.lastWatchedAt,
                lastDownloadedAt: work.lastDownloadedAt, isFavorite: work.isFavorite, hasMissingAssets: missing))
        }
        return result.sorted { a, b in
            switch sort {
            case .unfinishedFirst where unfinished.contains(a.id) != unfinished.contains(b.id):
                return unfinished.contains(a.id)
            case .unfinishedFirst, .recentlyWatched:
                if a.lastWatchedAt != b.lastWatchedAt { return (a.lastWatchedAt ?? .distantPast) > (b.lastWatchedAt ?? .distantPast) }
            case .recentlyDownloaded:
                if a.lastDownloadedAt != b.lastDownloadedAt { return (a.lastDownloadedAt ?? .distantPast) > (b.lastDownloadedAt ?? .distantPast) }
            case .storage where a.totalSizeBytes != b.totalSizeBytes: return a.totalSizeBytes > b.totalSizeBytes
            case .name, .storage: break
            }
            let order = a.title.localizedStandardCompare(b.title)
            return order == .orderedSame ? a.id.uuidString < b.id.uuidString : order == .orderedAscending
        }
    }

    // Never put an HTTP request on the critical path for opening the library offline.
    private func warmCover(_ id: UUID, url: URL) {
        guard coverLoads[id] == nil else { return }
        coverLoads[id] = Task {
            _ = try? await covers.image(workID: id, remoteURL: url)
            coverLoads[id] = nil
        }
    }

    func episodes(workID: UUID) async throws -> [LibraryEpisodeDTO] {
        try await startIfNeeded()
        return try await checkedEpisodes(workID: workID, ledger: LibraryLedger.load(store.paths))
    }

    private func checkedEpisodes(workID: UUID, ledger: LibraryLedger) async throws -> [LibraryEpisodeDTO] {
        let rows = try await repository.episodes(workID: workID)
        return try rows.map { row in
            row.replacing(asset: try row.asset.map(store.checked), progress: ledger.restoredProgress(for: row))
        }
    }

    func setFavorite(_ favorite: Bool, workID: UUID) async throws {
        try await repository.setFavorite(favorite, workID: workID)
    }

    func save(progress: PlaybackProgressDTO) async throws { try await repository.save(progress: progress) }

    func storageSummary() async throws -> StorageSummaryDTO {
        try await storageSummary(measurement: .allocatedBytes)
    }

    func storageSummary(measurement: StorageManager.Measurement) async throws -> StorageSummaryDTO {
        try await startIfNeeded()
        var assets: [UUID: [OfflineAssetDescriptor]] = [:]
        for work in try await repository.works() {
            assets[work.id] = try await repository.episodes(workID: work.id).compactMap(\.asset)
        }
        return try StorageManager(store: store).summary(assetsByWork: assets, measurement: measurement)
    }

    func removeAsset(assetID: UUID) async throws { try await removeAsset(assetID: assetID, keepProgress: false) }
    func removeWork(workID: UUID) async throws { try await removeWork(workID: workID, keepProgress: false) }

    func removeAsset(assetID: UUID, keepProgress: Bool) async throws {
        try await remove(workID: nil, assetID: assetID, keepProgress: keepProgress)
    }

    func removeWork(workID: UUID, keepProgress: Bool) async throws {
        try await remove(workID: workID, assetID: nil, keepProgress: keepProgress)
    }

    private func remove(workID: UUID?, assetID: UUID?, keepProgress: Bool) async throws {
        await acquire()
        defer { release() }
        started = false
        try await reconciler.resumeRemovals()
        var ledger = try LibraryLedger.load(store.paths)
        for work in try await repository.works() where workID == nil || work.id == workID {
            let rows = try await checkedEpisodes(workID: work.id, ledger: ledger)
            if let assetID, !rows.contains(where: { $0.asset?.id == assetID }) { continue }
            ledger.begin(work: work, episodes: rows, assetID: assetID, keepProgress: keepProgress)
            try ledger.save(store.paths)
            coverLoads[work.id]?.cancel()
            try await reconciler.resumeRemovals()
            break
        }
        // Sizes are derived from the current filesystem, never from a pre-removal snapshot.
    }
}
