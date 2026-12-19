import AVFoundation
import AVKit
import Foundation
import SwiftData
import XCTest
@testable import AniShelf

final class LibraryOfflineLifecycleIntegrationTests: XCTestCase {
    @MainActor
    func testVerifiedDownloadIsIdempotentAndColdLibraryRestoresOfflinePlaybackAcrossFolds() async throws {
        let fixture = try OfflineLibraryFixture()
        defer { fixture.cleanUp() }
        let repo = fixture.repository
        let request = fixture.request, asset = fixture.asset
        let transfer = IntegrationTransfer()
        let queue = await transfer.coordinator(client: fixture.client, repository: repo)
        let events = await queue.snapshots()
        try await queue.enqueue(request)
        try await IntegrationTransfer.wait(for: .downloading, jobID: request.jobID, in: queue)
        transfer.emit(.completed(jobID: request.jobID, asset: asset))
        try await IntegrationTransfer.wait(for: .completed, jobID: request.jobID, in: queue)
        // The engine did not publish .verifying: the coordinator must insert that phase itself.
        var states: [DownloadState] = []
        for await batch in events {
            guard let job = batch.first else { continue }
            states.append(job.state)
            if job.state == .completed { break }
        }
        XCTAssertEqual(states, [.queued, .resolving, .downloading, .verifying, .completed])
        let initial = try await repo.works()
        let work = try XCTUnwrap(initial.first)
        let initialEpisodes = try await repo.episodes(workID: work.id)
        let episode = try XCTUnwrap(initialEpisodes.first)
        try await repo.commit(asset: asset, for: request)
        let jobs = try await repo.jobs()
        XCTAssertEqual(jobs.map(\.id), [request.jobID])
        XCTAssertEqual(jobs.first?.state, .completed)
        XCTAssertEqual(jobs.first?.downloadedBytes, asset.sizeBytes)
        try await fixture.storeCover(for: work.id)

        // A fresh model context and cache rule out identity-map and in-memory image hits.
        let library = fixture.reopen()
        let works = try await library.works(filter: .offline)
        XCTAssertEqual(works.map(\.id), [work.id])
        XCTAssertEqual(works.first?.downloadedEpisodeCount, 1)
        XCTAssertEqual(works.first?.knownEpisodeCount, 1)
        XCTAssertEqual(works.first?.coverLocalPath, fixture.paths.cover(work.id).path)
        let image = try await library.covers.image(workID: work.id, maxPixelSize: 1)
        XCTAssertEqual(image.width, 1)
        let rows = try await library.episodes(workID: work.id)
        XCTAssertEqual(rows.map(\.id), [episode.id])
        let stored = try XCTUnwrap(rows.first?.asset)
        XCTAssertEqual(stored.id, asset.id)
        let store = OfflineAssetStore(paths: fixture.paths)
        XCTAssertEqual(try store.playableURL(for: stored).path, fixture.mediaURL.path)
        let inventory = try StorageManager(store: store).summary(assetsByWork: [work.id: [stored]])
        XCTAssertEqual(inventory.totalOfflineBytes, asset.sizeBytes)
        XCTAssertEqual(inventory.workSizes[work.id], asset.sizeBytes)
        XCTAssertGreaterThan(inventory.coverCacheBytes, 0)

        let session = PlaybackSession(queue: PlaybackQueue(episodes: rows), library: library,
                                      assetRoot: fixture.paths.media)
        defer { session.stop() }
        try await session.playCurrent()
        session.pause()
        let item = try XCTUnwrap(session.player.currentItem)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while item.status == .unknown && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard item.status == .readyToPlay else { return XCTFail("Local MPEG-4 fixture failed to load: \(String(describing: item.error))") }
        await session.seek(to: 12)
        session.pause()
        XCTAssertEqual(session.currentPosition, 12, accuracy: 0.1)
        let router = SceneRouter()
        router.openDetail(.work(work.id))
        router.openPlayer(episodeID: episode.episodeID, sourceID: episode.sourceID, routeID: episode.routeID)
        let modes: [DuoLayoutMode] = [.halfFoldedHorizontalSplit, .regularSplit,
                                      .halfFoldedVerticalSplit, .compactSingleColumn]
        for mode in modes {
            router.handleLayoutChange(mode)
            let controller = AVPlayerViewController()
            PlayerControllerBridge(session: session).bind(controller)
            XCTAssertTrue(controller.player?.currentItem === item)
            PlayerControllerBridge.dismantleUIViewController(controller, coordinator: ())
            XCTAssertTrue(session.player.currentItem === item)
            XCTAssertEqual(session.currentPosition, 12, accuracy: 0.1)
            XCTAssertEqual(router.selectedWorkID, work.id)
            XCTAssertEqual(router.selectedEpisodeID, session.currentEpisode?.episodeID)
            XCTAssertEqual(router.selectedSourceID, episode.sourceID)
            XCTAssertEqual(router.selectedRouteID, episode.routeID)
            XCTAssertTrue(router.isPlayerPresented)
        }
        session.stop()
        await session.waitForPendingWrites()
        let reopened = fixture.reopen()
        let saved = try await reopened.episodes(workID: work.id)
        let progress = try XCTUnwrap(saved.first?.progress)
        XCTAssertEqual(progress.assetID, asset.id)
        XCTAssertEqual(progress.positionSeconds, 12, accuracy: 0.1)
        XCTAssertFalse(progress.isCompleted)
        let resumed = PlaybackSession(library: reopened, assetRoot: fixture.paths.media)
        try await resumed.play(asset: stored)
        resumed.pause()
        XCTAssertTrue(resumed.isOfflineAsset)
        XCTAssertEqual(resumed.currentEpisode?.id, episode.id)
        XCTAssertEqual(resumed.currentPosition, 12, accuracy: 0.1)
        resumed.stop()
        await resumed.waitForPendingWrites()
    }

