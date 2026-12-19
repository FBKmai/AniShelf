import Foundation
import XCTest
@testable import AniShelf

final class CyfzSourceTests: XCTestCase {
    private var descriptor: SourceDescriptor {
        var result = CyfzSource.defaultDescriptor
        result.baseURL = URL(string: "https://mirror.example.org/site")!
        result.allowedHosts = ["mirror.example.org", "cdn.example.org"]
        return result
    }

    private var reference: SourceAnimeReference {
        SourceAnimeReference(sourceID: "cyfz", sourceAnimeID: "0042", detailURL: nil)
    }

    private var episode: SourceEpisodeReference {
        SourceEpisodeReference(sourceID: "cyfz", sourceAnimeID: "0042", routeID: "a", episodeID: "1",
                               episodeNumber: 1, title: "第1集", rawURL: "/watch/1.html", isDirectMedia: false)
    }

    func testSuggestUsesCurrentDomainAndEscapesPHPQuery() async throws {
        let client = FixtureClient(#"""
        {"code":1,"total":"2","list":[
          {"id":"0042","name":"星海 第二季","pic":"/images/a.jpg"},
          {"id":7,"name":"剧场版 星海","pic":"https://other.example.org/b.jpg"}
        ]}
        """#)
        let source = CyfzSource(descriptor: descriptor, client: client)
        let result = try await source.search(query: "星海 +&?#", cursor: nil)
        let calls = await client.calls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(call.request.httpMethod, "GET")
        XCTAssertEqual(call.policy.allowedHosts, descriptor.allowedHosts)
        let url = try XCTUnwrap(call.request.url)
        XCTAssertEqual(url.host, "mirror.example.org")
        XCTAssertEqual(url.path, "/site/index.php/ajax/suggest")
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertTrue(components.percentEncodedQuery?.contains("%2B") == true)
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "mid", value: "1"),
                                               URLQueryItem(name: "wd", value: "星海 +&?#"),
                                               URLQueryItem(name: "limit", value: "30")])
        XCTAssertEqual(result.sourceID, "cyfz")
        XCTAssertEqual(result.items.map(\.reference.sourceAnimeID), ["0042", "7"])
        XCTAssertEqual(result.items.map(\.title), ["星海 第二季", "剧场版 星海"])
        XCTAssertEqual(result.items.first?.seasonNumber, 2)
        XCTAssertEqual(result.items.first?.reference.detailURL?.absoluteString,
                       "https://mirror.example.org/site/index.php/vod/detail/id/0042.html")
        XCTAssertEqual(result.items.first?.coverURL?.absoluteString, "https://mirror.example.org/images/a.jpg")
        XCTAssertNil(result.items.last?.coverURL)
        XCTAssertEqual(result.totalCount, 2)
        XCTAssertNil(result.nextCursor)
    }

    func testDetailPreservesRouteSlotsAndRejectsUnsafeEpisodeLinks() async throws {
        let client = FixtureClient(#"""
        <h1 class="page-title">星海 第二季</h1>
        <div class="module-item-pic"><img src="/blank.gif" data-original="/poster.jpg"></div>
        <div class="module-info-introduction-content"><p>一段<b>旅程</b> &amp; 归途</p></div>
        <div class="module-tab-item"><span>原声</span><small>2</small></div>
        <div class="module-tab-item">空线路</div><div class="module-tab-item">配音</div>
        <div class="module-play-list"><div class="module-play-list-content">
          <a href="/watch/1.html"><span>第01集</span></a><a href="/watch/2.html">EP02</a>
          <a href="javascript:void(0)">更多</a><a href="https://outside.example.org/watch">广告</a>
        </div></div>
        <div class="module-play-list"><a href="#">无</a></div>
        <div class="module-play-list"><a href="/dub/1.html">第01集</a></div>
        """#)
        let detail = try await CyfzSource(descriptor: descriptor, client: client).detail(reference: reference)
        let calls = await client.calls
        XCTAssertEqual(calls.first?.request.url?.absoluteString,
                       "https://mirror.example.org/site/index.php/vod/detail/id/0042.html")
        XCTAssertEqual(detail.title, "星海 第二季")
        XCTAssertEqual(detail.synopsis, "一段旅程 & 归途")
        XCTAssertEqual(detail.coverURL?.absoluteString, "https://mirror.example.org/poster.jpg")
        XCTAssertEqual(detail.routes.map(\.name), ["原声", "配音"])
        let first = try XCTUnwrap(detail.routes.first)
        XCTAssertEqual(first.episodes.map(\.episodeNumber), [1, 2])
        XCTAssertEqual(first.episodes.first?.rawURL, "https://mirror.example.org/watch/1.html")
        XCTAssertEqual(first.episodes.first?.sourceAnimeID, reference.sourceAnimeID)
        XCTAssertEqual(first.episodes.first?.routeID, first.id)
        XCTAssertEqual(first.episodes.first?.isDirectMedia, false)
        XCTAssertNotEqual(first.episodes.first?.id, detail.routes.last?.episodes.first?.id)
    }

    func testPlayerModesPreserveSignedQueriesAndProvideCorrectOfflineCapability() async throws {
        let encoded = "https%3A%2F%2Fcdn.example.org%2Fv.M3U8%3Fsig%3DA%252FB%2BC"
        let hls = "https://cdn.example.org/v.M3U8?sig=A%2FB+C"
        let mp4 = "https://cdn.example.org/movie.mp4"
        let cases: [(String, String, String, MediaKind, OfflineCapability)] = [
            ("0", mp4, mp4, .mp4, .directFile),
            (#""1""#, encoded, hls, .hls, .nativeHLS),
            ("2", Data(encoded.utf8).base64EncodedString(), hls, .hls, .nativeHLS)
        ]
        for (mode, value, expected, kind, offline) in cases {
            let client = FixtureClient(#"<script>var player_aaaa={"encrypt":\#(mode),"url":"\#(value)"};</script>"#)
            let source = CyfzSource(descriptor: descriptor, client: client)
            let ticket = try await source.resolve(episode: episode, intent: .offlineDownload)
            let calls = await client.calls
            XCTAssertEqual(calls.first?.request.url?.absoluteString, "https://mirror.example.org/watch/1.html")
            XCTAssertEqual(ticket.requestPolicy.referer, calls.first?.request.url)
            XCTAssertEqual(ticket.requestPolicy.allowedHosts, descriptor.allowedHosts)
            XCTAssertEqual(ticket.kind, kind)
            XCTAssertEqual(ticket.offlineCapability, offline)
            XCTAssertEqual(ticket.url.absoluteString, expected)
            XCTAssertEqual(ticket.episodeRef, episode)
        }
    }

    func testInteractiveOrUntrustedPlayerNeverClaimsOfflineSupport() async throws {
        for html in [
            #"<iframe src="/interactive"></iframe>"#,
            #"<script>player_aaaa={"encrypt":0,"url":"https://cdn.example.org/share/video.mp4"}</script>"#,
            #"<script>player_aaaa={"encrypt":0,"url":"https://outside.example.org/video.mp4"}</script>"#,
            #"<script>player_aaaa={"encrypt":2,"url":"!invalid!"}</script>"#
        ] {
            let source = CyfzSource(descriptor: descriptor, client: FixtureClient(html))
            let ticket = try await source.resolve(episode: episode, intent: .offlineDownload)
            XCTAssertEqual(ticket.kind, .webOnly)
            XCTAssertEqual(ticket.offlineCapability, .webOnly)
            XCTAssertEqual(ticket.url.absoluteString, "https://mirror.example.org/watch/1.html")
        }
    }

    func testChallengeReplacesSuggestJSON() async throws {
        let client = FixtureClient(#"<form><input name="verify"><img src="/verify/index.html"></form>"#)
        let source = CyfzSource(client: client)
        do {
            _ = try await source.search(query: "星海", cursor: nil)
            XCTFail("Expected a verification challenge")
        } catch let error as AppError {
            let calls = await client.calls
            XCTAssertEqual(calls.first?.request.url?.host, "www.cyfz.org")
            XCTAssertEqual(error, .verificationRequired(sourceID: "cyfz", url: calls.first?.request.url))
        }
    }

    func testChallengeTakesPrecedenceOverPlayerAndHTTPFailure() async throws {
        let client = FixtureClient(#"""
        <div class="cf-turnstile" data-sitekey="test"></div>
        <script>player_aaaa={"encrypt":0,"url":"https://cdn.example.org/video.mp4"}</script>
        """#, status: 403)
        do {
            _ = try await CyfzSource(descriptor: descriptor, client: client).resolve(episode: episode, intent: .preview)
            XCTFail("Expected a verification challenge")
        } catch let error as AppError {
            XCTAssertEqual(error, .verificationRequired(sourceID: "cyfz", url: URL(string: "https://mirror.example.org/watch/1.html")))
        }
    }

    func testLoginRedirectBeforeAndAfterFollowingLocation() async throws {
        let login = try XCTUnwrap(URL(string: "https://mirror.example.org/index.php/user/login.html"))
        for client in [FixtureClient("", status: 302, headers: ["location": login.path]),
                       FixtureClient("<h1>登录</h1>", finalURL: login)] {
            do {
                _ = try await CyfzSource(descriptor: descriptor, client: client).detail(reference: reference)
                XCTFail("Expected loginRequired")
            } catch let error as AppError {
                XCTAssertEqual(error, .loginRequired(sourceID: "cyfz"))
            }
        }
    }
}

private actor FixtureClient: SiteHTTPClientProtocol {
    private let body: Data
    private let status: Int
    private let headers: [String: String]
    private let finalURL: URL?
    private(set) var calls: [(request: URLRequest, policy: RequestPolicy)] = []

    init(_ htmlOrJSON: String, status: Int = 200, headers: [String: String] = [:], finalURL: URL? = nil) {
        body = Data(htmlOrJSON.utf8)
        self.status = status
        self.headers = headers
        self.finalURL = finalURL
    }

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        calls.append((request, policy))
        guard let url = finalURL ?? request.url else { throw URLError(.badURL) }
        return HTTPResponseDTO(statusCode: status, url: url, headers: headers, data: body)
    }
}
