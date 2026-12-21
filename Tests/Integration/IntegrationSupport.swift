import Foundation
import XCTest
@testable import AniShelf

// Bound waits for callbacks, not the order or timing of the operations under test.
func integrationFirst<Element: Sendable>(
    _ stream: AsyncStream<Element>, timeout: Duration = .seconds(10),
    matching predicate: @escaping @Sendable (Element) -> Bool = { _ in true }
) async throws -> Element {
    try await withThrowingTaskGroup(of: Element.self) { group in
        group.addTask {
            for await value in stream where predicate(value) { return value }
            throw CancellationError()
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw URLError(.timedOut)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw CancellationError() }
        return first
    }
}

struct IntegrationHTTP: SiteHTTPClientProtocol {
    let respond: @Sendable (URLRequest, RequestPolicy) async throws -> HTTPResponseDTO

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        guard let host = request.url?.host, policy.allowedHosts.contains(host) else {
            throw URLError(.badURL)
        }
        return try await respond(request, policy)
    }
}

// Only the system transfer boundary is simulated. The coordinator still resolves and
// probes the ticket, runs the state machine and commits the engine's verified descriptor.
struct IntegrationTransfer: TransferEngine {
    let kind = OfflineAssetType.directMP4
    private let channel = AsyncStream<TransferEvent>.makeStream()

    func events() async -> AsyncStream<TransferEvent> { channel.stream }
    func emit(_ event: TransferEvent) { channel.continuation.yield(event) }
    func restoreTransfers() async throws -> [UUID: TransferHandle] { [:] }
    func start(request: DownloadRequest, ticket: MediaTicket) async throws -> TransferHandle {
        guard ticket.kind == .mp4, ticket.offlineCapability == .directFile,
              ticket.episodeRef == request.episodeRef else { throw URLError(.badServerResponse) }
        return TransferHandle(id: UUID(), engineKind: kind, systemTaskIdentifier: 1, createdAt: Date())
    }
    func pause(_ handle: TransferHandle) async throws {}
    func resume(_ handle: TransferHandle) async throws {}
    func cancel(_ handle: TransferHandle) async throws {}

    static func request(number: Int = 1) -> DownloadRequest {
        let source = GiriSource.defaultDescriptor
        let episode = SourceEpisodeReference(
            sourceID: source.id, sourceAnimeID: "27203", routeID: "0:mp4", episodeID: "0:\(number)",
            episodeNumber: Double(number), title: "第\(number)集",
            rawURL: "https://akua.girigirilove.com/27203/\(number).mp4", isDirectMedia: true
        )
        return DownloadRequest(jobID: UUID(), canonicalAnimeID: "council", animeTitle: "学生会也有洞！",
                               coverURL: nil, sourceID: source.id, sourceName: source.displayName,
                               routeID: episode.routeID, routeName: "MP4", episodeRef: episode, createdAt: Date())
    }

    func coordinator(client: any SiteHTTPClientProtocol, repository: SwiftDataLibraryRepository,
                     broker: SessionBroker? = nil, scope: SessionScope? = nil) async -> DownloadCoordinator {
        let registry = SourceRegistry()
        await registry.register(GiriSource(client: client))
        let resolver = MediaResolver(registry: registry, validator: MediaValidator(client: client))
        return DownloadCoordinator(
            resolver: resolver, repository: repository, engines: [self], sessions: broker,
            scopeForSource: { $0 == scope?.sourceID ? scope : nil }, registry: registry,
            network: { AsyncStream { $0.yield(.wifi); $0.finish() } }, availableBytes: { Int64.max }
        )
    }

    static func wait(for state: DownloadState, jobID: UUID, in queue: DownloadCoordinator) async throws {
        let snapshots = await queue.snapshots()
        let batch = try await integrationFirst(snapshots) { jobs in
            jobs.contains { $0.id == jobID && ($0.state == state || $0.state == .failed || $0.state == .cancelled) }
        }
        let job = try XCTUnwrap(batch.first { $0.id == jobID })
        guard job.state == state else {
            throw AppError.downloadFailed(reason: job.errorMessage ?? "Expected \(state), got \(job.state)")
        }
    }
}
