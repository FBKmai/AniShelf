import CoreGraphics
import Foundation
import ImageIO
import SwiftData
import XCTest
@testable import AniShelf

private struct Fixture: Sendable {
    let paths: LibraryPaths
    var store: OfflineAssetStore { OfflineAssetStore(paths: paths) }

    init() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        paths = LibraryPaths(library: root)
    }

    func clean() throws { try FileManager.default.removeItem(at: paths.library) }

    func write(_ file: URL, bytes: Int) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: file)
    }

    func work(_ name: String, downloaded: TimeInterval = 0, count: Int = 1, cover: URL? = nil) -> LibraryWorkDTO {
        LibraryWorkDTO(id: UUID(), canonicalID: name, title: name, alternateTitles: [], synopsis: nil,
                       coverLocalPath: nil, coverRemoteURL: cover, sourceIDs: ["s"], downloadedEpisodeCount: count,
                       knownEpisodeCount: count, totalSizeBytes: 999, lastWatchedEpisodeID: nil, lastWatchedTitle: nil,
                       lastWatchedAt: nil, lastDownloadedAt: Date(timeIntervalSince1970: downloaded),
                       isFavorite: false, hasMissingAssets: false)
    }

    func asset(_ name: String, number: Int = 1, path: String? = nil, hls: Bool = false,
               bookmark: Data? = nil) -> OfflineAssetDescriptor {
        OfflineAssetDescriptor(id: UUID(), jobID: UUID(), canonicalAnimeID: name, sourceID: "s", sourceAnimeID: name,
                               routeID: "main", episodeID: String(number), episodeTitle: "E\(number)", episodeNumber: Double(number),
                               assetType: hls ? .nativeHLS : .directMP4,
                               relativeLocation: path ?? "OfflineMedia/\(name)/\(number).mp4", bookmarkData: bookmark,
                               sizeBytes: 999, isPlayableOffline: true, verifiedAt: Date(), isMissing: false)
    }

    func episode(_ work: LibraryWorkDTO, _ asset: OfflineAssetDescriptor, watched: TimeInterval? = nil,
                 completed: Bool = false) -> LibraryEpisodeDTO {
        let progress = watched.map {
            PlaybackProgressDTO(episodeKey: work.canonicalID + asset.episodeID, workID: work.id, episodeID: asset.episodeID,
                                assetID: asset.id, positionSeconds: completed ? 60 : 20, durationSeconds: 60,
                                isCompleted: completed, lastPlayedAt: Date(timeIntervalSince1970: $0))
        }
        return LibraryEpisodeDTO(id: UUID(), workID: work.id, sourceID: asset.sourceID, sourceAnimeID: asset.sourceAnimeID,
                                 routeID: asset.routeID, routeName: "线路", episodeID: asset.episodeID, title: asset.episodeTitle,
                                 episodeNumber: asset.episodeNumber, asset: asset, progress: progress)
    }

    func job(_ name: String) -> DownloadJobSnapshot {
        DownloadJobSnapshot(id: UUID(), canonicalAnimeID: name, animeTitle: name, sourceID: "s", sourceName: "站点",
                            routeID: "main", routeName: "线路", episodeID: "2", episodeTitle: "E2", episodeNumber: 2,
                            state: .downloading, progress: 0, downloadedBytes: 0, expectedBytes: nil, retryCount: 0,
                            errorMessage: nil, updatedAt: Date(), createdAt: Date(), assetType: .directMP4)
    }
}

private func makeRequest(_ asset: OfflineAssetDescriptor) -> DownloadRequest {
    let ref = SourceEpisodeReference(sourceID: asset.sourceID, sourceAnimeID: asset.sourceAnimeID, routeID: asset.routeID,
                                     episodeID: asset.episodeID, episodeNumber: asset.episodeNumber, title: asset.episodeTitle,
                                     rawURL: "", isDirectMedia: true)
    return DownloadRequest(jobID: asset.jobID, canonicalAnimeID: asset.canonicalAnimeID, animeTitle: asset.canonicalAnimeID,
                           coverURL: nil, sourceID: asset.sourceID, sourceName: "站点", routeID: asset.routeID,
                           routeName: "线路", episodeRef: ref, createdAt: asset.verifiedAt)
}

