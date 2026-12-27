import Foundation
import Network

/// AVPlayer does not use SiteHTTPClient to fetch HLS segments. Give it a short-lived
/// loopback origin containing only opaque handles for the validated episode's URLs.
/// The player can seek normally, but it cannot choose an upstream host or headers.
actor DirectHLSRelay {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "org.anishelf.hls.loopback")
    private let upstream: any SiteHTTPClientProtocol
    private let policy: RequestPolicy
    private let root: URL
    private var origin = ""
    private var paths: [URL: String] = [:]
    private var urls: [String: URL] = [:]
    private var readers: [UUID: Task<Void, Never>] = [:]

    init(ticket: MediaTicket, upstream: any SiteHTTPClientProtocol = SiteHTTPClient()) throws {
        let access = ticket.requestPolicy
        guard ticket.kind == .hls, ticket.episodeRef.sourceID == LziSource.defaultDescriptor.id,
              access.prefersDirect, access.cookieScope == nil, ticket.sessionScope == nil,
              access.allowedHosts.count == 1, ticket.url.pathExtension.lowercased() == "m3u8",
              ticket.url.port == nil || ticket.url.port == 443 else {
            throw AppError.unsupportedMedia(reason: "无法直连此线路")
        }
        root = try HostValidator(allowedHosts: access.allowedHosts).validate(ticket.url)
        policy = access
        self.upstream = upstream
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters)
    }

    deinit { listener.cancel() }

    func start() async throws -> URL {
        let (ports, output) = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                if let port = listener?.port { output.yield(port.rawValue) }
                output.finish()
            case .failed, .cancelled: output.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] peer in
            Task {
                guard let self else { peer.cancel(); return }
                await self.accept(peer)
            }
        }
        listener.start(queue: queue)
        let timeout = Task { try await Task.sleep(for: .seconds(5)); output.finish() }
        defer { timeout.cancel() }
        for await port in ports {
            try Task.checkCancellation()
            origin = "http://127.0.0.1:\(port)"
            if let local = URL(string: try register(root)) { return local }
        }
        listener.cancel()
        throw AppError.networkUnavailable
    }

    func stop() {
        listener.cancel()
        origin = ""
        readers.values.forEach { $0.cancel() }
        readers.removeAll()
        paths.removeAll()
        urls.removeAll()
    }

    private func register(_ remote: URL) throws -> String {
        if let existing = paths[remote] { return origin + existing }
        guard urls.count < 12_000, HostValidator.sameOrigin(root, remote) else {
            throw AppError.ruleRejected(reason: "不受信任的媒体引用")
        }
        let ext = remote.pathExtension.lowercased()
        let suffix = ["m3u8", "ts", "m4s", "mp4", "vtt", "aac"].contains(ext) ? ext : "bin"
        let path = "/\(UUID().uuidString).\(suffix)"
        paths[remote] = path
        urls[path] = remote
        return origin + path
    }

    private func accept(_ peer: NWConnection) {
        guard !origin.isEmpty, readers.count < 12 else { peer.cancel(); return }
        let id = UUID()
        peer.start(queue: queue)
        readers[id] = Task {
            let timeout = Task {
                try await Task.sleep(for: .seconds(45))
                readers[id]?.cancel()
            }
            defer {
                timeout.cancel()
                readers[id] = nil
                peer.cancel()
            }
            await withTaskCancellationHandler {
                do {
                    let request = try await Self.read(peer)
                    let reply = try await response(to: request)
                    try Task.checkCancellation()
                    await Self.send(reply, to: peer)
                } catch {
                    if !Task.isCancelled { await Self.send(Self.failure("502 Bad Gateway"), to: peer) }
                }
            } onCancel: { peer.cancel() }
        }
    }

    private static func read(_ peer: NWConnection) async throws -> String {
        var received = Data()
        while received.count < 16_384 {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                peer.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: URLError(.badServerResponse)) }
                }
            }
            received.append(chunk)
            if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                return String(decoding: received[..<end.lowerBound], as: UTF8.self)
            }
        }
        throw URLError(.badServerResponse)
    }

    private static func send(_ data: Data, to peer: NWConnection) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            peer.send(content: data, contentContext: .finalMessage, isComplete: true,
                      completion: .contentProcessed { _ in done.resume() })
        }
    }

    private func response(to header: String) async throws -> Data {
        let lines = header.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, parts[0] == "GET" || parts[0] == "HEAD",
              let url = urls[String(parts[1])] else { return Self.failure("404 Not Found") }
        let range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces).lowercased() }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        var bounded = policy
        bounded.maximumResponseBytes = url.pathExtension.lowercased() == "m3u8" ? 2_097_152 : 16_777_216
        let remote = try await upstream.send(request, policy: bounded)
        try Task.checkCancellation()
        try LziSource.checkAvailability(remote)
        guard remote.statusCode == 200, HostValidator.sameOrigin(root, remote.url), !remote.data.isEmpty else {
            return Self.failure("502 Bad Gateway")
        }
        let data: Data
        let type: String
        if url.pathExtension.lowercased() == "m3u8" || remote.data.starts(with: "#EXTM3U".utf8) {
            data = try DirectHLSPlaylist.rewrite(remote.data, baseURL: remote.url) { try register($0) }
            type = "application/vnd.apple.mpegurl"
        } else {
            data = remote.data
            switch url.pathExtension.lowercased() {
            case "vtt": type = "text/vtt"
            case "m4s", "mp4": type = "video/mp4"
            case "aac": type = "audio/aac"
            default: type = "video/mp2t"
            }
        }
        // A byte range on a rewritten playlist refers to local bytes, not the remote text.
        let slice: Range<Int>
        var status = "200 OK"
        var contentRange = ""
        if let range {
            guard let requested = Self.byteRange(range, length: data.count) else {
                return Self.failure("416 Range Not Satisfiable", extra: "Content-Range: bytes */\(data.count)\r\n")
            }
            slice = requested
            status = "206 Partial Content"
            contentRange = "Content-Range: bytes \(slice.lowerBound)-\(slice.upperBound - 1)/\(data.count)\r\n"
        } else { slice = 0..<data.count }
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nAccept-Ranges: bytes\r\n" + contentRange
            + "Content-Length: \(slice.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var reply = Data(head.utf8)
        if parts[0] == "GET" { reply.append(data[slice]) }
        return reply
    }

    static func byteRange(_ header: String, length: Int) -> Range<Int>? {
        guard length > 0, header.hasPrefix("bytes=") else { return nil }
        let pair = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard pair.count == 2 else { return nil }
        if pair[0].isEmpty {
            guard let count = Int(pair[1]), count > 0 else { return nil }
            return (length - min(count, length))..<length
        }
        guard let first = Int(pair[0]), first >= 0, first < length else { return nil }
        if pair[1].isEmpty { return first..<length }
        guard let last = Int(pair[1]), last >= first else { return nil }
        return first..<(min(last, length - 1) + 1)
    }

    private static func failure(_ status: String, extra: String = "") -> Data {
        Data("HTTP/1.1 \(status)\r\n\(extra)Content-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
}
