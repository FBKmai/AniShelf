import Foundation

/// AVAssetDownloadURLSession owns its proxy configuration for its whole lifetime.
/// Keep disjoint background identifiers (task numbers can collide across sessions).
actor RoutedHLSDownloads: BackgroundTransferEngine {
    nonisolated let kind = OfflineAssetType.nativeHLS
    static let directIdentifier = NativeHLSDownloadEngine.backgroundIdentifier + ".direct"
    private let standard: any BackgroundTransferEngine
    private let direct: any BackgroundTransferEngine
    private var directJobs = Set<UUID>()

    init(standard: any BackgroundTransferEngine = NativeHLSDownloadEngine(),
         direct: any BackgroundTransferEngine = NativeHLSDownloadEngine(sessionIdentifier: RoutedHLSDownloads.directIdentifier)) {
        self.standard = standard
        self.direct = direct
    }

    func events() async -> AsyncStream<TransferEvent> {
        let streams = [await standard.events(), await direct.events()]
        return AsyncStream { output in
            let readers = streams.map { stream in
                Task {
                    for await event in stream {
                        guard !Task.isCancelled else { break }
                        output.yield(event)
                    }
                }
            }
            output.onTermination = { _ in readers.forEach { $0.cancel() } }
        }
    }

    func start(request: DownloadRequest, ticket: MediaTicket) async throws -> TransferHandle {
        if ticket.requestPolicy.prefersDirect {
            directJobs.insert(request.jobID)
            return try await direct.start(request: request, ticket: ticket)
        }
        directJobs.remove(request.jobID)
        return try await standard.start(request: request, ticket: ticket)
    }

    private func engine(_ handle: TransferHandle) -> any BackgroundTransferEngine {
        directJobs.contains(handle.id) ? direct : standard
    }

    func pause(_ handle: TransferHandle) async throws { try await engine(handle).pause(handle) }
    func resume(_ handle: TransferHandle) async throws { try await engine(handle).resume(handle) }
    func cancel(_ handle: TransferHandle) async throws {
        try await engine(handle).cancel(handle)
        directJobs.remove(handle.id)
    }

    func restoreTransfers() async throws -> [UUID: TransferHandle] {
        var tasks = try await standard.restoreTransfers()
        let bypass = try await direct.restoreTransfers()
        for (id, handle) in bypass {
            if let duplicate = tasks[id] { try await standard.cancel(duplicate) }
            tasks[id] = handle
        }
        directJobs = Set(bypass.keys)
        return tasks
    }

    func handleBackgroundSessionEvents(identifier: String,
                                       completionHandler: @escaping @MainActor @Sendable () -> Void) async {
        let target = identifier == Self.directIdentifier ? direct : standard
        await target.handleBackgroundSessionEvents(identifier: identifier, completionHandler: completionHandler)
    }
}
