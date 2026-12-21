import Foundation
import Observation

@MainActor
@Observable
final class AnimeDetailViewModel {
    struct Selection: Hashable {
        let groupID: String
        let reference: SourceAnimeReference
    }

    let search: SearchViewModel
    private let sources: SourceRegistry
    private let resolver: any MediaResolving
    private let downloads: any DownloadCoordinating
    private let library: any LibraryServicing
    private let playback: PlaybackSession
    private var router: SceneRouter { search.router }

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
    var message: String?
    var webURL: URL?
    @ObservationIgnored private var playTask: Task<Void, Never>?

    init(search: SearchViewModel, sources: SourceRegistry, resolver: any MediaResolving,
         downloads: any DownloadCoordinating, library: any LibraryServicing,
         playback: PlaybackSession) {
        self.search = search
        self.sources = sources
        self.resolver = resolver
        self.downloads = downloads
        self.library = library
        self.playback = playback
    }

    var selection: Selection? {
        guard let group = search.selectedGroup, let match = search.selectedMatch else { return nil }
        return Selection(groupID: group.id, reference: match.reference)
    }

    var detail: SourceAnimeDetail? { loaded == selection ? response : nil }
    var route: AnimeRoute? { detail?.routes.first { $0.id == router.selectedRouteID } }
    var selectedIDs: Set<String> { router.selectedDownloadEpisodeIDs }
    var eligible: [SourceEpisodeReference] { route?.episodes.filter { canDownload($0) } ?? [] }
    var selected: [SourceEpisodeReference] { eligible.filter { selectedIDs.contains($0.episodeID) } }

    func selectSource(_ item: SourceSearchItem) {
        guard let group = search.selectedGroup, item.id != search.selectedMatch?.id else { return }
        search.select(group, match: item)
    }

    func selectRoute(_ newRoute: AnimeRoute) {
        guard newRoute.id != router.selectedRouteID else { return }
        cancelPlaybackRequest()
        router.selectedRouteID = newRoute.id
        router.selectedEpisodeID = nil
        router.selectedDownloadEpisodeIDs.removeAll()
    }

    // One SwiftUI task per visible selection. Reattachment after a fold reuses the detail,
    // but subscribes to the queue again to get the latest snapshot and offline assets.
    func observe(_ target: Selection) async {
        guard target == selection, !Task.isCancelled else { return }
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
            } catch {
                guard isCurrent(id, target) else { return }
                loadError = (error as? AppError)?.errorDescription ?? "详情加载失败，请重试或切换来源。"
                return
            }
        }
        if route == nil, let first = detail?.routes.first {
            selectRoute(detail?.routes.first { !$0.isWebShareOnly && !$0.episodes.isEmpty } ?? first)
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
        !Task.isCancelled && observationID == id && selection == target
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
        guard !submitting, let group = search.selectedGroup, let route, !route.isWebShareOnly,
              let descriptor, let target = selection else { return }
        let episodes = single.map { [$0] } ?? selected
        let requests = episodes.filter { canDownload($0) }.map { episode in
            DownloadRequest(jobID: UUID(), canonicalAnimeID: group.canonicalID, animeTitle: group.primaryTitle,
                            coverURL: detail?.coverURL ?? group.coverURL, sourceID: descriptor.id,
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
                    if selection == target && self.route?.id == route.id {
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
        guard belongsToRoute(episode), let target = selection else { return }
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
                    guard !Task.isCancelled, selection == target, belongsToRoute(episode),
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
                guard !Task.isCancelled, selection == target, belongsToRoute(episode) else { return }
                router.openPlayer(episodeID: episode.episodeID, sourceID: episode.sourceID, routeID: episode.routeID)
            } catch {
                guard !Task.isCancelled, selection == target else { return }
                message = (error as? AppError)?.errorDescription ?? "播放失败，请重试。"
            }
        }
    }
}
