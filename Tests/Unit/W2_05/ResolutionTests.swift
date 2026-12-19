import Foundation
import XCTest
@testable import AniShelf

private actor ResolutionClient: SiteHTTPClientProtocol {
    private let responses: [HTTPResponseDTO]
    private(set) var requests: [URLRequest] = []

    init(_ responses: HTTPResponseDTO...) {
        self.responses = responses
    }

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        requests.append(request)
        guard request.httpMethod == "GET", let url = request.url,
              let response = responses.first(where: { $0.url == url }) else {
            throw URLError(.badServerResponse)
        }
        return response
    }

    func resolver() async -> any MediaResolving {
        let registry = SourceRegistry()
        await registry.register(GiriSource(client: self))
        return MediaResolver(registry: registry, validator: MediaValidator(client: self))
    }
}

private enum GiriMedia {
    static let base = URL(string: "https://akua.girigirilove.com/27203/cht/01/")!
    static let vod = """
    #EXTM3U
    #EXT-X-VERSION:3
    #EXT-X-TARGETDURATION:6
    #EXT-X-MEDIA-SEQUENCE:0
    #EXT-X-PLAYLIST-TYPE:VOD
    #EXTINF:6.000,
    0000.ts
    #EXTINF:4.500,
    0001.ts
    #EXT-X-ENDLIST
    """

    static func episode(_ path: String = "playlist.m3u8") -> SourceEpisodeReference {
        SourceEpisodeReference(sourceID: "girigirilove", sourceAnimeID: "27203", routeID: "0:cht",
                               episodeID: "0:01", episodeNumber: 1, title: "01",
                               rawURL: base.appendingPathComponent(path).absoluteString, isDirectMedia: true)
    }

    static func playlist(_ text: String, path: String = "playlist.m3u8") -> HTTPResponseDTO {
        HTTPResponseDTO(statusCode: 200, url: base.appendingPathComponent(path),
                        headers: ["Content-Type": "application/vnd.apple.mpegurl; charset=utf-8"],
                        data: Data(text.utf8))
    }

    static func sample(_ path: String, type: String, data: Data) -> HTTPResponseDTO {
        HTTPResponseDTO(statusCode: 206, url: base.appendingPathComponent(path),
                        headers: ["Content-Type": type, "Content-Length": "32", "content-range": "bytes 0-31/4096"],
                        data: data)
    }

    static func segment(_ path: String = "0000.ts") -> HTTPResponseDTO {
        sample(path, type: "video/mp2t", data: Data([0x47, 0x40, 0x00, 0x10]) + Data(repeating: 0, count: 28))
    }
}

final class ResolutionTests: XCTestCase {
    func testGiriTSVODProbesOnlyFirstSegmentAndAllowsOffline() async throws {
        let playlist = GiriMedia.playlist(GiriMedia.vod)
        let segment = GiriMedia.segment()
        let client = ResolutionClient(playlist, segment)
        let resolver = await client.resolver()
        let episode = GiriMedia.episode()
        let ticket = try await resolver.resolve(episode: episode, intent: .offlineDownload)

        XCTAssertEqual(ticket.episodeRef, episode)
        XCTAssertEqual(ticket.url, playlist.url)
        XCTAssertEqual(ticket.kind, .hls)
        XCTAssertEqual(ticket.offlineCapability, .nativeHLS)
        let requests = await client.requests
        XCTAssertEqual(requests.compactMap(\.url), [playlist.url, segment.url])
        XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Range"))
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Range"), "bytes=0-31")
    }

