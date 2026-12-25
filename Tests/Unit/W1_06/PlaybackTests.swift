import AVFoundation
import AVKit
import SwiftUI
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

    @MainActor
    func testExtendedPlaybackSpeedClampingPersistenceAndTemporaryBoost() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let file = try makeSilentAudio()
        defer { try? FileManager.default.removeItem(at: file) }
        let asset = makeAsset(path: file.lastPathComponent)
        let episode = makeEpisode(1, asset: asset)

        let store = PlaybackPreferencesStore(defaults: defaults)
        let session = PlaybackSession(
            queue: PlaybackQueue(episodes: [episode]),
            assetRoot: file.deletingLastPathComponent(),
            preferencesStore: store
        )
        defer { session.stop() }
        try await session.playCurrent()

        session.setRate(2.5)
        XCTAssertEqual(session.playbackRate, 2.5, accuracy: 0.001)
        XCTAssertEqual(store.preferences.defaultPlaybackRate, 2.5, accuracy: 0.001)
        XCTAssertEqual(PlaybackPreferencesStore(defaults: defaults).preferences.defaultPlaybackRate, 2.5, accuracy: 0.001)

        session.setRate(5.0)
        XCTAssertEqual(session.playbackRate, 3.0, accuracy: 0.001)
        session.setRate(0.1)
        XCTAssertEqual(session.playbackRate, 0.5, accuracy: 0.001)
        session.setRate(.nan)
        XCTAssertEqual(session.playbackRate, 0.5, accuracy: 0.001)

        session.setRate(1.5)
        XCTAssertEqual(store.preferences.defaultPlaybackRate, 1.5, accuracy: 0.001)

        session.beginTemporaryBoost(rate: 3.0)
        XCTAssertTrue(session.isBoostingRate)
        XCTAssertEqual(session.playbackRate, 3.0, accuracy: 0.001)
        XCTAssertEqual(store.preferences.defaultPlaybackRate, 1.5, accuracy: 0.001)

        session.endTemporaryBoost()
        XCTAssertFalse(session.isBoostingRate)
        XCTAssertEqual(session.playbackRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(store.preferences.defaultPlaybackRate, 1.5, accuracy: 0.001)
    }

    @MainActor
    func testSleepTimerEndOfEpisodeAndCountdownExpiration() async throws {
        let file1 = try makeSilentAudio()
        let file2 = try makeSilentAudio()
        defer {
            try? FileManager.default.removeItem(at: file1)
            try? FileManager.default.removeItem(at: file2)
        }
        let work = UUID()
        let ep1 = makeEpisode(1, work: work, asset: makeAsset(path: file1.lastPathComponent))
        let ep2 = makeEpisode(2, work: work, asset: makeAsset(path: file2.lastPathComponent))
        let session = PlaybackSession(
            queue: PlaybackQueue(episodes: [ep1, ep2], autoPlayNext: true),
            assetRoot: file1.deletingLastPathComponent()
        )
        defer { session.stop() }
        try await session.playCurrent()
        let item = try XCTUnwrap(session.player.currentItem)
        for _ in 0..<200 {
            if item.status == .readyToPlay { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        session.setSleepTimer(.endOfEpisode)
        XCTAssertEqual(session.sleepTimer, .endOfEpisode)
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        for _ in 0..<100 {
            if session.sleepTimer == .off { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.sleepTimer, .off)
        XCTAssertEqual(session.currentEpisode, ep1)
        XCTAssertFalse(session.isPlaying)
        XCTAssertEqual(session.statusNotice, "定时关闭已生效")

        session.resume()
        session.setSleepTimer(.countdown(deadline: Date().addingTimeInterval(0.15)))
        XCTAssertTrue(session.sleepTimer.isActive)
        for _ in 0..<200 {
            if session.sleepTimer == .off { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertEqual(session.sleepTimer, .off)
        XCTAssertEqual(session.player.timeControlStatus, .paused)
        XCTAssertFalse(session.isPlaying)
    }

    @MainActor
    func testVideoAspectModePersistsAcrossSessions() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PlaybackPreferencesStore(defaults: defaults)
        let session = PlaybackSession(preferencesStore: store)
        XCTAssertEqual(session.aspectMode, .fit)

        session.setAspectMode(.fill)
        XCTAssertEqual(session.aspectMode, .fill)
        XCTAssertEqual(PlaybackPreferencesStore(defaults: defaults).preferences.aspectMode, .fill)

        session.setAspectMode(.ratio16x9)
        XCTAssertEqual(session.aspectMode, .ratio16x9)
        XCTAssertEqual(PlaybackPreferencesStore(defaults: defaults).preferences.aspectMode, .ratio16x9)
    }

    @MainActor
    func testRouteSwitchingMatchesEpisodeNumberAndRollsBackOnFailure() async throws {
        let ref = SourceAnimeReference(sourceID: "src", sourceAnimeID: "anime-1", detailURL: nil)
        let routeA = AnimeRoute(id: "routeA", name: "线路 A", subtitleTag: "1080P", isWebShareOnly: false, episodes: [
            SourceEpisodeReference(sourceID: "src", sourceAnimeID: "anime-1", routeID: "routeA", episodeID: "a1",
                                   episodeNumber: 1, title: "第1集", rawURL: "https://media.example.org/a1.mp4", isDirectMedia: true),
            SourceEpisodeReference(sourceID: "src", sourceAnimeID: "anime-1", routeID: "routeA", episodeID: "a2",
                                   episodeNumber: 2, title: "第2集", rawURL: "https://media.example.org/a2.mp4", isDirectMedia: true),
            SourceEpisodeReference(sourceID: "src", sourceAnimeID: "anime-1", routeID: "routeA", episodeID: "a3",
                                   episodeNumber: 3, title: "第3集", rawURL: "https://media.example.org/a3.mp4", isDirectMedia: true)
        ])
        let routeB = AnimeRoute(id: "routeB", name: "线路 B", subtitleTag: "备选", isWebShareOnly: false, episodes: [
            SourceEpisodeReference(sourceID: "src", sourceAnimeID: "anime-1", routeID: "routeB", episodeID: "b2",
                                   episodeNumber: 2, title: "EP2", rawURL: "https://media.example.org/b2.mp4", isDirectMedia: true),
            SourceEpisodeReference(sourceID: "src", sourceAnimeID: "anime-1", routeID: "routeB", episodeID: "b3",
                                   episodeNumber: 3, title: "EP3", rawURL: "https://media.example.org/b3.mp4", isDirectMedia: true)
        ])
        let routeC = AnimeRoute(id: "routeC", name: "线路 C", subtitleTag: nil, isWebShareOnly: false, episodes: [
            SourceEpisodeReference(sourceID: "src", sourceAnimeID: "anime-1", routeID: "routeC", episodeID: "c1",
                                   episodeNumber: nil, title: "OVA", rawURL: "https://media.example.org/c1.mp4", isDirectMedia: true)
        ])
        let webOnly = AnimeRoute(id: "web", name: "网盘", subtitleTag: nil, isWebShareOnly: true, episodes: [
            SourceEpisodeReference(sourceID: "src", sourceAnimeID: "anime-1", routeID: "web", episodeID: "w1",
                                   episodeNumber: 1, title: "第1集", rawURL: "https://pan.example.org/1", isDirectMedia: false)
        ])
        let detail = SourceAnimeDetail(
            reference: ref, title: "测试番剧", alternateTitles: [], synopsis: nil,
            coverURL: nil, year: 2026, seasonNumber: 1, workKind: .tv,
            routes: [routeA, routeB, routeC, webOnly]
        )

        let queue = try PlaybackQueue(detail: detail, route: routeA, selected: routeA.episodes[1], autoPlayNext: true)
        XCTAssertTrue(queue.canSwitchRoute)
        XCTAssertEqual(queue.availableRoutes.map(\.id), ["routeA", "routeB", "routeC"])
        XCTAssertTrue(queue.hasPrevious)
        XCTAssertTrue(queue.hasNext)

        let switchedByNumber = try queue.switchingRoute(to: routeB)
        XCTAssertEqual(switchedByNumber.currentRouteID, "routeB")
        XCTAssertEqual(switchedByNumber.currentEpisode?.episodeID, "b2")
        XCTAssertEqual(switchedByNumber.currentIndex, 0)

        let switchedByFallback = try queue.switchingRoute(to: routeC)
        XCTAssertEqual(switchedByFallback.currentRouteID, "routeC")
        XCTAssertEqual(switchedByFallback.currentEpisode?.episodeID, "c1")

        // Transactional rollback on route switch failure keeps current online item intact.
        let urlA2 = try XCTUnwrap(URL(string: "https://media.example.org/a2.mp4"))
        let policy = RequestPolicy(allowedHosts: ["media.example.org"], referer: nil, origin: nil,
                                   userAgent: nil, cookieScope: nil, timeoutSeconds: 10)
        let ticketA2 = MediaTicket(id: UUID(), episodeRef: routeA.episodes[1], kind: .mp4, url: urlA2,
                                   expiresAt: Date().addingTimeInterval(300), requestPolicy: policy,
                                   sessionScope: nil, offlineCapability: .directFile)
        let session = PlaybackSession(ticketProvider: { _ in
            throw AppError.networkUnavailable
        })
        defer { session.stop() }
        try await session.play(ticket: ticketA2, detail: detail, route: routeA)
        let originalItem = try XCTUnwrap(session.player.currentItem)
        await session.switchRoute(to: routeB)
        XCTAssertEqual(session.queue.currentRouteID, "routeA")
        XCTAssertNil(session.errorMessage)
        XCTAssertNotNil(session.statusNotice)
        XCTAssertTrue(session.player.currentItem === originalItem)

        // Offline playback must never invoke ticketProvider when switchRoute is requested.
        let file = try makeSilentAudio()
        defer { try? FileManager.default.removeItem(at: file) }
        let offlineSession = PlaybackSession(
            queue: PlaybackQueue(episodes: [makeEpisode(1, asset: makeAsset(path: file.lastPathComponent))]),
            assetRoot: file.deletingLastPathComponent(),
            ticketProvider: { _ in
                XCTFail("Offline session must never resolve online route")
                throw AppError.networkUnavailable
            }
        )
        defer { offlineSession.stop() }
        try await offlineSession.playCurrent()
        await offlineSession.switchRoute(to: routeB)
        XCTAssertTrue(offlineSession.isOfflineAsset)
    }

    @MainActor
    func testBackgroundScenePhaseRespectsAllowBackgroundAudioPreference() async throws {
        let file = try makeSilentAudio()
        defer { try? FileManager.default.removeItem(at: file) }
        let asset = makeAsset(path: file.lastPathComponent)
        let episode = makeEpisode(1, asset: asset)
        let store = PlaybackPreferencesStore(defaults: nil)
        let session = PlaybackSession(
            queue: PlaybackQueue(episodes: [episode]),
            assetRoot: file.deletingLastPathComponent(),
            preferencesStore: store
        )
        defer { session.stop() }
        try await session.playCurrent()
        let item = try XCTUnwrap(session.player.currentItem)
        for _ in 0..<200 {
            if item.status == .readyToPlay { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Default allowBackgroundAudio == false pauses on background and increments displayGeneration on return.
        XCTAssertFalse(session.allowBackgroundAudio)
        session.handleScenePhaseChange(.inactive)
        session.handleScenePhaseChange(.background)
        XCTAssertFalse(session.isDetachedForBackground)
        XCTAssertEqual(session.player.timeControlStatus, .paused)
        session.handleScenePhaseChange(.active)
        XCTAssertEqual(session.displayGeneration, 1)

        // With allowBackgroundAudio == true, background detaches layer without pausing and rebinds on active.
        store.preferences.allowBackgroundAudio = true
        XCTAssertTrue(session.allowBackgroundAudio)
        session.resume()
        session.handleScenePhaseChange(.inactive)
        session.handleScenePhaseChange(.background)
        XCTAssertTrue(session.isDetachedForBackground)
        XCTAssertNotEqual(session.player.timeControlStatus, .paused)
        session.handleScenePhaseChange(.active)
        XCTAssertFalse(session.isDetachedForBackground)
        XCTAssertEqual(session.displayGeneration, 2)
    }

    func testPlayerLayoutTabletopPostureAndWidthTiers() {
        let size = CGSize(width: 520, height: 760)
        let crease = CGRect(x: 0, y: 290, width: 520, height: 24)
        let metrics = DuoLayoutPolicy.resolve(
            size: size,
            isRegularWidth: false,
            division: DuoDivisionReader.region(for: crease, in: size),
            safeAreaInsets: EdgeInsets(top: 35, leading: 8, bottom: 15, trailing: 22)
        )
        let panes = ShellPanes(metrics)
        let layout = PlayerLayout(metrics)
        XCTAssertTrue(layout.isTabletop)
        XCTAssertTrue(layout.isCreased)
        XCTAssertFalse(layout.isSideDrawer)
        XCTAssertEqual(layout.video, panes.primary)
        XCTAssertEqual(layout.immersive, panes.primary)
        XCTAssertEqual(layout.drawer, panes.secondary)
        XCTAssertEqual(layout.creaseGap, 24, accuracy: 0.01)

        let unfolded = DuoLayoutPolicy.resolve(
            size: CGSize(width: 760, height: 800),
            isRegularWidth: true,
            division: .inactive
        )
        let portraitLayout = PlayerLayout(unfolded)
        XCTAssertFalse(portraitLayout.isTabletop)
        XCTAssertFalse(portraitLayout.isSideDrawer)
        XCTAssertEqual(portraitLayout.video.height, min(800 * 0.56, 760 * 9 / 16), accuracy: 0.01)

        XCTAssertEqual(PlayerWidthTier(width: 320), .compact)
        XCTAssertEqual(PlayerWidthTier(width: 379), .compact)
        XCTAssertEqual(PlayerWidthTier(width: 380), .medium)
        XCTAssertEqual(PlayerWidthTier(width: 559), .medium)
        XCTAssertEqual(PlayerWidthTier(width: 560), .expanded)
    }

    func testDuoOcclusionInsetsCalculatesEdgeClearance() {
        let portrait = CGSize(width: 400, height: 800)
        let topNotch = CGRect(x: 140, y: 0, width: 120, height: 34)
        let bottomPill = CGRect(x: 130, y: 780, width: 140, height: 20)
        let portraitInsets = DuoDivisionReader.occlusionInsets(for: [topNotch, bottomPill], in: portrait)
        XCTAssertEqual(portraitInsets.top, 34, accuracy: 0.01)
        XCTAssertEqual(portraitInsets.bottom, 20, accuracy: 0.01)
        XCTAssertEqual(portraitInsets.leading, 0, accuracy: 0.01)
        XCTAssertEqual(portraitInsets.trailing, 0, accuracy: 0.01)

        let landscape = CGSize(width: 800, height: 400)
        let leadingBar = CGRect(x: 0, y: 80, width: 64, height: 240)
        let trailingCutout = CGRect(x: 768, y: 150, width: 32, height: 100)
        let landscapeInsets = DuoDivisionReader.occlusionInsets(for: [leadingBar, trailingCutout], in: landscape)
        XCTAssertEqual(landscapeInsets.leading, 64, accuracy: 0.01)
        XCTAssertEqual(landscapeInsets.trailing, 32, accuracy: 0.01)
        XCTAssertEqual(landscapeInsets.top, 0, accuracy: 0.01)
        XCTAssertEqual(landscapeInsets.bottom, 0, accuracy: 0.01)

        let degenerate = DuoDivisionReader.occlusionInsets(for: [.null, .infinite, .zero], in: .zero)
        XCTAssertEqual(degenerate, EdgeInsets())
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
