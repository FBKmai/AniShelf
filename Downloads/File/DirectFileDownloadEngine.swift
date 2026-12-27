import Foundation

/// Minimum restart information for a background wake, including when URLSession
/// has already removed the task from allTasks. Never archive the whole ticket.
struct DirectFileJob: Codable, Sendable {
    let id: UUID
    let createdAt: Date
    let canonicalAnimeID: String
    let sourceID: String
    let sourceAnimeID: String
    let routeID: String
    let episodeID: String
    let title: String
    let number: Double?
    let url: URL
    let allowedHosts: Set<String>
    let timeout: TimeInterval
    let expiresAt: Date?
    var taskID: Int?
    var eTag: String?
    var resuming = false

    init(request: DownloadRequest, ticket: MediaTicket) throws {
        let ref = request.episodeRef
        let policy = ticket.requestPolicy
        guard ticket.kind == .mp4, ticket.offlineCapability == .directFile,
              ticket.episodeRef.id == ref.id, request.sourceID == ref.sourceID, request.routeID == ref.routeID,
              ticket.sessionScope == nil, policy.cookieScope == nil, policy.origin == nil,
              policy.referer == nil, policy.userAgent == nil else {
            throw AppError.offlineNotSupported(reason: "需要可独立下载的直链文件")
        }
        id = request.jobID
        createdAt = request.createdAt
        canonicalAnimeID = request.canonicalAnimeID
        sourceID = ref.sourceID
        sourceAnimeID = ref.sourceAnimeID
        routeID = ref.routeID
        episodeID = ref.episodeID
        title = ref.title
        number = ref.episodeNumber
        url = ticket.url
        allowedHosts = policy.allowedHosts
        timeout = policy.timeoutSeconds
        expiresAt = ticket.expiresAt
    }

    var handle: TransferHandle {
        TransferHandle(id: id, engineKind: .directMP4, systemTaskIdentifier: taskID, createdAt: createdAt)
    }

    func verify(_ file: URL, response: HTTPURLResponse, validator: DirectFileValidator) throws -> OfflineAssetDescriptor {
        try HostValidator(allowedHosts: allowedHosts).validate(response.url)
        let assetID = UUID()
        let result = try validator.validateAndMove(file, response: response, expectedETag: eTag,
                                                   canonicalAnimeID: canonicalAnimeID,
                                                   episodeID: [sourceID, sourceAnimeID, routeID, episodeID],
                                                   assetID: assetID)
        return OfflineAssetDescriptor(id: assetID, jobID: id, canonicalAnimeID: canonicalAnimeID,
                                      sourceID: sourceID, sourceAnimeID: sourceAnimeID, routeID: routeID,
                                      episodeID: episodeID, episodeTitle: title, episodeNumber: number,
                                      assetType: .directMP4, relativeLocation: result.relativeLocation,
                                      bookmarkData: nil, sizeBytes: result.sizeBytes,
                                      isPlayableOffline: true, verifiedAt: Date(), isMissing: false)
    }
}

