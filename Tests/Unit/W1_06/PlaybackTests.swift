import AVFoundation
import AVKit
import XCTest
@testable import AniShelf

final class PlaybackTests: XCTestCase {
    @MainActor
    func testResumeAndCompletionThresholds() async {
        XCTAssertEqual(PlaybackProgressTracker.resumePosition(nil), 0)
        XCTAssertEqual(PlaybackProgressTracker.resumePosition(9.999), 0)
        XCTAssertEqual(PlaybackProgressTracker.resumePosition(10), 10)
        XCTAssertEqual(PlaybackProgressTracker.resumePosition(71.25), 71.25)
        XCTAssertEqual(PlaybackProgressTracker.resumePosition(.infinity), 0)

        let tracker = PlaybackProgressTracker(write: nil)
        let episode = makeEpisode(1)
        func completed(_ position: Double, _ duration: Double) -> Bool {
            tracker.save(episode: episode, assetID: nil, position: position, duration: duration).isCompleted
        }
        XCTAssertFalse(completed(94.99, 100))
        XCTAssertTrue(completed(95, 100))
        XCTAssertTrue(completed(110, 100))
        XCTAssertFalse(completed(100, 0))
    }

    @MainActor
    func testFiveSecondCadenceAndImmediateWritesStayOrdered() async {
        let log = PlaybackTestLibrary()
        let tracker = PlaybackProgressTracker { await log.save(progress: $0) }
        let episode = makeEpisode(1)
        tracker.start(at: 20)
        XCTAssertFalse(tracker.isDue(at: 24.999))
        XCTAssertTrue(tracker.isDue(at: 25))
        tracker.save(episode: episode, assetID: nil, position: 10, duration: 100, at: 25)
        tracker.save(episode: episode, assetID: nil, position: 70, duration: 100, at: 26)
        XCTAssertFalse(tracker.isDue(at: 30))
        XCTAssertTrue(tracker.isDue(at: 31))
        await tracker.waitForPendingWrites()
        let saved = await log.values
        XCTAssertEqual(saved.map(\.positionSeconds), [10, 70])
        XCTAssertEqual(saved.last?.workID, episode.workID)
        XCTAssertEqual(tracker.progress(for: episode), saved.last)
    }

    func testQueueDoesNotWrapOrMovePastBounds() {
        let work = UUID()
        let first = makeEpisode(1, work: work)
        let second = makeEpisode(2, work: work)
        var queue = PlaybackQueue(episodes: [first, second], autoPlayNext: false)
        XCTAssertNil(queue.previous())
        XCTAssertEqual(queue.currentEpisode, first)
        XCTAssertFalse(queue.autoPlayNext)
        XCTAssertEqual(queue.next(), second)
        XCTAssertNil(queue.next())
        XCTAssertEqual(queue.currentIndex, 1)
        XCTAssertEqual(queue.previous(), first)
        XCTAssertEqual(queue.currentIndex, 0)
        var empty = PlaybackQueue()
        XCTAssertNil(empty.next())
        XCTAssertNil(empty.previous())
        XCTAssertNil(empty.currentIndex)
    }

