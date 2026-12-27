import Foundation
import XCTest
@testable import AniShelf

final class DirectHLSRelayTests: XCTestCase {
    func testRangeBounds() {
        XCTAssertEqual(DirectHLSRelay.byteRange("bytes=2-3", length: 10), 2..<4)
        XCTAssertEqual(DirectHLSRelay.byteRange("bytes=5-", length: 10), 5..<10)
        XCTAssertEqual(DirectHLSRelay.byteRange("bytes=-40", length: 10), 0..<10)
        XCTAssertNil(DirectHLSRelay.byteRange("bytes=10-12", length: 10))
        XCTAssertNil(DirectHLSRelay.byteRange("bytes=1-3,4-5", length: 10))
    }

    @MainActor
    func testPlayerCanFollowLocalMasterVariantAndRangeButCannotChooseAURL() async throws {
        let mock = IntegrationHTTP { request, policy in
            let url = try XCTUnwrap(request.url)
            XCTAssertTrue(policy.prefersDirect)
            XCTAssertEqual(url.host, "v.lzv40.com")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            let data: Data
            switch url.path {
            case "/index.m3u8": data = Data("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000\n/v/playlist.m3u8\n".utf8)
            case "/v/playlist.m3u8": data = Data("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:5,\n001.ts\n#EXT-X-ENDLIST\n".utf8)
            case "/v/001.ts":
                if let range = request.value(forHTTPHeaderField: "Range"), range == "bytes=65536-196607" {
                    return HTTPResponseDTO(statusCode: 206, url: url,
                        headers: ["Content-Range": "bytes 65536-196607/104857600"], data: Data(repeating: 0x47, count: 131072))
                }
                XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=1-2")
                data = Data([0x47, 0x40, 0, 0x10])
            default: throw URLError(.badURL)
            }
            return HTTPResponseDTO(statusCode: 200, url: url, headers: [:], data: data)
        }
        let episode = SourceEpisodeReference(sourceID: "lzizy", sourceAnimeID: "1", routeID: "0:lzm3u8",
            episodeID: "01", episodeNumber: 1, title: "第1集", rawURL: "https://v.lzv40.com/index.m3u8", isDirectMedia: true)
        let candidate = try await LziSource(client: mock).resolve(episode: episode, intent: .preview)
        let relay = try DirectHLSRelay(ticket: candidate, upstream: mock)
        var local = try await relay.start()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.preferDirectConnection()
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        for _ in 0..<2 {
            XCTAssertEqual(local.host, "127.0.0.1")
            let (data, response) = try await session.data(from: local)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let text = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(text.contains("lzv40"))
            let child = try XCTUnwrap(text.split(whereSeparator: \.isNewline).first { !$0.hasPrefix("#") })
            local = try XCTUnwrap(URL(string: String(child)))
        }
        var request = URLRequest(url: local)
        request.setValue("bytes=1-2", forHTTPHeaderField: "Range")
        let (slice, response) = try await session.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(slice, Data([0x40, 0]))
        request.setValue("bytes=65536-196607", forHTTPHeaderField: "Range")
        let (partial, large) = try await session.data(for: request)
        XCTAssertEqual((large as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual((large as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"), "bytes 65536-196607/104857600")
        XCTAssertEqual(partial.count, 131072)
        let (_, blocked) = try await session.data(from: local.deletingLastPathComponent().appending(path: "other.ts"))
        XCTAssertEqual((blocked as? HTTPURLResponse)?.statusCode, 404)
        await relay.stop()
    }
}
