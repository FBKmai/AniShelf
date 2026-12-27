import Foundation
import SwiftData
import XCTest
@testable import AniShelf

private func request(_ episode: Int, source: String = "A", work: String = "42") -> DownloadRequest {
    let ref = SourceEpisodeReference(sourceID: source, sourceAnimeID: work, routeID: "main",
                                     episodeID: String(episode), episodeNumber: Double(episode), title: "第\(episode)集",
                                     rawURL: "https://cdn.example.org/episode", isDirectMedia: true)
    return DownloadRequest(jobID: UUID(), canonicalAnimeID: work, animeTitle: "示例", coverURL: nil,
                           sourceID: source, sourceName: source, routeID: ref.routeID, routeName: "线路",
                           episodeRef: ref, createdAt: Date())
}

private func asset(_ request: DownloadRequest, kind: OfflineAssetType = .directMP4) -> OfflineAssetDescriptor {
    let ref = request.episodeRef
    return OfflineAssetDescriptor(id: UUID(), jobID: request.jobID, canonicalAnimeID: request.canonicalAnimeID,
                                  sourceID: request.sourceID, sourceAnimeID: ref.sourceAnimeID, routeID: ref.routeID,
                                  episodeID: ref.episodeID, episodeTitle: ref.title, episodeNumber: ref.episodeNumber,
                                  assetType: kind, relativeLocation: "OfflineMedia/example", bookmarkData: nil,
                                  sizeBytes: 123, isPlayableOffline: true, verifiedAt: Date(), isMissing: false)
}

private actor Repository: LibraryRepositoryProtocol {
    var rows: [UUID: DownloadJobSnapshot] = [:]
    var requests: [UUID: DownloadRequest] = [:]
    var commits: [UUID] = []
    var rejectCommits = false

    func seed(_ request: DownloadRequest, state: DownloadState, kind: OfflineAssetType = .directMP4) {
        var job = DownloadJob(request: request).snapshot
        job.state = state
        job.assetType = kind
        save(job: job, request: request, handle: nil)
    }
    func failCommits() { rejectCommits = true }
    func save(job: DownloadJobSnapshot, request: DownloadRequest, handle: TransferHandle?) {
        rows[job.id] = job
        requests[job.id] = request
    }
    func commit(asset: OfflineAssetDescriptor, for request: DownloadRequest) throws {
        if rejectCommits { throw AppError.persistenceFailed(reason: "模拟事务失败") }
        commits.append(asset.jobID)
        rows[asset.jobID]?.state = .completed
    }
    func jobs() -> [DownloadJobSnapshot] { rows.values.sorted { $0.createdAt < $1.createdAt } }
    func request(jobID: UUID) -> DownloadRequest? { requests[jobID] }
    func removeJob(jobID: UUID) { rows[jobID] = nil; requests[jobID] = nil }
    func works() -> [LibraryWorkDTO] { [] }
    func episodes(workID: UUID) -> [LibraryEpisodeDTO] { [] }
    func removeAsset(assetID: UUID) {}
    func setFavorite(_ favorite: Bool, workID: UUID) {}
    func save(progress: PlaybackProgressDTO) {}
}

private actor Engine: CheckpointTransferEngine, BackgroundTransferEngine {
    nonisolated let kind: OfflineAssetType
    private let channel = AsyncStream<TransferEvent>.makeStream()
    private var restored: [UUID: TransferHandle] = [:]
    private var active: [UUID: DownloadRequest] = [:]
    private(set) var starts: [UUID] = []
    private(set) var cancelled: [UUID] = []
    private(set) var resumed: [UUID] = []
    private(set) var peak = 0
    private(set) var perSourcePeak = 0
    private(set) var restores = 0
    private let failures: [AppError]

    init(_ kind: OfflineAssetType = .directMP4, failures: [AppError] = []) {
        self.kind = kind
        self.failures = failures
    }
    func handleBackgroundSessionEvents(identifier: String,
                                       completionHandler: @escaping @MainActor @Sendable () -> Void) async {
        await completionHandler()
    }
    func events() -> AsyncStream<TransferEvent> { channel.stream }
    func start(request: DownloadRequest, ticket: MediaTicket) -> TransferHandle {
        let id = request.jobID
        starts.append(id)
        active[id] = request
        peak = max(peak, active.count)
        perSourcePeak = max(perSourcePeak, active.values.filter { $0.sourceID == request.sourceID }.count)
        if starts.count <= failures.count {
            active[id] = nil
            // An engine can emit before its start call returns the handle.
            channel.continuation.yield(.failed(jobID: id, error: failures[starts.count - 1]))
        }
        return TransferHandle(id: id, engineKind: kind, systemTaskIdentifier: starts.count, createdAt: Date())
    }
    func pause(_ handle: TransferHandle) { active[handle.id] = nil }
    private var stale = false
    func discardCheckpoint() { stale = true }
    func currentHandle(for id: UUID) -> TransferHandle? { restored[id] }
    func resume(_ handle: TransferHandle) throws {
        resumed.append(handle.id)
        if stale { throw AppError.downloadFailed(reason: "任务不可恢复") }
    }
    func cancel(_ handle: TransferHandle) {
        active[handle.id] = nil
        cancelled.append(handle.id)
        restored[handle.id] = nil
    }
    func seed(_ request: DownloadRequest, checkpoint: Bool = false) {
        restored[request.jobID] = TransferHandle(id: request.jobID, engineKind: kind,
                                                 systemTaskIdentifier: checkpoint ? nil : 37, createdAt: Date())
    }
    func restoreTransfers() -> [UUID: TransferHandle] { restores += 1; return restored }
    func emit(_ event: TransferEvent) { channel.continuation.yield(event) }
    func complete(_ request: DownloadRequest) {
        active[request.jobID] = nil
        emit(.completed(jobID: request.jobID, asset: asset(request, kind: kind)))
    }
}

