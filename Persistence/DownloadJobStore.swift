import Foundation
import SwiftData

@ModelActor actor DownloadJobStore {
    private var table: JobTable { JobTable(context: modelContext) }

    func save(job: DownloadJobSnapshot, request: DownloadRequest, handle: TransferHandle?,
              now: Date = Date()) throws {
        try table.save(job: job, request: request, handle: handle, now: now)
    }

    func jobs() throws -> [DownloadJobSnapshot] { try table.jobs() }
    func restore() throws -> [DownloadJobSnapshot] { try jobs() }
    func request(jobID: UUID) throws -> DownloadRequest? { try table.request(jobID: jobID) }
    func handle(jobID: UUID) throws -> TransferHandle? { try table.handle(jobID: jobID) }
    func removeJob(jobID: UUID) throws { try table.removeJob(jobID: jobID) }
}

// Synchronous and local to the calling model actor. A library commit must use its
// own context for the job write, not await another actor or save a second time.
struct JobTable {
    let context: ModelContext

    private func row(_ id: UUID) throws -> DownloadJobEntity? {
        let query = FetchDescriptor<DownloadJobEntity>(predicate: #Predicate { $0.jobID == id })
        return try context.fetch(query).first
    }

    func jobs() throws -> [DownloadJobSnapshot] {
        let query = FetchDescriptor<DownloadJobEntity>(sortBy: [SortDescriptor(\.createdAt)])
        return try context.fetch(query).map { try $0.snapshot() }
    }

    func request(jobID: UUID) throws -> DownloadRequest? { try row(jobID)?.request }
    func handle(jobID: UUID) throws -> TransferHandle? { try row(jobID)?.handle }

    func removeJob(jobID: UUID) throws {
        try context.persistChanges {
            if let job = try row(jobID) { context.delete(job) }
        }
    }

    func save(job: DownloadJobSnapshot, request: DownloadRequest, handle: TransferHandle?, now: Date) throws {
        try context.persistChanges {
            try upsert(job: job, request: request, handle: handle, now: now, force: false)
        }
    }

    func complete(asset: OfflineAssetDescriptor, request: DownloadRequest) throws {
        let previous = try row(asset.jobID)
        let job = DownloadJobSnapshot(
            id: asset.jobID, canonicalAnimeID: asset.canonicalAnimeID, animeTitle: request.animeTitle,
            sourceID: asset.sourceID, sourceName: request.sourceName, routeID: asset.routeID,
            routeName: request.routeName, episodeID: asset.episodeID, episodeTitle: asset.episodeTitle,
            episodeNumber: asset.episodeNumber, state: .completed, progress: 1,
            downloadedBytes: asset.sizeBytes, expectedBytes: asset.sizeBytes,
            retryCount: previous?.retryCount ?? 0, errorMessage: nil, updatedAt: asset.verifiedAt,
            createdAt: previous?.createdAt ?? request.createdAt, assetType: asset.assetType)
        try upsert(job: job, request: request, handle: nil, now: Date(), force: true)
    }

    func markRemoving(jobID: UUID) throws {
        guard let job = try row(jobID), job.stateRaw != DownloadState.removing.rawValue else { return }
        job.stateRaw = DownloadState.removing.rawValue
        job.updatedAt = Date()
        job.savedAt = job.updatedAt
    }

    func deleteInTransaction(jobID: UUID) throws {
        if let job = try row(jobID) { context.delete(job) }
    }

    private func upsert(job: DownloadJobSnapshot, request: DownloadRequest, handle: TransferHandle?,
                        now: Date, force: Bool) throws {
        let ref = request.episodeRef
        guard job.id == request.jobID, job.canonicalAnimeID == request.canonicalAnimeID,
              job.sourceID == request.sourceID, job.sourceID == ref.sourceID,
              job.routeID == request.routeID, job.routeID == ref.routeID, job.episodeID == ref.episodeID else {
            throw AppError.persistenceFailed(reason: "下载任务与请求不匹配")
        }
        let cover = PersistenceMetadata.cover(request.coverURL)
        let previous = try row(job.id)
        if let existing = previous {
            guard force || (existing.request.episodeRef.id == ref.id &&
                            existing.canonicalAnimeID == job.canonicalAnimeID) else {
                throw AppError.persistenceFailed(reason: "下载任务标识冲突")
            }
            guard existing.stateRaw != DownloadState.removing.rawValue || job.state == .removing else {
                throw AppError.persistenceFailed(reason: "下载任务正在删除")
            }
            // The clock measures actual writes, not untrusted or out-of-order event timestamps.
            // Compare every non-progress field before throttling, including transfer replacement.
            let elapsed = now.timeIntervalSince(existing.savedAt)
            if !force, elapsed >= 0, elapsed < 5,
               existing.stateRaw == job.state.rawValue, existing.retryCount == job.retryCount,
               existing.assetTypeRaw == job.assetType?.rawValue, existing.handle == handle,
               existing.animeTitle == job.animeTitle, existing.sourceName == job.sourceName,
               existing.routeName == job.routeName, existing.episodeTitle == job.episodeTitle,
               existing.episodeNumber == job.episodeNumber, existing.createdAt == job.createdAt,
               existing.isDirectMedia == ref.isDirectMedia, existing.coverURL == cover,
               existing.requestCreatedAt == request.createdAt { return }
        }
        try PersistenceMetadata.validate(job.canonicalAnimeID, job.animeTitle, job.sourceID, job.sourceName,
                                         ref.sourceAnimeID, job.routeID, job.routeName, job.episodeID, job.episodeTitle)
        let record = previous ?? DownloadJobEntity(job: job, request: request, now: now)
        if previous == nil { context.insert(record) }
        record.canonicalAnimeID = job.canonicalAnimeID
        record.sourceID = job.sourceID
        record.sourceAnimeID = ref.sourceAnimeID
        record.routeID = job.routeID
        record.episodeID = job.episodeID
        record.animeTitle = job.animeTitle
        record.sourceName = job.sourceName
        record.routeName = job.routeName
        record.episodeTitle = job.episodeTitle
        record.episodeNumber = job.episodeNumber
        record.isDirectMedia = ref.isDirectMedia
        record.coverURL = cover
        record.requestCreatedAt = request.createdAt
        record.stateRaw = job.state.rawValue
        record.progress = job.progress
        record.downloadedBytes = job.downloadedBytes
        record.expectedBytes = job.expectedBytes
        record.retryCount = job.retryCount
        record.updatedAt = job.updatedAt
        record.createdAt = job.createdAt
        record.assetTypeRaw = job.assetType?.rawValue
        record.handleID = handle?.id
        record.engineKindRaw = handle?.engineKind.rawValue
        record.systemTaskIdentifier = handle?.systemTaskIdentifier
        record.handleCreatedAt = handle?.createdAt
        record.savedAt = now
    }
}

private extension DownloadJobEntity {
    var handle: TransferHandle? {
        guard let handleID, let engineKindRaw, let kind = OfflineAssetType(rawValue: engineKindRaw),
              let handleCreatedAt else { return nil }
        return TransferHandle(id: handleID, engineKind: kind, systemTaskIdentifier: systemTaskIdentifier,
                              createdAt: handleCreatedAt)
    }

