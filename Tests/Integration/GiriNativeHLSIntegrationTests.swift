import AVFoundation
import SwiftData
import XCTest
@testable import AniShelf

final class GiriNativeHLSIntegrationTests: XCTestCase {
    @MainActor
    func testFailedTimelineRestoresDiagnosticAfterSwiftDataReloadAndClearsOnRetry() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DownloadFailureRecord.Store(directory: directory)
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let request = IntegrationTransfer.request(number: 5)
        var job = DownloadJob(request: request).snapshot
        job.state = .failed
        job.assetType = .nativeHLS
        job.progress = 1
        job.errorMessage = request.episodeRef.rawURL
        try await DownloadJobStore(modelContainer: container).save(job: job, request: request, handle: nil)
        let record = DownloadFailureRecord(stage: .validation, error: .corruptedAsset(reason: "HLS 缓存不可离线播放"),
                                           updatedAt: job.updatedAt)
        try store.save(record, for: job.id)
        let client = IntegrationHTTP { _, _ in throw URLError(.notConnectedToInternet) }
        let queue = DownloadCoordinator(
            resolver: MediaResolver(registry: SourceRegistry(), validator: MediaValidator(client: client)),
            repository: SwiftDataLibraryRepository(modelContainer: container), engines: [], failureStore: store,
            network: { AsyncStream { $0.finish() } }
        )
        try await queue.restore()
        let restored = try await integrationFirst(queue.snapshots())
        XCTAssertEqual(restored.first?.errorMessage, record.message)
        try await queue.retry(jobID: job.id)
        XCTAssertNil(store.restore(job))
    }

    /// Opt in only on a disposable simulator: this transfers one full episode. No archive or IPA required.
    @MainActor
    func testEpisode05DownloadCommitAndLocalReopen() async throws {
        #if targetEnvironment(simulator)
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RUN_GIRI_HLS_TEST"] == "1",
                          "Set RUN_GIRI_HLS_TEST=1 in the Xcode Test action to enable the live transfer.")
        let run = UUID().uuidString
        let client = SiteHTTPClient()
        let catalog = RuleCatalog(directory: URL.temporaryDirectory.appending(path: run))
        let registry = SourceRegistry(catalog: catalog, client: client)
        let provider = await registry.provider(for: "girigirilove")
        let source = try XCTUnwrap(provider)
        let detail = try await source.detail(reference: .init(sourceID: source.descriptor.id,
                                                              sourceAnimeID: "27203", detailURL: nil))
        let route = try XCTUnwrap(detail.routes.first { $0.name == "cht" })
        let episode = try XCTUnwrap(route.episodes.first { $0.title == "05" })
        let request = DownloadRequest(jobID: UUID(), canonicalAnimeID: run, animeTitle: detail.title,
                                      coverURL: detail.coverURL, sourceID: source.descriptor.id,
                                      sourceName: source.descriptor.displayName, routeID: route.id, routeName: route.name,
                                      episodeRef: episode, createdAt: Date())
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let engine = NativeHLSDownloadEngine(sessionIdentifier: "test.giri.hls." + run)
        let queue = DownloadCoordinator(
            resolver: MediaResolver(registry: registry, validator: MediaValidator(client: client)),
            repository: SwiftDataLibraryRepository(modelContainer: container), engines: [engine],
            configuration: DownloadConfiguration(maxAutoRetries: 0), registry: registry,
            network: { AsyncStream { $0.yield(.wifi); $0.finish() } }
        )
        let stream = await queue.snapshots()
        try await queue.enqueue(request)
        let batch: [DownloadJobSnapshot]
        do {
            batch = try await integrationFirst(stream, timeout: .seconds(1200)) { jobs in
                jobs.contains { job in
                    job.id == request.jobID && [.completed, .failed, .waitingForLogin, .waitingForVerification, .cancelled].contains(job.state)
                }
            }
        } catch {
            try? await queue.cancel(jobID: request.jobID)
            throw error
        }
        let result = try XCTUnwrap(batch.first { $0.id == request.jobID })
        guard result.state == .completed else {
            return XCTFail("\(result.state.rawValue), progress=\(result.progress): \(result.errorMessage ?? "no diagnostic")")
        }
        let reader = SwiftDataLibraryRepository(modelContainer: container)
        let works = try await reader.works()
        let work = try XCTUnwrap(works.first { $0.canonicalID == run })
        let rows = try await reader.episodes(workID: work.id)
        let asset = try XCTUnwrap(rows.first?.asset)
        let store = OfflineAssetStore()
        guard asset.jobID == request.jobID, asset.assetType == .nativeHLS else { return XCTFail("Wrong offline asset") }
        defer { try? store.remove(asset) }
        XCTAssertGreaterThan(asset.sizeBytes, 0)
        XCTAssertEqual(asset.sizeBytes, result.downloadedBytes)
        let local = try await PlaybackSource.offline(asset, root: store.paths.support)
        XCTAssertTrue(local.url.isFileURL)
        XCTAssertTrue(local.assetCache?.isPlayableOffline == true)
        let duration = try await local.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0)
        #else
        throw XCTSkip("Requires an isolated iOS simulator")
        #endif
    }
}