    @MainActor
    func testTenFoldCyclesKeepTheSessionPlayerItemAndPosition() async throws {
        let file = try makeSilentAudio()
        defer { try? FileManager.default.removeItem(at: file) }
        let asset = makeAsset(path: file.lastPathComponent)
        let episode = makeEpisode(1, asset: asset)
        let library = PlaybackTestLibrary()
        let session = PlaybackSession(queue: PlaybackQueue(episodes: [episode]), library: library,
                                      assetRoot: file.deletingLastPathComponent())
        defer { session.stop() }
        try await session.playCurrent()
        session.pause()
        let player = session.player
        let item = try XCTUnwrap(player.currentItem)
        for _ in 0..<500 {
            if item.status != .unknown { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard item.status == .readyToPlay else { return XCTFail("Local test media did not become ready") }
        await session.seek(to: 12)
        XCTAssertEqual(session.currentPosition, 12, accuracy: 0.1)
        for _ in 0..<10 {
            for _ in ["compact", "expanded"] {
                let bridge = PlayerControllerBridge(session: session)
                let controller = AVPlayerViewController()
                bridge.bind(controller)
                bridge.bind(controller)
                XCTAssertTrue(bridge.session === session)
                XCTAssertTrue(controller.player === player)
                PlayerControllerBridge.dismantleUIViewController(controller, coordinator: ())
                XCTAssertNil(controller.player)
                XCTAssertTrue(session.player === player)
                XCTAssertTrue(player.currentItem === item)
                XCTAssertEqual(session.currentPosition, 12, accuracy: 0.1)
                XCTAssertEqual(player.currentTime().seconds, 12, accuracy: 0.1)
            }
        }
        XCTAssertTrue(session.isOfflineAsset)
        XCTAssertEqual(session.currentEpisode, episode)
        await session.waitForPendingWrites()
        let afterSeek = await library.values
        XCTAssertEqual(afterSeek.last?.assetID, asset.id)
        XCTAssertEqual(afterSeek.last?.positionSeconds ?? 0, 12, accuracy: 0.1)
        session.pause()
        session.handleScenePhaseChange(.inactive)
        session.handleScenePhaseChange(.background)
        session.handleScenePhaseChange(.active)
        XCTAssertEqual(session.displayGeneration, 1)
        XCTAssertTrue(session.player.currentItem === item)
        XCTAssertEqual(session.player.timeControlStatus, .paused)
        XCTAssertEqual(session.currentPosition, 12, accuracy: 0.1)
        session.stop()
        await session.waitForPendingWrites()
        let afterClose = await library.values
        XCTAssertGreaterThanOrEqual(afterClose.count, afterSeek.count + 3)
        XCTAssertEqual(afterClose.last?.positionSeconds ?? 0, 12, accuracy: 0.1)
        XCTAssertNil(player.currentItem)
    }

    @MainActor
    func testMissingLocalFileNeverResolvesOnlineEvenWithStreamingEnabled() async {
        let asset = makeAsset(path: UUID().uuidString + ".mp4")
        let episode = makeEpisode(1, asset: asset)
        let queue = PlaybackQueue(episodes: [episode], allowsStreaming: true)
        let session = PlaybackSession(queue: queue, ticketProvider: { _ in
            XCTFail("Missing downloads must not trigger any network lookup")
            throw AppError.networkUnavailable
        })
        do {
            try await session.playCurrent()
            XCTFail("Expected assetMissing")
        } catch {
            XCTAssertEqual(error as? AppError, .assetMissing(assetID: asset.id))
        }
        XCTAssertEqual(session.errorMessage, AppError.assetMissing(assetID: asset.id).errorDescription)
        XCTAssertNil(session.player.currentItem)
        XCTAssertFalse(session.isPlaying)
    }

    @MainActor
    func testExpiredStreamRejectedBeforeAttachingItem() async throws {
        let session = PlaybackSession()
        let url = try XCTUnwrap(URL(string: "https://media.example.org/episode.mp4"))
        let ref = SourceEpisodeReference(sourceID: "source", sourceAnimeID: "work", routeID: "route",
                                         episodeID: "1", episodeNumber: 1, title: "Episode 1",
                                         rawURL: url.absoluteString, isDirectMedia: true)
        let policy = RequestPolicy(allowedHosts: ["media.example.org"], referer: nil, origin: nil,
                                   userAgent: nil, cookieScope: nil, timeoutSeconds: 10)
        let ticket = MediaTicket(id: UUID(), episodeRef: ref, kind: .mp4, url: url,
                                 expiresAt: .distantPast, requestPolicy: policy, sessionScope: nil,
                                 offlineCapability: .directFile)
        do {
            try await session.play(ticket: ticket)
            XCTFail("Expired ticket accepted")
        } catch {
            XCTAssertEqual(error as? AppError, .mediaURLExpired)
        }
        XCTAssertNil(session.player.currentItem)
    }

    @MainActor
    func testOnlineHistorySurvivesRestartAndOnlyResumesTheSelectedEpisode() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = LocalHistory(defaults: defaults)
        history.remember("  学生会  ")
        history.remember("番剧")
        history.remember("学生会")
        history.record(makeEpisode(5), title: "示例", position: 130, duration: 1400)
        history.record(makeEpisode(6), title: "示例", position: 325, duration: 1400)
        let reopened = LocalHistory(defaults: defaults)
        XCTAssertEqual(reopened.searches, ["学生会", "番剧"])
        XCTAssertEqual(reopened.streams.count, 1)
        let entry = try XCTUnwrap(reopened.streams.first)
        XCTAssertEqual(entry.resumeAt, 325)
        XCTAssertTrue(entry.matches(makeEpisode(6)))
        XCTAssertFalse(entry.matches(makeEpisode(5)))
        reopened.removeStream(entry)
        reopened.removeSearch()
        let cleared = LocalHistory(defaults: defaults)
        XCTAssertTrue(cleared.searches.isEmpty)
        XCTAssertTrue(cleared.streams.isEmpty)
    }

    func testDiagnosticLogCanBeExportedAndClearedWithoutBackendText() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = DeviceLog(directory: directory)
        let failure = DownloadFailureRecord(stage: .validation, error: .corruptedAsset(reason: "private media name"), updatedAt: Date())
        log.record(.downloadFailed, value: 301, code: -11800, failure: failure)
        let report = DeviceLog(directory: directory).report()
        XCTAssertTrue(report.contains("code=-11800"))
        XCTAssertTrue(report.contains("离线包校验"))
        XCTAssertFalse(report.contains("private media name"))
        try log.clear()
        XCTAssertFalse(log.report().contains("downloadFailed"))
    }

