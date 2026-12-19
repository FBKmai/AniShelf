import Foundation
import Network

actor NetworkMonitor {
    enum Status: Sendable, Equatable {
        case wifi, cellular, other, offline

        func allowsDownloads(wifiOnly: Bool = true) -> Bool {
            self == .wifi || (!wifiOnly && self != .offline)
        }

        init(connected: Bool, wifi: Bool, cellular: Bool) {
            if !connected { self = .offline }
            else if wifi { self = .wifi }
            else if cellular { self = .cellular }
            else { self = .other }
        }
    }

    private var listeners: [UUID: AsyncStream<Status>.Continuation] = [:]
    private var latest: Status?
    private var monitor: NWPathMonitor?
    private var consumer: Task<Void, Never>?

    func updates() -> AsyncStream<Status> {
        let id = UUID()
        let (stream, listener) = AsyncStream<Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listener.onTermination = { [weak self] _ in
            Task { await self?.remove(id) }
        }
        listeners[id] = listener
        if let latest { listener.yield(latest) }
        if monitor == nil { start() }
        return stream
    }

    private func start() {
        let monitor = NWPathMonitor()
        self.monitor = monitor
        // A single consumer preserves the serial path callback order across the actor hop.
        let (paths, continuation) = AsyncStream<Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { path in
            continuation.yield(Status(connected: path.status == .satisfied,
                                      wifi: path.usesInterfaceType(.wifi),
                                      cellular: path.usesInterfaceType(.cellular)))
        }
        consumer = Task.detached { [weak self] in
            for await status in paths {
                await self?.publish(status)
            }
        }
        monitor.start(queue: DispatchQueue(label: "AniShelf.NetworkMonitor"))
    }

    private func publish(_ status: Status) {
        guard !Task.isCancelled, status != latest else { return }
        latest = status
        for listener in listeners.values { listener.yield(status) }
    }

    private func remove(_ id: UUID) {
        listeners.removeValue(forKey: id)
        if listeners.isEmpty {
            monitor?.cancel()
            monitor = nil
            consumer?.cancel()
            consumer = nil
            latest = nil
        }
    }

    deinit {
        monitor?.cancel()
        consumer?.cancel()
        for listener in listeners.values { listener.finish() }
    }
}
