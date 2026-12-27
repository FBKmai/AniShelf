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
    private var initialManifests: [DirectManifest]
    private var playlists: [URL: Data] = [:]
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
        initialManifests = ticket.directManifests ?? []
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
            // Reuse the very VOD bytes that passed the media probe. Rewrite before
            // replacing the previous player item, so malformed routes fail in place.
            for item in initialManifests {
                guard HostValidator.sameOrigin(root, item.requestURL), HostValidator.sameOrigin(root, item.responseURL) else {
                    throw AppError.ruleRejected(reason: "直连清单与分集来源不符")
                }
                let rewritten = try DirectHLSPlaylist.rewrite(item.data, baseURL: item.responseURL) { try register($0) }
                playlists[item.requestURL] = rewritten
            }
            initialManifests.removeAll()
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
        playlists.removeAll()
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
        peer.stateUpdateHandler = { [weak self] state in
            if case .failed = state { Task { [weak self] in await self?.cancelReader(id) } }
        }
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

    private func cancelReader(_ id: UUID) { readers[id]?.cancel() }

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
        let isHead = parts[0] == "HEAD"
        let playlist = url.pathExtension.lowercased() == "m3u8"
        if let range, Self.byteRange(range, length: Int.max) == nil {
            return Self.failure("416 Range Not Satisfiable")
        }
        if let cached = playlists[url] {
            return Self.reply(cached, type: "application/vnd.apple.mpegurl", range: range, head: isHead)
        }

        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        if !playlist {
            request.httpMethod = isHead ? "HEAD" : "GET"
            request.setValue(range, forHTTPHeaderField: "Range")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        var bounded = policy
        bounded.maximumResponseBytes = playlist ? 2_097_152 : 16_777_216
        let remote = try await upstream.send(request, policy: bounded)
        try Task.checkCancellation()
        try LziSource.checkAvailability(remote)
        guard HostValidator.sameOrigin(root, remote.url) else { return Self.failure("502 Bad Gateway") }
        if playlist || remote.data.starts(with: "#EXTM3U".utf8) {
            guard remote.statusCode == 200 else { return Self.failure("502 Bad Gateway") }
            let local = try DirectHLSPlaylist.rewrite(remote.data, baseURL: remote.url) { try register($0) }
            return Self.reply(local, type: "application/vnd.apple.mpegurl", range: range, head: isHead)
        }
        let type: String
        switch url.pathExtension.lowercased() {
        case "vtt": type = "text/vtt"
        case "m4s", "mp4": type = "video/mp4"
        case "aac": type = "audio/aac"
        default: type = "video/mp2t"
        }
        return Self.mediaResponse(remote, type: type, range: range, head: isHead)
    }

    static func mediaResponse(_ remote: HTTPResponseDTO, type: String, range: String?, head: Bool) -> Data {
        if remote.statusCode == 206 {
            // An upstream subrange is already sliced. Never slice it again or proxy
            // arbitrary origin headers back to the player.
            guard let range, let value = remote.mediaHeader("Content-Range")?.lowercased(),
                  let match = value.wholeMatch(of: #/bytes ([0-9]+)-([0-9]+)/([0-9]+)/#),
                  let total = Int(match.3), let slice = byteRange(range, length: total),
                  Int(match.1) == slice.lowerBound, Int(match.2) == slice.upperBound - 1,
                  head || remote.data.count == slice.count else { return failure("502 Bad Gateway") }
            return packet(remote.data, type: type, total: total, slice: slice, head: head)
        }
        guard remote.statusCode == 200 else { return failure("502 Bad Gateway") }
        if head, let total = remote.mediaHeader("Content-Length").flatMap({ Int($0) }), total > 0 {
            return packet(Data(), type: type, total: total, slice: nil, head: true)
        }
        // A server can ignore Range on a small TS. Use the bounded full response.
        return reply(remote.data, type: type, range: range, head: head)
    }

    private static func reply(_ data: Data, type: String, range: String?, head: Bool) -> Data {
        guard !data.isEmpty else { return failure("502 Bad Gateway") }
        if let range {
            guard let slice = byteRange(range, length: data.count) else {
                return failure("416 Range Not Satisfiable", extra: "Content-Range: bytes */\(data.count)\r\n")
            }
            return packet(data[slice], type: type, total: data.count, slice: slice, head: head)
        }
        return packet(data, type: type, total: data.count, slice: nil, head: head)
    }

    private static func packet(_ data: Data, type: String, total: Int, slice: Range<Int>?, head: Bool) -> Data {
        let status = slice == nil ? "200 OK" : "206 Partial Content"
        var header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nAccept-Ranges: bytes\r\n"
        if let slice { header += "Content-Range: bytes \(slice.lowerBound)-\(slice.upperBound - 1)/\(total)\r\n" }
        header += "Content-Length: \(slice?.count ?? total)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        var reply = Data(header.utf8)
        if !head { reply.append(data) }
        return reply
    }

    static func byteRange(_ header: String, length: Int) -> Range<Int>? {
        guard length > 0, header.hasPrefix("bytes=") else { return nil }
        let pair = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard pair.count == 2, pair.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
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
