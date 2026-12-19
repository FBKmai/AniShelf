import Darwin
import Foundation

struct LibraryReconciler: Sendable {
    let repository: any LibraryRepositoryProtocol
    let store: OfflineAssetStore
    let covers: CoverCache

    /// The journal is committed before the first repository mark. Repeating either phase is safe:
    /// an absent file is already released, an absent row is already acknowledged.
    func resumeRemovals() async throws {
        var ledger = try LibraryLedger.load(store.paths)
        let maintenance = repository as? any LibraryMaintenanceRepository
        if let operation = ledger.pending {
            let assets: [OfflineAssetDescriptor]
            if let maintenance {
                if let id = operation.assetID {
                    assets = try await maintenance.beginRemovingAsset(assetID: id).map { [$0] } ?? []
                } else {
                    assets = try await maintenance.beginRemovingWork(workID: operation.workID,
                                                                     selectedIDs: operation.selectedIDs)
                }
            } else {
                let episodes = try await repository.episodes(workID: operation.workID)
                assets = episodes.compactMap(\.asset).filter { operation.selectedIDs.contains($0.id) }
            }
            try await release(assets)
            let remaining = try await repository.works()
            if !remaining.contains(where: { $0.id == operation.workID }) {
                try await covers.remove(workID: operation.workID)
            }
            ledger.pending = nil
            try ledger.save(store.paths)
        }
        // Also recover marks created directly by the repository, outside this service.
        if let maintenance {
            let pending = try await maintenance.pendingRemovals()
            try await release(pending)
        }
    }

    private func release(_ assets: [OfflineAssetDescriptor]) async throws {
        for asset in assets { try store.remove(asset) }
        for asset in assets { try await repository.removeAsset(assetID: asset.id) }
    }

    func reconcile(now: Date = Date(), stagingLifetime: TimeInterval = 24 * 60 * 60) async throws {
        try await resumeRemovals()
        for work in try await repository.works() {
            for episode in try await repository.episodes(workID: work.id) {
                guard let asset = episode.asset else { continue }
                let checked = try store.checked(asset)
                guard checked.isMissing != asset.isMissing else { continue }
                if let maintenance = repository as? any LibraryMaintenanceRepository {
                    try await maintenance.updateMissing(checked)
                } else if let request = try await repository.request(jobID: asset.jobID) {
                    try await repository.commit(asset: checked, for: request)
                }
                // A read-only/imported record without a request still gets a checked DTO on read.
            }
        }
        let jobs = try await repository.jobs()
        let active = Set(jobs.filter { $0.state.isUnfinishedTransfer }.map { $0.id.uuidString.lowercased() })
        if try store.paths.checkedType(at: store.paths.staging) == .typeDirectory {
            try clean(store.paths.staging, before: now.addingTimeInterval(-stagingLifetime), active: active)
        }
    }

    private func clean(_ directory: URL, before cutoff: Date, active: Set<String>) throws {
        let manager = FileManager.default
        for item in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            let name = item.lastPathComponent.lowercased()
            guard !active.contains(where: { name.contains($0) }) else { continue }
            let attributes = try manager.attributesOfItem(atPath: item.path)
            let type = attributes[.type] as? FileAttributeType
            let old = (attributes[.modificationDate] as? Date ?? .distantFuture) < cutoff
            if type == .typeDirectory {
                try clean(item, before: cutoff, active: active)
                if old { _ = rmdir(item.path) }
            } else if type == .typeRegular, old {
                try manager.removeItem(at: item)
            }
        }
    }
}

extension DownloadState {
    var isUnfinishedTransfer: Bool {
        switch self {
        case .queued, .resolving, .downloading, .paused, .waitingForLogin, .waitingForVerification, .verifying: true
        case .completed, .failed, .cancelled, .missing, .removing: false
        }
    }
}
