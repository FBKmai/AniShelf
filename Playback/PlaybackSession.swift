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
    private(set) var queue: PlaybackQueue
    var currentEpisode: LibraryEpisodeDTO? { queue.currentEpisode }
    private(set) var isPlaying = false
    private(set) var currentPosition: Double = 0
    private(set) var duration: Double = 0
    private(set) var playbackRate: Float = 1
    private(set) var isOfflineAsset = false
    private(set) var errorMessage: String?
    var positionSeconds: Double { currentPosition }
    var durationSeconds: Double { duration }
    var autoPlayNext: Bool {
        get { queue.autoPlayNext }
        set { queue.autoPlayNext = newValue }
    }

    let history: LocalHistory
    private(set) var displayGeneration = 0
    @ObservationIgnored private var backgroundItem: UUID?
    @ObservationIgnored private var resumeOnReturn = false
    @ObservationIgnored private var lastStreamSave: TimeInterval = 0
    @ObservationIgnored private var needsDisplayRestore = false
    @ObservationIgnored private var pendingDisplayAttach = false
    private let tracker: PlaybackProgressTracker
    private let library: (any LibraryServicing)?
    private let assetRoot: URL
    private let cookieBridge: (any CookieBridging)?
    private let ticketProvider: TicketProvider?

    private enum SourceID: Equatable {
        case offline(UUID), online(UUID)
    }

    @ObservationIgnored private var sourceID: SourceID?
    @ObservationIgnored private var requestID = UUID()
    @ObservationIgnored private var itemID = UUID()
    @ObservationIgnored private var seekID: UUID?
    @ObservationIgnored private var observations = Set<AnyCancellable>()
    @ObservationIgnored private var clock: AnyCancellable?

    init(queue: PlaybackQueue = PlaybackQueue(), library: (any LibraryServicing)? = nil,
         assetRoot: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true),
         cookieBridge: (any CookieBridging)? = nil, history: LocalHistory = LocalHistory(),
         ticketProvider: TicketProvider? = nil) {
        self.history = history
        self.queue = queue
        self.library = library
        self.assetRoot = assetRoot
        self.cookieBridge = cookieBridge
        self.ticketProvider = ticketProvider
        if let library {
            tracker = PlaybackProgressTracker { try await library.save(progress: $0) }
        } else {
            tracker = PlaybackProgressTracker(write: nil)
        }
        tracker.onFailure = { [weak self] error in self?.errorMessage = error.errorDescription }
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

    private func load(_ requested: PlaybackQueue, asset: OfflineAssetDescriptor? = nil,
                      ticket: MediaTicket? = nil, resumeAt seconds: Double? = nil) async throws {
        let request = UUID()
        requestID = request
        var selection = requested
        do {
            let local = try asset ?? (ticket == nil ? selection.preferredAsset() : nil)
            let source: SourceID
            let media: AVURLAsset
            if let local {
                source = .offline(local.id)
                media = try await PlaybackSource.offline(local, root: assetRoot)
                // A direct protocol call may have no queue yet. Recover the library UUID
                // from the canonical work instead of inventing a progress identity.
                if selection.onlineTitle != nil { selection = PlaybackQueue(autoPlayNext: requested.autoPlayNext) }
                if selection.currentEpisode == nil, let library,
                   let work = try await library.works().first(where: { $0.canonicalID == local.canonicalAnimeID }) {
                    let episodes = try await library.episodes(workID: work.id)
                    selection = PlaybackQueue(episodes: episodes, autoPlayNext: requested.autoPlayNext)
                    selection.select(sourceID: local.sourceID, sourceAnimeID: local.sourceAnimeID,
                                     routeID: local.routeID, episodeID: local.episodeID)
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
                media = try await PlaybackSource.online(stream, cookieBridge: cookieBridge)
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
            queue = selection
            sourceID = source
            isOfflineAsset = local != nil
            if queue.onlineTitle != nil, let episode = currentEpisode {
                currentPosition = history.streams.first(where: { $0.matches(episode) })?.resumeAt ?? 0
            } else {
                let saved = currentEpisode.flatMap { tracker.progress(for: $0) }
                currentPosition = PlaybackProgressTracker.resumePosition(seconds ?? saved?.positionSeconds)
            }
            DeviceLog.shared.record(isOfflineAsset ? .localOpened : .streamOpened, value: Int64(exactly: currentPosition.rounded()))
            let item = AVPlayerItem(asset: media)
            player.replaceCurrentItem(with: item)
            observe(item)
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
            errorMessage = failure.errorDescription
            throw failure
        }
    }

    func togglePlayPause() {
        if player.timeControlStatus == .paused { resume() } else { pause() }
    }

    func pause() {
        player.pause()
        clock = nil
        isPlaying = false
        flushProgress()
    }

    func resume() {
        guard player.currentItem != nil else { return }
        player.defaultRate = playbackRate
        player.play()
        updateState()
    }

    func setRate(_ rate: Float) {
        guard rate.isFinite else { return }
        playbackRate = min(2, max(0.5, rate))
        player.defaultRate = playbackRate
        if player.rate != 0 { player.rate = playbackRate }
    }

    func seek(to seconds: Double) async {
        guard player.currentItem != nil, seconds.isFinite else { return }
        let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
        let id = UUID()
        seekID = id
        let finished = await player.seek(to: mediaTime(target), toleranceBefore: .zero, toleranceAfter: .zero)
        guard seekID == id else { return }
        seekID = nil
        if finished { flushProgress() }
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
                DeviceLog.shared.record(.background, value: Int64(exactly: currentPosition.rounded()))
                player.pause()
                needsDisplayRestore = true
            }
        } else if phase == .active {
            defer { backgroundItem = nil; needsDisplayRestore = false; resumeOnReturn = false }
            guard backgroundItem == itemID, needsDisplayRestore, errorMessage == nil else { return }
            DeviceLog.shared.record(.foreground, value: Int64(exactly: currentPosition.rounded()))
            // Recreate only the video surface, not the AVPlayer, queue, or signed ticket.
            pendingDisplayAttach = true
            displayGeneration += 1
            if resumeOnReturn { resume() }
        }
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
        flushProgress()
        clearItem()
        queue = PlaybackQueue()
    }

    private func clearItem() {
        observations.removeAll()
        clock = nil
        itemID = UUID()
        backgroundItem = nil
        needsDisplayRestore = false
        pendingDisplayAttach = false
        resumeOnReturn = false
        seekID = nil
        sourceID = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isOfflineAsset = false
        currentPosition = 0
        duration = 0
    }

    private func sample() {
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        let length = item.duration.seconds
        if length.isFinite, length > 0 { duration = length }
        let time = player.currentTime().seconds
        if seekID == nil, time.isFinite { currentPosition = max(0, time) }
    }

    private func updateState() {
        guard let item = player.currentItem else { return }
        if item.status == .failed {
            playbackFailed()
            return
        }
        let wasPlaying = isPlaying
        isPlaying = player.timeControlStatus == .playing
        if isPlaying {
            if !wasPlaying { startClock() }
            if player.rate > 0, player.rate != playbackRate { setRate(player.rate) }
        } else {
            clock = nil
            if wasPlaying, player.timeControlStatus == .paused { flushProgress() }
        }
        sample()
    }

    private func playbackFailed() {
        let error = player.currentItem?.error as NSError?
        DeviceLog.shared.record(.playbackFailed, value: Int64(exactly: currentPosition.rounded()), code: error?.code,
                                cause: (error?.userInfo[NSUnderlyingErrorKey] as? NSError)?.code)
        clock = nil
        isPlaying = false
        let failure: AppError = isOfflineAsset ? .corruptedAsset(reason: "Playback failed") : .networkUnavailable
        errorMessage = failure.errorDescription
    }

    private func didEnd() async {
        clock = nil
        isPlaying = false
        flushProgress()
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
                let due = self.queue.onlineTitle == nil ? self.tracker.isDue()
                    : ProcessInfo.processInfo.systemUptime - self.lastStreamSave >= 5
                if due { self.flushProgress() }
            }
    }
}
