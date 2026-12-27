import Foundation

/// A background engine acknowledges the delegate drain, not just session creation.
protocol BackgroundTransferEngine: TransferEngine {
    func handleBackgroundSessionEvents(identifier: String,
                                       completionHandler: @escaping @MainActor @Sendable () -> Void) async
}

// File downloads replace the system task on resume. A network failure may
// also leave a usable checkpoint that cancelling would immediately delete.
protocol CheckpointTransferEngine: TransferEngine {
    func currentHandle(for id: UUID) async -> TransferHandle?
}

extension DirectFileDownloadEngine: BackgroundTransferEngine, CheckpointTransferEngine {}

struct DownloadReconciler: Sendable {
    let repository: any LibraryRepositoryProtocol
    let engines: [OfflineAssetType: any TransferEngine]
    let scheduler: DownloadScheduler

    struct Result: Sendable {
        var jobs: [DownloadJob] = []
        // A finished task can vanish from allTasks before its delegate delivers the asset.
        var awaitingDelivery: [UUID: OfflineAssetType] = [:]
    }

    func restore() async throws -> Result {
        let snapshots = try await repository.jobs()
        var jobs: [DownloadJob] = []
        for snapshot in snapshots {
            guard let request = try await repository.request(jobID: snapshot.id),
                  request.jobID == snapshot.id, request.sourceID == snapshot.sourceID,
                  request.routeID == snapshot.routeID, request.episodeRef.episodeID == snapshot.episodeID,
                  request.episodeRef.sourceID == snapshot.sourceID, request.episodeRef.routeID == snapshot.routeID,
                  request.canonicalAnimeID == snapshot.canonicalAnimeID else {
                throw AppError.persistenceFailed(reason: "无法恢复下载请求")
            }
            jobs.append(DownloadJob(request: request, snapshot: snapshot))
        }

        // Do not infer that a transfer is missing if one of the engine queries failed.
        var restored: [OfflineAssetType: [UUID: TransferHandle]] = [:]
        for (kind, engine) in engines { restored[kind] = try await engine.restoreTransfers() }
        // Older Lzi direct tickets requested verification before the first probe.
        // Re-resolve through the current provider, never reuse a stale session/task
        // or grant a capability here. Unblock the source before scheduling siblings.
        let legacyWaits = Set(jobs.filter {
            $0.request.sourceID == LziSource.defaultDescriptor.id && $0.request.episodeRef.isDirectMedia &&
            ($0.snapshot.state == .waitingForVerification || $0.snapshot.state == .waitingForLogin)
        }.map(\.snapshot.id))
        let blocked = Set(snapshots.filter {
            $0.state == .waitingForVerification && !legacyWaits.contains($0.id)
        }.map(\.sourceID))
        var active: [DownloadJobSnapshot] = []
        var result = Result()
        for var job in jobs {
            let original = job.snapshot
            let id = original.id
            if original.state == .removing {
                try await repository.removeJob(jobID: id)
                continue
            }
            if legacyWaits.contains(id) {
                try job.transition(to: .queued)
            } else if [DownloadState.queued, .resolving, .downloading, .verifying, .paused].contains(original.state) {
                let kind = original.assetType ?? restored.first(where: { $0.value[id] != nil })?.key
                if let kind, let handle = restored[kind]?.removeValue(forKey: id),
                   let engine = engines[kind] {
                    guard handle.engineKind == kind else { throw AppError.persistenceFailed(reason: "引擎标识冲突") }
                    job.handle = handle
                    job.snapshot.assetType = kind
                    // A nil system ID represents a checkpoint, not a live URLSession task.
                    if handle.systemTaskIdentifier != nil {
                        var candidate = original
                        candidate.state = .queued
                        let eligible = [DownloadState.queued, .resolving, .downloading, .verifying].contains(original.state)
                        if eligible, !blocked.contains(original.sourceID),
                           scheduler.select(active + [candidate]).contains(id) {
                            if original.state == .queued { try job.transition(to: .resolving) }
                            if job.snapshot.state == .resolving { try job.transition(to: .downloading) }
                            active.append(job.snapshot)
                        } else {
                            do {
                                try await engine.pause(handle)
                                job.handle = TransferHandle(id: handle.id, engineKind: kind,
                                                            systemTaskIdentifier: nil, createdAt: handle.createdAt)
                            } catch AppError.downloadFailed {
                                // allTasks raced completion/validation. Don't fail the
                                // entire restore because this task can no longer pause.
                                job.handle = nil
                                if eligible { result.awaitingDelivery[id] = kind }
                            }
                        }
                    }
                }
            }
            if job.handle?.systemTaskIdentifier == nil,
               [DownloadState.resolving, .downloading, .verifying].contains(original.state) {
                if job.handle == nil, original.state != .resolving {
                    result.awaitingDelivery[id] = job.snapshot.assetType
                }
                try job.transition(to: .queued)
            }
            if job.snapshot != original || job.handle != nil {
                try await repository.save(job: job.snapshot, request: job.request, handle: job.handle)
            }
            result.jobs.append(job)
        }
        // Remaining handles belong to deleted/cancelled jobs or a superseded engine.
        for (kind, handles) in restored {
            for handle in handles.values { try await engines[kind]?.cancel(handle) }
        }
        return result
    }
}
