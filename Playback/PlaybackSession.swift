import AVFoundation
import Combine
import Observation
import SwiftUI

/// Retain one session above the adaptive view hierarchy. Only explicit playback commands
/// may replace the item; attaching or detaching a presentation never starts playback.
@MainActor
@Observable
final class PlaybackSession: PlaybackControlling {
    typealias TicketProvider = @Sendable (LibraryEpisodeDTO) async throws -> MediaTicket

    let player = AVPlayer()
    let pipController = PictureInPictureController()
    private(set) var queue: PlaybackQueue
    var currentEpisode: LibraryEpisodeDTO? { queue.currentEpisode }
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var currentPosition: Double = 0
    private(set) var bufferedPosition: Double = 0
    private(set) var duration: Double = 0
    private(set) var playbackRate: Float = 1
    private(set) var isBoostingRate = false
    private(set) var isOfflineAsset = false
    private(set) var isDetachedForBackground = false
    private(set) var isSwitchingRoute = false
    private(set) var aspectMode: VideoAspectMode = .fit
    private(set) var sleepTimer: SleepTimerMode = .off
    private(set) var statusNotice: String?
    private(set) var errorMessage: String?

    var positionSeconds: Double { currentPosition }
    var durationSeconds: Double { duration }
    var hasNextEpisode: Bool { queue.hasNext }
    var hasPreviousEpisode: Bool { queue.hasPrevious }
    var activeWorkTitle: String? { queue.onlineTitle ?? offlineWorkTitle }

    var autoPlayNext: Bool {
        get { queue.autoPlayNext }
        set {
            queue.autoPlayNext = newValue
            preferencesStore?.preferences.autoPlayNext = newValue
        }
    }

    var allowBackgroundAudio: Bool {
        preferencesStore?.preferences.allowBackgroundAudio ?? false
    }

    var preferences: PlaybackPreferences {
        preferencesStore?.preferences ?? PlaybackPreferences()
    }

    let history: LocalHistory
    let preferencesStore: PlaybackPreferencesStore?
    private(set) var displayGeneration = 0

    @ObservationIgnored private var relay: DirectHLSRelay?
    @ObservationIgnored private var offlineWorkTitle: String?
    @ObservationIgnored private var rateBeforeBoost: Float?
    @ObservationIgnored private var backgroundItem: UUID?
    @ObservationIgnored private var resumeOnReturn = false
    @ObservationIgnored private var lastStreamSave: TimeInterval = 0
    @ObservationIgnored private var needsDisplayRestore = false
    @ObservationIgnored private var pendingDisplayAttach = false
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var sleepTimerTask: Task<Void, Never>?
    @ObservationIgnored private var artworkTask: Task<Void, Never>?

    private let tracker: PlaybackProgressTracker
    private let library: (any LibraryServicing)?
    private let assetRoot: URL
    private let cookieBridge: (any CookieBridging)?
    private let covers: CoverCache?
    private let ticketProvider: TicketProvider?
    private let audioSessionController: PlaybackAudioSessionController?
    private let nowPlayingController: NowPlayingController?

    private enum SourceID: Equatable {
        case offline(UUID), online(UUID)
    }

    @ObservationIgnored private var sourceID: SourceID?
    @ObservationIgnored private var requestID = UUID()
    @ObservationIgnored private var itemID = UUID()
    @ObservationIgnored private var seekID: UUID?
    @ObservationIgnored private var observations = Set<AnyCancellable>()
    @ObservationIgnored private var clock: AnyCancellable?