private actor LibraryMock: LibraryRepositoryProtocol {
    private var items: [LibraryWorkDTO]
    private var rows: [LibraryEpisodeDTO]
    private var transfers: [DownloadJobSnapshot]
    private let paths: LibraryPaths
    private var failNextAck: Bool
    private(set) var acknowledgements: [UUID] = []
    private(set) var commits: [OfflineAssetDescriptor] = []

    init(_ paths: LibraryPaths, _ works: [LibraryWorkDTO], _ episodes: [LibraryEpisodeDTO],
         jobs: [DownloadJobSnapshot] = [], failNextAck: Bool = false) {
        self.paths = paths
        items = works
        rows = episodes
        transfers = jobs
        self.failNextAck = failNextAck
    }

    func works() -> [LibraryWorkDTO] { items }
    func episodes(workID: UUID) -> [LibraryEpisodeDTO] { rows.filter { $0.workID == workID } }
    func jobs() -> [DownloadJobSnapshot] { transfers }
    func save(job: DownloadJobSnapshot, request: DownloadRequest, handle: TransferHandle?) { transfers.append(job) }
    func removeJob(jobID: UUID) { transfers.removeAll { $0.id == jobID } }
    func request(jobID: UUID) -> DownloadRequest? {
        guard let asset = rows.compactMap(\.asset).first(where: { $0.jobID == jobID }) else { return nil }
        return makeRequest(asset)
    }
    func commit(asset: OfflineAssetDescriptor, for request: DownloadRequest) {
        commits.append(asset)
        rows = rows.map { $0.asset?.id == asset.id ? $0.replacing(asset: asset, progress: $0.progress) : $0 }
    }
    func setFavorite(_ favorite: Bool, workID: UUID) {}
    func save(progress: PlaybackProgressDTO) {
        rows = rows.map { $0.asset?.id == progress.assetID ? $0.replacing(asset: $0.asset, progress: progress) : $0 }
    }
    func removeAsset(assetID: UUID) throws {
        guard let row = rows.first(where: { $0.asset?.id == assetID }), let asset = row.asset else { return }
        // Both the durable intent and physical release must precede the repository acknowledgement.
        XCTAssertNotNil(try LibraryLedger.load(paths).pending)
        XCTAssertNil(try OfflineAssetStore(paths: paths).location(of: asset))
        if failNextAck {
            failNextAck = false
            throw AppError.persistenceFailed(reason: "simulated interruption")
        }
        acknowledgements.append(assetID)
        rows.removeAll { $0.asset?.id == assetID }
        if !rows.contains(where: { $0.workID == row.workID }) { items.removeAll { $0.id == row.workID } }
    }
}

private actor PosterClient: SiteHTTPClientProtocol {
    let data: Data?
    private(set) var count = 0
    init(data: Data? = nil) { self.data = data }
    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        count += 1
        guard let data, let url = request.url else { throw AppError.networkUnavailable }
        XCTAssertEqual(policy.allowedHosts, ["images.example.org"])
        return HTTPResponseDTO(statusCode: 200, url: url, headers: [:], data: data)
    }
}

