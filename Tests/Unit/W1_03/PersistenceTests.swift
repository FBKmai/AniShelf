import Foundation
import SwiftData
import XCTest
@testable import AniShelf

private let epoch = Date(timeIntervalSince1970: 1_750_000_000)

private struct Sample: Sendable {
    let request: DownloadRequest
    let asset: OfflineAssetDescriptor
    let job: DownloadJobSnapshot

    init(episode: Int = 1, route: String = "main", jobID: UUID = UUID(), size: Int64 = 100,
         sourceName: String = "站点") {
        let ref = SourceEpisodeReference(
            sourceID: "site", sourceAnimeID: "show", routeID: route, episodeID: String(episode),
            episodeNumber: Double(episode), title: "第\(episode)集",
            rawURL: "https://example.org/stream.m3u8?sig=\(UUID().uuidString)", isDirectMedia: true)
        request = DownloadRequest(
            jobID: jobID, canonicalAnimeID: "work", animeTitle: "测试作品",
            coverURL: URL(string: "https://example.org/cover?sig=\(UUID().uuidString)"),
            sourceID: ref.sourceID, sourceName: sourceName, routeID: route, routeName: "线路",
            episodeRef: ref, createdAt: epoch)
        asset = OfflineAssetDescriptor(
            id: UUID(), jobID: jobID, canonicalAnimeID: "work", sourceID: ref.sourceID,
            sourceAnimeID: ref.sourceAnimeID, routeID: route, episodeID: ref.episodeID,
            episodeTitle: ref.title, episodeNumber: ref.episodeNumber, assetType: .nativeHLS,
            relativeLocation: "Offline/\(jobID.uuidString).movpkg", bookmarkData: nil,
            sizeBytes: size, isPlayableOffline: true, verifiedAt: epoch, isMissing: false)
        job = DownloadJobSnapshot(
            id: jobID, canonicalAnimeID: "work", animeTitle: "测试作品", sourceID: ref.sourceID,
            sourceName: sourceName, routeID: route, routeName: "线路", episodeID: ref.episodeID,
            episodeTitle: ref.title, episodeNumber: ref.episodeNumber, state: .downloading, progress: 0,
            downloadedBytes: 0, expectedBytes: size, retryCount: 0, errorMessage: nil,
            updatedAt: epoch, createdAt: epoch, assetType: .nativeHLS)
    }
}

final class PersistenceTests: XCTestCase {
    @MainActor
    func testCommitUpsertsByJobAndEpisodeAndPreservesFavorite() async throws {
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let writer = SwiftDataLibraryRepository(modelContainer: container)
        let repository: any LibraryRepositoryProtocol = writer
        let first = Sample()
        try await repository.save(job: first.job, request: first.request, handle: nil)
        try await repository.commit(asset: first.asset, for: first.request)
        let initial = try await repository.works()
        let work = try XCTUnwrap(initial.first)
        XCTAssertNil(work.coverRemoteURL)
        try await repository.setFavorite(true, workID: work.id)
        let originalEpisodes = try await repository.episodes(workID: work.id)
        let corrected = Sample(route: "corrected", jobID: first.job.id, size: 125)
        try await writer.commitVerifiedAsset(corrected.asset, for: corrected.request)
        let correctedEpisodes = try await repository.episodes(workID: work.id)
        XCTAssertEqual(correctedEpisodes.compactMap(\.asset), [corrected.asset])
        XCTAssertEqual(correctedEpisodes.map(\.id), originalEpisodes.map(\.id))
        let sameJob = Sample(jobID: first.job.id, size: 150)
        try await writer.commitVerifiedAsset(sameJob.asset, for: sameJob.request)
        let updated = try await repository.episodes(workID: work.id)
        XCTAssertEqual(updated.compactMap(\.asset), [sameJob.asset])
        let replacement = Sample(size: 300)
        try await repository.commit(asset: replacement.asset, for: replacement.request)
        try await repository.commit(asset: replacement.asset, for: replacement.request)

        let reader = SwiftDataLibraryRepository(modelContainer: container)
        let works = try await reader.works()
        let episodes = try await reader.episodes(workID: work.id)
        let jobs = try await reader.jobs()
        XCTAssertEqual(works.map(\.id), [work.id])
        XCTAssertEqual(works.first?.isFavorite, true)
        XCTAssertEqual(works.first?.downloadedEpisodeCount, 1)
        XCTAssertEqual(works.first?.totalSizeBytes, 300)
        XCTAssertEqual(episodes.map(\.id), originalEpisodes.map(\.id))
        XCTAssertEqual(episodes.compactMap(\.asset), [replacement.asset])
        XCTAssertEqual(jobs.map(\.id), [replacement.job.id])
        XCTAssertEqual(jobs.first?.state, .completed)
        XCTAssertEqual(jobs.first?.progress, 1)
        XCTAssertEqual(jobs.first?.downloadedBytes, 300)
    }

