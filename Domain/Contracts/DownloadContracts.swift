import Foundation

protocol TransferEngine: Sendable {
    var kind: OfflineAssetType { get }
    func events() async -> AsyncStream<TransferEvent>
    func start(request: DownloadRequest, ticket: MediaTicket) async throws -> TransferHandle
    func pause(_ handle: TransferHandle) async throws
    func resume(_ handle: TransferHandle) async throws
    func cancel(_ handle: TransferHandle) async throws
    func restoreTransfers() async throws -> [UUID: TransferHandle] // jobID → handle
}

protocol DownloadCoordinating: Sendable {
    /// Emit the current queue on subscription, then each updated snapshot.
    func snapshots() async -> AsyncStream<[DownloadJobSnapshot]>
    func enqueue(_ request: DownloadRequest) async throws
    func pause(jobID: UUID) async throws
    func resume(jobID: UUID) async throws
    func retry(jobID: UUID) async throws
    func cancel(jobID: UUID) async throws
    func remove(jobID: UUID) async throws
    func restore() async throws
    /// Return only after the URL session has delivered its events and writes have finished.
    func handleBackgroundEvents(identifier: String) async
}