    @MainActor
    func testWorkDeletionReleasesCoverMediaAndAllDatabaseRows() async throws {
        let fixture = try OfflineLibraryFixture()
        defer { fixture.cleanUp() }
        let work = try await fixture.commit()
        try await fixture.storeCover(for: work.id)
        let library = fixture.reopen()
        let episodes = try await library.episodes(workID: work.id)
        let episode = try XCTUnwrap(episodes.first)
        let progress = PlaybackProgressTracker(write: nil).save(episode: episode, assetID: fixture.asset.id,
                                                                position: 12, duration: 20)
        try await library.save(progress: progress)
        try await library.removeWork(workID: work.id)
        try await library.removeWork(workID: work.id)
        try await fixture.assertRemoved(workID: work.id)
    }

    @MainActor
    func testInterruptedTwoPhaseRemovalRecoversFromDurableMark() async throws {
        let fixture = try OfflineLibraryFixture()
        defer { fixture.cleanUp() }
        let work = try await fixture.commit()
        try await fixture.storeCover(for: work.id)
        let repo = fixture.repository
        let rows = try await repo.episodes(workID: work.id)
        var ledger = try LibraryLedger.load(fixture.paths)
        ledger.begin(work: work, episodes: rows, assetID: nil, keepProgress: false)
        try ledger.save(fixture.paths)
        let marked = try await repo.beginRemovingWork(workID: work.id)
        let visible = try await repo.works()
        let jobs = try await repo.jobs()
        XCTAssertEqual(marked.map(\.id), [fixture.asset.id])
        XCTAssertTrue(visible.isEmpty)
        XCTAssertEqual(jobs.map(\.state), [.removing])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.mediaURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.paths.cover(work.id).path))

        // Simulate process death between the SwiftData mark and the first filesystem removal.
        let restarted = fixture.reopen()
        try await restarted.reconcileAssets()
        try await restarted.reconcileAssets()
        try await fixture.assertRemoved(workID: work.id)
    }

    @MainActor
    func testReconciliationPersistsMissingAssetAndPreventsOfflinePlayback() async throws {
        let fixture = try OfflineLibraryFixture()
        defer { fixture.cleanUp() }
        let work = try await fixture.commit()
        try FileManager.default.removeItem(at: fixture.mediaURL)
        let library = fixture.reopen()
        try await library.reconcileAssets()
        let fresh = SwiftDataLibraryRepository(modelContainer: fixture.container)
        let rows = try await fresh.episodes(workID: work.id)
        let asset = try XCTUnwrap(rows.first?.asset)
        let jobs = try await fresh.jobs()
        let missing = try await library.works(filter: .missing)
        let offline = try await library.works(filter: .offline)
        XCTAssertTrue(asset.isMissing)
        XCTAssertEqual(jobs.map(\.state), [.missing])
        XCTAssertEqual(missing.map(\.id), [work.id])
        XCTAssertEqual(missing.first?.downloadedEpisodeCount, 0)
        XCTAssertTrue(offline.isEmpty)
        let session = PlaybackSession(queue: PlaybackQueue(episodes: rows), library: library,
                                      assetRoot: fixture.paths.media)
        defer { session.stop() }
        do {
            try await session.playCurrent()
            XCTFail("Missing assets must not open a player item")
        } catch let error as AppError {
            XCTAssertEqual(error, .assetMissing(assetID: asset.id))
        }
        XCTAssertNil(session.player.currentItem)
    }
}

