import Foundation
import XCTest
@testable import AniShelf

final class LziSourceTests: XCTestCase {
    // Shortened fixture URLs, no live requests or expiring CDN signatures.
    private static let detail = #"""
    {"code":1,"page":1,"pagecount":1,"total":1,"list":[{
      "vod_id":159554,"vod_name":"学生会也有洞！","vod_pic":"/covers/159554.jpg",
      "vod_remarks":"更新至02集","vod_year":"2026","type_name":"日韩动漫",
      "vod_content":"<p>脑洞学生会</p>","vod_play_from":"liangzi$$$lzm3u8",
      "vod_play_url":"第01集$https://v.lzcdn31.com/share/abc#第02集$https://v.lzcdn31.com/share/def$$$第01集$https://v.lzcdn31.com/abc/index.m3u8#第02集$https://v.lzcdn31.com/def/index.m3u8"
    }]}
    """#

    func testSearchAndPaginationKeepAnimeAheadOfCommentary() async throws {
        let first = #"""
        {"code":"1","page":"1","pagecount":"2","total":"3","list":[
          {"vod_id":7,"vod_name":"脑洞学生会[电影解说]"},
          {"vod_id":"159554","vod_name":"学生会也有洞！","vod_year":2026,"type_name":"日韩动漫",
           "vod_pic":"/covers/159554.jpg","vod_remarks":"更新至02集"}
        ]}
        """#
        let last = #"""
        {"page":2,"pagecount":2,"total":3,"list":[{"vod_id":8,"vod_name":"脑洞学生会 剧场版"}]}
        """#
        let client = MockClient([first, last])
        let source = LziSource(client: client)
        let page = try await source.search(query: "脑洞学生会", cursor: nil)
        XCTAssertEqual(page.sourceID, "lzizy")
        XCTAssertEqual(page.items.map(\.title), ["学生会也有洞！", "脑洞学生会[电影解说]"])
        let hit = try XCTUnwrap(page.items.first)
        XCTAssertEqual(hit.reference, SourceAnimeReference(sourceID: "lzizy", sourceAnimeID: "159554", detailURL: nil))
        XCTAssertEqual(hit.year, 2026)
        XCTAssertEqual(hit.remarks, "更新至02集")
        XCTAssertEqual(hit.coverURL?.absoluteString, "https://lzizy.net/covers/159554.jpg")
        XCTAssertEqual(page.totalCount, 3)
        let next = try XCTUnwrap(page.nextCursor)
        XCTAssertEqual(next, SearchCursor(offset: 2, page: 2, token: nil))
        let end = try await source.search(query: "脑洞学生会", cursor: next)
        XCTAssertEqual(end.items.first?.workKind, .movie)
        XCTAssertNil(end.nextCursor)

        let calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        for (index, call) in calls.enumerated() {
            let url = try XCTUnwrap(call.request.url)
            XCTAssertEqual(url.absoluteString.components(separatedBy: "?").first, "https://lzizy.net/api.php/provide/vod/")
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [
                URLQueryItem(name: "ac", value: "detail"), URLQueryItem(name: "wd", value: "脑洞学生会"),
                URLQueryItem(name: "pg", value: String(index + 1))
            ])
            XCTAssertEqual(call.request.httpMethod, "GET")
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "Accept"), "application/json")
            XCTAssertEqual(call.request.value(forHTTPHeaderField: "Referer"), "https://lzizy.net/")
            XCTAssertEqual(call.policy.referer?.absoluteString, "https://lzizy.net/")
            XCTAssertEqual(call.policy.allowedHosts, ["lzizy.net"])
            XCTAssertTrue(call.policy.prefersDirect)
            XCTAssertNil(call.policy.cookieScope)
        }
    }

    func testDetailPairsBeforeSortingAndReturnsNativeHLSCandidateOrWebOnly() async throws {
        let client = MockClient([Self.detail])
        let source = LziSource(client: client)
        let reference = SourceAnimeReference(sourceID: "lzizy", sourceAnimeID: "159554", detailURL: nil)
        let detail = try await source.detail(reference: reference)
        XCTAssertEqual(detail.reference, reference)
        XCTAssertEqual(detail.title, "学生会也有洞！")
        XCTAssertEqual(detail.synopsis, "脑洞学生会")
        XCTAssertEqual(detail.routes.map(\.name), ["lzm3u8", "liangzi"])
        let direct = try XCTUnwrap(detail.routes.first)
        let share = try XCTUnwrap(detail.routes.last)
        XCTAssertFalse(direct.isWebShareOnly)
        XCTAssertTrue(share.isWebShareOnly)
        for route in [direct, share] {
            XCTAssertEqual(route.episodes.map(\.episodeNumber), [1, 2])
            XCTAssertTrue(route.episodes.allSatisfy { $0.routeID == route.id && $0.sourceAnimeID == "159554" })
        }
        XCTAssertEqual(direct.episodes.map(\.isDirectMedia), [true, true])
        XCTAssertEqual(share.episodes.map(\.isDirectMedia), [false, false])
        XCTAssertEqual(direct.episodes.map(\.rawURL), ["https://v.lzcdn31.com/abc/index.m3u8", "https://v.lzcdn31.com/def/index.m3u8"])
        XCTAssertEqual(share.episodes.map(\.rawURL), ["https://v.lzcdn31.com/share/abc", "https://v.lzcdn31.com/share/def"])
        let web = try await source.resolve(episode: XCTUnwrap(share.episodes.first), intent: .offlineDownload)
        XCTAssertEqual(web.kind, .webOnly)
        XCTAssertEqual(web.offlineCapability, .webOnly)
        XCTAssertEqual(web.url.absoluteString, "https://v.lzcdn31.com/share/abc")
        let hls = try await source.resolve(episode: XCTUnwrap(direct.episodes.first), intent: .offlineDownload)
        XCTAssertEqual(hls.kind, .hls)
        XCTAssertEqual(hls.offlineCapability, .nativeHLS)
        XCTAssertEqual(hls.url.absoluteString, "https://v.lzcdn31.com/abc/index.m3u8")
        XCTAssertEqual(hls.requestPolicy.allowedHosts, ["v.lzcdn31.com"])
        XCTAssertTrue(hls.requestPolicy.prefersDirect)
        XCTAssertNil(hls.sessionScope)
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.request.url?.absoluteString, "https://lzizy.net/api.php/provide/vod/?ac=detail&ids=159554")
    }

    func testShareLabelAndSharePathEachOverrideMediaSuffix() async throws {
        let fixture = Self.detail
            .replacingOccurrences(of: "/share/abc", with: "/abc/index.m3u8")
            .replacingOccurrences(of: "/def/index.m3u8", with: "/share/def/index.m3u8")
        let source = LziSource(client: MockClient([fixture]))
        let reference = SourceAnimeReference(sourceID: "lzizy", sourceAnimeID: "159554", detailURL: nil)
        let detail = try await source.detail(reference: reference)
        let share = try XCTUnwrap(detail.routes.last)
        XCTAssertTrue(share.isWebShareOnly)
        let byName = try XCTUnwrap(share.episodes.first)
        let byPath = try XCTUnwrap(detail.routes.first?.episodes.last)
        for episode in [byName, byPath] {
            XCTAssertFalse(episode.isDirectMedia)
            let ticket = try await source.resolve(episode: episode, intent: .offlineDownload)
            XCTAssertEqual(ticket.kind, .webOnly)
            XCTAssertEqual(ticket.offlineCapability, .webOnly)
        }
    }

    func testCustomDomainsAndEmptyPageStop() async throws {
        var descriptor = LziSource.defaultDescriptor
        descriptor.baseURL = try XCTUnwrap(URL(string: "https://site.example.org"))
        descriptor.apiBaseURL = try XCTUnwrap(URL(string: "https://api.example.org"))
        descriptor.allowedHosts = ["site.example.org", "api.example.org"]
        let client = MockClient([#"{"page":1,"pagecount":4,"total":9,"list":[]}"#])
        let source = LziSource(descriptor: descriptor, client: client)
        let page = try await source.search(query: "A+B&C", cursor: nil)
        XCTAssertNil(page.nextCursor)
        let calls = await client.calls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.request.url?.absoluteString, "https://api.example.org/api.php/provide/vod/?ac=detail&wd=A%2BB%26C&pg=1")
        XCTAssertEqual(call.policy.referer?.absoluteString, "https://site.example.org/")
        XCTAssertEqual(call.policy.allowedHosts, descriptor.allowedHosts)
    }

    func testDetailRejectsDifferentVodID() async throws {
        let source = LziSource(client: MockClient([Self.detail]))
        let reference = SourceAnimeReference(sourceID: "lzizy", sourceAnimeID: "42", detailURL: nil)
        do {
            _ = try await source.detail(reference: reference)
            XCTFail("Must not attach another title's playlist to the requested ID")
        } catch AppError.invalidSourceResponse(let sourceID, _) {
            XCTAssertEqual(sourceID, "lzizy")
        }
    }

    func testPlaylistCannotAuthorizeAnotherMediaHost() async throws {
        let fixture = Self.detail.replacingOccurrences(of: "v.lzcdn31.com/abc/", with: "outside.example.org/abc/")
        let source = LziSource(client: MockClient([fixture]))
        let reference = SourceAnimeReference(sourceID: "lzizy", sourceAnimeID: "159554", detailURL: nil)
        let detail = try await source.detail(reference: reference)
        let episode = try XCTUnwrap(detail.routes.first?.episodes.first)
        do {
            _ = try await source.resolve(episode: episode, intent: .offlineDownload)
            XCTFail("A media suffix does not authorize a new host")
        } catch AppError.ruleRejected { }
    }

    private actor MockClient: SiteHTTPClientProtocol {
        struct Call: Sendable {
            let request: URLRequest
            let policy: RequestPolicy
        }

        private let responses: [String]
        private(set) var calls: [Call] = []

        init(_ responses: [String]) { self.responses = responses }

        func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
            guard let url = request.url, calls.count < responses.count else { throw AppError.networkUnavailable }
            let body = responses[calls.count]
            calls.append(Call(request: request, policy: policy))
            return HTTPResponseDTO(statusCode: 200, url: url, headers: [:], data: Data(body.utf8))
        }
    }
}