    func testOfflineOnlyQueueRejectsUndownloadedEpisode() {
        let episode = makeEpisode(1)
        var queue = PlaybackQueue(episodes: [episode])
        XCTAssertThrowsError(try queue.preferredAsset()) { error in
            XCTAssertEqual(error as? AppError, .assetMissing(assetID: episode.id))
        }
        queue.allowsStreaming = true
        XCTAssertNil(try queue.preferredAsset())
    }
}

private actor PlaybackTestLibrary: LibraryServicing {
    private(set) var values: [PlaybackProgressDTO] = []
    func save(progress: PlaybackProgressDTO) { values.append(progress) }
    func works() -> [LibraryWorkDTO] { [] }
    func episodes(workID: UUID) -> [LibraryEpisodeDTO] { [] }
    func setFavorite(_ favorite: Bool, workID: UUID) {}
    func storageSummary() throws -> StorageSummaryDTO { throw AppError.cancelled }
    func removeAsset(assetID: UUID) {}
    func removeWork(workID: UUID) {}
    func reconcileAssets() {}
}

private func makeEpisode(_ number: Int, work: UUID = UUID(), asset: OfflineAssetDescriptor? = nil) -> LibraryEpisodeDTO {
    LibraryEpisodeDTO(id: UUID(), workID: work, sourceID: "source", sourceAnimeID: "work",
                      routeID: "route", routeName: "Route", episodeID: String(number),
                      title: "Episode \(number)", episodeNumber: Double(number), asset: asset, progress: nil)
}

private func makeAsset(path: String) -> OfflineAssetDescriptor {
    OfflineAssetDescriptor(id: UUID(), jobID: UUID(), canonicalAnimeID: "work", sourceID: "source",
                           sourceAnimeID: "work", routeID: "route", episodeID: "1", episodeTitle: "Episode 1",
                           episodeNumber: 1, assetType: .directMP4, relativeLocation: path, bookmarkData: nil,
                           sizeBytes: 0, isPlayableOffline: true, verifiedAt: Date(), isMissing: false)
}

/// A real, seekable, local timeline without a network request or a checked-in binary fixture.
private func makeSilentAudio() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160_000))
    buffer.frameLength = buffer.frameCapacity
    let channel = try XCTUnwrap(buffer.floatChannelData?[0])
    channel.update(repeating: 0, count: Int(buffer.frameLength))
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
    return url
}