private actor Resolver: MediaResolving {
    private var failures: [AppError]
    private(set) var calls: [SourceEpisodeReference] = []
    private let replacement: SourceEpisodeReference?
    init(_ failures: [AppError] = [], replacement: SourceEpisodeReference? = nil) {
        self.failures = failures
        self.replacement = replacement
    }
    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) throws -> MediaTicket {
        XCTAssertEqual(intent, .offlineDownload)
        calls.append(episode)
        if !failures.isEmpty { throw failures.removeFirst() }
        let hls = episode.sourceID == "HLS"
        let policy = RequestPolicy(allowedHosts: ["cdn.example.org"], referer: nil, origin: nil,
                                   userAgent: nil, cookieScope: nil, timeoutSeconds: 20)
        return MediaTicket(id: UUID(), episodeRef: replacement ?? episode, kind: hls ? .hls : .mp4,
                           url: URL(string: "https://cdn.example.org/content")!, expiresAt: nil,
                           requestPolicy: policy, sessionScope: nil, offlineCapability: hls ? .nativeHLS : .directFile)
    }
}

private actor Sessions: SessionProviding {
    private(set) var generations: [Int] = []
    func session(for scope: SessionScope) -> SessionSnapshot {
        SessionSnapshot(scope: scope, generation: 7 + generations.count, cookies: [], bearerToken: nil,
                        expiresAt: nil, validatedAt: Date())
    }
    func refresh(for scope: SessionScope, failedGeneration: Int) -> SessionSnapshot {
        generations.append(failedGeneration)
        return session(for: scope)
    }
    func logout(scope: SessionScope) {}
}

private actor ClockLog {
    private(set) var waits: [Duration] = []
    func record(_ value: Duration) { waits.append(value) }
}

private struct Fixture: Sendable {
    let repository = Repository()
    let resolver: Resolver
    let file: Engine
    let hls = Engine(.nativeHLS)
    let clock = ClockLog()
    let paths = AsyncStream<NetworkMonitor.Status>.makeStream()
    let coordinator: DownloadCoordinator

    init(resolver: Resolver = Resolver(), file: Engine = Engine(), bytes: Int64 = .max,
         network: NetworkMonitor.Status = .wifi, sessions: Sessions? = nil,
         inactivityTimeout: Duration = .seconds(180)) {
        self.resolver = resolver
        self.file = file
        let stream = paths.stream
        coordinator = DownloadCoordinator(resolver: resolver, repository: repository, engines: [file, hls],
                                          sessions: sessions, scopeForSource: { source in
            guard sessions != nil else { return nil }
            return SessionScope(sourceID: source, origin: "https://example.org", accountID: "test")
        }, network: { stream }, availableBytes: { bytes }, inactivityTimeout: inactivityTimeout,
           sleep: { [clock] in await clock.record($0) })
        paths.continuation.yield(network)
    }

    // No unbounded awaits on a broken scheduler. Every wait observes an actual state/event.
    func wait(for id: UUID, _ state: DownloadState) async throws -> DownloadJobSnapshot {
        let snapshots = try await matching { rows in rows.contains { $0.id == id && $0.state == state } }
        return try XCTUnwrap(snapshots.first { $0.id == id })
    }

    func matching(_ predicate: @escaping @Sendable ([DownloadJobSnapshot]) -> Bool) async throws -> [DownloadJobSnapshot] {
        let stream = await coordinator.snapshots()
        return try await first(in: stream, matching: predicate)
    }
}