    init(
        queue: PlaybackQueue = PlaybackQueue(),
        library: (any LibraryServicing)? = nil,
        assetRoot: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
        cookieBridge: (any CookieBridging)? = nil,
        history: LocalHistory = LocalHistory(),
        preferencesStore: PlaybackPreferencesStore? = nil,
        covers: CoverCache? = nil,
        enableSystemMediaIntegration: Bool = false,
        ticketProvider: TicketProvider? = nil
    ) {
        // Phase 1: initialize all stored properties before touching self or @ObservationTracked setters.
        self.history = history
        self.preferencesStore = preferencesStore
        self.library = library
        self.assetRoot = assetRoot
        self.cookieBridge = cookieBridge
        self.covers = covers
        self.ticketProvider = ticketProvider

        var initialQueue = queue
        if let prefs = preferencesStore?.preferences {
            initialQueue.autoPlayNext = prefs.autoPlayNext
        }
        self.queue = initialQueue

        if let library {
            self.tracker = PlaybackProgressTracker { try await library.save(progress: $0) }
        } else {
            self.tracker = PlaybackProgressTracker(write: nil)
        }

        if enableSystemMediaIntegration {
            self.audioSessionController = PlaybackAudioSessionController()
            self.nowPlayingController = NowPlayingController()
        } else {
            self.audioSessionController = nil
            self.nowPlayingController = nil
        }

        // Phase 2: safe to mutate @ObservationTracked properties and capture [weak self].
        if let prefs = preferencesStore?.preferences {
            playbackRate = PlaybackPreferences.clampPlaybackRate(prefs.defaultPlaybackRate)
            aspectMode = prefs.aspectMode
            pipController.autoStartFromInline = prefs.autoStartPiP
        }
        tracker.onFailure = { [weak self] error in self?.errorMessage = error.errorDescription }
        player.allowsExternalPlayback = true

        if let audio = audioSessionController, let nowPlaying = nowPlayingController {
            nowPlaying.skipIntervalSeconds = preferencesStore?.preferences.doubleTapSeekSeconds ?? 10
            wireSystemMediaControllers(audio: audio, nowPlaying: nowPlaying)
        }
    }

    private func wireSystemMediaControllers(
        audio: PlaybackAudioSessionController,
        nowPlaying: NowPlayingController
    ) {
        audio.isCurrentlyPlaying = { [weak self] in self?.isPlaying ?? false }
        audio.onPauseRequested = { [weak self] in self?.pause() }
        audio.onResumeRequested = { [weak self] in self?.resume() }

        nowPlaying.onPlay = { [weak self] in self?.resume() }
        nowPlaying.onPause = { [weak self] in self?.pause() }
        nowPlaying.onTogglePlayPause = { [weak self] in self?.togglePlayPause() }
        nowPlaying.onSeek = { [weak self] position in
            guard let self else { return }
            Task { @MainActor in await self.seek(to: position) }
        }
        nowPlaying.onSkipForward = { [weak self] delta in
            guard let self else { return }
            Task { @MainActor in await self.seek(to: self.currentPosition + delta) }
        }
        nowPlaying.onSkipBackward = { [weak self] delta in
            guard let self else { return }
            Task { @MainActor in await self.seek(to: self.currentPosition - delta) }
        }
        nowPlaying.onNextTrack = { [weak self] in
            guard let self else { return }
            Task { @MainActor in try? await self.playNext() }
        }
        nowPlaying.onPreviousTrack = { [weak self] in
            guard let self else { return }
            Task { @MainActor in try? await self.playPrevious() }
        }
        nowPlaying.onChangeRate = { [weak self] rate in
            self?.setRate(rate, persist: false)
        }
    }

    func syncPreferences() {
        guard let prefs = preferencesStore?.preferences else { return }
        pipController.autoStartFromInline = prefs.autoStartPiP
        nowPlayingController?.skipIntervalSeconds = prefs.doubleTapSeekSeconds
        if aspectMode != prefs.aspectMode {
            aspectMode = prefs.aspectMode
        }
        if queue.autoPlayNext != prefs.autoPlayNext {
            queue.autoPlayNext = prefs.autoPlayNext
        }
    }

    func play(asset: OfflineAssetDescriptor, resumeAt seconds: Double? = nil) async throws {
        var selection = queue
        selection.select(sourceID: asset.sourceID, sourceAnimeID: asset.sourceAnimeID,
                         routeID: asset.routeID, episodeID: asset.episodeID)
        try await load(selection, asset: asset, resumeAt: seconds)
    }

    func play(ticket: MediaTicket) async throws {
        var selection = queue
        let ref = ticket.episodeRef
        selection.select(sourceID: ref.sourceID, sourceAnimeID: ref.sourceAnimeID,
                         routeID: ref.routeID, episodeID: ref.episodeID)
        try await load(selection, ticket: ticket)
    }

    func play(ticket: MediaTicket, detail: SourceAnimeDetail, route: AnimeRoute) async throws {
        let selection = try PlaybackQueue(detail: detail, route: route, selected: ticket.episodeRef,
                                          autoPlayNext: autoPlayNext)
        try await load(selection, ticket: ticket)
    }

    func play(queue: PlaybackQueue) async throws {
        try await load(queue)
    }