    @MainActor
    func testInvalidJobRollsBackEntireCommitAndNextSave() async throws {
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let writer = SwiftDataLibraryRepository(modelContainer: container)
        let invalid = Sample(episode: 2, sourceName: "https://example.org/?sig=invalid")
        do {
            try await writer.commit(asset: invalid.asset, for: invalid.request)
            XCTFail("Unexpectedly persisted a URL as a source label")
        } catch AppError.persistenceFailed { }
        let valid = Sample()
        try await writer.commit(asset: valid.asset, for: valid.request)
        let reader = SwiftDataLibraryRepository(modelContainer: container)
        let works = try await reader.works()
        let work = try XCTUnwrap(works.first)
        let episodes = try await reader.episodes(workID: work.id)
        let jobs = try await reader.jobs()
        XCTAssertEqual(episodes.compactMap(\.asset), [valid.asset])
        XCTAssertEqual(jobs.map(\.id), [valid.job.id])
    }

    @MainActor
    func testProgressIsRouteScopedAndRejectsStaleUpdates() async throws {
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let repository = SwiftDataLibraryRepository(modelContainer: container)
        let a = Sample(), b = Sample(route: "other")
        try await repository.commit(asset: a.asset, for: a.request)
        try await repository.commit(asset: b.asset, for: b.request)
        let works = try await repository.works()
        let work = try XCTUnwrap(works.first)
        XCTAssertEqual(work.knownEpisodeCount, 2)
        func progress(_ seconds: Double) -> PlaybackProgressDTO {
            PlaybackProgressDTO(episodeKey: "episode-a", workID: work.id, episodeID: a.asset.episodeID,
                                assetID: a.asset.id, positionSeconds: seconds, durationSeconds: 60,
                                isCompleted: seconds >= 60, lastPlayedAt: epoch.addingTimeInterval(seconds))
        }
        try await repository.save(progress: progress(5))
        try await repository.save(progress: progress(60))
        try await repository.save(progress: progress(15))
        let reader = SwiftDataLibraryRepository(modelContainer: container)
        let episodes = try await reader.episodes(workID: work.id)
        let refreshed = try await reader.works()
        XCTAssertEqual(episodes.compactMap(\.progress), [progress(60)])
        XCTAssertNil(episodes.first { $0.routeID == "other" }?.progress)
        XCTAssertEqual(refreshed.first?.lastWatchedAt, progress(60).lastPlayedAt)
        XCTAssertEqual(refreshed.first?.lastWatchedTitle, a.asset.episodeTitle)
        try await reader.removeProgress(episodeKey: "episode-a")
        let cleared = try await reader.episodes(workID: work.id)
        XCTAssertTrue(cleared.compactMap(\.progress).isEmpty)
    }

    @MainActor
    func testTwoPhaseRemovalSurvivesReopenAndIsRetryable() async throws {
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let writer = SwiftDataLibraryRepository(modelContainer: container)
        let a = Sample(), b = Sample(episode: 2)
        try await writer.commit(asset: a.asset, for: a.request)
        try await writer.commit(asset: b.asset, for: b.request)
        let works = try await writer.works()
        let work = try XCTUnwrap(works.first)
        let cleanup = try await writer.beginRemovingAsset(assetID: a.asset.id)
        XCTAssertEqual(cleanup, a.asset)
        let reader = SwiftDataLibraryRepository(modelContainer: container)
        let pending = try await reader.pendingRemovals()
        let jobs = try await reader.jobs()
        let remaining = try await reader.episodes(workID: work.id)
        XCTAssertEqual(pending, [a.asset])
        XCTAssertEqual(jobs.first { $0.id == a.job.id }?.state, .removing)
        XCTAssertEqual(remaining.compactMap(\.asset), [b.asset])
        try await reader.removeAsset(assetID: a.asset.id)
        try await reader.removeAsset(assetID: a.asset.id)
        let all = try await reader.beginRemovingWork(workID: work.id)
        XCTAssertEqual(all, [b.asset])
        let hidden = try await reader.works()
        XCTAssertTrue(hidden.isEmpty)
        try await reader.removeAsset(assetID: b.asset.id)
        let pendingAfter = try await reader.pendingRemovals()
        let jobsAfter = try await reader.jobs()
        let episodesAfter = try await reader.episodes(workID: work.id)
        XCTAssertTrue(pendingAfter.isEmpty)
        XCTAssertTrue(jobsAfter.isEmpty)
        XCTAssertTrue(episodesAfter.isEmpty)
    }

