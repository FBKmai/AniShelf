import Foundation
import XCTest
@testable import AniShelf

final class MacCMSCommonTests: XCTestCase {
    private let reference = SourceAnimeReference(sourceID: "test", sourceAnimeID: "42", detailURL: nil)

    private func parse(_ names: String, _ playlists: String) -> MacCMSPlaylistParser.Result {
        MacCMSPlaylistParser.parse(vodPlayFrom: names, vodPlayURL: playlists, reference: reference)
    }

    // 《脑洞学生会 / 学生会也有洞！》: abbreviated paths, no live requests or expiring signatures.
    func testGiriGiriLoveTraditionalAndSimplifiedPlaylists() throws {
        let json = #"""
        {"vod_id":42,"vod_name":"脑洞学生会","vod_play_from":"cht$$$chs",
         "vod_play_url":"01$https://akua.girigirilove.com/cht/01/playlist.m3u8#02$https://akua.girigirilove.com/cht/02/playlist.m3u8$$$01$https://akua.girigirilove.com/chs/01/playlist.m3u8#02$https://akua.girigirilove.com/chs/02/playlist.m3u8"}
        """#
        let vod = try JSONDecoder().decode(MacCMSVodDTO.self, from: Data(json.utf8))
        let result = vod.playlist(sourceID: "girigirilove")
        XCTAssertEqual(result.warnings, [])
        XCTAssertEqual(result.routes.map(\.name), ["cht", "chs"])
        XCTAssertEqual(result.routes.map(\.subtitleTag), ["繁体中文", "简体中文"])
        for route in result.routes {
            XCTAssertFalse(route.isWebShareOnly)
            XCTAssertEqual(route.episodes.map(\.episodeNumber), [1, 2])
            XCTAssertEqual(route.episodes.map(\.title), ["01", "02"])
            for episode in route.episodes {
                XCTAssertTrue(episode.isDirectMedia)
                XCTAssertEqual(episode.routeID, route.id)
                XCTAssertEqual(episode.sourceID, "girigirilove")
                XCTAssertEqual(episode.sourceAnimeID, "42")
                XCTAssertEqual(episode.rawURL, "https://akua.girigirilove.com/\(route.name)/\(episode.title)/playlist.m3u8")
            }
        }
    }

    func testLzizyShareAndHLSPlaylists() throws {
        let json = #"""
        {"vod_id":"0042","vod_name":"学生会也有洞！","vod_play_from":"liangzi$$$lzm3u8",
         "vod_play_url":"第01集$https://v.example.org/share/abc#第02集$https://v.example.org/share/def$$$第01集$https://v.example.org/abc/index.m3u8#第02集$https://v.example.org/def/index.m3u8"}
        """#
        let vod = try JSONDecoder().decode(MacCMSVodDTO.self, from: Data(json.utf8))
        let result = vod.playlist(sourceID: "lzizy")
        XCTAssertEqual(result.warnings, [])
        XCTAssertEqual(result.routes.map(\.name), ["liangzi", "lzm3u8"])
        XCTAssertEqual(result.routes.map(\.isWebShareOnly), [true, false])
        let share = try XCTUnwrap(result.routes.first)
        let direct = try XCTUnwrap(result.routes.last)
        XCTAssertEqual(share.episodes.map(\.isDirectMedia), [false, false])
        XCTAssertEqual(direct.episodes.map(\.isDirectMedia), [true, true])
        XCTAssertEqual(direct.subtitleTag, "HLS 直链")
        XCTAssertEqual(direct.episodes.first?.sourceAnimeID, "0042")
    }

    func testOnlyFirstDollarSplitsAndSignatureIsNotReencoded() throws {
        let raw = "https://cdn.example.org/a$b/file.M3U8?sig=A$b$$c%2f%2B+%3D&x=1&x=2&next=%23%24"
        let result = parse("cht", "EP03$\(raw)")
        let episode = try XCTUnwrap(result.routes.first?.episodes.first)
        XCTAssertEqual(episode.title, "EP03")
        XCTAssertEqual(episode.episodeNumber, 3)
        XCTAssertEqual(episode.rawURL, raw)
        XCTAssertTrue(episode.isDirectMedia)
    }

    func testInteriorGapsBadRoutesAndExtraNamesNeverShiftOtherSlots() {
        let result = parse("cht$$$$$$broken$$$chs$$$extra$$$",
                           "01$https://v.example.org/a.mp4$$$$$$bad#$url#03$#$$$02$https://v.example.org/b.mp4$$$")
        XCTAssertEqual(result.routes.map(\.name), ["cht", "chs"])
        XCTAssertEqual(result.routes.flatMap(\.episodes).map(\.title), ["01", "02"])
        XCTAssertEqual(result.routes.last?.episodes.first?.rawURL, "https://v.example.org/b.mp4")
        XCTAssertTrue(result.warnings.contains(.routeCountMismatch(names: 5, playlists: 4)))
        XCTAssertTrue(result.warnings.contains(.missingRouteName(route: 1)))
        XCTAssertTrue(result.warnings.contains(.invalidEpisode(route: 2, episode: 0)))
        XCTAssertTrue(result.warnings.contains(.noValidEpisodes(route: 2)))
    }

    func testOneSidedEmptySlotsAndSurplusPlaylists() {
        let a = "01$https://v.example.org/a.mp4"
        let b = "02$https://v.example.org/b.mp4"
        let c = "03$https://v.example.org/c.mp4"
        let missingName = parse("a$$$$$$c", "\(a)$$$\(b)$$$\(c)$$$\(b)")
        XCTAssertEqual(missingName.routes.map(\.name), ["a", "c"])
        XCTAssertEqual(missingName.routes.flatMap(\.episodes).map(\.title), ["01", "03"])
        XCTAssertTrue(missingName.warnings.contains(.routeCountMismatch(names: 3, playlists: 4)))
        let missingPlaylist = parse("a$$$b$$$c", "\(a)$$$$$$\(c)")
        XCTAssertEqual(missingPlaylist.routes.map(\.name), ["a", "c"])
        XCTAssertEqual(missingPlaylist.warnings, [.noValidEpisodes(route: 1)])
        XCTAssertEqual(parse("a$$$ ", "\(a)$$$ $$$").warnings, [])
        XCTAssertTrue(parse("", "").routes.isEmpty)
        XCTAssertTrue(parse("a", "##").routes.isEmpty)
    }

    func testMalformedLinksAreSkippedButAnUnknownWebEndpointSurvives() {
        let result = parse("bad$$$other", "01$not-a-url#02$javascript:alert(1)$$$03$https://v.example.org/watch?id=3")
        XCTAssertEqual(result.routes.map(\.name), ["other"])
        XCTAssertTrue(result.warnings.contains(.noValidEpisodes(route: 0)))
        XCTAssertEqual(result.routes.first?.isWebShareOnly, false)
        XCTAssertEqual(result.routes.first?.episodes.first?.isDirectMedia, false)
    }

    func testEpisodeNumbersKeepOriginalOrderAndIgnoreUnnumberedExtras() {
        let titles = ["第12话", "01", "第01集", "EP03", "12.5", "第 4 話", "SP", "1080p", "预告2026"]
        let playlist = titles.map { "\($0)$https://v.example.org/a.mp4" }.joined(separator: "##")
        let episodes = parse("one", "#bad#" + playlist + "#").routes.flatMap(\.episodes)
        XCTAssertEqual(episodes.map(\.title), titles)
        XCTAssertEqual(episodes.map(\.episodeNumber), [12, 1, 1, 3, 12.5, 4, nil, nil, nil])
    }

    func testIdentitySurvivesURLRefreshAndDisambiguatesDuplicateLabels() {
        let original = parse("a$$$a", "01$https://v.example.org/1.mp4#01$https://v.example.org/2.mp4$$$01$https://v.example.org/3.mp4")
        let updated = parse("a", "01$https://v.example.org/1.mp4?sig=new")
        let ids = original.routes.flatMap(\.episodes).map(\.id)
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertEqual(ids.first, updated.routes.first?.episodes.first?.id)
    }

    func testClassificationIsPathBasedNotRouteNameOrQueryBased() {
        let cases: [(String, MediaKind)] = [
            ("https://v.example.org/a.MP4?next=/share/123", .mp4),
            ("https://v.example.org/a.m3u8?sig=%2F", .hls),
            ("https://v.example.org/share/123?next=a.m3u8", .webOnly),
            ("https://v.example.org/watch?src=a.m3u8", .unsupported),
            ("https://v.example.org/x.mp4.html", .unsupported),
            ("https://v.example.org/a.m3u8/extra", .unsupported),
            ("https://v.example.org/shareholder", .unsupported),
            ("file:///a.mp4", .unsupported), ("not a URL.mp4", .unsupported)
        ]
        for (raw, expected) in cases { XCTAssertEqual(MacCMSRouteClassifier.classify(raw), expected, raw) }
        let mixed = parse("liangzi", "01$https://v.example.org/share/abc#02$https://v.example.org/b.mp4")
        XCTAssertEqual(mixed.routes.first?.isWebShareOnly, false)
        XCTAssertEqual(mixed.routes.flatMap(\.episodes).map(\.isDirectMedia), [false, true])
    }

    func testPlayerJSONDecodesExactlyOnceAndStopsAtClosingBrace() {
        let expected = "https://v.example.org/a.m3u8?sig=x%2Fy+z"
        let encoded = "https%3A%2F%2Fv.example.org%2Fa.m3u8%3Fsig%3Dx%252Fy%2Bz"
        let base64 = Data(encoded.utf8).base64EncodedString()
        let plain = #"<script>var player_aaaa = {"meta":{"note":"\"};"},"encrypt":0,"url":"https:\/\/v.example.org\/a.m3u8?sig=x%2Fy+z"}; var other={};</script>"#
        XCTAssertEqual(MacCMSRouteClassifier.playerURL(from: plain), expected)
        XCTAssertEqual(MacCMSRouteClassifier.playerURL(from: #"player_aaaa={"url":"\#(encoded)","encrypt":"1"}"#), expected)
        XCTAssertEqual(MacCMSRouteClassifier.playerURL(from: #"window.player_aaaa = {"encrypt":2,"url":"\#(base64)"};"#), expected)
    }

    func testPlayerRejectsMalformedUnsupportedAndExecutableInputs() {
        for script in ["", "player_aaaa = getConfig()", #"player_aaaa={"url":"abc""#,
                       #"notplayer_aaaa={"url":"abc","encrypt":0}"#,
                       #"player_aaaa={"url":"%ZZ","encrypt":1}"#,
                       #"player_aaaa={"url":"!!!","encrypt":2}"#,
                       #"player_aaaa={"url":"abc","encrypt":3}"#] {
            XCTAssertNil(MacCMSRouteClassifier.playerURL(from: script), script)
        }
    }

    func testCoverUsesImageDirectoryOrSourceBaseAndPreservesEscapes() throws {
        let base = try XCTUnwrap(URL(string: "https://site.example.org"))
        let image = try XCTUnwrap(URL(string: "https://img.example.org/static"))
        var source = SourceDescriptor(id: "test", displayName: "Test", baseURL: base, imageBaseURL: image,
                                      apiBaseURL: nil, allowedHosts: ["site.example.org", "IMG.example.org"],
                                      capabilities: [], isEnabled: false, priority: 0, isBuiltIn: true,
                                      ruleVersion: "1", supportsConfigurableDomain: false)
        let path = "upload/vod/20261001-1/cover.webp?sig=a%2Fb"
        XCTAssertEqual(SourceURLBuilder.coverURL(path, for: source)?.absoluteString, "https://img.example.org/static/" + path)
        XCTAssertEqual(SourceURLBuilder.coverURL("/cover.webp", for: source)?.absoluteString, "https://img.example.org/cover.webp")
        source.imageBaseURL = nil
        XCTAssertEqual(SourceURLBuilder.coverURL(path, for: source)?.absoluteString, "https://site.example.org/" + path)
        let absolute = "https://img.example.org/a.webp"
        XCTAssertEqual(SourceURLBuilder.coverURL(absolute, for: source)?.absoluteString, absolute)
        source.allowedHosts = ["site.example.org"]
        source.imageBaseURL = image
        XCTAssertNil(SourceURLBuilder.coverURL(path, for: source))
    }

    func testRejectsUnsafeURLsAndUnauthorizedHosts() throws {
        let base = try XCTUnwrap(URL(string: "https://site.example.org"))
        for value in ["", "javascript:alert(1)", "data:text/plain,hi", "file:///tmp/a", "http://site.example.org/a",
                      "//evil.example.org/a", "\\\\evil.example.org/a", "https://site.example.org.evil.org/a",
                      "https://evil.example.org@site.example.org/a", "https://site.example.org@evil.example.org/a",
                      "https://site.example.org:0/a", "https://site.example.org:65536/a", "a\nb"] {
            XCTAssertNil(SourceURLBuilder.resolve(value, relativeTo: base, allowedHosts: ["site.example.org"]), value)
        }
        XCTAssertNil(SourceURLBuilder.resolve("/a", relativeTo: base, allowedHosts: []))
    }

    func testSynopsisIsPlainTextWithEntitiesAndNoScripts() {
        let html = "<p>学生会 &amp; 日常</p><style>.x{}</style><script>hidden()</script><p>第二段</p>"
        XCTAssertEqual(SourceURLBuilder.plainText(from: html), "学生会 & 日常 第二段")
        XCTAssertNil(SourceURLBuilder.plainText(from: "<p> </p>"))
        XCTAssertNil(SourceURLBuilder.plainText(from: nil))
    }

    func testDTOHandlesMixedScalarsSuggestAliasesAndCanonicalRoundTrip() throws {
        let json = #"""
        {"code":"1","page":1,"pagecount":"2","total":"21","list":[
          {"vod_id":7,"vod_name":"作品 第二季 (2024)","vod_year":2026,"vod_remarks":null,"type_name":"日本动漫"},
          {"id":"008","name":"作品","pic":"upload/cover.webp"}]}
        """#
        let decoder = JSONDecoder()
        let response = try decoder.decode(MacCMSResponseDTO.self, from: Data(json.utf8))
        XCTAssertEqual(response.code, 1)
        XCTAssertEqual(response.page, 1)
        XCTAssertEqual(response.pageCount, 2)
        XCTAssertEqual(response.total, 21)
        XCTAssertEqual(response.list.map(\.vodID), ["7", "008"])
        XCTAssertEqual(response.list.last?.vodPic, "upload/cover.webp")
        let vod = try XCTUnwrap(response.list.first)
        XCTAssertEqual(SourceMetadataHeuristics.extract(from: vod), .init(year: 2026, seasonNumber: 2, workKind: .tv))
        let data = try JSONEncoder().encode(response)
        XCTAssertEqual(try decoder.decode(MacCMSResponseDTO.self, from: data), response)
        XCTAssertThrowsError(try decoder.decode(MacCMSVodDTO.self, from: Data(#"{"vod_id":{},"vod_name":"x"}"#.utf8)))
    }

    func testMetadataUsesExplicitSignalsAndDoesNotTreatEpisodeAsSeason() {
        let tv = SourceMetadataHeuristics.extract(vodName: "作品", vodRemarks: "更新至第12集 (2025)", vodYear: "未知")
        XCTAssertEqual(tv, .init(year: 2025, seasonNumber: nil, workKind: .tv))
        XCTAssertEqual(SourceMetadataHeuristics.extract(vodName: "作品 第十二季").seasonNumber, 12)
        XCTAssertEqual(SourceMetadataHeuristics.extract(vodName: "作品 第03季").seasonNumber, 3)
        XCTAssertEqual(SourceMetadataHeuristics.extract(vodName: "作品 S02").seasonNumber, 2)
        XCTAssertEqual(SourceMetadataHeuristics.extract(vodName: "作品 Season 4").seasonNumber, 4)
        XCTAssertEqual(SourceMetadataHeuristics.extract(vodName: "作品", typeName: "动画电影").workKind, .movie)
        XCTAssertEqual(SourceMetadataHeuristics.extract(vodName: "作品 剧场版", vodRemarks: "全1集").workKind, .movie)
        XCTAssertEqual(SourceMetadataHeuristics.extract(vodName: "作品OVA").workKind, .ova)
        XCTAssertEqual(SourceMetadataHeuristics.extract(vodName: "作品", vodRemarks: "特别篇").workKind, .special)
        XCTAssertEqual(SourceMetadataHeuristics.extract(vodName: "NOVA 20261001"), .init(year: nil, seasonNumber: nil, workKind: .unknown))
    }
}