@MainActor
private struct OfflineLibraryFixture {
    let container: ModelContainer
    let repository: SwiftDataLibraryRepository
    let paths: LibraryPaths
    let request = IntegrationTransfer.request()
    let asset: OfflineAssetDescriptor
    let mediaURL: URL
    let client: IntegrationHTTP

    init() throws {
        container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        repository = SwiftDataLibraryRepository(modelContainer: container)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        paths = LibraryPaths(library: root)
        let relative = "council/01.mp4"
        mediaURL = paths.media.appending(path: relative)
        let data: Data
        do {
            try FileManager.default.createDirectory(at: mediaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Audio-only MPEG-4 supplies a real seekable timeline without a bundled binary.
            let audio = paths.media.appending(path: "silent.m4a")
            try Self.writeSilence(to: audio)
            try FileManager.default.moveItem(at: audio, to: mediaURL)
            data = try Data(contentsOf: mediaURL)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        let ref = request.episodeRef
        asset = OfflineAssetDescriptor(
            id: UUID(), jobID: request.jobID, canonicalAnimeID: request.canonicalAnimeID, sourceID: ref.sourceID,
            sourceAnimeID: ref.sourceAnimeID, routeID: ref.routeID, episodeID: ref.episodeID, episodeTitle: ref.title,
            episodeNumber: ref.episodeNumber, assetType: .directMP4, relativeLocation: relative, bookmarkData: nil,
            sizeBytes: Int64(data.count), isPlayableOffline: true, verifiedAt: Date(), isMissing: false
        )
        client = IntegrationHTTP { request, _ in
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.absoluteString, ref.rawURL)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-31")
            return HTTPResponseDTO(statusCode: 206, url: url,
                                   headers: ["Content-Range": "bytes 0-31/\(data.count)", "Content-Type": "video/mp4"],
                                   data: data.prefix(32))
        }
    }

    private static func writeSilence(to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100.0,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 44_100))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        channel.update(repeating: 0, count: Int(buffer.frameLength))
        for _ in 0..<20 { try file.write(from: buffer) }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: paths.library) }

    func reopen() -> LibraryService {
        let offline = IntegrationHTTP { _, _ in
            XCTFail("Cold library reads must not request a remote poster")
            throw URLError(.notConnectedToInternet)
        }
        return LibraryService(repository: SwiftDataLibraryRepository(modelContainer: container),
                              covers: CoverCache(paths: paths, client: offline))
    }

    func commit() async throws -> LibraryWorkDTO {
        try await repository.commit(asset: asset, for: request)
        let works = try await repository.works()
        return try XCTUnwrap(works.first)
    }

    func storeCover(for id: UUID) async throws {
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        try await CoverCache(paths: paths, client: client).store(png, for: id)
    }

    func assertRemoved(workID: UUID) async throws {
        let fresh = SwiftDataLibraryRepository(modelContainer: container)
        let pending = try await fresh.pendingRemovals()
        let works = try await fresh.works()
        let episodes = try await fresh.episodes(workID: workID)
        let jobs = try await fresh.jobs()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(works.isEmpty)
        XCTAssertTrue(episodes.isEmpty)
        XCTAssertTrue(jobs.isEmpty)
        // Public reads hide tombstones and orphaned progress; also count the underlying rows.
        let context = ModelContext(container)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<AnimeWorkEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<AnimeEpisodeEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<OfflineAssetEntity>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PlaybackProgressEntity>()), 0)
        XCTAssertNil(try LibraryLedger.load(paths).pending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mediaURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.cover(workID).path))
        let summary = try await reopen().storageSummary(measurement: .fileBytes)
        XCTAssertEqual(summary.totalOfflineBytes, 0)
        XCTAssertEqual(summary.coverCacheBytes, 0)
    }
}
