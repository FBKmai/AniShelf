import Foundation
import Observation

// The base contract exposes snapshots only. The production coordinator also publishes
// transfer events; don't subscribe to the engines (their events haven't been verified).
protocol DownloadEventProviding: DownloadCoordinating {
    func events() async -> AsyncStream<TransferEvent>
}

extension DownloadCoordinator: DownloadEventProviding {}

enum DownloadSection: String, CaseIterable {
    case active = "进行中"
    case waiting = "等待与暂停"
    case completed = "已完成"
    case attention = "异常与需验证"

    init(_ state: DownloadState) {
        switch state {
        case .resolving, .downloading, .verifying, .removing: self = .active
        case .queued, .paused: self = .waiting
        case .completed: self = .completed
        case .waitingForLogin, .waitingForVerification, .failed, .missing, .cancelled: self = .attention
        }
    }
}

enum DownloadAction {
    case pause, resume, retry, cancel, remove

    func allows(_ state: DownloadState) -> Bool {
        switch self {
        case .pause: DownloadStateMachine.canTransition(from: state, to: .paused)
        case .resume: state == .paused || state == .waitingForLogin || state == .waitingForVerification
        case .retry: state == .failed || state == .missing
        case .cancel: DownloadStateMachine.canTransition(from: state, to: .cancelled)
        case .remove: state == .completed || state == .cancelled || state == .removing
        }
    }
}

/// Stable row identity keeps progress changes local to the row and its inspector.
@MainActor @Observable
final class DownloadRowModel: Identifiable {
    nonisolated let id: UUID
    private(set) var job: DownloadJobSnapshot
    private(set) var bytesPerSecond: Int64?
    @ObservationIgnored private var sample: (bytes: Int64, time: ContinuousClock.Instant)?

    init(_ snapshot: DownloadJobSnapshot) {
        id = snapshot.id
        job = snapshot
    }

    func update(_ snapshot: DownloadJobSnapshot) {
        guard snapshot != job else { return }
        if snapshot.state != .downloading || snapshot.downloadedBytes < job.downloadedBytes {
            resetSpeed()
        }
        job = snapshot
    }

    func resetSpeed() {
        sample = nil
        bytesPerSecond = nil
    }

    func measure(_ bytes: Int64, now: ContinuousClock.Instant = ContinuousClock().now) {
        guard job.state == .downloading, bytes >= 0 else { return }
        guard let start = sample, bytes >= start.bytes else {
            sample = (bytes, now)
            bytesPerSecond = nil
            return
        }
        let elapsed = start.time.duration(to: now)
        guard elapsed >= .milliseconds(500) else { return }
        let parts = elapsed.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        bytesPerSecond = Int64(exactly: (Double(bytes - start.bytes) / seconds).rounded())
        sample = (bytes, now)
    }
}

@MainActor
struct DownloadWorkSummary: Identifiable {
    nonisolated let id: String
    let animeTitle: String
    let rows: [DownloadRowModel]
    let completedCount: Int
    let totalCount: Int
    let aggregateProgress: Double
}

@MainActor @Observable
final class DownloadsViewModel {
    enum GroupingMode: String, CaseIterable, Sendable, Identifiable {
        case byStatus = "按状态"
        case byWork = "按作品"

        var id: String { rawValue }
    }

    private let coordinator: any DownloadCoordinating
    private let library: any LibraryServicing
    private let playback: any PlaybackControlling
    private let sources: SourceRegistry

    @ObservationIgnored private var rows: [UUID: DownloadRowModel] = [:]
    private(set) var sections: [DownloadSection: [DownloadRowModel]] = [:]
    private(set) var selected: DownloadRowModel?
    private(set) var loaded = false
    private(set) var restoreFailed = false
    private(set) var pending: Set<UUID> = []
    private(set) var storage: StorageSummaryDTO?
    private(set) var storageRevision = 0
    private(set) var storageFailed = false
    private(set) var pausableIDs: [UUID] = []
    var groupingMode: GroupingMode = .byStatus
    @ObservationIgnored private var storageRequest: UUID?
    var notice: String?

    private var allOrderedRows: [DownloadRowModel] {
        DownloadSection.allCases.flatMap { sections[$0] ?? [] }
    }

    var resumableIDs: [UUID] {
        allOrderedRows
            .filter { DownloadAction.resume.allows($0.job.state) }
            .map(\.id)
    }

    var retryableIDs: [UUID] {
        allOrderedRows
            .filter { DownloadAction.retry.allows($0.job.state) }
            .map(\.id)
    }

