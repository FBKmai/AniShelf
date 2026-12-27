import Foundation
import XCTest
@testable import AniShelf

private actor GiriMockClient: SiteHTTPClientProtocol {
    struct Call: Sendable {
        let request: URLRequest
        let policy: RequestPolicy
    }

    private let body: Data
    private let status: Int
    private(set) var calls: [Call] = []

    init(_ body: String, status: Int = 200) {
        self.body = Data(body.utf8)
        self.status = status
    }

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        guard let url = request.url else { throw URLError(.badURL) }
        calls.append(Call(request: request, policy: policy))
        return HTTPResponseDTO(statusCode: status, url: url, headers: [:], data: body)
    }
}

// Reproduce the get_list/get_detail shapes without storing live CDN signatures or opaque filenames.
private enum GiriFixture {
    static let reference = SourceAnimeReference(sourceID: "girigirilove", sourceAnimeID: "27203", detailURL: nil)
    static let list = #"""
    {"info":{"total":"1","rows":[{
        "vod_id":27203,"vod_name":"学生会也有洞！","vod_pic":"upload/vod/20261001-1/27203.webp",
        "vod_remarks":"更新至12集","vod_year":2026,"vod_blurb":"学生会的日常"
    }]}}
    """#

    static let labels = (1...12).map { String(format: "%02d", $0) }
    static let detail: String = {
        let playlists = ["cht", "chs"].map { route in
            let available = route == "cht" ? labels : Array(labels.dropLast())
            return available.map { "\($0)$https://akua.girigirilove.com/27203/\(route)/\($0)/playlist.m3u8" }.joined(separator: "#")
        }.joined(separator: "$$$")
        return #"""
        {"info":{
            "vod_id":"27203","vod_name":"学生会也有洞！","vod_pic":"upload/vod/20261001-1/27203.webp",
            "vod_year":"2026","vod_content":"<p>学生会的日常</p>","vod_play_from":"cht$$$chs",
            "vod_play_url":"\#(playlists)"
        }}
        """#
    }()

    static func episode(_ url: String) -> SourceEpisodeReference {
        SourceEpisodeReference(sourceID: reference.sourceID, sourceAnimeID: reference.sourceAnimeID,
                               routeID: "0:cht", episodeID: "0:01", episodeNumber: 1, title: "01",
                               rawURL: url, isDirectMedia: true)
    }
}

final class GiriSourceTests: XCTestCase {
    func testPackagedRuleResolvesAbsoluteListAndRelativeDetailCoversToSameCDN() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let rules = try await RuleCatalog(directory: directory).rules()
        let rule = try XCTUnwrap(rules.first { $0.id == GiriFixture.reference.sourceID })
        let descriptor = try SourceRegistry.descriptor(for: rule, native: GiriSource.defaultDescriptor)
        let list = GiriFixture.list.replacingOccurrences(of: "upload/vod/", with: "https://jpg.girigirilove.com/upload/vod/")
        let page = try await GiriSource(descriptor: descriptor, client: GiriMockClient(list)).search(query: "学生会", cursor: nil)
        let detail = try await GiriSource(descriptor: descriptor, client: GiriMockClient(GiriFixture.detail))
            .detail(reference: GiriFixture.reference)
        let cover = try XCTUnwrap(page.items.first?.coverURL)
        XCTAssertEqual(cover.absoluteString, "https://jpg.girigirilove.com/upload/vod/20261001-1/27203.webp")
        XCTAssertEqual(detail.coverURL, cover)
        XCTAssertNil(SourceURLBuilder.coverURL("https://jpg.girigirilove.com.example.org/a.webp", for: descriptor))
    }

    func testSearchUsesListEnvelopeAndImageCDN() async throws {
        let client = GiriMockClient(GiriFixture.list)
        let page = try await GiriSource(client: client).search(query: "脑洞学生会", cursor: nil)
        XCTAssertEqual(page.sourceID, "girigirilove")
        XCTAssertEqual(page.totalCount, 1)
        XCTAssertNil(page.nextCursor)
        XCTAssertEqual(page.items.count, 1)
        let item = try XCTUnwrap(page.items.first)
        XCTAssertEqual(item.reference, GiriFixture.reference)
        XCTAssertEqual(item.title, "学生会也有洞！")
        XCTAssertEqual(item.coverURL?.absoluteString, "https://jpg.girigirilove.com/upload/vod/20261001-1/27203.webp")
        XCTAssertEqual(item.remarks, "更新至12集")
        XCTAssertEqual(item.year, 2026)
        XCTAssertEqual(item.workKind, .tv)

        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        let call = try XCTUnwrap(calls.first)
        let url = try XCTUnwrap(call.request.url)
        XCTAssertEqual(call.request.httpMethod, "GET")
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "m3u8.girigirilove.com")
        XCTAssertEqual(url.path, "/api.php/Vod/get_list")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [
            URLQueryItem(name: "vod_name", value: "脑洞学生会"),
            URLQueryItem(name: "offset", value: "0"), URLQueryItem(name: "limit", value: "24")
        ])
        XCTAssertEqual(call.policy.allowedHosts, ["m3u8.girigirilove.com"])
        XCTAssertNil(call.policy.cookieScope)
        XCTAssertFalse(call.request.httpShouldHandleCookies)
    }

    func testDetailPreservesEveryEpisodeAndResolvesHLSLocally() async throws {
        let client = GiriMockClient(GiriFixture.detail)
        let source = GiriSource(client: client)
        let detail = try await source.detail(reference: GiriFixture.reference)
        XCTAssertEqual(detail.reference, GiriFixture.reference)
        XCTAssertEqual(detail.title, "学生会也有洞！")
        XCTAssertEqual(detail.synopsis, "学生会的日常")
        XCTAssertEqual(detail.year, 2026)
        XCTAssertEqual(detail.routes.map(\.name), ["cht", "chs"])
        XCTAssertEqual(detail.routes.map(\.subtitleTag), ["繁体中文", "简体中文"])
        XCTAssertEqual(detail.routes.map { $0.episodes.count }, [12, 11])
        for route in detail.routes {
            XCTAssertEqual(route.episodes.map(\.title), Array(GiriFixture.labels.prefix(route.episodes.count)))
            for (index, episode) in route.episodes.enumerated() {
                XCTAssertEqual(episode.sourceAnimeID, "27203")
                XCTAssertEqual(episode.routeID, route.id)
                XCTAssertEqual(episode.episodeNumber, Double(index + 1))
                XCTAssertTrue(episode.isDirectMedia)
                let ticket = try await source.resolve(episode: episode, intent: .offlineDownload)
                XCTAssertEqual(ticket.episodeRef, episode)
                XCTAssertEqual(ticket.kind, .hls)
                XCTAssertEqual(ticket.offlineCapability, .nativeHLS)
                XCTAssertEqual(ticket.url.absoluteString,
                               "https://akua.girigirilove.com/27203/\(route.name)/\(episode.title)/playlist.m3u8")
                XCTAssertEqual(ticket.requestPolicy.allowedHosts, ["akua.girigirilove.com"])
                XCTAssertNil(ticket.requestPolicy.cookieScope)
                XCTAssertNil(ticket.sessionScope)
            }
        }
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.request.httpMethod, "GET")
        XCTAssertEqual(calls.first?.request.url?.absoluteString,
                       "https://m3u8.girigirilove.com/api.php/Vod/get_detail?vod_id=27203")
    }

    func testPackagedSourcePreservesMP4SpecialsEvenWhenTotalIsZero() async throws {
        let rules = try await RuleCatalog(directory: URL.temporaryDirectory.appending(path: UUID().uuidString)).rules()
        let rule = try XCTUnwrap(rules.first { $0.id == GiriFixture.reference.sourceID })
        let descriptor = try SourceRegistry.descriptor(for: rule, native: GiriSource.defaultDescriptor)
        XCTAssertTrue(descriptor.allowedHosts.contains("ana.girigirilove.com"))
        let body = #"""
        {"code":1,"info":{"vod_id":25524,"vod_name":"葬送的芙莉莲","vod_total":0,"vod_play_from":"chs",
         "vod_play_url":"01$https://ana.girigirilove.com/01.mp4#SP01$https://ana.girigirilove.com/SP01.mp4"}}
        """#
        let source = GiriSource(descriptor: descriptor, client: GiriMockClient(body))
        let detail = try await source.detail(reference: .init(sourceID: descriptor.id, sourceAnimeID: "25524", detailURL: nil))
        let route = try XCTUnwrap(detail.routes.first)
        XCTAssertEqual(route.episodes.map(\.title), ["01", "SP01"])
        let special = try XCTUnwrap(route.episodes.last)
        XCTAssertNil(special.episodeNumber)
        let ticket = try await source.resolve(episode: special, intent: .preview)
        XCTAssertEqual(ticket.kind, .mp4)
        XCTAssertEqual(ticket.requestPolicy.allowedHosts, ["ana.girigirilove.com"])
        XCTAssertNil(ticket.requestPolicy.cookieScope)
    }

    func testRepointedSiteRequiresExplicitMediaHostEvenForGiriCDNs() async throws {
        var descriptor = GiriSource.defaultDescriptor
        descriptor.baseURL = try XCTUnwrap(URL(string: "https://site.example.org"))
        descriptor.allowedHosts = ["site.example.org", "media.example.org"]
        let source = GiriSource(descriptor: descriptor, client: GiriMockClient(""))
        for url in ["https://ana.girigirilove.com/01.mp4", "https://cdn2.girigirilove.com/01.m3u8"] {
            do {
                _ = try await source.resolve(episode: GiriFixture.episode(url), intent: .preview)
                XCTFail("Re-pointed site inherited Giri CDN privileges")
            } catch AppError.ruleRejected { }
        }
        let ticket = try await source.resolve(episode: GiriFixture.episode("https://media.example.org/01.mp4"), intent: .preview)
        XCTAssertEqual(ticket.requestPolicy.allowedHosts, ["media.example.org"])
    }

    func testMP4OnRotatedCDNPreservesQueryAndRejectsUnsafeURLs() async throws {
        let client = GiriMockClient("")
        let source = GiriSource(client: client)
        let raw = "https://cdn2.girigirilove.com/path/01.MP4?v=a%2Fb+c"
        let ticket = try await source.resolve(episode: GiriFixture.episode(raw), intent: .preview)
        XCTAssertEqual(ticket.kind, .mp4)
        XCTAssertEqual(ticket.offlineCapability, .directFile)
        XCTAssertEqual(ticket.url.absoluteString, raw)
        XCTAssertEqual(ticket.requestPolicy.allowedHosts, ["cdn2.girigirilove.com"])
        XCTAssertNil(ticket.requestPolicy.cookieScope)
        XCTAssertNil(ticket.sessionScope)
        for url in ["http://akua.girigirilove.com/01.m3u8", "https://akua.girigirilove.com.example.org/01.mp4",
                    "https://notgirigirilove.com/01.m3u8", "https://akua.girigirilove.com/share/01.m3u8",
                    "https://akua.girigirilove.com/play?file=01.mp4"] {
            do {
                _ = try await source.resolve(episode: GiriFixture.episode(url), intent: .offlineDownload)
                XCTFail("Unsafe or non-direct URL accepted")
            } catch AppError.ruleRejected, AppError.offlineNotSupported { }
        }
        let calls = await client.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testCustomBasesPaginationAndEscapedQuery() async throws {
        var descriptor = GiriSource.defaultDescriptor
        descriptor.baseURL = try XCTUnwrap(URL(string: "https://site.example.org"))
        descriptor.apiBaseURL = URL(string: "https://api.example.org/v1")
        descriptor.imageBaseURL = URL(string: "https://images.example.org/covers")
        descriptor.allowedHosts = ["site.example.org", "api.example.org", "images.example.org"]
        let client = GiriMockClient(GiriFixture.list.replacingOccurrences(of: #""total":"1""#, with: #""total":26"#))
        let source = GiriSource(descriptor: descriptor, client: client)
        let page = try await source.search(query: "A+B & C", cursor: SearchCursor(offset: 24, page: 2, token: nil))
        XCTAssertEqual(page.nextCursor, SearchCursor(offset: 25, page: 3, token: nil))
        XCTAssertEqual(page.items.first?.coverURL?.absoluteString, "https://images.example.org/covers/upload/vod/20261001-1/27203.webp")
        let calls = await client.calls
        XCTAssertEqual(calls.first?.policy.allowedHosts, ["api.example.org"])
        XCTAssertEqual(calls.first?.request.url?.absoluteString,
                       "https://api.example.org/v1/api.php/Vod/get_list?vod_name=A%2BB%20%26%20C&offset=24&limit=24")

        descriptor.apiBaseURL = nil
        descriptor.imageBaseURL = nil
        let fallback = GiriMockClient(#"{"info":{"vod_id":27203,"vod_name":"学生会也有洞！","vod_blurb":"简介","vod_pic":"a.webp"}}"#)
        let detail = try await GiriSource(descriptor: descriptor, client: fallback).detail(reference: GiriFixture.reference)
        XCTAssertEqual(detail.synopsis, "简介")
        XCTAssertEqual(detail.coverURL?.absoluteString, "https://site.example.org/a.webp")
        let fallbackCalls = await fallback.calls
        XCTAssertEqual(fallbackCalls.first?.request.url?.host, "site.example.org")
    }

    func testEmptyRowsAreAnEmptyPage() async throws {
        let client = GiriMockClient(#"{"info":{"rows":[],"total":0}}"#)
        let page = try await GiriSource(client: client).search(query: "脑洞学生会", cursor: nil)
        XCTAssertTrue(page.items.isEmpty)
        XCTAssertEqual(page.totalCount, 0)
        XCTAssertNil(page.nextCursor)
    }

    func testInvalidResponsesAreNotEmptyResults() async throws {
        for body in ["{", #"{"info":{}}"#, #"{"info":{"rows":[{"vod_id":false,"vod_name":"A"}]}}"#] {
            do {
                _ = try await GiriSource(client: GiriMockClient(body)).search(query: "脑洞学生会", cursor: nil)
                XCTFail("Invalid response accepted")
            } catch AppError.invalidSourceResponse(let id, _) {
                XCTAssertEqual(id, "girigirilove")
            }
        }
        let wrongID = GiriMockClient(#"{"info":{"vod_id":"27204","vod_name":"A"}}"#)
        do {
            _ = try await GiriSource(client: wrongID).detail(reference: GiriFixture.reference)
            XCTFail("Mismatched detail accepted")
        } catch AppError.invalidSourceResponse(let id, _) {
            XCTAssertEqual(id, "girigirilove")
        }
    }

    func testHTTP500TakesPrecedenceOverDecoding() async throws {
        let source = GiriSource(client: GiriMockClient("<html>server error</html>", status: 500))
        do {
            _ = try await source.search(query: "脑洞学生会", cursor: nil)
            XCTFail("HTTP error accepted")
        } catch let error as AppError {
            XCTAssertEqual(error, .sourceUnavailable(sourceID: "girigirilove", reason: "HTTP 500"))
        }
    }

    func testLoginRejectsCDNOriginAndStopsBeforeSubmittingCaptcha() async throws {
        let html = #"<form><input name="verify" placeholder="验证码"></form>"#
        let client = GiriMockClient(html)
        let profile = GiriAuthProfile(client: client)
        let login = try XCTUnwrap(URL(string: "https://ani.girigirilove.com/user/login.html"))
        XCTAssertEqual(profile.method, .macCMSForm)
        XCTAssertEqual(profile.classify(AuthResponseContext(statusCode: 200, url: login, headers: [:], bodySnippet: html)),
                       .challengeRequired(login))
        let credentials = CredentialPayload(username: UUID().uuidString, password: UUID().uuidString)
        let cdn = SessionScope(sourceID: profile.sourceID, origin: "https://akua.girigirilove.com", accountID: "test")
        do {
            _ = try await profile.login(scope: cdn, credentials: credentials)
            XCTFail("CDN login accepted")
        } catch AppError.ruleRejected { }
        let scope = SessionScope(sourceID: profile.sourceID, origin: "https://ani.girigirilove.com", accountID: "test")
        do {
            _ = try await profile.login(scope: scope, credentials: credentials)
            XCTFail("Expected manual verification")
        } catch let error as AppError {
            XCTAssertEqual(error, .verificationRequired(sourceID: profile.sourceID, url: login))
        }
        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.request.url, login)
        XCTAssertEqual(calls.first?.request.httpMethod, "GET")
        XCTAssertNil(calls.first?.request.httpBody)
        XCTAssertEqual(calls.first?.policy.allowedHosts, ["ani.girigirilove.com"])
    }
}
