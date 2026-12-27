import Foundation
import Observation

@MainActor
@Observable
final class AnimeDetailViewModel {
    struct Selection: Hashable, Sendable {
        let groupID: String
        let reference: SourceAnimeReference
    }

    struct StandaloneTarget: Hashable, Sendable {
        let reference: SourceAnimeReference
        let canonicalID: String
        let title: String
    }

    struct EpisodeChunk: Identifiable, Equatable {
        let id: Int
        let label: String
        let episodes: [SourceEpisodeReference]
    }

    static let episodeChunkSize = 50

    let search: SearchViewModel
    let watchlist: WatchlistStore
    private let sources: SourceRegistry
    private let resolver: any MediaResolving
    private let downloads: any DownloadCoordinating
    private let library: any LibraryServicing
    private let playback: PlaybackSession
    private var router: SceneRouter { search.router }

    private var standalone: StandaloneTarget?
    private var loaded: Selection?
    private var descriptor: SourceDescriptor?
    private var response: SourceAnimeDetail?
    private var jobs: [[String]: DownloadState] = [:]
    private var local: [[String]: LibraryEpisodeDTO] = [:]
    private var pending: Set<[String]> = []
    private var webEpisodes: Set<[String]> = []
    private var unavailableOffline: Set<[String]> = []
    private var observationID: UUID?
    private var receivedInventory = false
    private(set) var loadError: String?
    private(set) var libraryError: String?
    private(set) var playingID: [String]?
    private(set) var submitting = false
    var episodeSortAscending = true {
        didSet {
            if episodeSortAscending != oldValue {
                selectChunkContainingLastWatched()
            }
        }
    }
    var selectedChunkIndex = 0
    var message: String?
    var webURL: URL?
    @ObservationIgnored private var playTask: Task<Void, Never>?

    init(search: SearchViewModel, sources: SourceRegistry, resolver: any MediaResolving,
         downloads: any DownloadCoordinating, library: any LibraryServicing,
         playback: PlaybackSession, watchlist: WatchlistStore? = nil) {
        self.search = search
        self.sources = sources
        self.resolver = resolver
        self.downloads = downloads
        self.library = library
        self.playback = playback
        self.watchlist = watchlist ?? WatchlistStore()
    }

    var selection: Selection? {
        guard let group = search.selectedGroup, let match = search.selectedMatch else { return nil }
        return Selection(groupID: group.id, reference: match.reference)
    }

    var activeTarget: Selection? {
        if let standalone {
            return Selection(groupID: standalone.canonicalID, reference: standalone.reference)
        }
        return selection
    }

    var detail: SourceAnimeDetail? { loaded == activeTarget ? response : nil }
    var route: AnimeRoute? { detail?.routes.first { $0.id == router.selectedRouteID } }
    var selectedIDs: Set<String> { router.selectedDownloadEpisodeIDs }
    var eligible: [SourceEpisodeReference] { route?.episodes.filter { canDownload($0) } ?? [] }
    var selected: [SourceEpisodeReference] { eligible.filter { selectedIDs.contains($0.episodeID) } }

    var orderedEpisodes: [SourceEpisodeReference] {
        guard let episodes = route?.episodes else { return [] }
        return episodeSortAscending ? episodes : Array(episodes.reversed())
    }

    var episodeChunks: [EpisodeChunk] {
        let episodes = orderedEpisodes
        let total = episodes.count
        guard total > Self.episodeChunkSize else {
            return total == 0 ? [] : [EpisodeChunk(id: 0, label: "1-\(total)", episodes: episodes)]
        }
        var chunks: [EpisodeChunk] = []
        var start = 0
        var chunkID = 0
        while start < total {
            let end = min(start + Self.episodeChunkSize, total)
            let label = episodeSortAscending
                ? "\(start + 1)-\(end)"
                : "\(total - start)-\(total - end + 1)"
            chunks.append(EpisodeChunk(id: chunkID, label: label, episodes: Array(episodes[start..<end])))
            start = end
            chunkID += 1
        }
        return chunks
    }

    var visibleEpisodes: [SourceEpisodeReference] {
        let chunks = episodeChunks
        guard chunks.count > 1 else { return orderedEpisodes }
        let safeIndex = min(max(0, selectedChunkIndex), chunks.count - 1)
        return chunks[safeIndex].episodes
    }

    var lastWatchedEpisode: SourceEpisodeReference? {
        guard let route else { return nil }
        var latestEpisode: SourceEpisodeReference?
        var latestDate = Date.distantPast
        for episode in route.episodes {
            if let progress = episodeProgress(for: episode), progress.watchedAt > latestDate {
                latestDate = progress.watchedAt
                latestEpisode = episode
            }
        }
        if let latestEpisode { return latestEpisode }
        if let ref = detail?.reference ?? activeTarget?.reference,
           let stream = playback.history.streams.first(where: { $0.id == ref.id && $0.routeID == route.id }) {
            return route.episodes.first { $0.episodeID == stream.episodeID }
        }
        return nil
    }