    var workSummaries: [DownloadWorkSummary] {
        let grouped = Dictionary(grouping: allOrderedRows) { $0.job.canonicalAnimeID }
        let items: [(summary: DownloadWorkSummary, latestCreatedAt: Date)] = grouped.map { canonicalID, groupRows in
            let sortedRows = groupRows.sorted { lhs, rhs in
                let leftNumber = lhs.job.episodeNumber
                let rightNumber = rhs.job.episodeNumber
                if let leftNumber, let rightNumber, leftNumber.isFinite, rightNumber.isFinite, leftNumber != rightNumber {
                    return leftNumber < rightNumber
                }
                if lhs.job.createdAt != rhs.job.createdAt {
                    return lhs.job.createdAt < rhs.job.createdAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            let title = sortedRows.first(where: { !$0.job.animeTitle.isEmpty })?.job.animeTitle ?? canonicalID
            let total = sortedRows.count
            let completed = sortedRows.filter { $0.job.state == .completed }.count
            let progressSum = sortedRows.reduce(0.0) { partial, row in
                if row.job.state == .completed { return partial + 1.0 }
                let raw = row.job.progress
                return partial + (raw.isFinite ? min(1, max(0, raw)) : 0)
            }
            let aggregate = total > 0 ? min(1, max(0, progressSum / Double(total))) : 0
            let latestCreated = sortedRows.map(\.job.createdAt).max() ?? .distantPast
            return (
                DownloadWorkSummary(
                    id: canonicalID,
                    animeTitle: title,
                    rows: sortedRows,
                    completedCount: completed,
                    totalCount: total,
                    aggregateProgress: aggregate
                ),
                latestCreated
            )
        }
        return items.sorted { lhs, rhs in
            let lhsIncomplete = lhs.summary.completedCount < lhs.summary.totalCount
            let rhsIncomplete = rhs.summary.completedCount < rhs.summary.totalCount
            if lhsIncomplete != rhsIncomplete { return lhsIncomplete }
            if lhs.latestCreatedAt != rhs.latestCreatedAt { return lhs.latestCreatedAt > rhs.latestCreatedAt }
            let titleOrder = lhs.summary.animeTitle.localizedStandardCompare(rhs.summary.animeTitle)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return lhs.summary.id < rhs.summary.id
        }
        .map(\.summary)
    }

    init(coordinator: any DownloadCoordinating, library: any LibraryServicing,
         playback: any PlaybackControlling, sources: SourceRegistry) {
        self.coordinator = coordinator
        self.library = library
        self.playback = playback
        self.sources = sources
    }

    func select(_ row: DownloadRowModel) {
        selected = rows[row.id]
    }

    private func restoreQueue() async {
        do {
            try await coordinator.restore()
            guard !Task.isCancelled else { return }
            restoreFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            restoreFailed = true
        }
    }

    func refresh() async {
        await restoreQueue()
        await refreshStorage()
    }

    /// Called by the master only. SwiftUI cancels both streams when the tab disappears.
    func observe() async {
        await restoreQueue()
        guard !Task.isCancelled else { return }
        let provider = coordinator as? any DownloadEventProviding
        let snapshots = await coordinator.snapshots()
        let events = await provider?.events()
        for row in rows.values { row.resetSpeed() }
        async let rates: Void = observeRates(events)
        for await queue in snapshots {
            guard !Task.isCancelled else { break }
            if !queue.isEmpty { restoreFailed = false }
            apply(queue, measureFromSnapshots: events == nil)
        }
        _ = await rates
    }

    private func observeRates(_ events: AsyncStream<TransferEvent>?) async {
        guard let events else { return }
        for await event in events {
            guard !Task.isCancelled else { break }
            // Both streams carry progress. Only snapshots may change state, progress or
            // membership: a late event must never undo a retry, pause or removal.
            if case let .progress(id, _, bytes, _) = event { rows[id]?.measure(bytes) }
        }
    }

    private func apply(_ queue: [DownloadJobSnapshot], measureFromSnapshots: Bool) {
        var regroup = rows.count != queue.count
        var storageChanged = false
        for job in queue {
            let old = rows[job.id]
            let previous = old?.job.state
            if previous != job.state {
                regroup = true
                if loaded && (job.state == .completed || job.state == .missing || job.state == .cancelled) {
                    storageChanged = true
                }
            }
            let row = old ?? DownloadRowModel(job)
            if old == nil { rows[job.id] = row }
            let changed = row.job.downloadedBytes != job.downloadedBytes || previous != job.state
            row.update(job)
            if measureFromSnapshots && changed { row.measure(job.downloadedBytes) }
        }
        if regroup {
            let ordered = queue.compactMap { rows[$0.id] }
            rows = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, $0) })
            sections = Dictionary(grouping: ordered) { DownloadSection($0.job.state) }
            // Pause queued jobs first so they don't fill newly freed slots.
            let candidates = (sections[.waiting] ?? []) + (sections[.active] ?? [])
            pausableIDs = candidates.filter { DownloadAction.pause.allows($0.job.state) }.map(\.id)
            if selected.flatMap({ rows[$0.id] }) == nil {
                selected = DownloadSection.allCases.compactMap { sections[$0]?.first }.first
            }
        }
        if !loaded { loaded = true }
        if storageChanged { storageRevision += 1 }
    }

    func refreshStorage() async {
        let request = UUID()
        storageRequest = request
        do {
            let summary = try await library.storageSummary()
            guard !Task.isCancelled, storageRequest == request else { return }
            storage = summary
            storageFailed = false
        } catch {
            if !Task.isCancelled, storageRequest == request { storageFailed = true }
        }
    }

    func workTitles() async throws -> [UUID: String] {
        let works = try await library.works()
        return Dictionary(uniqueKeysWithValues: works.map { ($0.id, $0.title) })
    }

    func pauseAll() async {
        await perform(.pause, ids: pausableIDs)
    }

    func resumeAll() async {
        await perform(.resume, ids: resumableIDs)
    }

    func retryAllFailed() async {
        await perform(.retry, ids: retryableIDs)
    }

    func clearCompleted() async {
        await perform(.remove, ids: sections[.completed]?.map(\.id) ?? [])
    }

    func perform(_ action: DownloadAction, jobID: UUID) async {
        await perform(action, ids: [jobID])
    }

    private func perform(_ action: DownloadAction, ids: [UUID]) async {
        let targets = ids.filter { !pending.contains($0) }
        guard !targets.isEmpty else { return }
        pending.formUnion(targets)
        defer { pending.subtract(targets) }
        var failures = 0
        for id in targets {
            guard let job = rows[id]?.job, action.allows(job.state) else { continue }
            do {
                switch action {
                case .pause: try await coordinator.pause(jobID: id)
                case .resume: try await coordinator.resume(jobID: id)
                case .retry: try await coordinator.retry(jobID: id)
                case .cancel: try await coordinator.cancel(jobID: id)
                case .remove: try await coordinator.remove(jobID: id)
                }
            } catch {
                if targets.count == 1 {
                    switch error as? AppError {
                    case .persistenceFailed: notice = "无法保存下载状态，请检查可用空间并解锁设备后重试。"
                    case .downloadFailed(reason: "重复或不匹配的下载任务"):
                        notice = "这集已有下载任务或已完成，请查看现有记录。"
                    default: notice = "任务状态已变化，请查看当前进度后重试。"
                    }
                    return
                }
                failures += 1
            }
        }
        if failures > 0 { notice = "有 \(failures) 个任务操作失败，请检查当前状态后重试。" }
    }

    func openVerification(for job: DownloadJobSnapshot, router: SceneRouter) async {
        guard job.sourceID != LziSource.defaultDescriptor.id else {
            notice = "量子无需登录。请检查 VPN 分流后继续下载。"
            return
        }
        guard pending.insert(job.id).inserted else { return }
        defer { pending.remove(job.id) }
        // No URL is carried in a job snapshot. Only use the registered source origin,
        // never parse error text as a link. WebChallengeView also checks the session scope.
        let enabled = await sources.enabledSources()
        guard let source = enabled.first(where: { $0.id == job.sourceID }),
              source.baseURL.scheme?.lowercased() == "https", source.baseURL.host != nil else {
            notice = "该来源没有可用的安全验证地址，请在设置中检查来源。"
            return
        }
        guard rows[job.id]?.job.state == .waitingForVerification,
              router.selectedTab == .downloads, router.activeChallenge == nil else { return }
        router.activeChallenge = ChallengeRequest(id: UUID(), sourceID: source.id,
            sourceName: source.displayName, challengeURL: source.baseURL,
            reason: "请完成站点验证，返回下载中心后点“继续”。")
    }

    func playOffline(_ job: DownloadJobSnapshot, router: SceneRouter) async {
        guard pending.insert(job.id).inserted else { return }
        defer { pending.remove(job.id) }
        do {
            let works = try await library.works()
            guard let work = works.first(where: { $0.canonicalID == job.canonicalAnimeID }) else {
                notice = "番库中找不到这部作品，请检查离线文件。"
                return
            }
            let episodes = try await library.episodes(workID: work.id)
            guard let episode = episodes.first(where: { $0.asset?.jobID == job.id }),
                  let asset = episode.asset, asset.isPlayableOffline, !asset.isMissing else {
                notice = "该集离线文件已丢失或不可播放，请在番库中检查。"
                return
            }
            guard rows[job.id]?.job.state == .completed, router.selectedTab == .downloads else { return }
            let progress = episode.progress
            let seconds = progress?.isCompleted == false ? progress?.positionSeconds : nil
            try await playback.play(asset: asset, resumeAt: seconds)
            router.openPlayer(episodeID: asset.episodeID, sourceID: asset.sourceID, routeID: asset.routeID)
        } catch {
            notice = (error as? AppError)?.errorDescription ?? "离线播放失败，请检查本地文件。"
        }
    }
}