    @MainActor
    func testThrottleUsesPerJobWriteTimeAndPersistsAllTransitions() async throws {
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let store = DownloadJobStore(modelContainer: container)
        let a = Sample(), b = Sample(episode: 2)
        var job = a.job
        try await store.save(job: job, request: a.request, handle: nil, now: epoch)
        job.progress = 0.45
        job.downloadedBytes = 45
        job.updatedAt = epoch.addingTimeInterval(90)
        try await store.save(job: job, request: a.request, handle: nil, now: epoch.addingTimeInterval(4.99))
        try await store.save(job: b.job, request: b.request, handle: nil, now: epoch.addingTimeInterval(4.99))
        let early = try await DownloadJobStore(modelContainer: container).restore()
        XCTAssertEqual(early.count, 2)
        XCTAssertEqual(early.first { $0.id == job.id }?.progress, 0)
        try await store.save(job: job, request: a.request, handle: nil, now: epoch.addingTimeInterval(5))
        let checkpoint = try await DownloadJobStore(modelContainer: container).jobs()
        XCTAssertEqual(checkpoint.first { $0.id == job.id }?.downloadedBytes, 45)
        for state in [DownloadState.paused, .downloading, .failed, .queued, .cancelled, .verifying, .completed] {
            job.state = state
            job.progress += 0.01
            try await store.save(job: job, request: a.request, handle: nil, now: epoch.addingTimeInterval(5.1))
            let persisted = try await DownloadJobStore(modelContainer: container).restore()
            XCTAssertEqual(persisted.first { $0.id == job.id }, job)
        }
    }

    @MainActor
    func testTransferRestoresOnlySafeMetadataAndCanBeRemoved() async throws {
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let repository = SwiftDataLibraryRepository(modelContainer: container)
        let sample = Sample()
        var job = sample.job
        job.errorMessage = sample.request.episodeRef.rawURL
        let handle = TransferHandle(id: UUID(), engineKind: .nativeHLS, systemTaskIdentifier: 12, createdAt: epoch)
        try await repository.save(job: job, request: sample.request, handle: nil)
        try await repository.save(job: job, request: sample.request, handle: handle)
        let store = DownloadJobStore(modelContainer: container)
        let request = try await store.request(jobID: job.id)
        let restored = try await store.handle(jobID: job.id)
        let jobs = try await store.jobs()
        XCTAssertEqual(restored, handle)
        XCTAssertEqual(request?.episodeRef.id, sample.request.episodeRef.id)
        XCTAssertEqual(request?.episodeRef.rawURL, "")
        XCTAssertNil(request?.coverURL)
        XCTAssertNil(jobs.first?.errorMessage)
        try await repository.removeJob(jobID: job.id)
        let removed = try await repository.request(jobID: job.id)
        XCTAssertNil(removed)
    }

    @MainActor
    func testAccountMetadataAndKeychainScope() async throws {
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let store = SiteAccountStore(modelContainer: container)
        var account = SiteAccountDTO(
            id: UUID(), sourceID: "site", displayName: "个人账号", origin: "https://example.org",
            username: "viewer", authMethod: .macCMSForm, savePasswordEnabled: true,
            autoReloginEnabled: false, allowLockedBackgroundRelogin: false,
            sessionStatus: .guest, lastVerifiedAt: nil, lastErrorMessage: "untrusted response")
        try await store.save(account)
        account.autoReloginEnabled = true
        account.sessionStatus = .authenticated
        account.lastVerifiedAt = epoch
        try await store.save(account)
        let reader = SiteAccountStore(modelContainer: container)
        let accounts = try await reader.accounts()
        let saved = try await reader.account(id: account.id)
        let scope = try await reader.credentialScope(id: account.id)
        XCTAssertEqual(accounts.count, 1)
        XCTAssertEqual(saved, accounts.first)
        XCTAssertEqual(saved?.displayName, account.displayName)
        XCTAssertNotEqual(saved?.username, account.username)
        XCTAssertNil(saved?.lastErrorMessage)
        XCTAssertEqual(saved?.sessionStatus, .authenticated)
        XCTAssertEqual(saved?.autoReloginEnabled, true)
        XCTAssertEqual(saved?.lastVerifiedAt, epoch)
        XCTAssertEqual(scope, SessionScope(sourceID: account.sourceID, origin: account.origin,
                                           accountID: account.id.uuidString))
        try await reader.remove(id: account.id)
        let empty = try await reader.accounts()
        XCTAssertTrue(empty.isEmpty)
    }

    @MainActor
    func testConcurrentCommitsAndReadsExposeOnlyValueSnapshots() async throws {
        let container = try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true)
        let repository: any LibraryRepositoryProtocol = SwiftDataLibraryRepository(modelContainer: container)
        let samples = (1...12).map { Sample(episode: $0) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for sample in samples + samples {
                group.addTask {
                    try await repository.commit(asset: sample.asset, for: sample.request)
                    let works = try await repository.works()
                    if let work = works.first { _ = try await repository.episodes(workID: work.id) }
                }
            }
            try await group.waitForAll()
        }
        let reader = SwiftDataLibraryRepository(modelContainer: container)
        let works = try await reader.works()
        let work = try XCTUnwrap(works.first)
        let episodes = try await reader.episodes(workID: work.id)
        let jobs = try await reader.jobs()
        XCTAssertEqual(works.count, 1)
        XCTAssertEqual(work.downloadedEpisodeCount, samples.count)
        XCTAssertEqual(episodes.compactMap(\.asset), samples.map(\.asset))
        XCTAssertEqual(Set(jobs.map(\.id)), Set(samples.map(\.job.id)))
    }
}