    var request: DownloadRequest {
        let ref = SourceEpisodeReference(sourceID: sourceID, sourceAnimeID: sourceAnimeID, routeID: routeID,
                                         episodeID: episodeID, episodeNumber: episodeNumber, title: episodeTitle,
                                         rawURL: "", isDirectMedia: isDirectMedia)
        return DownloadRequest(jobID: jobID, canonicalAnimeID: canonicalAnimeID, animeTitle: animeTitle,
                               coverURL: coverURL, sourceID: sourceID, sourceName: sourceName, routeID: routeID,
                               routeName: routeName, episodeRef: ref, createdAt: requestCreatedAt)
    }

    func snapshot() throws -> DownloadJobSnapshot {
        guard let state = DownloadState(rawValue: stateRaw) else {
            throw AppError.persistenceFailed(reason: "未知的下载状态")
        }
        return DownloadJobSnapshot(
            id: jobID, canonicalAnimeID: canonicalAnimeID, animeTitle: animeTitle, sourceID: sourceID,
            sourceName: sourceName, routeID: routeID, routeName: routeName, episodeID: episodeID,
            episodeTitle: episodeTitle, episodeNumber: episodeNumber, state: state, progress: progress,
            downloadedBytes: downloadedBytes, expectedBytes: expectedBytes, retryCount: retryCount,
            errorMessage: nil, updatedAt: updatedAt, createdAt: createdAt,
            assetType: assetTypeRaw.flatMap(OfflineAssetType.init(rawValue:)))
    }
}