    var primaryPlayAction: (episode: SourceEpisodeReference, title: String)? {
        guard let episodes = route?.episodes, !episodes.isEmpty else { return nil }
        if let last = lastWatchedEpisode {
            if episodeProgress(for: last)?.isCompleted == true,
               let index = episodes.firstIndex(where: { $0.id == last.id }) {
                let nextIndex = episodes.index(after: index)
                if nextIndex < episodes.endIndex {
                    let next = episodes[nextIndex]
                    return (next, "下一集 · \(next.title)")
                }
                return (last, "重看 · \(last.title)")
            }
            return (last, "继续观看 · \(last.title)")
        }
        let first = episodes[0]
        return (first, "立即播放 · \(first.title)")
    }

    var isInWatchlist: Bool {
        guard let ref = detail?.reference ?? activeTarget?.reference else { return false }
        return watchlist.contains(sourceID: ref.sourceID, sourceAnimeID: ref.sourceAnimeID)
    }

    func toggleWatchlist() {
        guard let target = activeTarget else { return }
        let ref = detail?.reference ?? target.reference
        let match = standalone == nil ? search.selectedMatch : nil
        let group = standalone == nil ? search.selectedGroup : nil
        let title = detail?.title ?? match?.title ?? group?.primaryTitle ?? standalone?.title ?? ""
        guard !title.isEmpty else { return }
        let item = WatchlistItem(
            canonicalID: target.groupID,
            sourceID: ref.sourceID,
            sourceAnimeID: ref.sourceAnimeID,
            detailURL: ref.detailURL,
            title: title,
            coverURL: detail?.coverURL ?? match?.coverURL ?? group?.coverURL,
            year: detail?.year ?? match?.year ?? group?.year,
            seasonNumber: detail?.seasonNumber ?? match?.seasonNumber ?? group?.seasonNumber,
            remarks: match?.remarks,
            status: .watching
        )
        watchlist.toggle(item)
    }

    func episodeProgress(for episode: SourceEpisodeReference) -> EpisodeWatchProgress? {
        if let progress = local[episode.id]?.progress {
            return EpisodeWatchProgress(
                position: progress.positionSeconds,
                duration: progress.durationSeconds,
                watchedAt: progress.lastPlayedAt
            )
        }
        return playback.history.progress(for: episode)
    }

    func selectSource(_ item: SourceSearchItem) {
        guard let group = search.selectedGroup, item.id != search.selectedMatch?.id else { return }
        standalone = nil
        search.select(group, match: item)
    }

    func selectRoute(_ newRoute: AnimeRoute) {
        guard newRoute.id != router.selectedRouteID else { return }
        cancelPlaybackRequest()
        router.selectedRouteID = newRoute.id
        router.selectedEpisodeID = nil
        router.selectedDownloadEpisodeIDs.removeAll()
        selectChunkContainingLastWatched()
    }

    func selectChunkContainingLastWatched() {
        let episodes = orderedEpisodes
        guard episodes.count > Self.episodeChunkSize else {
            selectedChunkIndex = 0
            return
        }
        if let last = lastWatchedEpisode, let idx = episodes.firstIndex(where: { $0.id == last.id }) {
            selectedChunkIndex = idx / Self.episodeChunkSize
        } else {
            selectedChunkIndex = 0
        }
    }

    // One SwiftUI task per visible selection. Reattachment after a fold reuses the detail,
    // but subscribes to the queue again to get the latest snapshot and offline assets.
    func observe(_ target: Selection) async {
        standalone = nil
        await observeActive(target)
    }

    func observeStandalone(_ target: StandaloneTarget) async {
        standalone = target
        let selection = Selection(groupID: target.canonicalID, reference: target.reference)
        await observeActive(selection)
    }

