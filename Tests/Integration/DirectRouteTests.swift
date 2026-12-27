import CoreGraphics
import Foundation
import XCTest
@testable import AniShelf

final class DirectRouteTests: XCTestCase {
    private let reference = SourceAnimeReference(sourceID: "lzizy", sourceAnimeID: "42", detailURL: nil)

    @MainActor
    func testTwoCDNsAndAnonymousDefaultKeepSeparateDownloadSessionsAcrossRestore() async throws {
        let http = RouteHTTP()
        let registry = SourceRegistry(client: http)
        let lzi = LziSource(client: http)
        await registry.register(lzi)
        await registry.register(GiriSource(client: http))
        let resolver = MediaResolver(registry: registry, validator: MediaValidator(client: http))
        let detail = try await lzi.detail(reference: reference)
        let route = try XCTUnwrap(detail.routes.first { $0.name == "lzm3u8" })
        XCTAssertEqual(route.episodes.map(\.rawURL), ["https://v.lzcdn31.com/a/index.m3u8", "https://v.lzv40.com/b/index.m3u8"])

        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = CoverCache(paths: LibraryPaths(library: root), client: http)
        let poster = try await cache.image(remoteURL: XCTUnwrap(detail.coverURL))
        XCTAssertEqual(poster.width, 1)
        let catalog = await http.takeURLs()
        XCTAssertEqual(catalog, ["https://lzizy.net/api.php/provide/vod/?ac=detail&ids=42", "https://p.lzp261224.com/42.png"])

        let standard = RouteEngine(), direct = RouteEngine()
        let downloads = RoutedHLSDownloads(standard: standard, direct: direct)
        let giri = SourceEpisodeReference(sourceID: "girigirilove", sourceAnimeID: "7", routeID: "0:cht",
            episodeID: "0:1", episodeNumber: 1, title: "01", rawURL: "https://akua.girigirilove.com/c/index.m3u8", isDirectMedia: true)
        var handles: [TransferHandle] = []
        for episode in route.episodes + [giri] {
            let url = try XCTUnwrap(URL(string: episode.rawURL))
            let base = url.deletingLastPathComponent()
            for intent in [MediaIntent.preview, .offlineDownload] {
                let ticket = try await resolver.resolve(episode: episode, intent: intent)
                XCTAssertEqual(ticket.episodeRef, episode)
                XCTAssertEqual(ticket.url, url)
                XCTAssertEqual(ticket.kind, .hls)
                XCTAssertEqual(ticket.offlineCapability, .nativeHLS)
                XCTAssertEqual(ticket.directManifests?.count, episode.sourceID == "lzizy" ? 2 : nil)
                XCTAssertNil(ticket.sessionScope)
                XCTAssertNil(ticket.requestPolicy.cookieScope)
                XCTAssertEqual(ticket.requestPolicy.prefersDirect, episode.sourceID == "lzizy")
                let probes = await http.takeURLs()
                XCTAssertEqual(probes, ["index.m3u8", "hd/vod.m3u8", "hd/first.ts"].map { base.appending(path: $0).absoluteString })
                guard intent == .offlineDownload else { continue }
                let request = DownloadRequest(jobID: UUID(), canonicalAnimeID: "fixture", animeTitle: detail.title,
                    coverURL: nil, sourceID: episode.sourceID, sourceName: episode.sourceID, routeID: episode.routeID,
                    routeName: episode.routeID, episodeRef: episode, createdAt: Date())
                let handle = try await downloads.start(request: request, ticket: ticket)
                XCTAssertEqual(handle.id, request.jobID)
                try await downloads.pause(handle)
                handles.append(handle)
            }
        }
        // Both sessions number their tasks from 1. A fresh router must recover ownership by job ID.
        let restored = RoutedHLSDownloads(standard: standard, direct: direct)
        let tasks = try await restored.restoreTransfers()
        XCTAssertEqual(Set(tasks.values), Set(handles))
        for handle in handles {
            try await restored.resume(handle)
            try await restored.cancel(handle)
        }
        let bypass = await direct.operations
        let normal = await standard.operations
        XCTAssertEqual(bypass, ["start:a", "pause:a", "start:b", "pause:b", "resume:a", "cancel:a", "resume:b", "cancel:b"])
        XCTAssertEqual(normal, ["start:c", "pause:c", "resume:c", "cancel:c"])
    }