private struct TimedOut: Error {}

private func first<T: Sendable>(in stream: AsyncStream<T>, matching predicate: @escaping @Sendable (T) -> Bool) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            for await value in stream where predicate(value) { return value }
            throw TimedOut()
        }
        group.addTask {
            try await Task.sleep(for: .seconds(3))
            throw TimedOut()
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw TimedOut() }
        return result
    }
}

private struct LziDownloadClient: SiteHTTPClientProtocol {
    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        guard let url = request.url else { throw AppError.networkUnavailable }
        let data: Data
        switch url.pathExtension {
        case "m3u8": data = Data("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n1.ts\n#EXT-X-ENDLIST".utf8)
        case "ts": data = Data(repeating: 0x47, count: 32)
        default:
            data = Data(#"""
            {"code":1,"list":[{"vod_id":"42","vod_name":"示例","vod_play_from":"lzm3u8",
              "vod_play_url":"01$https://v.lzcdn31.com/1/index.m3u8#02$https://v.lzcdn31.com/2/index.m3u8"}]}
            """#.utf8)
        }
        return HTTPResponseDTO(statusCode: 200, url: url, headers: [:], data: data)
    }
}

final class DownloadCoordinatorTests: XCTestCase {
    @MainActor
    func testLegacyLziWaitsReloadExactEpisodesFromSwiftDataAndPassHLSProbe() async throws {
        let client = LziDownloadClient()
        let source = LziSource(client: client)
        let registry = SourceRegistry()
        await registry.register(source)
        let detail = try await source.detail(reference: .init(sourceID: "lzizy", sourceAnimeID: "42", detailURL: nil))
        let route = try XCTUnwrap(detail.routes.first)
        XCTAssertEqual(route.episodes.count, 2)
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let store = DownloadJobStore(modelContainer: container)
        let engine = Engine(.nativeHLS)
        let standard = Engine(.nativeHLS)
        let router = RoutedHLSDownloads(standard: standard, direct: engine)
        var items: [DownloadRequest] = []
        for (index, episode) in route.episodes.enumerated() {
            let item = DownloadRequest(jobID: UUID(), canonicalAnimeID: "work", animeTitle: detail.title,
                                       coverURL: nil, sourceID: episode.sourceID, sourceName: "量子资源",
                                       routeID: route.id, routeName: route.name, episodeRef: episode,
                                       createdAt: Date(timeIntervalSince1970: Double(100 + index)))
            var row = DownloadJob(request: item).snapshot
            row.state = index == 0 ? .waitingForVerification : .waitingForLogin
            try await store.save(job: row, request: item, handle: nil)
            let stored = try await store.request(jobID: item.jobID)
            XCTAssertEqual(stored?.episodeRef.rawURL, "")
            items.append(item)
        }
        let queue = DownloadCoordinator(resolver: MediaResolver(registry: registry, validator: MediaValidator(client: client)),
            repository: SwiftDataLibraryRepository(modelContainer: container), engines: [router], registry: registry,
            network: { AsyncStream { $0.yield(.wifi); $0.finish() } }, availableBytes: { .max })
        try await queue.restore()
        for item in items {
            _ = try await first(in: queue.snapshots()) { $0.contains { $0.id == item.jobID && $0.state == .downloading } }
            let handle = try await DownloadJobStore(modelContainer: container).handle(jobID: item.jobID)
            XCTAssertEqual(handle?.engineKind, .nativeHLS)
            await engine.complete(item)
            _ = try await first(in: queue.snapshots()) { $0.contains { $0.id == item.jobID && $0.state == .completed } }
        }
        let saved = try await DownloadJobStore(modelContainer: container).jobs()
        XCTAssertEqual(saved.map(\.state), [.completed, .completed])
        let starts = await engine.starts
        XCTAssertEqual(starts, items.map(\.jobID))
        let standardStarts = await standard.starts
        XCTAssertTrue(standardStarts.isEmpty)
    }

    func testRestoredWaitDoesNotBypassNewChallengeOrResumeUnrelatedAccounts() async throws {
        let fixture = Fixture(resolver: Resolver([.verificationRequired(sourceID: "lzizy", url: nil)]))
        let old = request(1, source: "lzizy"), other = request(2), paused = request(3, source: "lzizy")
        await fixture.repository.seed(old, state: .waitingForLogin)
        await fixture.file.seed(old, checkpoint: true)
        await fixture.repository.seed(other, state: .waitingForVerification)
        await fixture.repository.seed(paused, state: .paused)
        try await fixture.coordinator.restore()
        _ = try await fixture.wait(for: old.jobID, .waitingForVerification)
        try await fixture.coordinator.restore()
        let rows = await fixture.repository.jobs()
        XCTAssertEqual(rows.first { $0.id == other.jobID }?.state, .waitingForVerification)
        XCTAssertEqual(rows.first { $0.id == paused.jobID }?.state, .paused)
        let calls = await fixture.resolver.calls
        XCTAssertEqual(calls, [old.episodeRef])
        let cancelled = await fixture.file.cancelled
        XCTAssertEqual(cancelled, [old.jobID])
    }

    func testPolicyChangeUnblocksQueueWithoutPathChangeAndAppliesConcurrency() async throws {
        let fixture = Fixture(network: .cellular)
        try await fixture.coordinator.enqueue([request(1), request(2), request(3, source: "B")])
        _ = try await fixture.matching { $0.first?.errorMessage?.contains("Wi-Fi") == true }
        await fixture.coordinator.updateConfiguration(.init(maxConcurrentJobs: 3, maxConcurrentPerSource: 2, wifiOnly: false))
        _ = try await fixture.matching { $0.filter { $0.state == .downloading }.count == 3 }
        let persisted = await fixture.repository.jobs()
        XCTAssertTrue(persisted.allSatisfy { $0.errorMessage == nil })
    }

    func testMissingSuspendedHLSHandleReResolvesAndStartsOnlyOnce() async throws {
        let fixture = Fixture()
        let item = request(1, source: "HLS")
        await fixture.repository.seed(item, state: .paused, kind: .nativeHLS)
        await fixture.hls.seed(item, checkpoint: true)
        await fixture.hls.discardCheckpoint()
        try await fixture.coordinator.resume(jobID: item.jobID)
        _ = try await fixture.wait(for: item.jobID, .downloading)
        let resumed = await fixture.hls.resumed
        let starts = await fixture.hls.starts
        XCTAssertEqual(resumed, [item.jobID])
        XCTAssertEqual(starts, [item.jobID])
    }

    func testNetworkRetryUsesFileCheckpointRatherThanDeletingIt() async throws {
        let fixture = Fixture()
        let item = request(1)
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: item.jobID, .downloading)
        await fixture.file.seed(item, checkpoint: true)
        await fixture.file.emit(.failed(jobID: item.jobID, error: .networkUnavailable))
        _ = try await fixture.matching { $0.first?.state == .downloading && $0.first?.retryCount == 1 }
        let resumed = await fixture.file.resumed
        let cancelled = await fixture.file.cancelled
        XCTAssertEqual(resumed, [item.jobID])
        XCTAssertTrue(cancelled.isEmpty)
    }

    func testLateHLSVerificationWinsOverReplacementEvenOnWiFi() async throws {
        let fixture = Fixture()
        let item = request(1, source: "HLS")
        await fixture.repository.seed(item, state: .downloading, kind: .nativeHLS)
        try await fixture.coordinator.restore()
        await fixture.hls.emit(.stateChanged(jobID: item.jobID, state: .verifying, message: nil))
        _ = try await fixture.wait(for: item.jobID, .verifying)
        await fixture.hls.complete(item)
        _ = try await fixture.wait(for: item.jobID, .completed)
        let starts = await fixture.hls.starts
        XCTAssertTrue(starts.isEmpty)
    }

    func testStalledHLSVerificationReleasesSourceAndHonorsRetryBudget() async throws {
        let fixture = Fixture(inactivityTimeout: .milliseconds(300))
        await fixture.coordinator.updateConfiguration(.init(maxAutoRetries: 0))
        let item = request(1, source: "HLS"), next = request(2, source: "HLS")
        try await fixture.coordinator.enqueue([item, next])
        _ = try await fixture.wait(for: item.jobID, .downloading)
        await fixture.hls.emit(.stateChanged(jobID: item.jobID, state: .verifying, message: nil))
        let failed = try await fixture.wait(for: item.jobID, .failed)
        XCTAssertTrue(failed.errorMessage?.contains("校验") == true)
        _ = try await fixture.wait(for: next.jobID, .downloading)
        let starts = await fixture.hls.starts
        XCTAssertEqual(starts, [item.jobID, next.jobID])
    }

    func testTwelveEpisodesRespectBothConcurrencyLimitsAndSkipBlockedHead() async throws {
        let fixture = Fixture()
        let requests = (0..<12).map { request($0, source: ["A", "B", "C"][$0 / 4]) }
        try await fixture.coordinator.enqueue(requests)
        for count in 0..<12 {
            let rows = try await fixture.matching { rows in
                rows.filter { $0.state == .completed }.count == count && rows.contains { $0.state == .downloading }
                    && (count != 0 || rows.filter { $0.state == .downloading }.count == 2)
            }
            let running = rows.filter { [DownloadState.resolving, .downloading, .verifying].contains($0.state) }
            XCTAssertLessThanOrEqual(running.count, 2)
            XCTAssertEqual(Set(running.map(\.sourceID)).count, running.count)
            let next = try XCTUnwrap(rows.first { $0.state == .downloading })
            let item = try XCTUnwrap(requests.first { $0.jobID == next.id })
            await fixture.file.complete(item)
        }
        _ = try await fixture.matching { $0.count == 12 && $0.allSatisfy { $0.state == .completed } }
        let peak = await fixture.file.peak
        let perSource = await fixture.file.perSourcePeak
        let commits = await fixture.repository.commits
        XCTAssertEqual(peak, 2)
        XCTAssertEqual(perSource, 1)
        XCTAssertEqual(Set(commits), Set(requests.map(\.jobID)))
        XCTAssertEqual(commits.count, 12)
    }

    func testLibraryChangesReleaseCompletedEpisodeWithoutRestartingActiveWork() async throws {
        let fixture = Fixture()
        let item = request(1), other = request(2, source: "B")
        await fixture.repository.seed(item, state: .completed)
        try await fixture.coordinator.enqueue(other)
        _ = try await fixture.wait(for: other.jobID, .downloading)
        await fixture.repository.seed(item, state: .missing)
        try await fixture.coordinator.restore()
        _ = try await fixture.wait(for: item.jobID, .missing)
        await fixture.repository.removeJob(jobID: item.jobID)
        let rows = try await fixture.matching { $0.count == 1 }
        XCTAssertEqual(rows.first?.id, other.jobID)
        let replacement = request(1)
        try await fixture.coordinator.enqueue(replacement)
        _ = try await fixture.wait(for: replacement.jobID, .downloading)
        let starts = await fixture.file.starts
        XCTAssertEqual(starts, [other.jobID, replacement.jobID])
    }

    func testDuplicatesRejectedDuringTransferAfterCommitAndWithinBatch() async throws {
        let fixture = Fixture()
        let item = request(1)
        do { try await fixture.coordinator.enqueue([item, request(1)]); XCTFail("重复批次应被拒绝") }
        catch AppError.downloadFailed { }
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: item.jobID, .downloading)
        do { try await fixture.coordinator.enqueue(request(1)); XCTFail("进行中重复入队") }
        catch AppError.downloadFailed { }
        await fixture.file.complete(item)
        _ = try await fixture.wait(for: item.jobID, .completed)
        do { try await fixture.coordinator.enqueue(request(1)); XCTFail("已完成重复入队") }
        catch AppError.downloadFailed { }
        try await fixture.coordinator.enqueue(request(1, work: "other"))
    }

    func testInsufficientSpaceStopsBeforeResolutionAndExactThresholdAllowsStart() async throws {
        let threshold: Int64 = 2 * 1024 * 1024 * 1024
        let item = request(1)
        let low = Fixture(bytes: threshold - 1)
        let events = await low.coordinator.events()
        try await low.coordinator.enqueue(item)
        let failed = try await low.wait(for: item.jobID, .failed)
        let event = try await first(in: events) { if case .failed = $0 { true } else { false } }
        guard case let .failed(_, error) = event else { return XCTFail() }
        XCTAssertEqual(error, .insufficientStorage(requiredBytes: threshold, availableBytes: threshold - 1))
        XCTAssertEqual(failed.retryCount, 0)
        let calls = await low.resolver.calls
        let starts = await low.file.starts
        let commits = await low.repository.commits
        XCTAssertTrue(calls.isEmpty && starts.isEmpty && commits.isEmpty)
        let enough = Fixture(bytes: threshold)
        try await enough.coordinator.enqueue(item)
        _ = try await enough.wait(for: item.jobID, .downloading)
    }

    func testExpiredEngineLinkResolvesExactlyOnceMoreOnSameSource() async throws {
        let fixture = Fixture(file: Engine(failures: [.mediaURLExpired, .mediaURLExpired]))
        let item = request(1)
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: item.jobID, .failed)
        let calls = await fixture.resolver.calls
        XCTAssertEqual(calls, [item.episodeRef, item.episodeRef])
        let success = Fixture(resolver: Resolver([.mediaURLExpired]))
        try await success.coordinator.enqueue(item)
        _ = try await success.wait(for: item.jobID, .downloading)
        let resolutions = await success.resolver.calls
        XCTAssertEqual(resolutions.count, 2)
    }

    func testTemporaryFailuresBackOffThreeTimesThenStop() async throws {
        let error = AppError.sourceUnavailable(sourceID: "A", reason: "Media HTTP 503")
        let fixture = Fixture(file: Engine(failures: [.networkUnavailable, error, .sourceTimeout(sourceID: "A"), error]))
        let item = request(1)
        try await fixture.coordinator.enqueue(item)
        let failed = try await fixture.wait(for: item.jobID, .failed)
        let waits = await fixture.clock.waits
        let starts = await fixture.file.starts
        XCTAssertEqual(waits, [.seconds(1), .seconds(2), .seconds(4)])
        XCTAssertEqual(failed.retryCount, 3)
        XCTAssertEqual(starts, Array(repeating: item.jobID, count: 4))
        try await fixture.coordinator.retry(jobID: item.jobID)
        let restarted = try await fixture.wait(for: item.jobID, .downloading)
        XCTAssertEqual(restarted.retryCount, 0)
    }

    func testCancelIgnoresLateCompletionAndDuplicateEventsAreIdempotent() async throws {
        let fixture = Fixture()
        let item = request(1), next = request(2)
        let firstListener = await fixture.coordinator.events()
        let secondListener = await fixture.coordinator.events()
        try await fixture.coordinator.enqueue([item, next])
        _ = try await fixture.wait(for: item.jobID, .downloading)
        try await fixture.coordinator.cancel(jobID: item.jobID)
        await fixture.file.complete(item)
        _ = try await fixture.wait(for: next.jobID, .downloading)
        await fixture.file.emit(.stateChanged(jobID: next.jobID, state: .completed, message: nil))
        await fixture.file.complete(next)
        await fixture.file.complete(next)
        // A subsequent event on the same FIFO proves the late events have been consumed.
        let last = request(3)
        try await fixture.coordinator.enqueue(last)
        _ = try await fixture.wait(for: last.jobID, .downloading)
        await fixture.file.emit(.progress(jobID: last.jobID, progress: 0.5, downloadedBytes: 5, expectedBytes: 10))
        let rows = try await fixture.matching { $0.last?.downloadedBytes == 5 }
        XCTAssertEqual(rows.first?.state, .cancelled)
        let commits = await fixture.repository.commits
        XCTAssertEqual(commits, [next.jobID])
        for listener in [firstListener, secondListener] {
            let event = try await first(in: listener) { if case .completed = $0 { true } else { false } }
            guard case .completed(let id, _) = event else { return XCTFail() }
            XCTAssertEqual(id, next.jobID)
        }
    }

    func testWiFiGateAndNativeHLSDispatch() async throws {
        let fixture = Fixture(network: .cellular)
        let item = request(1, source: "HLS")
        try await fixture.coordinator.enqueue(item)
        let rows = try await fixture.matching { !$0.isEmpty }
        XCTAssertEqual(rows.first?.state, .queued)
        fixture.paths.continuation.yield(.wifi)
        let job = try await fixture.wait(for: item.jobID, .downloading)
        XCTAssertEqual(job.assetType, .nativeHLS)
        await fixture.hls.complete(item)
        _ = try await fixture.wait(for: item.jobID, .completed)
        let direct = await fixture.file.starts
        XCTAssertTrue(direct.isEmpty)
    }

    func testRegressiveHLSSamplesDoNotEraseProgressBeforeVerification() async throws {
        let fixture = Fixture()
        let item = request(1, source: "HLS")
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: item.jobID, .downloading)
        await fixture.hls.emit(.progress(jobID: item.jobID, progress: 0.7, downloadedBytes: 900, expectedBytes: nil))
        await fixture.hls.emit(.progress(jobID: item.jobID, progress: 0, downloadedBytes: 0, expectedBytes: 100))
        await fixture.hls.emit(.stateChanged(jobID: item.jobID, state: .verifying, message: nil))
        let row = try await fixture.wait(for: item.jobID, .verifying)
        XCTAssertEqual(row.progress, 0.7)
        XCTAssertEqual(row.downloadedBytes, 900)
        XCTAssertNil(row.expectedBytes)
    }

    func testHLSFullTimelineWithUnknownBytesRequiresValidationBeforeReportingPackageSize() async throws {
        let fixture = Fixture()
        let item = request(5, source: "HLS")
        let id = item.jobID
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: id, .downloading)
        await fixture.hls.emit(.progress(jobID: id, progress: 1, downloadedBytes: 0, expectedBytes: nil))
        await fixture.hls.emit(.stateChanged(jobID: id, state: .verifying, message: nil))
        let verifying = try await fixture.wait(for: id, .verifying)
        XCTAssertEqual(verifying.progress, 1)
        XCTAssertNil(verifying.expectedBytes)
        let before = await fixture.repository.commits
        XCTAssertTrue(before.isEmpty)
        await fixture.hls.complete(item)
        let saved = try await fixture.wait(for: id, .completed)
        XCTAssertEqual(saved.downloadedBytes, 123)
        XCTAssertEqual(saved.expectedBytes, saved.downloadedBytes)
        let after = await fixture.repository.commits
        XCTAssertEqual(after, [id])
    }

    func testHLSRetryAfterFailedVerificationStartsWithFreshTimeline() async throws {
        let fixture = Fixture()
        let item = request(5, source: "HLS")
        let id = item.jobID
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: id, .downloading)
        await fixture.hls.emit(.progress(jobID: id, progress: 1, downloadedBytes: 500, expectedBytes: 500))
        await fixture.hls.emit(.stateChanged(jobID: id, state: .verifying, message: nil))
        await fixture.hls.emit(.failed(jobID: id, error: .corruptedAsset(reason: "HLS 缓存不可离线播放")))
        let failed = try await fixture.wait(for: id, .failed)
        XCTAssertTrue(failed.errorMessage?.contains("缓存") == true)
        try await fixture.coordinator.retry(jobID: id)
        let restarted = try await fixture.wait(for: id, .downloading)
        XCTAssertEqual(restarted.progress, 0)
        XCTAssertEqual(restarted.downloadedBytes, 0)
        XCTAssertNil(restarted.expectedBytes)
    }

    func testWrappedHLSConnectionLossRetriesAndCompletesSameJob() async throws {
        let fixture = Fixture()
        let item = request(1, source: "HLS")
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: item.jobID, .downloading)
        let wrapped = NSError(domain: "AVFoundationErrorDomain", code: -11800,
                              userInfo: [NSUnderlyingErrorKey: URLError(.networkConnectionLost) as NSError])
        let error = AssetDownloadSessionDelegate.transferError(wrapped, sourceID: item.sourceID)
        await fixture.hls.emit(.failed(jobID: item.jobID, error: error))
        _ = try await fixture.matching { jobs in
            jobs.contains { $0.id == item.jobID && $0.retryCount == 1 && $0.state == .downloading }
        }
        await fixture.hls.complete(item)
        _ = try await fixture.wait(for: item.jobID, .completed)
        let starts = await fixture.hls.starts
        let commits = await fixture.repository.commits
        XCTAssertEqual(starts, [item.jobID, item.jobID])
        XCTAssertEqual(commits, [item.jobID])
    }

    func testSessionRecoveryUsesFailedGenerationOnceThenWaitsForLogin() async throws {
        let sessions = Sessions()
        let expired = AppError.sessionExpired(sourceID: "A")
        let fixture = Fixture(resolver: Resolver([expired, expired]), sessions: sessions)
        let item = request(1)
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: item.jobID, .waitingForLogin)
        let generations = await sessions.generations
        let calls = await fixture.resolver.calls
        XCTAssertEqual(generations, [7])
        XCTAssertEqual(calls.count, 2)
        try await fixture.coordinator.resume(jobID: item.jobID)
        _ = try await fixture.wait(for: item.jobID, .downloading)
    }

    func testVerificationBlocksOnlyItsSourceUntilManualResume() async throws {
        let fixture = Fixture(resolver: Resolver([.verificationRequired(sourceID: "A", url: nil)]))
        let item = request(1), same = request(2), other = request(1, source: "B")
        try await fixture.coordinator.enqueue([item, same])
        _ = try await fixture.wait(for: item.jobID, .waitingForVerification)
        try await fixture.coordinator.enqueue(other)
        _ = try await fixture.wait(for: other.jobID, .downloading)
        let starts = await fixture.file.starts
        XCTAssertEqual(starts, [other.jobID])
        try await fixture.coordinator.resume(jobID: item.jobID)
        _ = try await fixture.wait(for: item.jobID, .downloading)
        await fixture.file.complete(item)
        _ = try await fixture.wait(for: same.jobID, .downloading)
    }

    func testRestoreAdoptsLiveTransferRequeuesInterruptedAndCleansCancelled() async throws {
        let fixture = Fixture()
        let live = request(1), interrupted = request(2), cancelled = request(3), checkpoint = request(4, source: "B")
        await fixture.repository.seed(live, state: .downloading)
        await fixture.repository.seed(interrupted, state: .verifying)
        await fixture.repository.seed(cancelled, state: .cancelled)
        await fixture.repository.seed(checkpoint, state: .paused)
        await fixture.file.seed(live)
        await fixture.file.seed(cancelled)
        await fixture.file.seed(checkpoint, checkpoint: true)
        try await fixture.coordinator.reconcileOnLaunch()
        try await fixture.coordinator.restore()
        _ = try await fixture.wait(for: live.jobID, .downloading)
        let starts = await fixture.file.starts
        let cleanups = await fixture.file.cancelled
        let restores = await fixture.hls.restores
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(cleanups, [cancelled.jobID])
        XCTAssertEqual(restores, 1)
        try await fixture.coordinator.resume(jobID: checkpoint.jobID)
        _ = try await fixture.wait(for: checkpoint.jobID, .downloading)
        let resumed = await fixture.file.resumed
        XCTAssertEqual(resumed, [checkpoint.jobID])
        await fixture.file.complete(live)
        _ = try await fixture.wait(for: interrupted.jobID, .downloading)
        let restarted = await fixture.file.starts
        XCTAssertEqual(restarted, [interrupted.jobID])
    }

    func testLateBackgroundCompletionWithoutSystemHandleIsCommittedOffline() async throws {
        let fixture = Fixture(network: .offline)
        let item = request(1)
        await fixture.repository.seed(item, state: .downloading)
        try await fixture.coordinator.restore()
        await fixture.file.complete(item)
        _ = try await fixture.wait(for: item.jobID, .completed)
        let commits = await fixture.repository.commits
        let starts = await fixture.file.starts
        XCTAssertEqual(commits, [item.jobID])
        XCTAssertTrue(starts.isEmpty)
    }

    func testPauseResumeUsesCheckpointAndRemovalClearsHistory() async throws {
        let fixture = Fixture()
        let item = request(1)
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: item.jobID, .downloading)
        try await fixture.coordinator.pause(jobID: item.jobID)
        _ = try await fixture.wait(for: item.jobID, .paused)
        try await fixture.coordinator.resume(jobID: item.jobID)
        _ = try await fixture.wait(for: item.jobID, .downloading)
        let starts = await fixture.file.starts
        let resumed = await fixture.file.resumed
        XCTAssertEqual(starts, [item.jobID])
        XCTAssertEqual(resumed, [item.jobID])
        try await fixture.coordinator.remove(jobID: item.jobID)
        let saved = await fixture.repository.jobs()
        XCTAssertTrue(saved.isEmpty)
    }

    func testForeignTicketAndFailedCommitCannotComplete() async throws {
        let item = request(1)
        let wrong = Fixture(resolver: Resolver(replacement: request(1, source: "B").episodeRef))
        try await wrong.coordinator.enqueue(item)
        _ = try await wrong.wait(for: item.jobID, .failed)
        let starts = await wrong.file.starts
        XCTAssertTrue(starts.isEmpty)
        let fixture = Fixture()
        await fixture.repository.failCommits()
        try await fixture.coordinator.enqueue(item)
        _ = try await fixture.wait(for: item.jobID, .downloading)
        await fixture.file.complete(item)
        let failed = try await fixture.wait(for: item.jobID, .failed)
        XCTAssertTrue(failed.errorMessage?.contains("番库入库") == true)
        let commits = await fixture.repository.commits
        XCTAssertTrue(commits.isEmpty)
    }

    func testFailureRecordRestoresOnlyMatchingAttemptAndNeverStoresRawErrors() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadFailureRecord.Store(directory: directory)
        var job = DownloadJob(request: request(5, source: "HLS")).snapshot
        job.state = .failed
        let transfer = DownloadFailureRecord(stage: .transfer, error: .hlsTransferFailed(code: -11800, underlyingCode: -1001),
                                             updatedAt: job.updatedAt)
        try store.save(transfer, for: job.id)
        XCTAssertTrue(store.restore(job)?.contains("-11800 / -1001") == true)
        job.updatedAt.addTimeInterval(1)
        XCTAssertNil(store.restore(job))
        let raw = "https://example.org/private-playlist.m3u8"
        let failure = DownloadFailureRecord(stage: .validation, error: .corruptedAsset(reason: raw), updatedAt: job.updatedAt)
        try store.save(failure, for: job.id)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(failure), as: UTF8.self).contains(raw))
        XCTAssertTrue(store.restore(job)?.contains("离线包校验") == true)
        store.remove(job.id)
        XCTAssertNil(store.restore(job))
    }

    func testStateMachineRejectsOutOfOrderTerminalUpdates() {
        XCTAssertTrue(DownloadStateMachine.canTransition(from: .verifying, to: .completed))
        XCTAssertTrue(DownloadStateMachine.canTransition(from: .completed, to: .missing))
        XCTAssertTrue(DownloadStateMachine.canTransition(from: .missing, to: .queued))
        XCTAssertFalse(DownloadStateMachine.canTransition(from: .downloading, to: .completed))
        XCTAssertFalse(DownloadStateMachine.canTransition(from: .verifying, to: .downloading))
        XCTAssertFalse(DownloadStateMachine.canTransition(from: .cancelled, to: .completed))
        XCTAssertFalse(DownloadStateMachine.canTransition(from: .removing, to: .queued))
    }
}
