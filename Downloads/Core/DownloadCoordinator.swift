import Foundation

actor DownloadCoordinator: DownloadCoordinating {
    private let repository: any LibraryRepositoryProtocol
    private let engines: [OfflineAssetType: any TransferEngine]
    private var scheduler: DownloadScheduler
    private let initialPreferences = DownloadConfiguration.saved
    private let inactivityTimeout: Duration
    private let failureStore: DownloadFailureRecord.Store?
    private let resolver: any MediaResolving
    private let sessions: (any SessionProviding)?
    private let scopeForSource: @Sendable (String) -> SessionScope?
    private let registry: SourceRegistry?
    private let network: @Sendable () async -> AsyncStream<NetworkMonitor.Status>
    private let availableBytes: @Sendable () throws -> Int64
    private let sleep: @Sendable (Duration) async throws -> Void

    private var queue: [DownloadJob] = []
    private var awaitingDelivery: [UUID: OfflineAssetType] = [:]
    private var backgroundWakes = 0
    private var ready = false
    private var networkStatus: NetworkMonitor.Status?
    private var connected: Bool {
        networkStatus?.allowsDownloads(wifiOnly: scheduler.configuration.wifiOnly) == true
    }
    private var watchdogs: [UUID: Task<Void, Never>] = [:]
    private var observers: [Task<Void, Never>] = []
    private var workers: [UUID: Task<Void, Never>] = [:]
    private var delays: [UUID: Task<Void, Never>] = [:]
    private var snapshotsByID: [UUID: AsyncStream<[DownloadJobSnapshot]>.Continuation] = [:]
    private var eventsByID: [UUID: AsyncStream<TransferEvent>.Continuation] = [:]
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(resolver: any MediaResolving, repository: any LibraryRepositoryProtocol,
         engines: [any TransferEngine], configuration: DownloadConfiguration = .init(),
         sessions: (any SessionProviding)? = nil,
         scopeForSource: @escaping @Sendable (String) -> SessionScope? = { _ in nil },
         registry: SourceRegistry? = nil, failureStore: DownloadFailureRecord.Store? = nil,
         network: @escaping @Sendable () async -> AsyncStream<NetworkMonitor.Status> = {
             [monitor = NetworkMonitor()] in await monitor.updates()
         },
         availableBytes: @escaping @Sendable () throws -> Int64 = DownloadConfiguration.availableBytes,
         inactivityTimeout: Duration = .seconds(180),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.resolver = resolver
        self.repository = repository
        self.engines = Dictionary(engines.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
        scheduler = DownloadScheduler(configuration: configuration)
        self.sessions = sessions
        self.scopeForSource = scopeForSource
        self.registry = registry
        self.failureStore = failureStore
        self.network = network
        self.availableBytes = availableBytes
        self.inactivityTimeout = inactivityTimeout
        self.sleep = sleep
    }

    deinit {
        for observer in observers { observer.cancel() }
        for worker in workers.values { worker.cancel() }
        for watchdog in watchdogs.values { watchdog.cancel() }
        for delay in delays.values { delay.cancel() }
        for listener in snapshotsByID.values { listener.finish() }
        for listener in eventsByID.values { listener.finish() }
    }

    // Serialize durable mutations across actor reentrancy. Network resolution, login and
    // retry sleeps run outside this section, so another source can make progress.
    private func acquire() async {
        if busy { await withCheckedContinuation { waiters.append($0) } }
        else { busy = true }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
            schedule()
        } else {
            waiters.removeFirst().resume()
        }
    }

    func snapshots() async -> AsyncStream<[DownloadJobSnapshot]> {
        // The detail screen also subscribes directly. A library deletion must
        // not leave a phantom .completed row disabling its download button.
        if ready && hasLibraryRows {
            await acquire()
            try? await refreshLibraryRows()
            release()
        }
        let key = UUID()
        let (stream, listener) = AsyncStream<[DownloadJobSnapshot]>.makeStream()
        snapshotsByID[key] = listener
        listener.onTermination = { [weak self] _ in Task { await self?.unsubscribe(key) } }
        listener.yield(displaySnapshots())
        return stream
    }

    func events() async -> AsyncStream<TransferEvent> {
        let key = UUID()
        let (stream, listener) = AsyncStream<TransferEvent>.makeStream()
        eventsByID[key] = listener
        listener.onTermination = { [weak self] _ in Task { await self?.unsubscribe(key) } }
        return stream
    }

    private func unsubscribe(_ key: UUID) {
        snapshotsByID[key] = nil
        eventsByID[key] = nil
    }

    // Waiting reasons are transient display data, not durable failure records.
    private func displaySnapshots() -> [DownloadJobSnapshot] {
        let blocked = Set(queue.filter { $0.snapshot.state == .waitingForVerification }.map(\.request.sourceID))
        return queue.map { job in
            var row = job.snapshot
            guard row.state == .queued else { return row }
            if blocked.contains(row.sourceID) {
                row.errorMessage = "同站任务需要验证。请先到“异常与需验证”完成验证并继续。"
            } else if !connected {
                switch networkStatus {
                case nil: row.errorMessage = "正在检查网络连接。"
                case .offline: row.errorMessage = "网络不可用，恢复连接后将自动开始。"
                default: row.errorMessage = DownloadConfiguration.waitingForWiFi
                }
            } else if awaitingDelivery[row.id] != nil {
                row.errorMessage = "正在核对后台任务，未收到结果将自动重新解析。"
            } else if row.retryCount > 0, let reason = row.errorMessage {
                row.errorMessage = "\(reason) 将自动重试（第 \(row.retryCount) 次）。"
            } else {
                row.errorMessage = "等待下载名额，空出后自动开始。"
            }
            return row
        }
    }

    private func publish(_ event: TransferEvent? = nil) {
        let snapshots = displaySnapshots()
        for listener in snapshotsByID.values { listener.yield(snapshots) }
        if let event { for listener in eventsByID.values { listener.yield(event) } }
    }

    private var hasLibraryRows: Bool {
        queue.contains { $0.snapshot.state == .completed || $0.snapshot.state == .missing }
    }

    // Library maintenance can mark an asset missing, restore it or remove its
    // job in the same process. Never reload active workers or stale progress.
    private func refreshLibraryRows() async throws {
        guard hasLibraryRows else { return }
        let saved = try await repository.jobs()
        let records = Dictionary(uniqueKeysWithValues: saved.map { ($0.id, $0) })
        var changed = false
        for i in queue.indices.reversed() {
            let row = queue[i].snapshot
            guard row.state == .completed || row.state == .missing else { continue }
            guard let record = records[row.id] else {
                queue.remove(at: i)
                changed = true
                continue
            }
            if record.state != row.state, record.state == .completed || record.state == .missing {
                queue[i].snapshot = record
                changed = true
            }
        }
        if changed { publish() }
    }

    func restore() async throws { try await reconcileOnLaunch() }

    func reconcileOnLaunch() async throws {
        await acquire()
        defer { release() }
        if ready { try await refreshLibraryRows() }
        else { try await startIfNeeded() }
    }

    private func startIfNeeded() async throws {
        guard !ready else { return }
        if observers.isEmpty {
            for (kind, engine) in engines {
                let stream = await engine.events()
                observers.append(Task { [weak self] in
                    for await event in stream { await self?.receive(event, from: kind) }
                })
            }
            observers.append(Task { [weak self, initialPreferences] in
                let changes = NotificationCenter.default.notifications(named: UserDefaults.didChangeNotification)
                    .map { _ in DownloadConfiguration.saved }
                var previous = initialPreferences
                if let current = DownloadConfiguration.saved, previous != current {
                    previous = current
                    await self?.updateConfiguration(current)
                }
                for await current in changes {
                    guard let current, current != previous else { continue }
                    previous = current
                    await self?.updateConfiguration(current)
                }
            })
            let statuses = await network()
            observers.append(Task { [weak self] in
                for await status in statuses { await self?.networkChanged(status) }
            })
        }
        let restored = try await DownloadReconciler(repository: repository, engines: engines, scheduler: scheduler).restore()
        queue = restored.jobs
        if let failureStore {
            for i in queue.indices where queue[i].snapshot.state == .failed {
                let snapshot = queue[i].snapshot
                queue[i].snapshot.errorMessage = failureStore.restore(snapshot) ?? snapshot.errorMessage
            }
        }
        awaitingDelivery = restored.awaitingDelivery
        for job in queue {
            watch(job.snapshot)
            let id = job.snapshot.id
            // allTasks can be empty just before delivery. Give the delegate a
            // bounded head start, but do not hold a source slot or the writer lock.
            if awaitingDelivery[id] != nil {
                delays[id] = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                    await self?.wake(id)
                }
            }
        }
        ready = true
        publish()
    }

    func handleBackgroundEvents(identifier: String) async {
        backgroundWakes += 1
        defer {
            backgroundWakes -= 1
            schedule()
        }
        do { try await restore() } catch { return }
        for engine in engines.values {
            guard let engine = engine as? any BackgroundTransferEngine else { continue }
            await withCheckedContinuation { (completion: CheckedContinuation<Void, Never>) in
                Task {
                    await engine.handleBackgroundSessionEvents(identifier: identifier) { completion.resume() }
                }
            }
        }
        await acquire()
        release()
    }

    private func networkChanged(_ status: NetworkMonitor.Status) {
        guard networkStatus != status else { return }
        let first = networkStatus == nil
        networkStatus = status
        // The first allowed path immediately schedules work. Avoid an extra
        // .queued snapshot between enqueue and .resolving for that transition.
        if !first || !connected { publish() }
        schedule()
    }

    func updateConfiguration(_ configuration: DownloadConfiguration) {
        guard scheduler.configuration != configuration else { return }
        scheduler.configuration = configuration
        publish()
        schedule()
    }

    private func index(_ id: UUID) throws -> Int {
        guard let i = queue.firstIndex(where: { $0.request.jobID == id }) else {
            throw AppError.downloadFailed(reason: "下载任务不存在")
        }
        return i
    }

    private func save(_ job: DownloadJob, event: TransferEvent? = nil) async throws {
        let i = try index(job.request.jobID)
        try await repository.save(job: job.snapshot, request: job.request, handle: job.handle)
        if queue[i].snapshot.state == .failed && job.snapshot.state != .failed {
            failureStore?.remove(job.request.jobID)
        }
        let old = queue[i].snapshot
        queue[i] = job
        if old.state != job.snapshot.state || old.progress < job.snapshot.progress ||
            old.downloadedBytes < job.snapshot.downloadedBytes {
            watch(job.snapshot)
        }
        publish(event ?? .stateChanged(jobID: job.request.jobID, state: job.snapshot.state,
                                       message: job.snapshot.errorMessage))
    }

    func enqueue(_ request: DownloadRequest) async throws { try await enqueue([request]) }

    func enqueue(_ requests: [DownloadRequest]) async throws {
        await acquire()
        defer { release() }
        try await startIfNeeded()
        let episodes = Set(requests.map(\.episodeRef.id))
        if queue.contains(where: { $0.snapshot.state == .completed && episodes.contains($0.request.episodeRef.id) }) {
            try await refreshLibraryRows()
        }
        try DownloadScheduler.validate(requests, against: queue)
        for request in requests {
            let job = DownloadJob(request: request)
            try await repository.save(job: job.snapshot, request: request, handle: nil)
            queue.append(job)
            publish(.stateChanged(jobID: request.jobID, state: .queued, message: nil))
        }
    }

    // A missing terminal callback must not reserve this source forever. Reset
    // only on a state change or actual progress (including time-only HLS).
    private func watch(_ snapshot: DownloadJobSnapshot) {
        let id = snapshot.id
        watchdogs.removeValue(forKey: id)?.cancel()
        guard [DownloadState.resolving, .downloading, .verifying].contains(snapshot.state) else { return }
        watchdogs[id] = Task { [weak self, inactivityTimeout] in
            // Device sleep is not evidence of a stalled background transfer.
            do { try await Task.sleep(for: inactivityTimeout, clock: .suspending) } catch { return }
            await self?.timedOut(id)
        }
    }

    private func timedOut(_ id: UUID) async {
        await acquire()
        defer { release() }
        guard !Task.isCancelled, let i = try? index(id) else { return }
        watchdogs[id] = nil
        stopWorker(id)
        let job = queue[i]
        await recover(job, from: AppError.sourceTimeout(sourceID: job.request.sourceID))
    }

    private func stopWorker(_ id: UUID) {
        awaitingDelivery[id] = nil
        workers.removeValue(forKey: id)?.cancel()
        delays.removeValue(forKey: id)?.cancel()
    }

    func pause(jobID: UUID) async throws {
        await acquire()
        defer { release() }
        try await startIfNeeded()
        let current = queue[try index(jobID)]
        var job = current
        let downloading = job.snapshot.state == .downloading
        try job.transition(to: .paused)
        if downloading, let handle = job.handle, let engine = engines[handle.engineKind] {
            try await engine.pause(handle)
            // Files cancel and recreate the task. HLS merely suspends it.
            if handle.engineKind == .directMP4 {
                job.handle = TransferHandle(id: handle.id, engineKind: handle.engineKind,
                                            systemTaskIdentifier: nil, createdAt: handle.createdAt)
            }
        }
        do {
            try await save(job)
        } catch {
            // Don't leave the UI in .downloading with a stopped engine.
            if downloading { await recover(current, from: error) }
            throw error
        }
        stopWorker(jobID)
    }

    func resume(jobID: UUID) async throws {
        await acquire()
        defer { release() }
        try await startIfNeeded()
        var job = queue[try index(jobID)]
        guard [DownloadState.paused, .waitingForVerification, .waitingForLogin].contains(job.snapshot.state) else {
            throw AppError.downloadFailed(reason: "任务不可恢复")
        }
        if job.snapshot.state != .paused {
            // Account settings or the source origin may have changed while waiting.
            job.scope = nil
            job.refreshPending = false
            job.refreshedSession = false
            job.generation = nil
        }
        try job.transition(to: .queued)
        try await save(job)
    }

    func retry(jobID: UUID) async throws {
        await acquire()
        defer { release() }
        try await startIfNeeded()
        let i = try index(jobID)
        var job = queue[i]
        guard [DownloadState.failed, .missing].contains(job.snapshot.state) else {
            throw AppError.downloadFailed(reason: "任务不可重试")
        }
        try DownloadScheduler.validate([job.request], against: queue.filter { $0.request.jobID != jobID })
        try job.transition(to: .queued)
        job.snapshot.retryCount = 0
        job.scope = nil
        job.renewedURL = false
        job.refreshedSession = false
        job.refreshPending = false
        job.generation = nil
        try await save(job)
    }

    func cancel(jobID: UUID) async throws {
        await acquire()
        defer { release() }
        try await startIfNeeded()
        try await cancelJob(jobID)
    }

    private func cancelJob(_ id: UUID) async throws {
        var job = queue[try index(id)]
        if job.snapshot.state == .cancelled { return }
        try job.transition(to: .cancelled)
        let handle = job.handle
        job.handle = nil
        // Record cancellation before calling the engine; a late completion cannot win.
        try await save(job)
        stopWorker(id)
        if let handle { try await engines[handle.engineKind]?.cancel(handle) }
    }

    func remove(jobID: UUID) async throws {
        await acquire()
        defer { release() }
        try await startIfNeeded()
        let i = try index(jobID)
        if ![DownloadState.completed, .cancelled, .missing, .removing].contains(queue[i].snapshot.state) {
            try await cancelJob(jobID)
        }
        var job = queue[i]
        if job.snapshot.state != .removing {
            try job.transition(to: .removing)
            try await save(job)
        }
        // This removes queue history, not the library's media files.
        try await repository.removeJob(jobID: jobID)
        queue.remove(at: i)
        publish()
    }

    private func schedule() {
        guard ready, connected, !busy, backgroundWakes == 0 else { return }
        let selected = scheduler.select(queue.map(\.snapshot), reserved: Set(workers.keys), delayed: Set(delays.keys))
        for id in selected {
            workers[id] = Task { [weak self] in await self?.run(id) }
        }
    }

    private func checkSpace() throws {
        let available = try availableBytes()
        let minimum = scheduler.configuration.minimumFreeDiskBytes
        guard available >= minimum else {
            throw AppError.insufficientStorage(requiredBytes: minimum, availableBytes: available)
        }
    }

    private func run(_ id: UUID) async {
        await acquire()
        guard !Task.isCancelled, let i = try? index(id) else { release(); return }
        var job = queue[i]
        guard connected, job.snapshot.state == .queued else {
            workers[id] = nil
            release()
            return
        }
        do {
            try checkSpace()
            try job.transition(to: .resolving)
            try await save(job)
        } catch {
            workers[id] = nil
            await recover(queue[i], from: error)
            release()
            return
        }
        release()

        // A cancelled worker never writes its local copy over a pause, resume or removal.
        let ticket: MediaTicket?
        do {
            if job.handle == nil { ticket = try await resolve(&job) }
            else { ticket = nil }
        } catch {
            await acquire()
            defer { release() }
            guard !Task.isCancelled else { return }
            workers[id] = nil
            await recover(job, from: error)
            return
        }
        await acquire()
        defer { release() }
        guard !Task.isCancelled else { return }
        workers[id] = nil
        do {
            guard connected else {
                try job.transition(to: .queued)
                try await save(job)
                return
            }
            try checkSpace()
            awaitingDelivery[id] = nil
            if let ticket {
                let kind: OfflineAssetType
                switch ticket.offlineCapability {
                case .nativeHLS: kind = .nativeHLS
                case .directFile: kind = .directMP4
                case .requiresVerification: throw AppError.verificationRequired(sourceID: job.request.sourceID, url: nil)
                case .unsupported, .webOnly: throw AppError.offlineNotSupported(reason: "不能离线下载")
                }
                guard let engine = engines[kind] else { throw AppError.offlineNotSupported(reason: "未安装下载引擎") }
                job.snapshot.assetType = kind
                // Starting from a fresh ticket never inherits a previous timeline.
                job.snapshot.progress = 0
                job.snapshot.downloadedBytes = 0
                job.snapshot.expectedBytes = nil
                job.handle = try await engine.start(request: job.request, ticket: ticket)
                DeviceLog.shared.record(.downloadStarted, job: id)
            } else if let handle = job.handle, let engine = engines[handle.engineKind] {
                do {
                    try await engine.resume(handle)
                    if let file = engine as? any CheckpointTransferEngine,
                       let current = await file.currentHandle(for: id) { job.handle = current }
                } catch AppError.downloadFailed {
                    // A suspended system task can disappear after restore. Drop
                    // only the stale handle; the next run must resolve a new ticket.
                    try await engine.cancel(handle)
                    job.handle = nil
                    try job.transition(to: .queued)
                    try await save(job)
                    return
                }
            } else {
                throw AppError.downloadFailed(reason: "找不到下载引擎")
            }
            try job.transition(to: .downloading)
            try await save(job)
        } catch {
            await recover(job, from: error)
        }
    }

    private func resolve(_ job: inout DownloadJob) async throws -> MediaTicket {
        let source = job.request.sourceID
        if job.scope == nil { job.scope = scopeForSource(source) }
        if let scope = job.scope {
            guard scope.sourceID == source else { throw AppError.permissionDenied(sourceID: source) }
            if let sessions {
                if job.refreshPending {
                    job.refreshPending = false
                    let failed: Int
                    if let generation = job.generation { failed = generation }
                    else { failed = try await sessions.session(for: scope).generation }
                    job.generation = try await sessions.refresh(for: scope, failedGeneration: failed).generation
                } else {
                    job.generation = try await sessions.session(for: scope).generation
                }
            }
        }
        var episode = job.request.episodeRef
        // SwiftData intentionally omits rawURL. Fetch only this same source and exact episode.
        if let registry, episode.rawURL.isEmpty || job.renewedURL {
            guard let provider = await registry.provider(for: source), provider.descriptor.isEnabled else {
                throw AppError.offlineNotSupported(reason: "来源不可用")
            }
            let detail = try await provider.detail(reference: .init(sourceID: source,
                                                                   sourceAnimeID: episode.sourceAnimeID, detailURL: nil))
            guard let fresh = detail.routes.first(where: { $0.id == episode.routeID })?.episodes
                .first(where: { $0.id == episode.id }) else {
                throw AppError.invalidSourceResponse(sourceID: source, detail: "剧集不存在")
            }
            episode = fresh
        }
        try Task.checkCancellation()
        let ticket = try await resolver.resolve(episode: episode, intent: .offlineDownload)
        guard ticket.episodeRef.id == episode.id else {
            throw AppError.invalidSourceResponse(sourceID: source, detail: "剧集不匹配")
        }
        if let scope = ticket.sessionScope ?? ticket.requestPolicy.cookieScope {
            guard scope.sourceID == source, job.scope == nil || job.scope == scope,
                  ticket.requestPolicy.cookieScope == nil || ticket.requestPolicy.cookieScope == scope else {
                throw AppError.permissionDenied(sourceID: source)
            }
            job.scope = scope
            if let sessions, job.generation == nil { job.generation = try await sessions.session(for: scope).generation }
        }
        if let expiry = ticket.expiresAt, expiry <= Date() { throw AppError.mediaURLExpired }
        return ticket
    }

    private func receive(_ event: TransferEvent, from kind: OfflineAssetType) async {
        await acquire()
        defer { release() }
        let id: UUID
        switch event {
        case .progress(let key, _, _, _), .stateChanged(let key, _, _), .completed(let key, _), .failed(let key, _):
            id = key
        }
        guard let i = try? index(id), queue[i].snapshot.assetType == kind else { return }
        var job = queue[i]
        do {
            if awaitingDelivery[id] == kind, [DownloadState.queued, .resolving].contains(job.snapshot.state) {
                switch event {
                case .completed, .failed, .stateChanged(_, .verifying, _):
                    stopWorker(id)
                    if job.snapshot.state == .queued { try job.transition(to: .resolving) }
                    try job.transition(to: .downloading)
                default: return
                }
            }
            guard [DownloadState.downloading, .verifying].contains(job.snapshot.state) else { return }
            switch event {
            case let .progress(_, fraction, written, expected):
                guard job.snapshot.state == .downloading, fraction.isFinite, written >= 0 else { return }
                // Different HLS media selections can report overlapping ranges
                // and zero parent byte counts. Only a new attempt resets these.
                let progress = max(kind == .nativeHLS ? job.snapshot.progress : 0, min(1, fraction))
                let bytes = kind == .nativeHLS ? max(written, job.snapshot.downloadedBytes) : written
                let total: Int64? = expected.flatMap { $0 > 0 && $0 >= bytes ? $0 : nil }
                guard progress != job.snapshot.progress || bytes != job.snapshot.downloadedBytes ||
                      total != job.snapshot.expectedBytes else { return }
                job.snapshot.progress = progress
                job.snapshot.downloadedBytes = bytes
                job.snapshot.expectedBytes = total
                job.snapshot.updatedAt = Date()
                try await save(job, event: .progress(jobID: id, progress: progress, downloadedBytes: bytes,
                                                     expectedBytes: total))
            case .stateChanged(_, let state, _):
                switch state {
                case .verifying where job.snapshot.state == .downloading:
                    DeviceLog.shared.record(.downloadVerifying, job: id, value: job.snapshot.downloadedBytes)
                    try job.transition(to: .verifying)
                    try await save(job)
                case .waitingForVerification, .waitingForLogin:
                    if let handle = job.handle {
                        try await engines[kind]?.cancel(handle)
                        job.handle = nil
                    }
                    try job.transition(to: state)
                    try await save(job)
                default: break // Control acknowledgements and unverified completion are not commands.
                }
            case .failed(_, let error):
                // User cancellation was persisted before calling the engine and
                // is filtered above. An unsolicited OS cancellation is recoverable.
                await recover(job, from: error == .cancelled ? AppError.networkUnavailable : error)
            case .completed(_, let asset):
                guard asset.isPlayableOffline, !asset.isMissing, asset.sizeBytes > 0, asset.jobID == id,
                      asset.assetType == kind, asset.canonicalAnimeID == job.request.canonicalAnimeID,
                      [asset.sourceID, asset.sourceAnimeID, asset.routeID, asset.episodeID] == job.request.episodeRef.id else {
                    throw AppError.corruptedAsset(reason: "未通过离线校验")
                }
                if job.snapshot.state == .downloading {
                    try job.transition(to: .verifying)
                    try await save(job)
                }
                // The repository's commit performs commitVerifiedAsset and the completed job write atomically.
                do {
                    try await repository.commit(asset: asset, for: job.request)
                } catch {
                    await recover(job, from: error, stage: .commit)
                    return
                }
                try job.transition(to: .completed)
                job.handle = nil
                job.snapshot.progress = 1
                job.snapshot.downloadedBytes = asset.sizeBytes
                job.snapshot.expectedBytes = asset.sizeBytes
                job.snapshot.updatedAt = asset.verifiedAt
                DeviceLog.shared.record(.downloadSaved, job: id, value: asset.sizeBytes)
                queue[i] = job
                watch(job.snapshot)
                publish(event)
            }
        } catch {
            await recover(queue[i], from: error)
        }
    }

    private func recover(_ current: DownloadJob, from failure: any Error,
                         stage: DownloadFailureRecord.Stage? = nil) async {
        var job = current
        let id = job.request.jobID
        let source = job.request.sourceID
        awaitingDelivery[id] = nil
        if job.scope == nil, let scope = scopeForSource(source), scope.sourceID == source {
            job.scope = scope
        }
        let error = Self.classify(failure, source: source)
        let target: DownloadState
        var delay: Duration?
        switch error {
        case .mediaURLExpired where !job.renewedURL:
            job.renewedURL = true
            target = .queued
        case .sessionExpired(let failedSource) where failedSource == source && !job.refreshedSession && sessions != nil && job.scope != nil:
            job.refreshedSession = true
            job.refreshPending = true
            target = .queued
        case .sessionExpired, .loginRequired, .invalidCredentials:
            target = .waitingForLogin
        case .verificationRequired:
            target = .waitingForVerification
        case .cancelled:
            target = .cancelled
        default:
            if Self.transient(error), job.snapshot.retryCount < min(5, scheduler.configuration.maxAutoRetries) {
                delay = .seconds(1 << max(0, job.snapshot.retryCount))
                job.snapshot.retryCount += 1
                target = .queued
            } else {
                target = .failed
            }
        }
        do {
            if let handle = job.handle {
                if delay != nil, current.snapshot.state == .downloading,
                   let engine = engines[handle.engineKind] as? any CheckpointTransferEngine,
                   let checkpoint = await engine.currentHandle(for: id), checkpoint.systemTaskIdentifier == nil {
                    job.handle = checkpoint
                } else {
                    try await engines[handle.engineKind]?.cancel(handle)
                    job.handle = nil
                }
            }
            try job.transition(to: target, message: error.errorDescription)
            if target == .failed {
                let phase: DownloadFailureRecord.Stage = switch current.snapshot.state {
                case .resolving: .resolution
                case .downloading: .transfer
                case .verifying: .validation
                default: .preparation
                }
                let record = DownloadFailureRecord(stage: stage ?? phase, error: error, updatedAt: job.snapshot.updatedAt)
                DeviceLog.shared.record(.downloadFailed, job: id, value: job.snapshot.downloadedBytes, failure: record)
                job.snapshot.errorMessage = record.liveMessage(for: error)
                try await save(job, event: .failed(jobID: id, error: error))
                try? failureStore?.save(record, for: id)
            } else {
                try await save(job)
            }
            if let delay {
                DeviceLog.shared.record(.downloadRetry, job: id, code: job.snapshot.retryCount)
                delays[id] = Task { [weak self, sleep] in
                    do { try await sleep(delay) } catch { if Task.isCancelled { return } }
                    await self?.wake(id)
                }
            }
        } catch {
            // A failing repository must not leave a schedulable job in an infinite retry loop.
            guard let i = try? index(id) else { return }
            let issue = AppError.persistenceFailed(reason: "无法保存下载状态")
            try? queue[i].transition(to: .failed, message: issue.errorDescription)
            watchdogs.removeValue(forKey: id)?.cancel()
            publish(.failed(jobID: id, error: issue))
        }
    }

    private func wake(_ id: UUID) {
        guard !Task.isCancelled else { return }
        delays[id] = nil
        schedule()
    }

    private static func classify(_ error: any Error, source: String) -> AppError {
        if let error = error as? AppError { return error }
        if error is CancellationError { return .cancelled }
        if let error = error as? URLError {
            switch error.code {
            case .cancelled: return .cancelled
            case .timedOut: return .sourceTimeout(sourceID: source)
            case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .cannotFindHost:
                return .networkUnavailable
            default: break
            }
        }
        return .downloadFailed(reason: "下载出错")
    }

    private static func transient(_ error: AppError) -> Bool {
        switch error {
        case .networkUnavailable, .sourceTimeout: return true
        case .sourceUnavailable(_, let reason), .downloadFailed(let reason):
            // AppError has no HTTP status field. The transport reports e.g. "Media HTTP 503".
            if reason == "文件传输失败" || reason == "Transport failure" { return true }
            return reason.split(whereSeparator: { !$0.isNumber }).contains { value in
                value.count == 3 && value.first == "5"
            }
        default: return false
        }
    }
}