    func testMasterPrefersHighestBitrate1080pAndResolvesRelativeSegment() async throws {
        let master = GiriMedia.playlist("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=9000000,RESOLUTION=3840x2160
        uhd/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1920x1080
        low/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4500000,CODECS="avc1.640028,mp4a.40.2",RESOLUTION=1920x1080
        high/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=1280x720
        hd/index.m3u8
        """)
        let variant = GiriMedia.playlist(GiriMedia.vod, path: "high/index.m3u8")
        let segment = GiriMedia.segment("high/0000.ts")
        let client = ResolutionClient(master, variant, segment)
        let resolver = await client.resolver()
        let ticket = try await resolver.resolve(episode: GiriMedia.episode(), intent: .offlineDownload)

        XCTAssertEqual(ticket.url, master.url)
        XCTAssertEqual(ticket.offlineCapability, .nativeHLS)
        let requests = await client.requests
        XCTAssertEqual(requests.compactMap(\.url), [master.url, variant.url, segment.url])
    }

    func testLivePlaylistRejectsOfflineWithoutProbingSegment() async throws {
        let live = GiriMedia.playlist("""
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:42
        #EXTINF:6,
        0042.ts
        """)
        try await assertPreviewOnly(live)
    }

    func testFairPlayRejectsOfflineEvenAfterKeyIsCleared() async throws {
        let protected = GiriMedia.playlist("""
        #EXTM3U
        #EXT-X-TARGETDURATION:6
        #EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://asset",KEYFORMAT="com.apple.streamingkeydelivery"
        #EXTINF:6,
        0000.ts
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:6,
        0001.ts
        #EXT-X-ENDLIST
        """)
        try await assertPreviewOnly(protected)
    }

    func testFairPlaySessionKeyStopsBeforeVariantRequest() async throws {
        let master = GiriMedia.playlist("""
        #EXTM3U
        #EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,URI="skd://asset",KEYFORMAT="com.apple.streamingkeydelivery"
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1920x1080
        high/index.m3u8
        """)
        try await assertPreviewOnly(master)
    }

    private func assertPreviewOnly(_ playlist: HTTPResponseDTO) async throws {
        let client = ResolutionClient(playlist)
        let resolver = await client.resolver()
        let episode = GiriMedia.episode()
        let preview = try await resolver.resolve(episode: episode, intent: .preview)
        XCTAssertEqual(preview.offlineCapability, .unsupported)
        do {
            _ = try await resolver.resolve(episode: episode, intent: .offlineDownload)
            XCTFail("Expected offline download to be rejected")
        } catch AppError.offlineNotSupported { }
        let requests = await client.requests
        XCTAssertEqual(requests.compactMap(\.url), [playlist.url, playlist.url])
    }

    func testHTMLChallengeDisguisedAsM3U8RequiresVerification() async throws {
        let challenge = GiriMedia.playlist("\u{FEFF}  <!DOCTYPE html><html>Verify</html>")
        let client = ResolutionClient(challenge)
        let resolver = await client.resolver()
        let episode = GiriMedia.episode()
        do {
            _ = try await resolver.resolve(episode: episode, intent: .offlineDownload)
            XCTFail("Expected verification instead of a media ticket")
        } catch let error as AppError {
            XCTAssertEqual(error, .verificationRequired(sourceID: episode.sourceID, url: challenge.url))
        }
    }

    func testMP4FtypWithByteRangeAllowsDirectFile() async throws {
        let data = Data([0, 0, 0, 32]) + Data("ftypisom\0\0\0\0isomiso2avc1mp41".utf8)
        let sample = GiriMedia.sample("episode.mp4", type: "video/mp4", data: data)
        let client = ResolutionClient(sample)
        let resolver = await client.resolver()
        let ticket = try await resolver.resolve(episode: GiriMedia.episode("episode.mp4"), intent: .offlineDownload)

        XCTAssertEqual(ticket.kind, .mp4)
        XCTAssertEqual(ticket.offlineCapability, .directFile)
        let requests = await client.requests
        XCTAssertEqual(requests.compactMap(\.url), [sample.url])
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Range"), "bytes=0-31")
    }

    func testMP4RejectsMissingFtypAndAVIFBrandDespiteVideoMIME() async throws {
        for signature in ["freeisom", "ftypavif"] {
            let data = Data([0, 0, 0, 32]) + Data(signature.utf8) + Data(repeating: 0, count: 20)
            let client = ResolutionClient(GiriMedia.sample("episode.mp4", type: "video/mp4", data: data))
            let resolver = await client.resolver()
            do {
                _ = try await resolver.resolve(episode: GiriMedia.episode("episode.mp4"), intent: .preview)
                XCTFail("Unexpected MP4 signature accepted: \(signature)")
            } catch AppError.unsupportedMedia { }
        }
    }
}
