import Foundation
import XCTest
@testable import AniShelf

final class DualSourceSearchIntegrationTests: XCTestCase {
    func testMergedSearchHandsScopedReferencesToBothDetailAndResolutionPipelines() async throws {
        let sources = CouncilSources()
        let group = try await sources.search()
        XCTAssertEqual(group.confidence, .high)
        XCTAssertEqual(group.year, 2026)
        XCTAssertEqual(group.matches.count, 2)
        XCTAssertEqual(Set(group.matches.map(\.id)), [["girigirilove", "27203"], ["lzizy", "159554"]])
        let giri = try XCTUnwrap(group.matches.first { $0.reference.sourceID == "girigirilove" })
        let lzi = try XCTUnwrap(group.matches.first { $0.reference.sourceID == "lzizy" })
        let detail = try await sources.giri.detail(reference: giri.reference)
        XCTAssertEqual(detail.routes.map(\.name), ["cht", "chs"])
        for route in detail.routes {
            XCTAssertFalse(route.isWebShareOnly)
            let episode = try XCTUnwrap(route.episodes.first)
            XCTAssertTrue(episode.isDirectMedia)
            let ticket = try await sources.giri.resolve(episode: episode, intent: .offlineDownload)
            XCTAssertEqual(ticket.kind, .hls)
            XCTAssertEqual(ticket.offlineCapability, .nativeHLS)
            XCTAssertEqual(ticket.url.absoluteString,
                           "https://akua.girigirilove.com/27203/\(route.name)/01/playlist.m3u8")
        }

        let quantum = try await sources.lzi.detail(reference: lzi.reference)
        XCTAssertEqual(quantum.routes.map(\.name), ["lzm3u8", "liangzi"])
        let web = try XCTUnwrap(quantum.routes.first { $0.name == "liangzi" })
        let hls = try XCTUnwrap(quantum.routes.first { $0.name == "lzm3u8" })
        XCTAssertTrue(web.isWebShareOnly)
        XCTAssertFalse(hls.isWebShareOnly)
        let share = try XCTUnwrap(web.episodes.first)
        let direct = try XCTUnwrap(hls.episodes.first)
        XCTAssertFalse(share.isDirectMedia)
        XCTAssertTrue(direct.isDirectMedia)
        let page = try await sources.lzi.resolve(episode: share, intent: .preview)
        let candidate = try await sources.lzi.resolve(episode: direct, intent: .preview)
        XCTAssertEqual(page.kind, .webOnly)
        XCTAssertEqual(page.offlineCapability, .webOnly)
        XCTAssertEqual(page.url.path, "/share/abc")
        XCTAssertEqual(candidate.url.path, "/abc/index.m3u8")
        XCTAssertEqual(candidate.kind, .hls)
        XCTAssertEqual(candidate.offlineCapability, .requiresVerification)
    }

    func testOneHTTPFailureStillPublishesTheOtherSourceAndCompletes() async throws {
        for failed in ["girigirilove", "lzizy"] {
            let group = try await CouncilSources(failed: failed).search()
            let survivor = failed == "lzizy" ? ["girigirilove", "27203"] : ["lzizy", "159554"]
            XCTAssertEqual(group.matches.map(\.id), [survivor])
            XCTAssertEqual(group.confidence, .low)
        }
    }

    @MainActor
    func testDuoKeepsAliasGroupDetailAndDownloadSelectionAcrossLayoutChanges() async throws {
        let sources = CouncilSources(giriTitle: "脑洞学生会")
        let group = try await sources.search()
        XCTAssertEqual(group.confidence, .high)
        XCTAssertEqual(Set(group.matches.map(\.title)), ["脑洞学生会", "学生会也有洞！"])
        let hit = try XCTUnwrap(group.matches.first { $0.reference.sourceID == "girigirilove" })
        let detail = try await sources.giri.detail(reference: hit.reference)
        let episode = try XCTUnwrap(detail.routes.first?.episodes.first)
        let router = SceneRouter()
        router.selectTab(.search)
        router.searchQuery = CouncilSources.query
        router.searchResults = [group]
        router.openDetail(.aggregatedGroup(group.id))
        router.toggleDownloadEpisode(episode.episodeID)
        router.scrollAnchorID = episode.episodeID
        let modes: [DuoLayoutMode] = [.regularSplit, .halfFoldedHorizontalSplit,
                                      .halfFoldedVerticalSplit, .compactSingleColumn]
        for mode in modes {
            router.handleLayoutChange(mode)
            if mode != .compactSingleColumn { router.setStackPath([], for: .search, split: true) }
            XCTAssertEqual(router.layoutMode, mode)
            XCTAssertEqual(router.selectedTab, .search)
            XCTAssertEqual(router.searchQuery, CouncilSources.query)
            XCTAssertEqual(router.searchResults, [group])
            XCTAssertEqual(router.navigationPath, [.aggregatedGroup(group.id)])
            XCTAssertEqual(router.selectedAggregatedGroupID, group.id)
            XCTAssertEqual(router.selectedDownloadEpisodeIDs, [episode.episodeID])
            XCTAssertEqual(router.scrollAnchorID, episode.episodeID)
        }
    }
}