    @MainActor
    func testPublicCatalogAndMediaRefusalsNeverBecomeLoginOrVerification() async throws {
        for status in [403, 200, 404] {
            let expected: AppError = status == 404 ? .sourceUnavailable(sourceID: "lzizy", reason: "notFound")
                                                   : .permissionDenied(sourceID: "lzizy")
            for stage in ["vod", "index.m3u8", "vod.m3u8", "first.ts"] {
                let http = RouteHTTP(reject: stage, status: status)
                let source = LziSource(client: http)
                let registry = SourceRegistry(client: http)
                await registry.register(source)
                let resolver = MediaResolver(registry: registry, validator: MediaValidator(client: http))
                for intent in [MediaIntent.preview, .offlineDownload] {
                    do {
                        let detail = try await source.detail(reference: reference)
                        let episode = try XCTUnwrap(detail.routes.first?.episodes.first)
                        _ = try await resolver.resolve(episode: episode, intent: intent)
                        XCTFail("Accepted \(status) at \(stage) for \(intent)")
                    } catch let error as AppError {
                        XCTAssertEqual(error, expected, "\(stage), \(status), \(intent)")
                    }
                }
            }
        }
    }
}

private actor RouteHTTP: SiteHTTPClientProtocol {
    private let reject: String?
    private let status: Int
    private var urls: [String] = []
    init(reject: String? = nil, status: Int = 200) { self.reject = reject; self.status = status }
    func takeURLs() -> [String] {
        defer { urls.removeAll() }
        return urls
    }

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        let url = try XCTUnwrap(request.url)
        let host = try XCTUnwrap(url.host)
        urls.append(url.absoluteString)
        XCTAssertEqual(policy.allowedHosts, [host])
        XCTAssertEqual(policy.prefersDirect, host != "akua.girigirilove.com")
        XCTAssertNil(policy.cookieScope)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        func reply(_ type: String, _ data: Data, _ code: Int = 200) -> HTTPResponseDTO {
            HTTPResponseDTO(statusCode: code, url: url, headers: ["Content-Type": type], data: data)
        }
        if url.lastPathComponent == reject {
            // Exercise status alone, a disguised HTML block, and 404 taking precedence over HTML.
            if status == 403 { return reply("text/plain", Data("denied".utf8), status) }
            return reply(status == 200 ? "application/octet-stream" : "text/html", Data("<html>blocked</html>".utf8), status)
        }
        switch url.lastPathComponent {
        case "vod":
            let body = #"""
            {"code":1,"list":[{"vod_id":42,"vod_name":"Fixture","vod_pic":"https://p.lzp261224.com/42.png",
             "vod_play_from":"lzm3u8","vod_play_url":"01$https://v.lzcdn31.com/a/index.m3u8#02$https://v.lzv40.com/b/index.m3u8"}]}
            """#
            return reply("application/json", Data(body.utf8))
        case "42.png":
            let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMoCPgHAALyAb9/80KEAAAAAElFTkSuQmCC"
            return reply("image/png", try XCTUnwrap(Data(base64Encoded: png)))
        case "index.m3u8":
            return reply("application/vnd.apple.mpegurl", Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nhd/vod.m3u8".utf8))
        case "vod.m3u8":
            let vod = "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:6,\nfirst.ts\n#EXTINF:6,\nnext.ts\n#EXT-X-ENDLIST"
            return reply("application/vnd.apple.mpegurl", Data(vod.utf8))
        case "first.ts":
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-31")
            return reply("video/mp2t", Data([0x47]) + Data(repeating: 0, count: 31), 206)
        default: throw URLError(.badURL)
        }
    }
}

private actor RouteEngine: BackgroundTransferEngine {
    nonisolated let kind = OfflineAssetType.nativeHLS
    private var tasks: [UUID: TransferHandle] = [:]
    private var names: [UUID: String] = [:]
    private(set) var operations: [String] = []

    func start(request: DownloadRequest, ticket: MediaTicket) -> TransferHandle {
        let handle = TransferHandle(id: request.jobID, engineKind: kind, systemTaskIdentifier: tasks.count + 1, createdAt: Date())
        tasks[handle.id] = handle
        names[handle.id] = ticket.url.deletingLastPathComponent().lastPathComponent
        record("start", handle)
        return handle
    }
    private func record(_ action: String, _ handle: TransferHandle) {
        XCTAssertEqual(tasks[handle.id], handle)
        operations.append(action + ":" + (names[handle.id] ?? "unknown"))
    }
    func pause(_ handle: TransferHandle) { record("pause", handle) }
    func resume(_ handle: TransferHandle) { record("resume", handle) }
    func cancel(_ handle: TransferHandle) { record("cancel", handle); tasks[handle.id] = nil }
    func restoreTransfers() -> [UUID: TransferHandle] { tasks }
    func events() -> AsyncStream<TransferEvent> { AsyncStream { $0.finish() } }
    func handleBackgroundSessionEvents(identifier: String, completionHandler: @escaping @MainActor @Sendable () -> Void) async {
        await completionHandler()
    }
}
