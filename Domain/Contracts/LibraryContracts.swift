import Foundation

protocol LibraryRepositoryProtocol: Sendable {
    func works() async throws -> [LibraryWorkDTO]
    func episodes(workID: UUID) async throws -> [LibraryEpisodeDTO]
    func save(job: DownloadJobSnapshot, request: DownloadRequest, handle: TransferHandle?) async throws
    func jobs() async throws -> [DownloadJobSnapshot]
    func request(jobID: UUID) async throws -> DownloadRequest?
    func removeJob(jobID: UUID) async throws
    /// Atomically commit the verified asset, its library entry and completed job.
    func commit(asset: OfflineAssetDescriptor, for request: DownloadRequest) async throws
    func removeAsset(assetID: UUID) async throws
    func setFavorite(_ favorite: Bool, workID: UUID) async throws
    func save(progress: PlaybackProgressDTO) async throws
}

protocol LibraryServicing: Sendable {
    func works() async throws -> [LibraryWorkDTO]
    func episodes(workID: UUID) async throws -> [LibraryEpisodeDTO]
    func setFavorite(_ favorite: Bool, workID: UUID) async throws
    func save(progress: PlaybackProgressDTO) async throws
    func storageSummary() async throws -> StorageSummaryDTO
    func removeAsset(assetID: UUID) async throws
    func removeWork(workID: UUID) async throws
    func reconcileAssets() async throws
}