    private func observeActive(_ target: Selection) async {
        guard target == activeTarget, !Task.isCancelled else { return }
        let id = UUID()
        observationID = id
        if target != loaded || response == nil {
            cancelPlaybackRequest()
            loaded = target
            response = nil
            descriptor = nil
            loadError = nil
            libraryError = nil
            jobs = [:]
            receivedInventory = false
            local = [:]
            webEpisodes = []
            unavailableOffline = []
            selectedChunkIndex = 0
            do {
                let ref = target.reference
                guard let provider = await sources.provider(for: ref.sourceID), provider.descriptor.isEnabled else {
                    throw AppError.sourceUnavailable(sourceID: ref.sourceID, reason: "")
                }
                try Task.checkCancellation()
                let value = try await provider.detail(reference: ref)
                guard isCurrent(id, target) else { return }
                guard value.reference.id == ref.id else {
                    throw AppError.invalidSourceResponse(sourceID: ref.sourceID, detail: "")
                }
                descriptor = provider.descriptor
                response = value
                watchlist.refreshPoster(for: value.reference, url: value.coverURL)
            } catch {
                guard isCurrent(id, target) else { return }
                loadError = (error as? AppError)?.errorDescription ?? "详情加载失败，请重试或切换来源。"
                return
            }
        }
        if route == nil, let first = detail?.routes.first {
            let preferred = detail?.routes.first { !$0.isWebShareOnly && !$0.episodes.isEmpty } ?? first
            selectRoute(preferred)
        } else {
            selectChunkContainingLastWatched()
        }
        var completed: Set<UUID>?
        for await snapshot in await downloads.snapshots() {
            guard isCurrent(id, target) else { return }
            var states: [[String]: DownloadState] = [:]
            var finished = Set<UUID>()
            for job in snapshot where job.canonicalAnimeID == target.groupID && job.sourceID == target.reference.sourceID {
                switch job.state {
                case .failed, .cancelled, .missing: continue
                case .completed: finished.insert(job.id)
                default: break
                }
                // Snapshots omit sourceAnimeID. Scope the remaining fields to the active match.
                states[target.reference.id + [job.routeID, job.episodeID]] = job.state
            }
            if states != jobs { jobs = states }
            if finished != completed {
                completed = finished
                await refreshLibrary(target, id: id)
                guard isCurrent(id, target) else { return }
                receivedInventory = true
            }
            pruneSelection()
        }
    }

    private func isCurrent(_ id: UUID, _ target: Selection) -> Bool {
        !Task.isCancelled && observationID == id && activeTarget == target
    }

    private func refreshLibrary(_ target: Selection, id: UUID) async {
        do {
            let works = try await library.works()
            var records: [[String]: LibraryEpisodeDTO] = [:]
            if let work = works.first(where: { $0.canonicalID == target.groupID }) {
                for episode in try await library.episodes(workID: work.id) {
                    guard let asset = episode.asset, asset.isPlayableOffline, !asset.isMissing,
                          asset.canonicalAnimeID == target.groupID, asset.sourceID == target.reference.sourceID,
                          asset.sourceAnimeID == target.reference.sourceAnimeID else { continue }
                    records[target.reference.id + [asset.routeID, asset.episodeID]] = episode
                }
            }
            guard isCurrent(id, target) else { return }
            local = records
            libraryError = nil
        } catch {
            guard isCurrent(id, target) else { return }
            libraryError = "无法读取本地番库，下载状态可能不完整。"
        }
    }

    private func belongsToRoute(_ episode: SourceEpisodeReference) -> Bool {
        guard let ref = detail?.reference else { return false }
        return ref.sourceID == episode.sourceID && ref.sourceAnimeID == episode.sourceAnimeID
            && route?.id == episode.routeID
    }

    func isWebOnly(_ episode: SourceEpisodeReference) -> Bool {
        route?.isWebShareOnly == true || webEpisodes.contains(episode.id)
            || MacCMSRouteClassifier.classify(episode.rawURL) == .webOnly
    }

    func hasLocalCopy(_ episode: SourceEpisodeReference) -> Bool { local[episode.id] != nil }

    func canPreview(_ episode: SourceEpisodeReference) -> Bool {
        belongsToRoute(episode) && descriptor?.capabilities.contains(.onlinePlay) == true
    }

    func canDownload(_ episode: SourceEpisodeReference) -> Bool {
        guard receivedInventory, belongsToRoute(episode), !isWebOnly(episode), !unavailableOffline.contains(episode.id),
              !hasLocalCopy(episode), jobs[episode.id] == nil, !pending.contains(episode.id),
              let capabilities = descriptor?.capabilities else { return false }
        if !episode.isDirectMedia {
            return capabilities.contains(.webResolve) && !capabilities.intersection([.offlineHLS, .offlineMP4]).isEmpty
        }
        switch MacCMSRouteClassifier.classify(episode.rawURL) {
        case .hls: return capabilities.contains(.offlineHLS)
        case .mp4: return capabilities.contains(.offlineMP4)
        case .webOnly: return false
        case .unsupported: return !capabilities.intersection([.offlineHLS, .offlineMP4]).isEmpty
        }
    }

    func status(_ episode: SourceEpisodeReference) -> String {
        if isWebOnly(episode) { return "仅网页观看" }
        if !receivedInventory { return "核对下载状态…" }
        if hasLocalCopy(episode) { return "已下载" }
        if let state = jobs[episode.id] {
            switch state {
            case .completed: return "已下载 · 待核对"
            case .paused: return "已暂停"
            case .waitingForLogin: return "需登录"
            case .waitingForVerification: return "需验证"
            case .removing: return "移除中"
            case .queued: return "排队中"
            case .verifying: return "校验中"
            default: return "下载中"
            }
        }
        if pending.contains(episode.id) { return "提交中" }
        if canDownload(episode) { return episode.isDirectMedia ? "可离线" : "离线需解析" }
        return canPreview(episode) ? "仅在线" : "不可用"
    }