private func posterData() throws -> Data {
    let pixels = try XCTUnwrap(CGContext(data: nil, width: 120, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    pixels.fill(CGRect(x: 0, y: 0, width: 120, height: 60))
    let data = NSMutableData()
    let target = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(target, try XCTUnwrap(pixels.makeImage()), nil)
    XCTAssertTrue(CGImageDestinationFinalize(target))
    return data as Data
}

final class LibraryTests: XCTestCase {
    func testMP4MissingDetectionSiblingAndRecursiveRemoval() throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let a = f.asset("A", path: "A/route/1.mp4"), b = f.asset("A", path: "OfflineMedia/A/route/2.mp4")
        let file = f.paths.media.appending(path: a.relativeLocation)
        XCTAssertTrue(try f.store.checked(a).isMissing)
        XCTAssertThrowsError(try f.store.playableURL(for: a)) { XCTAssertEqual($0 as? AppError, .assetMissing(assetID: a.id)) }
        try f.write(file, bytes: 65536)
        try f.write(f.paths.support.appending(path: b.relativeLocation), bytes: 12)
        XCTAssertEqual(try f.store.playableURL(for: a).path, file.path)
        try f.store.remove(a)
        try f.store.remove(a)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(try f.store.checked(b).isMissing)
        try f.store.remove(b)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.paths.media.appending(path: "A").path))
        XCTAssertEqual(try StorageManager(store: f.store).summary(assetsByWork: [:]).totalOfflineBytes, 0)
    }

    func testHLSBookmarkPreferredThenRelativeFallback() throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let primary = f.paths.library.appending(path: "Media/primary.movpkg", directoryHint: .isDirectory)
        let second = f.paths.support.appending(path: "Offline/b.movpkg", directoryHint: .isDirectory)
        try f.write(primary.appending(path: "stream/0.ts"), bytes: 24)
        try f.write(second.appending(path: "stream/1.ts"), bytes: 53)
        let bookmark = try primary.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let asset = f.asset("A", path: "Offline/b.movpkg", hls: true, bookmark: bookmark)
        XCTAssertEqual(try f.store.playableURL(for: asset).path, primary.path)
        try f.store.remove(asset)
        XCTAssertFalse(FileManager.default.fileExists(atPath: primary.path))
        XCTAssertEqual(try f.store.playableURL(for: asset).path, second.path)
        try f.store.remove(asset)
        XCTAssertTrue(try f.store.checked(asset).isMissing)
    }

    @MainActor
    func testHLSPlaybackFindsLibraryRelativePackageWithoutBookmarkAndRejectsInvalidMedia() async throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let package = f.paths.library.appending(path: "Media/episode.movpkg", directoryHint: .isDirectory)
        try f.write(package.appending(path: "stream/0.ts"), bytes: 24)
        let asset = f.asset("A", path: "Library/Media/episode.movpkg", hls: true)
        XCTAssertEqual(try f.store.playableURL(for: asset).path, package.path)
        do {
            _ = try await PlaybackSource.offline(asset, root: f.paths.support)
            XCTFail("Invalid package must never play")
        } catch AppError.corruptedAsset { /* Found the package and checked its contents. */ }
    }

    func testRejectsTraversalSymlinksAndNonPackageDirectories() throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let protected = f.paths.support.appending(path: "Other/keep.mp4")
        try f.write(protected, bytes: 20)
        try FileManager.default.createDirectory(at: f.paths.media, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: f.paths.media.appending(path: "alias"),
                                                  withDestinationURL: protected.deletingLastPathComponent())
        for path in ["../Other/keep.mp4", "/tmp/file.mp4", "alias/keep.mp4", "Library/Application Support/Other/keep.mp4"] {
            XCTAssertThrowsError(try f.store.remove(f.asset("A", path: path)))
        }
        XCTAssertThrowsError(try f.store.remove(f.asset("A", path: "Other", hls: true)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: protected.path))
    }

    @MainActor
    func testCoverPromotionDownsamplingAndOfflineColdStart() async throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let bytes = try posterData(), url = try XCTUnwrap(URL(string: "https://images.example.org/a.png"))
        let online = PosterClient(data: bytes), offline = PosterClient()
        let search = CoverCache(paths: f.paths, client: online)
        let poster = try await search.image(remoteURL: url, maxPixelSize: 30)
        let memory = try await search.image(remoteURL: url, maxPixelSize: 30)
        XCTAssertTrue(poster === memory)
        XCTAssertEqual(poster.width, 30)
        XCTAssertEqual(poster.height, 15)
        let a = f.work("A", cover: url), asset = f.asset("A")
        try f.write(f.paths.support.appending(path: asset.relativeLocation), bytes: 12)
        let repo = LibraryMock(f.paths, [a], [f.episode(a, asset)])
        let service = LibraryService(repository: repo, covers: CoverCache(paths: f.paths, client: offline))
        let works = try await service.works()
        let local = f.paths.cover(a.id)
        XCTAssertEqual(works.first?.coverLocalPath, local.path)
        XCTAssertEqual(try Data(contentsOf: local), bytes)
        XCTAssertEqual(try local.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let summary = try await service.storageSummary(measurement: .fileBytes)
        XCTAssertEqual(summary.coverCacheBytes, Int64(2 * bytes.count))
        try FileManager.default.removeItem(at: f.paths.remoteImages)
        let cold = CoverCache(paths: f.paths, client: offline)
        let image = try await cold.image(workID: a.id, remoteURL: url, maxPixelSize: 24)
        XCTAssertEqual(image.width, 24)
        let attempts = await offline.count, requests = await online.count
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(requests, 1)
        let rows = try await service.episodes(workID: a.id)
        XCTAssertEqual(rows.first?.asset, asset)
    }

    func testRecursiveStorageCountsActualFilesAndUnregisteredMediaOnce() throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let first = UUID(), second = UUID()
        let a = f.asset("A"), b = f.asset("B", path: "OfflineMedia/B/show.movpkg", hls: true)
        try f.write(f.paths.support.appending(path: a.relativeLocation), bytes: 34)
        let package = f.paths.support.appending(path: b.relativeLocation)
        try f.write(package.appending(path: "a/1.ts"), bytes: 45)
        try f.write(package.appending(path: "b/.index"), bytes: 56)
        try f.write(f.paths.media.appending(path: "unregistered.mp4"), bytes: 13)
        try f.write(f.paths.cover(first), bytes: 2)
        try f.write(f.paths.remoteImages.appending(path: "a/cache.img"), bytes: 9)
        let report = try StorageManager(store: f.store).summary(assetsByWork: [first: [a, a], second: [b, f.asset("missing")]])
        XCTAssertEqual(report.workSizes, [first: 34, second: 101])
        XCTAssertEqual(report.totalOfflineBytes, 148)
        XCTAssertEqual(report.coverCacheBytes, 11)
        let disk = try StorageManager(store: f.store).summary(assetsByWork: [first: [a]], measurement: .allocatedBytes)
        let values = try f.paths.support.appending(path: a.relativeLocation)
            .resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        XCTAssertEqual(disk.workSizes[first], Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 34))
        XCTAssertGreaterThanOrEqual(report.availableDiskBytes, 0)
        XCTAssertFalse(StorageManager.formattedBytes(2048).isEmpty)
    }

    @MainActor
    func testAllSortsAndFiltersUseActualAvailabilityAndProgress() async throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let a = f.work("A", downloaded: 2), b = f.work("B", downloaded: 3), c = f.work("C", downloaded: 1)
        let first = f.asset("A"), second = f.asset("B"), third = f.asset("C")
        try f.write(f.paths.support.appending(path: first.relativeLocation), bytes: 15)
        try f.write(f.paths.support.appending(path: second.relativeLocation), bytes: 131072)
        let repo = LibraryMock(f.paths, [c, b, a], [f.episode(a, first, watched: 10),
                               f.episode(b, second, watched: 30, completed: true), f.episode(c, third)], jobs: [f.job("C")])
        let service = LibraryService(repository: repo, covers: CoverCache(paths: f.paths))
        let sorts: [(LibrarySort, [String])] = [(.name, ["A", "B", "C"]), (.storage, ["B", "A", "C"]),
            (.recentlyWatched, ["B", "A", "C"]), (.recentlyDownloaded, ["B", "A", "C"]), (.unfinishedFirst, ["A", "B", "C"])]
        for (sort, expected) in sorts {
            let items = try await service.works(sort: sort)
            XCTAssertEqual(items.map(\.title), expected)
        }
        let filters: [(LibraryFilter, [String])] = [(.all, ["A", "B", "C"]), (.offline, ["A", "B"]),
            (.downloading, ["C"]), (.unfinished, ["A"]), (.completed, ["B"]), (.missing, ["C"])]
        for (filter, expected) in filters {
            let items = try await service.works(sort: .name, filter: filter)
            XCTAssertEqual(items.map(\.title), expected)
        }
        let changes = await repo.commits
        XCTAssertEqual(changes.map(\.isMissing), [true])
        try f.write(f.paths.support.appending(path: third.relativeLocation), bytes: 5)
        try await service.reconcileAssets()
        let restored = await repo.commits
        XCTAssertEqual(restored.map(\.isMissing), [true, false])
    }

    @MainActor
    func testReconciliationPreservesRecentAndActiveStagingFiles() async throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let job = f.job("A"), fresh = f.paths.staging.appending(path: "new.part")
        let stale = f.paths.staging.appending(path: "old/old.part")
        let active = f.paths.staging.appending(path: "\(job.id.uuidString)/active.part")
        try f.write(fresh, bytes: 10)
        for file in [stale, active] {
            try f.write(file, bytes: 10)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: file.path)
        }
        let repo = LibraryMock(f.paths, [], [], jobs: [job])
        try await LibraryService(repository: repo, covers: CoverCache(paths: f.paths)).reconcileAssets()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: active.path))
    }

    @MainActor
    func testSingleAndWholeWorkRemovalReleasesFilesAndCover() async throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let work = f.work("A", count: 2), a = f.asset("A")
        let b = f.asset("A", number: 2, path: "OfflineMedia/A/2.movpkg", hls: true)
        try f.write(f.paths.support.appending(path: a.relativeLocation), bytes: 40)
        try f.write(f.paths.support.appending(path: b.relativeLocation + "/v/chunk"), bytes: 80)
        let cache = CoverCache(paths: f.paths)
        try await cache.store(posterData(), for: work.id)
        let repo = LibraryMock(f.paths, [work], [f.episode(work, a, watched: 1), f.episode(work, b)])
        let service = LibraryService(repository: repo, covers: cache)
        try await service.removeAsset(assetID: a.id)
        let partial = try await service.storageSummary(measurement: .fileBytes)
        XCTAssertEqual(partial.totalOfflineBytes, 80)
        XCTAssertGreaterThan(partial.coverCacheBytes, 0)
        XCTAssertNil(try f.store.location(of: a))
        try await service.removeWork(workID: work.id)
        try await service.removeWork(workID: work.id)
        let empty = try await service.storageSummary(measurement: .fileBytes), ids = await repo.acknowledgements
        XCTAssertEqual(ids, [a.id, b.id])
        XCTAssertEqual(empty.totalOfflineBytes, 0)
        XCTAssertEqual(empty.coverCacheBytes, 0)
        XCTAssertTrue(empty.workSizes.isEmpty)
        XCTAssertNil(try LibraryLedger.load(f.paths).pending)
    }

    @MainActor
    func testCrashAfterUnlinkReplaysAndRestoresOnlyOptedInProgress() async throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let a = f.work("A"), first = f.asset("A")
        try f.write(f.paths.support.appending(path: first.relativeLocation), bytes: 8192)
        let repo = LibraryMock(f.paths, [a], [f.episode(a, first, watched: 42)], failNextAck: true)
        let service = LibraryService(repository: repo, covers: CoverCache(paths: f.paths))
        do {
            try await service.removeWork(workID: a.id, keepProgress: true)
            XCTFail("Expected acknowledgement failure")
        } catch AppError.persistenceFailed { }
        XCTAssertNil(try f.store.location(of: first))
        XCTAssertNotNil(try LibraryLedger.load(f.paths).pending)
        let restarted = LibraryService(repository: repo, covers: CoverCache(paths: f.paths))
        let works = try await restarted.works()
        XCTAssertTrue(works.isEmpty)
        XCTAssertNil(try LibraryLedger.load(f.paths).pending)
        let newWork = f.work("A"), replacement = f.asset("A")
        try f.write(f.paths.support.appending(path: replacement.relativeLocation), bytes: 100)
        let newRepo = LibraryMock(f.paths, [newWork], [f.episode(newWork, replacement)])
        let newService = LibraryService(repository: newRepo, covers: CoverCache(paths: f.paths))
        let rows = try await newService.episodes(workID: newWork.id)
        XCTAssertEqual(rows.first?.progress?.positionSeconds, 20)
        XCTAssertEqual(rows.first?.progress?.assetID, replacement.id)
        XCTAssertEqual(rows.first?.progress?.workID, newWork.id)
        try await newService.removeAsset(assetID: replacement.id, keepProgress: false)
        XCTAssertNil(try LibraryLedger.load(f.paths).restoredProgress(for: f.episode(newWork, replacement)))
    }

    @MainActor
    func testWorkReplayDoesNotDeleteANewerEpisode() async throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let work = f.work("A"), first = f.asset("A"), later = f.asset("A", number: 2)
        let oldRow = f.episode(work, first), newRow = f.episode(work, later)
        try f.write(f.paths.support.appending(path: first.relativeLocation), bytes: 10)
        var ledger = try LibraryLedger.load(f.paths)
        ledger.begin(work: work, episodes: [oldRow], assetID: nil, keepProgress: false)
        try ledger.save(f.paths)
        try f.write(f.paths.support.appending(path: later.relativeLocation), bytes: 30)
        let repository = LibraryMock(f.paths, [work], [oldRow, newRow])
        let service = LibraryService(repository: repository, covers: CoverCache(paths: f.paths))
        let rows = try await service.episodes(workID: work.id)
        XCTAssertEqual(rows, [newRow])
        XCTAssertNil(try f.store.location(of: first))
        XCTAssertNotNil(try f.store.location(of: later))
    }

    @MainActor
    func testSwiftDataMissingStateAndPendingRemovalAcrossRepositoryRestart() async throws {
        let f = try Fixture()
        defer { try? f.clean() }
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let writer = SwiftDataLibraryRepository(modelContainer: container), asset = f.asset("A")
        try await writer.commit(asset: asset, for: makeRequest(asset))
        let service = LibraryService(repository: writer, covers: CoverCache(paths: f.paths))
        try await service.reconcileAssets()
        let jobs = try await writer.jobs(), works = try await writer.works()
        XCTAssertEqual(jobs.first?.state, .missing)
        XCTAssertEqual(works.first?.hasMissingAssets, true)
        try f.write(f.paths.support.appending(path: asset.relativeLocation), bytes: 40)
        try await service.reconcileAssets()
        let repaired = try await writer.jobs()
        XCTAssertEqual(repaired.first?.state, .completed)
        _ = try await writer.beginRemovingAsset(assetID: asset.id)
        let reader = SwiftDataLibraryRepository(modelContainer: container)
        try await LibraryService(repository: reader, covers: CoverCache(paths: f.paths)).reconcileAssets()
        let pending = try await reader.pendingRemovals(), remaining = try await reader.works()
        XCTAssertTrue(pending.isEmpty)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertNil(try f.store.location(of: asset))
    }
}
