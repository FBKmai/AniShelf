import AVFoundation
import Foundation

actor NativeHLSDownloadEngine: TransferEngine {
    nonisolated let kind = OfflineAssetType.nativeHLS
    static let backgroundIdentifier = "com.anishelf.download.nativehls"
    private typealias Completion = @MainActor @Sendable () -> Void

    private let validator = HLSAssetValidator()
    private let sessionIdentifier: String

    init(sessionIdentifier: String = NativeHLSDownloadEngine.backgroundIdentifier) {
        self.sessionIdentifier = sessionIdentifier
    }
    private var session: AVAssetDownloadURLSession?
    private var active: [UUID: AVAssetDownloadTask] = [:]
    private var locations: [Int: URL] = [:]
    private var segmentBytes: [Int: Int64] = [:]
    private var cancelling: Set<Int> = []
    private var verifying: [UUID: TransferHandle] = [:]
    private var restored = false
    private var launchCompletions: [UUID: TransferHandle] = [:]
    private var listeners: [UUID: AsyncStream<TransferEvent>.Continuation] = [:]
    private var pending: [UUID: TransferEvent] = [:]
    private var completions: [Completion] = []
    private var drained = false

    deinit {
        session?.finishTasksAndInvalidate()
        for listener in listeners.values { listener.finish() }
    }

    func events() async -> AsyncStream<TransferEvent> {
        let id = UUID()
        let (stream, listener) = AsyncStream<TransferEvent>.makeStream()
        listeners[id] = listener
        listener.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
        for event in pending.values { listener.yield(event) }
        pending.removeAll()
        return stream
    }

    private func unsubscribe(_ id: UUID) { listeners[id] = nil }

    private func send(_ event: TransferEvent) {
        if listeners.isEmpty {
            // Retain the latest event per job if the OS wakes us before subscription.
            switch event {
            case .progress(let id, _, _, _), .stateChanged(let id, _, _), .completed(let id, _), .failed(let id, _):
                pending[id] = event
            }
        }
        for listener in listeners.values { listener.yield(event) }
    }

    private func connect() -> AVAssetDownloadURLSession {
        if let session { return session }
        let configuration = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        if sessionIdentifier == RoutedHLSDownloads.directIdentifier { configuration.preferDirectConnection() }
        configuration.sessionSendsLaunchEvents = true
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let delegate = AssetDownloadSessionDelegate(validator: validator)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = AVAssetDownloadURLSession(configuration: configuration, assetDownloadDelegate: delegate,
                                                delegateQueue: queue)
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
        let policy = ticket.requestPolicy
        let ref = request.episodeRef
        guard ticket.kind == .hls, ticket.offlineCapability == .nativeHLS,
              ticket.episodeRef.id == ref.id, request.sourceID == ref.sourceID, request.routeID == ref.routeID,
              policy.cookieScope == nil, ticket.sessionScope == nil, policy.referer == nil,
              policy.origin == nil, policy.userAgent == nil else {
            throw AppError.offlineNotSupported(reason: "仅支持无需自定义请求头或登录会话的原生 HLS 票据")
        }
        try HostValidator(allowedHosts: policy.allowedHosts).validate(ticket.url)
        if !restored { _ = try await reconcile() }
        if let expiry = ticket.expiresAt, expiry <= Date() { throw AppError.mediaURLExpired }
        let metadata = HLSTaskMetadata(request: request)
        let id = metadata.jobID
        guard active[id] == nil, verifying[id] == nil else {
            throw AppError.downloadFailed(reason: "HLS 任务已在下载或验收")
        }
        let description = try metadata.encoded()
        let asset = AVURLAsset(url: ticket.url, options: [AVURLAssetHTTPCookiesKey: [HTTPCookie]()])
        let configuration = AVAssetDownloadConfiguration(asset: asset, title: "\(request.animeTitle) · \(ref.title)")
        let candidate: AVAssetDownloadTask? = connect().makeAssetDownloadTask(downloadConfiguration: configuration)
        guard let task = candidate else { throw AppError.downloadFailed(reason: "无法创建 HLS 下载任务") }
        task.taskDescription = description
        active[id] = task
        task.resume()
        send(.stateChanged(jobID: id, state: .downloading, message: nil))
        return metadata.handle(taskID: task.taskIdentifier)
    }

    private func lookup(_ handle: TransferHandle) async throws -> AVAssetDownloadTask? {
        guard handle.engineKind == kind else { throw AppError.downloadFailed(reason: "下载引擎不匹配") }
        if !restored { _ = try await reconcile() }
        guard let task = active[handle.id],
              handle.systemTaskIdentifier == nil || handle.systemTaskIdentifier == task.taskIdentifier else { return nil }
        return task
    }

    func pause(_ handle: TransferHandle) async throws {
        guard let task = try await lookup(handle), task.state == .running || task.state == .suspended else {
            throw AppError.downloadFailed(reason: "HLS 任务不可暂停")
        }
        // Keep the system task and its description. Repeated suspend calls must not stack.
        if task.state == .running { task.suspend() }
        send(.stateChanged(jobID: handle.id, state: .paused, message: nil))
    }

    func resume(_ handle: TransferHandle) async throws {
        guard let task = try await lookup(handle), task.state == .suspended || task.state == .running else {
            throw AppError.downloadFailed(reason: "HLS 任务不可恢复")
        }
        if task.state == .suspended { task.resume() }
        send(.stateChanged(jobID: handle.id, state: .downloading, message: nil))
    }

    func cancel(_ handle: TransferHandle) async throws {
        if let task = try await lookup(handle) {
            active[handle.id] = nil
            locations[task.taskIdentifier] = nil
            segmentBytes[task.taskIdentifier] = nil
            cancelling.insert(task.taskIdentifier)
            task.cancel()
        } else if let current = verifying[handle.id],
                  handle.systemTaskIdentifier == nil || current.systemTaskIdentifier == handle.systemTaskIdentifier {
            verifying[handle.id] = nil
        } else { return }
        send(.stateChanged(jobID: handle.id, state: .cancelled, message: nil))
    }

    func restoreTransfers() async throws -> [UUID: TransferHandle] {
        try await reconcile()
    }

    func reconcile() async throws -> [UUID: TransferHandle] {
        let previous = active.mapValues(\.taskIdentifier)
        let session = connect()
        let tasks: [URLSessionTask] = await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
        let liveIDs = Set(tasks.map(\.taskIdentifier))
        // Do not discard a new attempt started during the await, or a completion
        // already queued on the delegate. A later callback still carries its metadata.
        for (id, taskID) in previous where !liveIDs.contains(taskID) && active[id]?.taskIdentifier == taskID {
            active[id] = nil
        }
        for case let task as AVAssetDownloadTask in tasks {
            guard task.state == .running || task.state == .suspended,
                  !cancelling.contains(task.taskIdentifier) else { continue }
            guard let metadata = HLSTaskMetadata.decode(task.taskDescription) else {
                task.cancel()
                continue
            }
            let id = metadata.jobID
            if let current = active[id], current.taskIdentifier != task.taskIdentifier {
                cancelling.insert(task.taskIdentifier)
                task.cancel()
                continue
            }
            active[id] = task
        }
        // A background completion can outrun allTasks. Keep its job eligible for the
        // queued terminal event during the coordinator's first restore, not a new download.
        var handles = launchCompletions
        launchCompletions.removeAll()
        restored = true
        for (id, handle) in verifying { handles[id] = handle }
        for (id, task) in active {
            guard task.state == .running || task.state == .suspended,
                  let metadata = HLSTaskMetadata.decode(task.taskDescription) else { continue }
            // A suspended task is a checkpoint; let the scheduler decide when to resume it.
            handles[id] = metadata.handle(taskID: task.state == .suspended ? nil : task.taskIdentifier)
        }
        return handles
    }

    func handleBackgroundSessionEvents(identifier: String,
                                       completionHandler: @escaping @MainActor @Sendable () -> Void) async {
        guard identifier == sessionIdentifier else {
            await completionHandler()
            return
        }
        completions.append(completionHandler)
        // During cold launch the coordinator restores transfers before forwarding
        // the handler, so the serial delegate may already have supplied its marker.
        if !drained { _ = connect() }
        await deliverIfDrained()
    }

    private func deliverIfDrained() async {
        guard drained, !completions.isEmpty else { return }
        drained = false
        let handlers = completions
        completions.removeAll()
        await MainActor.run { for handler in handlers { handler() } }
    }

    private func accepts(_ taskID: Int, jobID: UUID) -> Bool {
        !cancelling.contains(taskID) && (active[jobID] == nil || active[jobID]?.taskIdentifier == taskID)
    }

    func receive(_ event: AssetDownloadSessionDelegate.Event) async {
        switch event {
        case let .location(taskID, metadata, url):
            guard accepts(taskID, jobID: metadata.jobID) else { return }
            locations[taskID] = url
        case let .segmentBytes(taskID, metadata, count):
            guard accepts(taskID, jobID: metadata.jobID), count > 0 else { return }
            segmentBytes[taskID, default: 0] += count
        case let .progress(taskID, metadata, fraction, received, expected):
            guard accepts(taskID, jobID: metadata.jobID), active[metadata.jobID]?.state != .suspended else { return }
            // Both counters describe the same transfer. Never add them together.
            let written = max(received, segmentBytes[taskID] ?? 0)
            send(.progress(jobID: metadata.jobID, progress: fraction, downloadedBytes: written,
                           expectedBytes: expected.flatMap { $0 >= written ? $0 : nil }))
        case let .complete(taskID, metadata, error):
            segmentBytes[taskID] = nil
            let id = metadata.jobID
            let location = locations.removeValue(forKey: taskID)
            guard cancelling.remove(taskID) == nil, accepts(taskID, jobID: id) else { return }
            active[id] = nil
            let handle = metadata.handle(taskID: taskID)
            if !restored { launchCompletions[id] = handle }
            if let error {
                send(.failed(jobID: id, error: error))
                return
            }
            verifying[id] = handle
            send(.stateChanged(jobID: id, state: .verifying, message: nil))
            let result: TransferEvent
            do {
                let restoredURL = metadata.relativeLocation.map { validator.root.appending(path: $0) }
                guard let url = location ?? restoredURL else {
                    throw AppError.corruptedAsset(reason: "系统未交付 HLS 离线包")
                }
                let asset = try await validator.validate(url, metadata: metadata)
                result = .completed(jobID: id, asset: asset)
            } catch {
                result = .failed(jobID: id, error: error as? AppError ?? .corruptedAsset(reason: "HLS 验收失败"))
            }
            // Cancellation during async AVFoundation loading wins over validation.
            guard verifying[id] == handle else { return }
            verifying[id] = nil
            send(result)
        case .drained:
            drained = true
            await deliverIfDrained()
        }
    }
}

extension NativeHLSDownloadEngine: BackgroundTransferEngine {}