    private func pruneSelection() {
        guard receivedInventory, !selectedIDs.isEmpty, let route else { return }
        // A snapshot for the first accepted job can arrive before the rest of a batch.
        // Keep pending selections until their own enqueue succeeds, so failures remain retryable.
        let valid = Set(route.episodes.compactMap { episode in
            pending.contains(episode.id) || canDownload(episode) ? episode.episodeID : nil
        })
        if !selectedIDs.isSubset(of: valid) { router.selectedDownloadEpisodeIDs.formIntersection(valid) }
    }

    func toggle(_ episode: SourceEpisodeReference) {
        guard !submitting, canDownload(episode) else { return }
        router.toggleDownloadEpisode(episode.episodeID)
    }

    func selectAll(_ all: Bool) {
        guard !submitting else { return }
        router.selectedDownloadEpisodeIDs = all ? Set(eligible.map(\.episodeID)) : []
    }

    func download(_ single: SourceEpisodeReference? = nil) {
        guard !submitting, let route, !route.isWebShareOnly,
              let descriptor, let target = activeTarget else { return }
        let animeTitle = detail?.title ?? (standalone == nil ? search.selectedGroup?.primaryTitle : standalone?.title) ?? ""
        guard !animeTitle.isEmpty else { return }
        let coverURL = detail?.coverURL ?? (standalone == nil ? search.selectedGroup?.coverURL : nil)
        let episodes = single.map { [$0] } ?? selected
        let requests = episodes.filter { canDownload($0) }.map { episode in
            DownloadRequest(jobID: UUID(), canonicalAnimeID: target.groupID, animeTitle: animeTitle,
                            coverURL: coverURL, sourceID: descriptor.id,
                            sourceName: descriptor.displayName, routeID: route.id, routeName: route.name,
                            episodeRef: episode, createdAt: Date())
        }
        guard !requests.isEmpty else { return }
        submitting = true
        pending.formUnion(requests.map(\.episodeRef.id))
        // Once confirmed, finish submitting this immutable batch even if the panes move.
        Task {
            var failed = 0
            for request in requests {
                do {
                    try await downloads.enqueue(request)
                    if activeTarget == target && self.route?.id == route.id {
                        router.selectedDownloadEpisodeIDs.remove(request.episodeRef.episodeID)
                    }
                } catch {
                    failed += 1
                }
                pending.remove(request.episodeRef.id)
            }
            submitting = false
            if failed > 0 { message = "有 \(failed) 集未能加入下载队列，请检查下载任务后重试。" }
        }
    }

    func cancelPlaybackRequest() {
        playTask?.cancel()
        playingID = nil
        webURL = nil
    }

    func play(_ episode: SourceEpisodeReference, offline: Bool) {
        guard belongsToRoute(episode), let target = activeTarget else { return }
        cancelPlaybackRequest()
        playingID = episode.id
        playTask = Task {
            defer { if !Task.isCancelled { playingID = nil } }
            do {
                try Task.checkCancellation()
                if offline {
                    guard let record = local[episode.id], let asset = record.asset else { return }
                    let resumeAt = record.progress?.isCompleted == true ? nil : record.progress?.positionSeconds
                    try await playback.play(asset: asset, resumeAt: resumeAt)
                } else {
                    guard canPreview(episode) else { return }
                    let ticket = try await resolver.resolve(episode: episode, intent: .preview)
                    guard !Task.isCancelled, activeTarget == target, belongsToRoute(episode),
                          ticket.episodeRef.id == episode.id else { return }
                    if ticket.kind == .webOnly {
                        webEpisodes.insert(episode.id)
                        pruneSelection()
                        webURL = ticket.url
                        return
                    }
                    guard !isWebOnly(episode), ticket.kind == .hls || ticket.kind == .mp4 else {
                        throw AppError.unsupportedMedia(reason: "")
                    }
                    if ticket.offlineCapability == .unsupported || ticket.offlineCapability == .webOnly {
                        unavailableOffline.insert(episode.id)
                        pruneSelection()
                    }
                    guard let detail, let route else { return }
                    try await playback.play(ticket: ticket, detail: detail, route: route)
                }
                guard !Task.isCancelled, activeTarget == target, belongsToRoute(episode) else { return }
                router.openPlayer(episodeID: episode.episodeID, sourceID: episode.sourceID, routeID: episode.routeID)
            } catch {
                guard !Task.isCancelled, activeTarget == target else { return }
                message = (error as? AppError)?.errorDescription ?? "播放失败，请重试。"
            }
        }
    }
}
