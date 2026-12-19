import Foundation
import XCTest
@testable import AniShelf

final class AGEAndTemplateSourceTests: XCTestCase {
    private var mirror: SourceDescriptor {
        var descriptor = AGESource.defaultDescriptor
        descriptor.baseURL = URL(string: "https://mirror.example.org")!
        descriptor.allowedHosts = ["mirror.example.org", "images.example.org"]
        return descriptor
    }

    @MainActor
    func testAGESearchUsesEditedDomainAndEncodesQuery() async throws {
        XCTAssertEqual(AGESource.defaultDescriptor.baseURL.absoluteString, "https://www.agedm.io")
        XCTAssertTrue(mirror.capabilities.contains(.webResolve))
        let client = FixtureClient(#"""
        <base href="https://other.example.org/">
        <div class="cata_video_item">
          <a href="/detail/0042"><img src="/blank.gif" data-original="https://images.example.org/42.jpg"></a>
          <div class="cata_video_title"><a href="/detail/0042">星海 第二季</a></div>
          <span class="remarks">更新至第3集</span><span class="year">2025</span>
        </div>
        <div class="search-item"><a href="/detail/7" title="剧场版 星海"><img src="/7.jpg"></a></div>
        <div class="search-item"><a href="https://other.example.org/detail/8">广告</a></div>
        <a rel="next" href="/search?page=3">下一页</a>
        """#)
        let source = AGESource(descriptor: mirror, client: client)
        let page = try await source.search(query: "星海 +&?#", cursor: SearchCursor(offset: 2, page: 2, token: nil))
        let calls = await client.calls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.request.httpMethod, "GET")
        let url = try XCTUnwrap(call.request.url)
        XCTAssertEqual(url.host, "mirror.example.org")
        XCTAssertEqual(url.path, "/search")
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "query", value: "星海 +&?#"), URLQueryItem(name: "page", value: "2")])
        XCTAssertTrue(parts.percentEncodedQuery?.contains("%2B") == true)
        XCTAssertEqual(page.items.map(\.title), ["星海 第二季", "剧场版 星海"])
        let first = try XCTUnwrap(page.items.first)
        XCTAssertEqual(first.reference.sourceAnimeID, "0042")
        XCTAssertEqual(first.reference.detailURL?.absoluteString, "https://mirror.example.org/detail/0042")
        XCTAssertEqual(first.coverURL?.host, "images.example.org")
        XCTAssertEqual(first.remarks, "更新至第3集")
        XCTAssertEqual(first.year, 2025)
        XCTAssertEqual(first.seasonNumber, 2)
        XCTAssertEqual(page.nextCursor, SearchCursor(offset: 4, page: 3, token: nil))
    }

    @MainActor
    func testAGEPairsReorderedTabsAndFiltersEpisodeLinks() async throws {
        let client = FixtureClient(#"""
        <h1>星海</h1><div class="video_detail_desc">海上 &amp; 星间</div>
        <ul class="nav-tabs"><li><a href="#sub">原声</a></li><li><button data-bs-target="#dub">配音</button></li></ul>
        <div class="tab-content">
          <div class="tab-pane" id="dub"><ul><li><a href="/watch/42/1">第01集</a></li>
            <li><a href="javascript:void(0)">忽略</a></li><li><a href="https://other.example.org/a">广告</a></li></ul></div>
          <div class="tab-pane" id="sub"><ul><li><a href="/movie/1.m3u8?q=1">01</a></li>
            <li><a href="/movie/2.mp4">EP02</a></li></ul></div>
        </div>
        """#)
        let source = AGESource(descriptor: mirror, client: client)
        let reference = SourceAnimeReference(sourceID: "age", sourceAnimeID: "42", detailURL: nil)
        let detail = try await source.detail(reference: reference)
        XCTAssertEqual(detail.reference.detailURL?.absoluteString, "https://mirror.example.org/detail/42")
        XCTAssertEqual(detail.title, "星海")
        XCTAssertEqual(detail.synopsis, "海上 & 星间")
        XCTAssertEqual(detail.routes.map(\.name), ["配音", "原声"])
        XCTAssertEqual(detail.routes.first?.episodes.map(\.rawURL), ["https://mirror.example.org/watch/42/1"])
        let route = try XCTUnwrap(detail.routes.last)
        XCTAssertEqual(route.episodes.map(\.episodeNumber), [1, 2])
        let direct = try XCTUnwrap(route.episodes.first)
        XCTAssertTrue(direct.isDirectMedia)
        let ticket = try await source.resolve(episode: direct, intent: .preview)
        XCTAssertEqual(ticket.kind, .hls)
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1, "A direct episode should not trigger a page fetch")
    }

    @MainActor
    func testAGEVerificationIsNeverAnEmptyResult() async throws {
        for client in [FixtureClient("", status: 403), FixtureClient("<title>Just a moment...</title>", status: 503),
                       FixtureClient(#"<div class="cf-turnstile"></div>"#),
                       FixtureClient("", headers: ["CF-Mitigated": "challenge"])] {
            do {
                _ = try await AGESource(client: client).search(query: "test", cursor: nil)
                XCTFail("Challenge must interrupt search")
            } catch AppError.verificationRequired(let sourceID, let url) {
                XCTAssertEqual(sourceID, "age")
                XCTAssertEqual(url?.absoluteString, "https://www.agedm.io/search?query=test&page=1")
            }
            let calls = await client.calls
            XCTAssertEqual(calls.count, 1)
        }
        let empty = try await AGESource(client: FixtureClient("<p>未找到相关结果</p>")).search(query: "test", cursor: nil)
        XCTAssertTrue(empty.items.isEmpty)
    }

    @MainActor
    func testAGEPlayerUsesOnlyStaticAllowedMediaOrVisibleWebPage() async throws {
        let player = episode(sourceID: "age")
        let client = FixtureClient(#"<video><source src="/stream/movie.mp4"></video>"#)
        let ticket = try await AGESource(client: client).resolve(episode: player, intent: .preview)
        XCTAssertEqual(ticket.kind, .mp4)
        XCTAssertEqual(ticket.url.path, "/stream/movie.mp4")
        let dynamic = FixtureClient(#"<video src="https://other.example.org/video.mp4"></video><iframe src="/player"></iframe>"#)
        let web = try await AGESource(client: dynamic).resolve(episode: player, intent: .offlineDownload)
        XCTAssertEqual(web.kind, .webOnly)
        XCTAssertEqual(web.offlineCapability, .webOnly)
        XCTAssertEqual(web.url.path, "/watch/1")
        do {
            _ = try await AGESource(client: FixtureClient("", status: 403)).resolve(episode: player, intent: .preview)
            XCTFail("Do not turn a challenge into a player ticket")
        } catch AppError.verificationRequired(_, let url) { XCTAssertEqual(url?.path, "/watch/1") }
    }

    @MainActor
    func testImportedKazumiRuleIsSearchOnlyAndDoesNotFollowResults() async throws {
        let fixture = Data(#"""
        {"name":"示例","baseURL":"https://anime.example.org","searchMode":"api","searchApiConfig":{
          "request":{"method":"GET","url":"/suggest?mid=1&wd=@keyword&pg=@page"},
          "response":{"listPath":"$.info.rows[*]","namePath":"$.item.name","sourcePath":"$.id",
                      "coverPath":"$.pic","sourceTemplate":"/anime/@source.html"}}}
        """#.utf8)
        let preview = KazumiAPIRuleImporter().preview(data: fixture)
        XCTAssertTrue(preview.isSafe, preview.rejectionReason ?? "")
        var rule = preview.rule
        let client = FixtureClient(#"""
        {"info":{"rows":[{"item":{"name":"星海"},"id":7,"pic":"/poster.jpg"},
          {"id":8},{"item":{"name":"无效"},"id":"../a"},
          {"item":{"name":"星海 第二季"},"id":"009","pic":"https://elsewhere.example.org/a.jpg"}]}}
        """#)
        let disabled = try DeclarativeAPISource(rule: rule, client: client)
        do {
            _ = try await disabled.search(query: "test", cursor: nil)
            XCTFail("Imported rules require explicit activation")
        } catch AppError.sourceUnavailable { }
        rule.enabled = true
        let source = try DeclarativeAPISource(rule: rule, client: client)
        XCTAssertEqual(source.descriptor.capabilities, .search)
        let page = try await source.search(query: "星海+&pg=9", cursor: nil)
        XCTAssertEqual(page.items.map(\.reference.sourceAnimeID), ["7", "009"])
        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(item.reference.detailURL?.absoluteString, "https://anime.example.org/anime/7.html")
        XCTAssertEqual(item.coverURL?.absoluteString, "https://anime.example.org/poster.jpg")
        XCTAssertNil(page.items.last?.coverURL)
        do {
            _ = try await source.detail(reference: item.reference)
            XCTFail("No detail capability")
        } catch AppError.unsupportedMedia(let reason) { XCTAssertFalse(reason.isEmpty) }
        let player = episode(sourceID: rule.sourceID)
        do {
            _ = try await source.resolve(episode: player, intent: .preview)
            XCTFail("No playback capability")
        } catch AppError.unsupportedMedia(let reason) { XCTAssertFalse(reason.isEmpty) }
        do {
            _ = try await source.resolve(episode: player, intent: .offlineDownload)
            XCTFail("No download capability")
        } catch AppError.offlineNotSupported(let reason) { XCTAssertFalse(reason.isEmpty) }
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.policy.allowedHosts, ["anime.example.org"])
        XCTAssertNil(call.policy.cookieScope)
        XCTAssertEqual(call.request.httpMethod, "GET")
        XCTAssertNil(call.request.httpBody)
        let url = try XCTUnwrap(call.request.url)
        XCTAssertEqual(url.path, "/suggest")
        let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(parts.queryItems, [URLQueryItem(name: "mid", value: "1"), URLQueryItem(name: "pg", value: "1"),
                                          URLQueryItem(name: "wd", value: "星海+&pg=9")])
    }

    @MainActor
    func testConfiguredTemplateUsesOnlySameOriginHTMLLinks() async throws {
        let search = RuleEndpointConfig(method: "GET", pathOrURL: "/search", queryTemplate: ["q": "{query}"],
                                        listPath: ".result a", namePath: "title", sourcePath: "href",
                                        sourceTemplate: nil, coverPath: "data-src")
        let rule = DeclarativeRule(schemaVersion: 1, sourceID: "yinghua_template", displayName: "樱花模板", revision: 1,
                                   adapterType: .customTemplate, baseURL: "https://custom.example.org",
                                   allowedHosts: ["custom.example.org"], enabled: true, priority: 50,
                                   searchEndpoint: search, detailEndpoint: nil, capabilities: ["search"])
        let client = FixtureClient(#"""
        <div class="result"><a href="/detail/42.html" title="星海"><img data-src="/a.jpg"></a>
          <a href="https://other.example.org/detail/12.html">广告</a></div>
        """#)
        let source = try DeclarativeAPISource(rule: rule, client: client)
        let page = try await source.search(query: "星海", cursor: nil)
        XCTAssertEqual(page.items.map(\.title), ["星海"])
        XCTAssertEqual(page.items.first?.coverURL?.absoluteString, "https://custom.example.org/a.jpg")
        var unsafe = rule
        unsafe.apiBaseURL = "https://other.example.org"
        unsafe.allowedHosts.append("other.example.org")
        XCTAssertThrowsError(try DeclarativeAPISource(rule: unsafe, client: client))
    }

    @MainActor
    func testAjaxSuggestKeepsOnlySafeResultLinks() async throws {
        let search = RuleEndpointConfig(method: "GET", pathOrURL: "/suggest", queryTemplate: ["wd": "{query}"],
                                        listPath: "list", namePath: "name", sourcePath: "url", sourceTemplate: nil, coverPath: "pic")
        let rule = DeclarativeRule(schemaVersion: 1, sourceID: "suggest", displayName: "搜索建议", revision: 1,
                                   adapterType: .ajaxSuggest, baseURL: "https://custom.example.org",
                                   allowedHosts: ["custom.example.org"], enabled: true, priority: 100,
                                   searchEndpoint: search, detailEndpoint: nil, capabilities: ["search"])
        let client = FixtureClient(#"""
        {"list":[{"name":"星海","url":"/detail/42.html"}, {"name":"无效","url":"//other.example.org/item"},
                 {"name":"不同端口","url":"https://custom.example.org:8443/detail/43"}]}
        """#)
        let source = try DeclarativeAPISource(rule: rule, client: client)
        let page = try await source.search(query: "星海", cursor: nil)
        XCTAssertEqual(page.items.map(\.reference.sourceAnimeID), ["42"])
        XCTAssertEqual(page.items.first?.reference.detailURL?.absoluteString, "https://custom.example.org/detail/42.html")
    }

    @MainActor
    func testMacCMSBareArrayPathAndDetailUseDeclaredGETOnly() async throws {
        let search = RuleEndpointConfig(method: "GET", pathOrURL: "/list", queryTemplate: ["wd": "{query}", "pg": "{page}"],
                                        listPath: "list", namePath: "vod_name", sourcePath: "vod_id", sourceTemplate: nil, coverPath: nil)
        let detail = RuleEndpointConfig(method: "GET", pathOrURL: "/detail", queryTemplate: ["ids": "{id}"],
                                        listPath: "list", namePath: "vod_name", sourcePath: "vod_play_url", sourceTemplate: nil, coverPath: nil)
        let rule = DeclarativeRule(schemaVersion: 1, sourceID: "custom", displayName: "自定义", revision: 1,
                                   adapterType: .macCMSJSON, baseURL: "https://custom.example.org",
                                   allowedHosts: ["custom.example.org"], enabled: true, priority: 100,
                                   searchEndpoint: search, detailEndpoint: detail, capabilities: ["search", "detail"])
        let client = FixtureClient(#"""
        {"pagecount":2,"total":"2","list":[{"vod_id":42,"vod_name":"星海","vod_year":2025,"vod_content":"<p>简介</p>",
        "vod_play_from":"原声","vod_play_url":"01$https://custom.example.org/1.m3u8#02$https://other.example.org/2.mp4"}]}
        """#)
        let source = try DeclarativeAPISource(rule: rule, client: client)
        let page = try await source.search(query: "星海", cursor: nil)
        XCTAssertEqual(page.items.first?.year, 2025)
        XCTAssertEqual(page.nextCursor?.page, 2)
        let reference = SourceAnimeReference(sourceID: "custom", sourceAnimeID: "42", detailURL: URL(string: "https://other.example.org/untrusted"))
        let result = try await source.detail(reference: reference)
        XCTAssertEqual(result.title, "星海")
        XCTAssertEqual(result.synopsis, "简介")
        XCTAssertEqual(result.routes.first?.episodes.map(\.title), ["01"])
        let calls = await client.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.last?.request.url?.absoluteString, "https://custom.example.org/detail?ids=42")
    }

    private func episode(sourceID: String) -> SourceEpisodeReference {
        SourceEpisodeReference(sourceID: sourceID, sourceAnimeID: "42", routeID: "line", episodeID: "1",
                               episodeNumber: 1, title: "01", rawURL: "/watch/1", isDirectMedia: false)
    }
}

private actor FixtureClient: SiteHTTPClientProtocol {
    struct Call: Sendable {
        let request: URLRequest
        let policy: RequestPolicy
    }
    private(set) var calls: [Call] = []
    private let data: Data
    private let status: Int
    private let headers: [String: String]

    init(_ body: String, status: Int = 200, headers: [String: String] = [:]) {
        data = Data(body.utf8)
        self.status = status
        self.headers = headers
    }

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        calls.append(Call(request: request, policy: policy))
        guard let url = request.url else { throw AppError.networkUnavailable }
        return HTTPResponseDTO(statusCode: status, url: url, headers: headers, data: data)
    }
}