actor DirectFileDownloadEngine: TransferEngine {
    nonisolated let kind = OfflineAssetType.directMP4
    static let backgroundIdentifier = "com.anishelf.download.directfile"
    private typealias Key = FileDownloadSessionDelegate.TaskKey
    private typealias Completion = @MainActor @Sendable () -> Void

    private let configuration: URLSessionConfiguration
    private let store: ResumeDataStore
    private let validator: DirectFileValidator
    private var session: URLSession?
    private var jobs: [UUID: DirectFileJob] = [:]
    private var active: [UUID: URLSessionDownloadTask] = [:]
    // allTasks can omit a finished task whose delegate callbacks are still queued.
    // Retain its key until completion or explicit retry, but never report it as live.
    private var missing: Set<UUID> = []
    private var lastProgress: [Key: ContinuousClock.Instant] = [:]
    private var pausing: Set<Key> = []
    private var pauseData: [Key: Data] = [:]
    private var staged: [Key: Result<URL, AppError>] = [:]
    private var listeners: [UUID: AsyncStream<TransferEvent>.Continuation] = [:]
    private var pendingEvents: [UUID: TransferEvent] = [:]
    private var completions: [Completion] = []
    private var drained = false

    init(configuration: URLSessionConfiguration? = nil, root: URL = .applicationSupportDirectory) {
        self.configuration = (configuration?.copy() as? URLSessionConfiguration)
            ?? .background(withIdentifier: Self.backgroundIdentifier)
        store = ResumeDataStore(root: root)
        validator = DirectFileValidator(root: root)
    }

    deinit {
        session?.finishTasksAndInvalidate()
        for listener in listeners.values { listener.finish() }
    }

    func events() async -> AsyncStream<TransferEvent> {
        let id = UUID()
        let (stream, listener) = AsyncStream<TransferEvent>.makeStream()
        listeners[id] = listener
        listener.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        for event in pendingEvents.values { listener.yield(event) }
        pendingEvents.removeAll()
        return stream
    }

    private func unsubscribe(_ id: UUID) { listeners[id] = nil }

    private func send(_ event: TransferEvent) {
        if listeners.isEmpty {
            // A cold launch can deliver background events before subscription.
            switch event {
            case .progress(let id, _, _, _), .stateChanged(let id, _, _), .completed(let id, _), .failed(let id, _):
                pendingEvents[id] = event
            }
        }
        for listener in listeners.values { listener.yield(event) }
    }

    private func connect() throws -> URLSession {
        if let session { return session }
        jobs = try store.loadJobs()
        let delegate = FileDownloadSessionDelegate(root: validator.root)
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        self.session = session
        Task { [weak self, events = delegate.events] in
            for await event in events {
                guard let self else { break }
                await self.receive(event)
            }
        }
        return session
    }

    func start(request: DownloadRequest, ticket: MediaTicket) async throws -> TransferHandle {
        let session = try connect()
        let job = try DirectFileJob(request: request, ticket: ticket)
        guard jobs[job.id]?.taskID == nil || missing.contains(job.id) else {
            throw AppError.downloadFailed(reason: "任务已在下载")
        }
        return try launch(job, session: session, resumeData: nil)
    }

    @discardableResult
    private func launch(_ job: DirectFileJob, session: URLSession, resumeData: Data?) throws -> TransferHandle {
        var job = job
        if let expiry = job.expiresAt, expiry <= Date() { throw AppError.mediaURLExpired }
        try HostValidator(allowedHosts: job.allowedHosts).validate(job.url)
        let task: URLSessionDownloadTask
        if let resumeData, !resumeData.isEmpty, job.eTag?.hasPrefix("W/") != true {
            task = session.downloadTask(withResumeData: resumeData)
            job.resuming = true
        } else {
            try store.remove(for: job.id)
            job.eTag = nil
            job.resuming = false
            var request = URLRequest(url: job.url, timeoutInterval: job.timeout)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            task = session.downloadTask(with: request)
        }
        task.taskDescription = job.id.uuidString
        job.taskID = task.taskIdentifier
        do { try store.saveJob(job) }
        catch { task.cancel(); throw error }
        jobs[job.id] = job
        active[job.id] = task
        missing.remove(job.id)
        task.resume()
        send(.stateChanged(jobID: job.id, state: .downloading, message: nil))
        return job.handle
    }

    func currentHandle(for id: UUID) -> TransferHandle? {
        guard let job = jobs[id] else { return nil }
        if active[id]?.state == .running { return job.handle }
        guard job.taskID == nil, let data = try? store.load(for: id), !data.isEmpty else { return nil }
        return job.handle
    }

    func pause(_ handle: TransferHandle) async throws {
        if active[handle.id] == nil { _ = try await reconcile() }
        guard handle.engineKind == kind, let task = active[handle.id], let key = Key(task: task),
              pausing.insert(key).inserted else { throw AppError.downloadFailed(reason: "任务不可暂停") }
        defer {
            pausing.remove(key)
            pauseData[key] = nil
            deliverCompletionsIfReady()
        }
        let data: Data? = await withCheckedContinuation { continuation in
            task.cancel(byProducingResumeData: { continuation.resume(returning: $0) })
        }
        // Cancel, or a successful finish, may have won the race during the await.
        guard var job = jobs[key.jobID], job.taskID == key.taskID else {
            // Do not let the coordinator write .paused over a queued terminal event.
            throw AppError.downloadFailed(reason: "任务已结束")
        }
        discardStaged(key)
        lastProgress[key] = nil
        active[job.id] = nil
        job.taskID = nil
        jobs[job.id] = job
        do {
            try checkpoint(job, data: data ?? pauseData[key], response: task.response as? HTTPURLResponse)
        } catch {
            // The URLSession task is already cancelled: there will be no more progress.
            let failure = AppError.persistenceFailed(reason: "无法保存暂停进度")
            send(.failed(jobID: job.id, error: failure))
            throw failure
        }
        send(.stateChanged(jobID: job.id, state: .paused, message: nil))
    }

    private func checkpoint(_ job: DirectFileJob, data: Data?, response: HTTPURLResponse?) throws {
        var job = job
        if let data, !data.isEmpty {
            job.eTag = job.eTag ?? response?.value(forHTTPHeaderField: "ETag")
            try store.save(data, for: job.id)
        } else {
            job.eTag = nil
            try store.remove(for: job.id)
        }
        jobs[job.id] = job
        try store.saveJob(job)
    }

    func resume(_ handle: TransferHandle) async throws {
        let session = try connect()
        if handle.engineKind == kind, let task = active[handle.id], task.state == .suspended,
           let job = jobs[handle.id], job.taskID == task.taskIdentifier {
            task.resume()
            send(.stateChanged(jobID: job.id, state: .downloading, message: nil))
            return
        }
        guard handle.engineKind == kind, let job = jobs[handle.id], job.taskID == nil || missing.contains(handle.id) else {
            throw AppError.downloadFailed(reason: "任务不可恢复")
        }
        try launch(job, session: session, resumeData: store.load(for: job.id))
    }

    func cancel(_ handle: TransferHandle) async throws {
        guard handle.engineKind == kind else { return }
        let session = try connect()
        missing.remove(handle.id)
        let job = jobs.removeValue(forKey: handle.id)
        if let task = active.removeValue(forKey: handle.id) {
            task.cancel()
        } else if let taskID = job?.taskID {
            // The app may receive cancel before restoreTransfers on a cold launch.
            let tasks = await Self.tasks(in: session)
            for task in tasks where task.taskIdentifier == taskID && task.taskDescription == handle.id.uuidString {
                task.cancel()
            }
            guard jobs[handle.id] == nil else { return }
        }
        lastProgress = lastProgress.filter { $0.key.jobID != handle.id }
        for key in staged.keys where key.jobID == handle.id { discardStaged(key) }
        try store.removeJob(handle.id)
        send(.stateChanged(jobID: handle.id, state: .cancelled, message: nil))
    }

    func restoreTransfers() async throws -> [UUID: TransferHandle] {
        try await reconcile()
    }

    private static func tasks(in session: URLSession) async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
    }

    func reconcile() async throws -> [UUID: TransferHandle] {
        let session = try connect()
        var unmatched = jobs.compactMapValues(\.taskID)
        let tasks = await Self.tasks(in: session)
        for case let task as URLSessionDownloadTask in tasks {
            guard let key = Key(task: task), jobs[key.jobID]?.taskID == key.taskID else {
                task.cancel()
                continue
            }
            guard task.state == .running || task.state == .suspended else { continue }
            unmatched[key.jobID] = nil
            missing.remove(key.jobID)
            active[key.jobID] = task
        }
        for (id, taskID) in unmatched where jobs[id]?.taskID == taskID && active[id] == nil {
            missing.insert(id)
        }
        var handles = jobs.mapValues(\.handle)
        // Never resume behind the scheduler's back (paused / offline / Wi-Fi only).
        for (id, task) in active where task.state == .suspended {
            if var job = jobs[id] {
                job.taskID = nil
                handles[id] = job.handle
            }
        }
        for id in missing {
            if var job = jobs[id], try store.load(for: id) != nil {
                job.taskID = nil
                handles[id] = job.handle
            } else {
                handles[id] = nil
            }
        }
        return handles
    }

    func handleBackgroundSessionEvents(identifier: String,
                                       completionHandler: @escaping @MainActor @Sendable () -> Void) async {
        guard identifier == configuration.identifier,
              (try? connect()) != nil else {
            await completionHandler()
            return
        }
        completions.append(completionHandler)
        deliverCompletionsIfReady()
    }

    private func deliverCompletionsIfReady() {
        guard drained, !completions.isEmpty, pausing.isEmpty else { return }
        let handlers = completions
        completions.removeAll()
        drained = false
        Task { @MainActor in
            for handler in handlers { handler() }
        }
    }

    private func receive(_ event: FileDownloadSessionDelegate.Event) async {
        switch event {
        case let .progress(key, written, expected):
            guard jobs[key.jobID]?.taskID == key.taskID, !pausing.contains(key) else { return }
            // Avoid building an unbounded queue of SwiftData fetches ahead
            // of completion. Always deliver the first and final byte reports.
            let now = ContinuousClock().now
            if let last = lastProgress[key], last.duration(to: now) < .milliseconds(200),
               expected <= 0 || written < expected { return }
            lastProgress[key] = now
            let fraction = expected > 0 ? min(1, max(0, Double(written) / Double(expected))) : 0
            send(.progress(jobID: key.jobID, progress: fraction, downloadedBytes: written,
                           expectedBytes: expected > 0 ? expected : nil))
        case let .staged(key, result):
            staged[key] = result
            if jobs[key.jobID]?.taskID != key.taskID { discardStaged(key) }
        case let .complete(key, response, error, data):
            finish(key, response: response, error: error, data: data)
        case .drained:
            drained = true
            deliverCompletionsIfReady()
        }
    }

    private func discardStaged(_ key: Key) {
        if case .success(let url)? = staged.removeValue(forKey: key) { try? FileManager.default.removeItem(at: url) }
    }

    private func finish(_ key: Key, response: HTTPURLResponse?, error: AppError?, data: Data?) {
        lastProgress[key] = nil
        defer { discardStaged(key) }
        guard var job = jobs[key.jobID], job.taskID == key.taskID else { return }
        missing.remove(key.jobID)
        if pausing.contains(key), error != nil {
            pauseData[key] = data // pause owns the cancellation checkpoint
            return
        }
        active[job.id] = nil
        job.taskID = nil
        jobs[job.id] = job
        do {
            // Foundation treats resume data as opaque. An unusable checkpoint
            // can fail asynchronously; retry from byte zero at most once.
            if job.resuming, (error != nil && data == nil || response?.statusCode == 416) {
                try launch(job, session: connect(), resumeData: nil)
                return
            }
            if let error {
                try checkpoint(job, data: data, response: response)
                send(.failed(jobID: job.id, error: error))
                return
            }
            send(.stateChanged(jobID: job.id, state: .verifying, message: nil))
            guard let response, let result = staged[key] else {
                throw AppError.corruptedAsset(reason: "缺少下载响应或临时文件")
            }
            let asset = try job.verify(result.get(), response: response, validator: validator)
            do { try store.removeJob(job.id) }
            catch {
                try? FileManager.default.removeItem(at: validator.root.appending(path: asset.relativeLocation))
                throw error
            }
            jobs[job.id] = nil
            send(.completed(jobID: job.id, asset: asset))
        } catch {
            try? store.removeJob(job.id)
            jobs[job.id] = nil
            send(.failed(jobID: job.id, error: error as? AppError ?? .persistenceFailed(reason: "文件保存失败")))
        }
    }
}