private struct CouncilSources: Sendable {
    static let query = "脑洞学生会"
    let giri: GiriSource
    let lzi: LziSource
    let failed: String?

    init(failed: String? = nil, giriTitle: String = "学生会也有洞！") {
        self.failed = failed
        let client = IntegrationHTTP { request, _ in
            let url = try XCTUnwrap(request.url)
            let parts = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let params = parts.queryItems ?? []
            XCTAssertEqual(request.httpMethod, "GET")
            let source: String
            let body: String
            switch (url.host, parts.path) {
            case ("m3u8.girigirilove.com", "/api.php/Vod/get_list"):
                XCTAssertTrue(params.contains(URLQueryItem(name: "vod_name", value: Self.query)))
                source = "girigirilove"
                body = #"{"info":{"total":"1","rows":[{"vod_id":27203,"vod_name":"\#(giriTitle)","vod_year":2026}]}}"#
            case ("m3u8.girigirilove.com", "/api.php/Vod/get_detail"):
                XCTAssertEqual(params, [URLQueryItem(name: "vod_id", value: "27203")])
                source = "girigirilove"
                body = #"""
                {"info":{"vod_id":"27203","vod_name":"学生会也有洞！","vod_year":"2026",
                  "vod_play_from":"cht$$$chs",
                  "vod_play_url":"01$https://akua.girigirilove.com/27203/cht/01/playlist.m3u8$$$01$https://akua.girigirilove.com/27203/chs/01/playlist.m3u8"}}
                """#
            case ("lzizy.net", "/api.php/provide/vod/"):
                source = "lzizy"
                XCTAssertTrue(params.contains(URLQueryItem(name: "ac", value: "detail")))
                if params.contains(URLQueryItem(name: "ids", value: "159554")) {
                    body = #"""
                    {"code":1,"list":[{"vod_id":159554,"vod_name":"学生会也有洞！",
                      "vod_play_from":"liangzi$$$lzm3u8",
                      "vod_play_url":"第01集$https://v.lzcdn31.com/share/abc$$$第01集$https://v.lzcdn31.com/abc/index.m3u8"}]}
                    """#
                } else {
                    XCTAssertTrue(params.contains(URLQueryItem(name: "wd", value: Self.query)))
                    body = #"""
                    {"code":"1","page":"1","pagecount":1,"total":1,"list":[
                      {"vod_id":"159554","vod_name":"学生会也有洞！","vod_year":"2026","type_name":"日韩动漫"}]}
                    """#
                }
            default: throw URLError(.badURL)
            }
            return HTTPResponseDTO(statusCode: source == failed ? 503 : 200, url: url,
                                   headers: [:], data: Data(body.utf8))
        }
        giri = GiriSource(client: client)
        lzi = LziSource(client: client)
    }

    func search() async throws -> AggregatedAnimeGroup {
        let coordinator = SearchCoordinator(providers: [giri, lzi], matcher: AnimeMatcher(), debounce: .zero)
        let id = UUID()
        var states: [String: SourceQueryState] = [:]
        var groups: [AggregatedAnimeGroup] = []
        var completions: [UUID] = []
        for await event in await coordinator.search(query: Self.query, queryID: id) {
            switch event {
            case .sourceStatusUpdated(let status): states[status.sourceID] = status.state
            case .groupsUpdated(let update): groups = update
            case .completed(let queryID): completions.append(queryID)
            }
        }
        XCTAssertEqual(completions, [id])
        for source in [giri.descriptor.id, lzi.descriptor.id] {
            XCTAssertEqual(states[source], failed == source ? .failed : .found)
        }
        XCTAssertEqual(groups.count, 1)
        return try XCTUnwrap(groups.first)
    }
}