    func playCurrent() async throws {
        try await load(queue)
    }

    func playNext() async throws {
        var selection = queue
        guard selection.next() != nil else { return }
        try await load(selection)
    }

    func playPrevious() async throws {
        var selection = queue
        guard selection.previous() != nil else { return }
        try await load(selection)
    }

    func switchRoute(to route: AnimeRoute) async {
        guard !isSwitchingRoute, !isOfflineAsset, queue.canSwitchRoute,
              route.id != queue.currentRouteID else { return }
        isSwitchingRoute = true
        defer { isSwitchingRoute = false }
        let savedPosition = currentPosition
        do {
            let targetQueue = try queue.switchingRoute(to: route)
            try await load(targetQueue, resumeAt: savedPosition, preserveOnFailure: true)
            DeviceLog.shared.record(.routeSwitched)
            showStatusNotice("已切换至 \(route.name)")
        } catch {
            if !Task.isCancelled {
                let reason = (error as? AppError)?.errorDescription ?? "请稍后重试"
                showStatusNotice("切换线路失败：\(reason)")
            }
        }
    }

    private func load(
        _ requested: PlaybackQueue,
        asset: OfflineAssetDescriptor? = nil,
        ticket: MediaTicket? = nil,
        resumeAt seconds: Double? = nil,
        preserveOnFailure: Bool = false
    ) async throws {
        let request = UUID()
        requestID = request
        var selection = requested
        var resolvedWorkTitle: String?
        do {
            let local = try asset ?? (ticket == nil ? selection.preferredAsset() : nil)
            let source: SourceID
            let media: AVURLAsset
            var newRelay: DirectHLSRelay?
            if let local {
                source = .offline(local.id)
                media = try await PlaybackSource.offline(local, root: assetRoot)
                // A direct protocol call may have no queue yet. Recover the library UUID
                // from the canonical work instead of inventing a progress identity.
                if selection.onlineTitle != nil { selection = PlaybackQueue(autoPlayNext: requested.autoPlayNext) }
                if let library,
                   let work = try? await library.works().first(where: { $0.canonicalID == local.canonicalAnimeID }) {
                    resolvedWorkTitle = work.title
                    if selection.currentEpisode == nil {
                        let episodes = try await library.episodes(workID: work.id)
                        selection = PlaybackQueue(episodes: episodes, autoPlayNext: requested.autoPlayNext)
                        selection.select(sourceID: local.sourceID, sourceAnimeID: local.sourceAnimeID,
                                         routeID: local.routeID, episodeID: local.episodeID)
                    }
                }
            } else {
                let stream: MediaTicket
                if let ticket {
                    stream = ticket
                } else if let episode = selection.currentEpisode, let ticketProvider {
                    stream = try await ticketProvider(episode)
                    guard stream.episodeRef.id == [episode.sourceID, episode.sourceAnimeID,
                                                  episode.routeID, episode.episodeID] else {
                        throw AppError.invalidSourceResponse(sourceID: episode.sourceID, detail: "Wrong episode")
                    }
                } else {
                    throw AppError.unsupportedMedia(reason: "No stream provider")
                }
                source = .online(stream.id)
                if stream.requestPolicy.prefersDirect, stream.kind == .hls {
                    if let expiry = stream.expiresAt, expiry <= Date() { throw AppError.mediaURLExpired }
                    let scoped = try DirectHLSRelay(ticket: stream)
                    let localURL = try await scoped.start()
                    newRelay = scoped
                    media = AVURLAsset(url: localURL, options: [AVURLAssetHTTPCookiesKey: [HTTPCookie]()])
                } else {
                    media = try await PlaybackSource.online(stream, cookieBridge: cookieBridge)
                }
            }
            guard requestID == request, !Task.isCancelled else { throw AppError.cancelled }
            errorMessage = nil
            if sourceID == source, let item = player.currentItem, item.status != .failed {
                queue = selection
                if !isPlaying { resume() }
                return
            }
            flushProgress()
            clearItem()
            relay = newRelay
            // A remote AirPlay device cannot fetch a URL on the phone's loopback.
            player.allowsExternalPlayback = newRelay == nil
            queue = selection
            offlineWorkTitle = resolvedWorkTitle
            sourceID = source
            isOfflineAsset = local != nil
            if queue.onlineTitle != nil, let episode = currentEpisode {
                if let seconds, seconds.isFinite, seconds >= 0 {
                    currentPosition = seconds
                } else {
                    currentPosition = history.streams.first(where: { $0.matches(episode) })?.resumeAt ?? 0
                }
            } else {
                let saved = currentEpisode.flatMap { tracker.progress(for: $0) }
                currentPosition = PlaybackProgressTracker.resumePosition(seconds ?? saved?.positionSeconds)
            }
            DeviceLog.shared.record(isOfflineAsset ? .localOpened : .streamOpened, value: Int64(exactly: currentPosition.rounded()))
            let item = AVPlayerItem(asset: media)
            item.audioTimePitchAlgorithm = .timeDomain
            player.replaceCurrentItem(with: item)
            observe(item)
            loadNowPlayingArtwork()
            if currentPosition > 0 {
                // Do not await buffering in the load command or let an initial zero tick
                // overwrite the saved position while the seek is pending.
                let target = currentPosition
                let id = UUID()
                seekID = id
                player.seek(to: mediaTime(target), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.seekID == id else { return }
                        self.seekID = nil
                        self.sample()
                    }
                }
            }
            resume()
        } catch {
            guard requestID == request, !Task.isCancelled else { throw AppError.cancelled }
            let failure = error as? AppError ?? .networkUnavailable
            if !preserveOnFailure {
                errorMessage = failure.errorDescription
            }
            throw failure
        }
    }

    func togglePlayPause() {
        if player.timeControlStatus == .paused { resume() } else { pause() }
    }

    func pause() {
        endTemporaryBoost()
        player.pause()
        clock = nil
        isPlaying = false
        isBuffering = false
        flushProgress()
        updateNowPlaying()
    }

    func resume() {
        guard player.currentItem != nil else { return }
        audioSessionController?.activate()
        syncPreferences()
        player.defaultRate = playbackRate
        player.play()
        updateState()
    }

    func setRate(_ rate: Float, persist: Bool = true) {
        guard rate.isFinite else { return }
        let clamped = PlaybackPreferences.clampPlaybackRate(rate)
        playbackRate = clamped
        player.defaultRate = clamped
        player.currentItem?.audioTimePitchAlgorithm = .timeDomain
        if player.rate != 0 { player.rate = clamped }
        if persist && !isBoostingRate {
            preferencesStore?.preferences.defaultPlaybackRate = clamped
        }
        updateNowPlaying()
    }

    func beginTemporaryBoost(rate: Float) {
        guard !isBoostingRate, player.currentItem != nil else { return }
        rateBeforeBoost = playbackRate
        isBoostingRate = true
        setRate(PlaybackPreferences.clampBoostRate(rate), persist: false)
    }

    func endTemporaryBoost() {
        guard isBoostingRate else { return }
        let saved = rateBeforeBoost ?? preferencesStore?.preferences.defaultPlaybackRate ?? 1.0
        isBoostingRate = false
        rateBeforeBoost = nil
        setRate(saved, persist: false)
    }

    func setAspectMode(_ mode: VideoAspectMode) {
        aspectMode = mode
        preferencesStore?.preferences.aspectMode = mode
        showStatusNotice("画面：\(mode.displayTitle)")
    }

    func setSleepTimer(_ mode: SleepTimerMode) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimer = mode
        switch mode {
        case .off:
            showStatusNotice("定时关闭已取消")
        case .endOfEpisode:
            showStatusNotice("定时关闭：播完本集后暂停")
        case .countdown(let deadline):
            showStatusNotice("定时关闭：\(mode.displayTitle)")
            sleepTimerTask = Task { @MainActor [weak self] in
                let remaining = deadline.timeIntervalSinceNow
                if remaining > 0 {
                    try? await Task.sleep(for: .seconds(remaining))
                }
                guard let self, !Task.isCancelled, self.sleepTimer == mode else { return }
                self.triggerSleepTimer()
            }
        }
    }

    func showStatusNotice(_ message: String) {
        noticeTask?.cancel()
        statusNotice = message
        noticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard let self, !Task.isCancelled, self.statusNotice == message else { return }
            self.statusNotice = nil
        }
    }

    func seek(to seconds: Double) async {
        guard player.currentItem != nil, seconds.isFinite else { return }
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        let id = UUID()
        seekID = id
        currentPosition = target
        let finished = await player.seek(to: mediaTime(target), toleranceBefore: .zero, toleranceAfter: .zero)
        guard seekID == id else { return }
        seekID = nil
        if finished {
            flushProgress()
            updateNowPlaying()
        }
    }

    private func mediaTime(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 600)
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        guard player.currentItem != nil else { return }
        if phase == .inactive || phase == .background {
            if backgroundItem == nil {
                resumeOnReturn = player.timeControlStatus != .paused || isPlaying
                backgroundItem = itemID
            }
            flushProgress()
            if phase == .background {
                if pipController.isActive || pipController.isStarting {
                    return
                }
                DeviceLog.shared.record(.background, value: Int64(exactly: currentPosition.rounded()))
                if allowBackgroundAudio {
                    isDetachedForBackground = true
                    needsDisplayRestore = true
                } else {
                    player.pause()
                    needsDisplayRestore = true
                }
            }
        } else if phase == .active {
            let wasDetached = isDetachedForBackground
            isDetachedForBackground = false
            defer { backgroundItem = nil; needsDisplayRestore = false; resumeOnReturn = false }
            guard backgroundItem == itemID, (needsDisplayRestore || wasDetached), errorMessage == nil else { return }
            DeviceLog.shared.record(.foreground, value: Int64(exactly: currentPosition.rounded()))
            // Recreate only the video surface, not the AVPlayer, queue, or signed ticket.
            pendingDisplayAttach = true
            displayGeneration += 1
            if resumeOnReturn && !isPlaying { resume() }
        }
    }

    func requestDisplayRestore() {
        guard player.currentItem != nil, errorMessage == nil else { return }
        isDetachedForBackground = false
        pendingDisplayAttach = true
        displayGeneration += 1
    }

    func displayAttached() {
        guard pendingDisplayAttach else { return }
        pendingDisplayAttach = false
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        DeviceLog.shared.record(.displayRebound, value: Int64(exactly: currentPosition.rounded()))
        if player.timeControlStatus == .paused && seekID == nil {
            // An already paused item needs to render its current frame on the new surface.
            player.seek(to: player.currentTime(), toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func flushProgress() {
        guard let episode = currentEpisode, player.currentItem?.status == .readyToPlay,
              seekID == nil else { return }
        sample()
        if let title = queue.onlineTitle {
            lastStreamSave = ProcessInfo.processInfo.systemUptime
            history.record(episode, title: title, position: currentPosition, duration: duration)
            return
        }
        let assetID: UUID?
        if case .offline(let id) = sourceID { assetID = id } else { assetID = nil }
        tracker.save(episode: episode, assetID: assetID, position: currentPosition, duration: duration)
    }

    func waitForPendingWrites() async {
        await tracker.waitForPendingWrites()
    }

    func stop() {
        requestID = UUID()
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimer = .off
        flushProgress()
        pipController.detach()
        clearItem()
        queue = PlaybackQueue(autoPlayNext: preferencesStore?.preferences.autoPlayNext ?? true)
        offlineWorkTitle = nil
        nowPlayingController?.clear()
        audioSessionController?.deactivate(notifyOthers: false)
    }

    private func triggerSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimer = .off
        pause()
        showStatusNotice("定时关闭已生效")
    }

    private func clearItem() {
        endTemporaryBoost()
        observations.removeAll()
        artworkTask?.cancel()
        artworkTask = nil
        clock = nil
        itemID = UUID()
        backgroundItem = nil
        needsDisplayRestore = false
        pendingDisplayAttach = false
        isDetachedForBackground = false
        resumeOnReturn = false
        seekID = nil
        sourceID = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let relay {
            self.relay = nil
            Task { await relay.stop() }
        }
        isPlaying = false
        isBuffering = false
        isOfflineAsset = false
        currentPosition = 0
        bufferedPosition = 0
        duration = 0
    }

    private func sample() {
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        let length = item.duration.seconds
        if length.isFinite, length > 0 { duration = length }
        let time = player.currentTime().seconds
        if seekID == nil, time.isFinite { currentPosition = max(0, time) }

        var maxBuffered = currentPosition
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds
            let span = range.duration.seconds
            guard start.isFinite, span.isFinite, span > 0 else { continue }
            let end = start + span
            if start <= currentPosition + 0.5 && end > maxBuffered {
                maxBuffered = end
            }
        }
        bufferedPosition = duration > 0 ? min(duration, maxBuffered) : maxBuffered
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }

    private func updateState() {
        guard let item = player.currentItem else { return }
        if item.status == .failed {
            playbackFailed()
            return
        }
        let wasPlaying = isPlaying
        isPlaying = player.timeControlStatus == .playing
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if isPlaying {
            if !wasPlaying { startClock() }
            if player.rate > 0, player.rate != playbackRate { setRate(player.rate, persist: false) }
        } else {
            clock = nil
            if wasPlaying, player.timeControlStatus == .paused { flushProgress() }
        }
        sample()
        updateNowPlaying()
    }

    private func playbackFailed() {
        let error = player.currentItem?.error as NSError?
        DeviceLog.shared.record(.playbackFailed, value: Int64(exactly: currentPosition.rounded()), code: error?.code,
                                cause: (error?.userInfo[NSUnderlyingErrorKey] as? NSError)?.code)
        clock = nil
        isPlaying = false
        isBuffering = false
        let failure: AppError = isOfflineAsset ? .corruptedAsset(reason: "Playback failed") : .networkUnavailable
        errorMessage = failure.errorDescription
    }

    private func didEnd() async {
        clock = nil
        isPlaying = false
        isBuffering = false
        flushProgress()
        if sleepTimer == .endOfEpisode {
            triggerSleepTimer()
            return
        }
        guard autoPlayNext else { return }
        // load records the user-facing error and leaves the previous selection intact.
        try? await playNext()
    }

    private func observe(_ item: AVPlayerItem) {
        let id = itemID
        // AVFoundation can publish on arbitrary queues. Only send the generation back
        // to the main actor, never the observed item, KVO change or notification.
        let changed: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, self.itemID == id else { return }
                self.updateState()
            }
        }
        player.publisher(for: \.timeControlStatus).sink { @Sendable _ in changed() }.store(in: &observations)
        player.publisher(for: \.rate).sink { @Sendable _ in changed() }.store(in: &observations)
        item.publisher(for: \.status).sink { @Sendable _ in changed() }.store(in: &observations)
        let center = NotificationCenter.default
        center.publisher(for: AVPlayerItem.timeJumpedNotification, object: item)
            .sink { @Sendable [weak self] _ in
                Task { @MainActor in
                    guard let self, self.itemID == id else { return }
                    self.flushProgress()
                }
            }.store(in: &observations)
        center.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .sink { @Sendable [weak self] _ in
                Task { @MainActor in
                    guard let self, self.itemID == id else { return }
                    await self.didEnd()
                }
            }.store(in: &observations)
        center.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .sink { @Sendable [weak self] _ in
                Task { @MainActor in
                    guard let self, self.itemID == id else { return }
                    self.playbackFailed()
                }
            }.store(in: &observations)
    }

    private func startClock() {
        tracker.start()
        lastStreamSave = ProcessInfo.processInfo.systemUptime
        clock = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                guard let self, self.isPlaying else { return }
                self.sample()
                if case .countdown(let deadline) = self.sleepTimer, Date() >= deadline {
                    self.triggerSleepTimer()
                    return
                }
                let due = self.queue.onlineTitle == nil ? self.tracker.isDue()
                    : ProcessInfo.processInfo.systemUptime - self.lastStreamSave >= 5
                if due { self.flushProgress() }
            }
    }

    private func updateNowPlaying() {
        guard let nowPlayingController, let episode = currentEpisode, player.currentItem != nil else { return }
        nowPlayingController.update(
            title: episode.playerTitle,
            workTitle: activeWorkTitle,
            position: currentPosition,
            duration: duration,
            rate: playbackRate,
            isPlaying: isPlaying,
            hasNext: queue.hasNext,
            hasPrevious: queue.hasPrevious
        )
    }

    private func loadNowPlayingArtwork() {
        guard let nowPlayingController, let covers else { return }
        artworkTask?.cancel()
        nowPlayingController.setArtwork(nil)
        let id = itemID
        let workID = isOfflineAsset ? currentEpisode?.workID : nil
        let remoteURL = queue.onlineDetail?.coverURL
        guard workID != nil || remoteURL != nil else { return }
        artworkTask = Task { @MainActor [weak self] in
            guard let image = try? await covers.image(workID: workID, remoteURL: remoteURL, maxPixelSize: 512),
                  let self, !Task.isCancelled, self.itemID == id else { return }
            self.nowPlayingController?.setArtwork(image)
            self.updateNowPlaying()
        }
    }
}
