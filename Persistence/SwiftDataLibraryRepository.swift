import Foundation
import SwiftData

@ModelActor actor SwiftDataLibraryRepository: LibraryRepositoryProtocol {
    private var jobTable: JobTable { JobTable(context: modelContext) }

    func save(job: DownloadJobSnapshot, request: DownloadRequest, handle: TransferHandle?) async throws {
        try jobTable.save(job: job, request: request, handle: handle, now: Date())
    }

    func jobs() async throws -> [DownloadJobSnapshot] { try jobTable.jobs() }
    func request(jobID: UUID) async throws -> DownloadRequest? { try jobTable.request(jobID: jobID) }
    func removeJob(jobID: UUID) async throws { try jobTable.removeJob(jobID: jobID) }

    func works() async throws -> [LibraryWorkDTO] {
        let works = try modelContext.fetch(FetchDescriptor<AnimeWorkEntity>(sortBy: [SortDescriptor(\.title)]))
        let episodes = Dictionary(grouping: try modelContext.fetch(FetchDescriptor<AnimeEpisodeEntity>()), by: \.workID)
        let assets = Dictionary(grouping: try modelContext.fetch(FetchDescriptor<OfflineAssetEntity>()), by: \.workID)
        let progress = Dictionary(grouping: try modelContext.fetch(FetchDescriptor<PlaybackProgressEntity>()), by: \.workID)
        return works.filter { !$0.isRemoving }.map { work in
            let visible = (assets[work.id] ?? []).filter { !$0.isRemoving }
            let removing = Set((assets[work.id] ?? []).filter(\.isRemoving).map(\.episodeKey))
            let known = (episodes[work.id] ?? []).filter { !removing.contains($0.episodeKey) }
            let last = progress[work.id]?.filter { !removing.contains($0.episodeKey) }
                .max { $0.lastPlayedAt < $1.lastPlayedAt }
            return LibraryWorkDTO(
                id: work.id, canonicalID: work.canonicalID, title: work.title, alternateTitles: [],
                synopsis: nil, coverLocalPath: nil, coverRemoteURL: work.coverRemoteURL,
                sourceIDs: Set(known.map(\.sourceID)).sorted(),
                downloadedEpisodeCount: visible.filter { !$0.isMissing }.count, knownEpisodeCount: known.count,
                totalSizeBytes: visible.filter { !$0.isMissing }.reduce(0) { $0 + $1.sizeBytes },
                lastWatchedEpisodeID: last?.episodeID,
                lastWatchedTitle: known.first { $0.episodeKey == last?.episodeKey }?.title,
                lastWatchedAt: last?.lastPlayedAt, lastDownloadedAt: visible.map(\.verifiedAt).max(),
                isFavorite: work.isFavorite, hasMissingAssets: visible.contains { $0.isMissing })
        }
    }

    func episodes(workID: UUID) async throws -> [LibraryEpisodeDTO] {
        let rows = try episodeRows(workID: workID)
        let assets = Dictionary(uniqueKeysWithValues: try assetRows(workID: workID).map { ($0.episodeKey, $0) })
        let query = FetchDescriptor<PlaybackProgressEntity>(predicate: #Predicate { $0.workID == workID })
        let progress = Dictionary(uniqueKeysWithValues: try modelContext.fetch(query).map { ($0.episodeKey, $0.dto) })
        return try rows.compactMap { row in
            let asset = assets[row.episodeKey]
            guard asset?.isRemoving != true else { return nil }
            return LibraryEpisodeDTO(
                id: row.id, workID: row.workID, sourceID: row.sourceID, sourceAnimeID: row.sourceAnimeID,
                routeID: row.routeID, routeName: row.routeName, episodeID: row.episodeID, title: row.title,
                episodeNumber: row.episodeNumber, asset: try asset?.descriptor(), progress: progress[row.episodeKey])
        }
    }

    func setFavorite(_ favorite: Bool, workID: UUID) async throws {
        try modelContext.persistChanges {
            guard let work = try workRow(workID), !work.isRemoving else {
                throw AppError.persistenceFailed(reason: "作品不存在或正在删除")
            }
            work.isFavorite = favorite
        }
    }

    func commit(asset: OfflineAssetDescriptor, for request: DownloadRequest) async throws {
        try commitVerifiedAsset(asset, for: request)
    }

    func commitVerifiedAsset(_ asset: OfflineAssetDescriptor, for request: DownloadRequest) throws {
        let ref = request.episodeRef
        let identity = [asset.sourceID, asset.sourceAnimeID, asset.routeID, asset.episodeID]
        guard asset.jobID == request.jobID, asset.canonicalAnimeID == request.canonicalAnimeID,
              identity == ref.id, asset.sourceID == request.sourceID, asset.routeID == request.routeID,
              asset.sizeBytes >= 0 else {
            throw AppError.corruptedAsset(reason: "离线资产标识或大小无效")
        }
        try PersistenceMetadata.validateLocation(asset)
        try PersistenceMetadata.validate(asset.episodeTitle, request.animeTitle, request.routeName)
        let key = PersistenceMetadata.episodeKey(ref)
        let canonicalID = asset.canonicalAnimeID
        let id = asset.id
        let jobID = asset.jobID
        try modelContext.persistChanges {
            let matches = try modelContext.fetch(FetchDescriptor<OfflineAssetEntity>(predicate: #Predicate {
                $0.episodeKey == key || $0.jobID == jobID || $0.id == id
            }))
            // A retry may correct the episode identity for a job. Never merge two
            // unrelated existing rows or take over an ID already pending cleanup.
            guard matches.count <= 1, matches.allSatisfy({
                !$0.isRemoving && ($0.episodeKey == key || $0.jobID == jobID)
            }) else {
                throw AppError.persistenceFailed(reason: "离线资产标识冲突或正在删除")
            }
            let workQuery = FetchDescriptor<AnimeWorkEntity>(predicate: #Predicate { $0.canonicalID == canonicalID })
            let work: AnimeWorkEntity
            if let existing = try modelContext.fetch(workQuery).first {
                guard !existing.isRemoving else { throw AppError.persistenceFailed(reason: "作品正在删除") }
                work = existing
            } else {
                work = AnimeWorkEntity(canonicalID: canonicalID, title: request.animeTitle)
                modelContext.insert(work)
            }
            work.title = request.animeTitle
            if let cover = PersistenceMetadata.cover(request.coverURL) { work.coverRemoteURL = cover }

            let oldKey = matches.first?.episodeKey ?? key
            let episodeQuery = FetchDescriptor<AnimeEpisodeEntity>(predicate: #Predicate { $0.episodeKey == oldKey })
            if let episode = try modelContext.fetch(episodeQuery).first {
                episode.workID = work.id
                episode.episodeKey = key
                episode.sourceID = asset.sourceID
                episode.sourceAnimeID = asset.sourceAnimeID
                episode.routeID = asset.routeID
                episode.episodeID = asset.episodeID
                episode.routeName = request.routeName
                episode.title = asset.episodeTitle
                episode.episodeNumber = asset.episodeNumber
            } else {
                modelContext.insert(AnimeEpisodeEntity(key: key, workID: work.id, asset: asset, routeName: request.routeName))
            }
            if let existing = matches.first {
                if existing.jobID != jobID { try jobTable.deleteInTransaction(jobID: existing.jobID) }
                if existing.workID != work.id, let oldWork = try workRow(existing.workID), !oldWork.isFavorite,
                   try assetRows(workID: existing.workID).count == 1 { modelContext.delete(oldWork) }
                if let progress = try progressRow(oldKey) {
                    progress.workID = work.id
                    progress.episodeID = asset.episodeID
                    if oldKey != key {
                        progress.episodeKey = key
                        progress.reportedKey = key
                    }
                    if progress.assetID != nil { progress.assetID = id }
                }
                existing.workID = work.id
                existing.canonicalAnimeID = canonicalID
                existing.episodeKey = key
                existing.sourceID = asset.sourceID
                existing.sourceAnimeID = asset.sourceAnimeID
                existing.routeID = asset.routeID
                existing.episodeID = asset.episodeID
                existing.jobID = jobID
                existing.id = id
                existing.episodeTitle = asset.episodeTitle
                existing.episodeNumber = asset.episodeNumber
                existing.assetTypeRaw = asset.assetType.rawValue
                existing.relativeLocation = asset.relativeLocation
                existing.bookmarkData = asset.bookmarkData
                existing.sizeBytes = asset.sizeBytes
                existing.isPlayableOffline = asset.isPlayableOffline
                existing.verifiedAt = asset.verifiedAt
                existing.isMissing = asset.isMissing
            } else {
                modelContext.insert(OfflineAssetEntity(key: key, workID: work.id, asset: asset))
            }
            try jobTable.complete(asset: asset, request: request)
        }
    }

    func save(progress: PlaybackProgressDTO) async throws {
        try PersistenceMetadata.validate(progress.episodeKey)
        try modelContext.persistChanges {
            let key: String
            if let id = progress.assetID {
                guard let asset = try assetRow(id), !asset.isRemoving, asset.workID == progress.workID,
                      asset.episodeID == progress.episodeID else { throw AppError.assetMissing(assetID: id) }
                key = asset.episodeKey
            } else {
                let matches = try episodeRows(workID: progress.workID).filter { $0.episodeID == progress.episodeID }
                guard let episode = matches.first(where: { $0.episodeKey == progress.episodeKey })
                    ?? (matches.count == 1 ? matches.first : nil) else {
                    throw AppError.persistenceFailed(reason: "无法确定播放分集")
                }
                key = episode.episodeKey
            }
            if let row = try progressRow(key) {
                guard row.lastPlayedAt <= progress.lastPlayedAt else { return }
                row.reportedKey = progress.episodeKey
                row.assetID = progress.assetID
                row.positionSeconds = progress.positionSeconds
                row.durationSeconds = progress.durationSeconds
                row.isCompleted = progress.isCompleted
                row.lastPlayedAt = progress.lastPlayedAt
            } else {
                modelContext.insert(PlaybackProgressEntity(key: key, progress: progress))
            }
        }
    }

    func removeProgress(episodeKey: String) throws {
        try modelContext.persistChanges {
            let query = FetchDescriptor<PlaybackProgressEntity>(predicate: #Predicate {
                $0.episodeKey == episodeKey || $0.reportedKey == episodeKey
            })
            let rows = try modelContext.fetch(query)
            guard rows.count <= 1 else { throw AppError.persistenceFailed(reason: "播放记录标识不唯一") }
            if let row = rows.first { modelContext.delete(row) }
        }
    }

    // Phase 1 is durable. The caller removes the files, then acknowledges each ID
    // via removeAsset. After a crash pendingRemovals provides the same descriptors.
    func beginRemovingAsset(assetID: UUID) throws -> OfflineAssetDescriptor? {
        try modelContext.persistChanges {
            guard let asset = try assetRow(assetID) else { return nil }
            return try markRemoving(asset)
        }
    }

    func beginRemovingWork(workID: UUID) throws -> [OfflineAssetDescriptor] {
        try modelContext.persistChanges {
            guard let work = try workRow(workID) else { return [] }
            work.isRemoving = true
            let assets = try assetRows(workID: workID)
            if assets.isEmpty { modelContext.delete(work) }
            return try assets.map { try markRemoving($0) }
        }
    }

    func pendingRemovals() throws -> [OfflineAssetDescriptor] {
        let query = FetchDescriptor<OfflineAssetEntity>(predicate: #Predicate { $0.isRemoving == true })
        return try modelContext.fetch(query).map { try $0.descriptor() }
    }

    func removeAsset(assetID: UUID) async throws {
        try modelContext.persistChanges {
            guard let asset = try assetRow(assetID) else { return }
            let key = asset.episodeKey
            let workID = asset.workID
            let query = FetchDescriptor<AnimeEpisodeEntity>(predicate: #Predicate { $0.episodeKey == key })
            if let episode = try modelContext.fetch(query).first { modelContext.delete(episode) }
            if let progress = try progressRow(key) { modelContext.delete(progress) }
            try jobTable.deleteInTransaction(jobID: asset.jobID)
            if let work = try workRow(workID), (work.isRemoving || !work.isFavorite),
               try assetRows(workID: workID).allSatisfy({ $0.id == assetID }) {
                modelContext.delete(work)
            }
            modelContext.delete(asset)
        }
    }

    private func markRemoving(_ asset: OfflineAssetEntity) throws -> OfflineAssetDescriptor {
        asset.isRemoving = true
        try jobTable.markRemoving(jobID: asset.jobID)
        return try asset.descriptor()
    }

    private func workRow(_ id: UUID) throws -> AnimeWorkEntity? {
        try modelContext.fetch(FetchDescriptor<AnimeWorkEntity>(predicate: #Predicate { $0.id == id })).first
    }

    private func episodeRows(workID: UUID) throws -> [AnimeEpisodeEntity] {
        try modelContext.fetch(FetchDescriptor<AnimeEpisodeEntity>(predicate: #Predicate { $0.workID == workID },
            sortBy: [SortDescriptor(\.episodeNumber), SortDescriptor(\.episodeKey)]))
    }

    private func assetRows(workID: UUID) throws -> [OfflineAssetEntity] {
        try modelContext.fetch(FetchDescriptor<OfflineAssetEntity>(predicate: #Predicate { $0.workID == workID }))
    }

    private func assetRow(_ id: UUID) throws -> OfflineAssetEntity? {
        try modelContext.fetch(FetchDescriptor<OfflineAssetEntity>(predicate: #Predicate { $0.id == id })).first
    }

    private func progressRow(_ key: String) throws -> PlaybackProgressEntity? {
        try modelContext.fetch(FetchDescriptor<PlaybackProgressEntity>(predicate: #Predicate { $0.episodeKey == key })).first
    }
}

private extension OfflineAssetEntity {
    func descriptor() throws -> OfflineAssetDescriptor {
        guard let type = OfflineAssetType(rawValue: assetTypeRaw) else {
            throw AppError.persistenceFailed(reason: "未知的离线资产类型")
        }
        return OfflineAssetDescriptor(
            id: id, jobID: jobID, canonicalAnimeID: canonicalAnimeID, sourceID: sourceID,
            sourceAnimeID: sourceAnimeID, routeID: routeID, episodeID: episodeID, episodeTitle: episodeTitle,
            episodeNumber: episodeNumber, assetType: type, relativeLocation: relativeLocation,
            bookmarkData: bookmarkData, sizeBytes: sizeBytes, isPlayableOffline: isPlayableOffline,
            verifiedAt: verifiedAt, isMissing: isMissing)
    }
}

private extension PlaybackProgressEntity {
    var dto: PlaybackProgressDTO {
        PlaybackProgressDTO(episodeKey: reportedKey, workID: workID, episodeID: episodeID, assetID: assetID,
                            positionSeconds: positionSeconds, durationSeconds: durationSeconds,
                            isCompleted: isCompleted, lastPlayedAt: lastPlayedAt)
    }
}
