import Foundation
import SwiftData

/// Optional capabilities of the app repository. Other LibraryRepositoryProtocol implementations
/// can use the same file journal without depending on SwiftData or changing the Domain contract.
protocol LibraryMaintenanceRepository: LibraryRepositoryProtocol {
    func beginRemovingAsset(assetID: UUID) async throws -> OfflineAssetDescriptor?
    func beginRemovingWork(workID: UUID, selectedIDs: Set<UUID>) async throws -> [OfflineAssetDescriptor]
    func pendingRemovals() async throws -> [OfflineAssetDescriptor]
    func updateMissing(_ asset: OfflineAssetDescriptor) async throws
}

extension SwiftDataLibraryRepository: LibraryMaintenanceRepository {
    // Check membership and mark on the same model actor, without an intervening await.
    func beginRemovingWork(workID: UUID, selectedIDs: Set<UUID>) throws -> [OfflineAssetDescriptor] {
        let query = FetchDescriptor<OfflineAssetEntity>(predicate: #Predicate { $0.workID == workID })
        let current = try modelContext.fetch(query).map(\.id)
        if current.allSatisfy(selectedIDs.contains) { return try beginRemovingWork(workID: workID) }
        return try current.filter(selectedIDs.contains).compactMap { try beginRemovingAsset(assetID: $0) }
    }

    // Recommitting a missing asset would validate a broken bookmark, replace a newer download,
    // and mark the job completed. Change just the matching row and its terminal job instead.
    func updateMissing(_ asset: OfflineAssetDescriptor) throws {
        let id = asset.id, jobID = asset.jobID
        try modelContext.persistChanges {
            let query = FetchDescriptor<OfflineAssetEntity>(predicate: #Predicate { $0.id == id })
            guard let row = try modelContext.fetch(query).first, !row.isRemoving, row.jobID == jobID,
                  row.verifiedAt == asset.verifiedAt, row.relativeLocation == asset.relativeLocation,
                  row.bookmarkData == asset.bookmarkData else { return }
            row.isMissing = asset.isMissing
            let jobs = FetchDescriptor<DownloadJobEntity>(predicate: #Predicate { $0.jobID == jobID })
            if let job = try modelContext.fetch(jobs).first,
               job.stateRaw == DownloadState.completed.rawValue || job.stateRaw == DownloadState.missing.rawValue {
                job.stateRaw = (asset.isMissing ? DownloadState.missing : .completed).rawValue
                job.updatedAt = Date()
            }
        }
    }
}

/// The repository deliberately cascades progress deletion. Keep opted-in history separately
/// using the source/route identity, since both the work UUID and asset UUID change on re-download.
struct LibraryLedger: Codable, Sendable {
    struct Removal: Codable, Sendable {
        let workID: UUID
        let assetID: UUID? // nil means the entire work, including its cover
        let selectedIDs: Set<UUID>
    }

    private struct History: Codable, Sendable {
        let canonicalID: String
        let identity: [String]
        let progress: PlaybackProgressDTO
    }

    var pending: Removal?
    private var history: [History] = []

    static func load(_ paths: LibraryPaths) throws -> Self {
        guard try paths.checkedType(at: paths.ledger) != nil else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: paths.ledger))
    }

    func save(_ paths: LibraryPaths) throws {
        try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: paths.ledger, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    mutating func begin(work: LibraryWorkDTO, episodes: [LibraryEpisodeDTO], assetID: UUID?, keepProgress: Bool) {
        let selected = episodes.filter { assetID == nil || $0.asset?.id == assetID }
        let keys = Set(selected.map(\.libraryIdentity))
        history.removeAll { item in
            item.canonicalID == work.canonicalID && (assetID == nil && !keepProgress || keys.contains(item.identity))
        }
        if keepProgress {
            for episode in selected {
                if let progress = episode.progress {
                    history.append(History(canonicalID: work.canonicalID, identity: episode.libraryIdentity, progress: progress))
                }
            }
        }
        pending = Removal(workID: work.id, assetID: assetID, selectedIDs: Set(selected.compactMap { $0.asset?.id }))
    }

    func restoredProgress(for episode: LibraryEpisodeDTO) -> PlaybackProgressDTO? {
        guard let asset = episode.asset, let saved = history.last(where: {
            $0.canonicalID == asset.canonicalAnimeID && $0.identity == episode.libraryIdentity
        })?.progress else { return episode.progress }
        if let current = episode.progress, current.lastPlayedAt >= saved.lastPlayedAt { return current }
        return PlaybackProgressDTO(episodeKey: saved.episodeKey, workID: episode.workID, episodeID: episode.episodeID,
                                   assetID: asset.id, positionSeconds: saved.positionSeconds,
                                   durationSeconds: saved.durationSeconds, isCompleted: saved.isCompleted,
                                   lastPlayedAt: saved.lastPlayedAt)
    }
}

extension LibraryEpisodeDTO {
    fileprivate var libraryIdentity: [String] { [sourceID, sourceAnimeID, routeID, episodeID] }

    func replacing(asset: OfflineAssetDescriptor?, progress: PlaybackProgressDTO?) -> Self {
        Self(id: id, workID: workID, sourceID: sourceID, sourceAnimeID: sourceAnimeID, routeID: routeID,
             routeName: routeName, episodeID: episodeID, title: title, episodeNumber: episodeNumber,
             asset: asset, progress: progress)
    }
}
