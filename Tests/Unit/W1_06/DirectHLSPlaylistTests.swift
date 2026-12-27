import Foundation
import XCTest
@testable import AniShelf

final class DirectHLSPlaylistTests: XCTestCase {
    private let base = URL(string: "https://v.lzcdn31.com/show/episode/index.m3u8?old=1")!
    private let relay = "http://127.0.0.1:9123/r/"

    private func rewrite(_ source: String) throws -> (text: String, urls: [String]) {
        var urls: [String] = []
        let data = try DirectHLSPlaylist.rewrite(Data(source.utf8), baseURL: base) { remote in
            urls.append(remote.absoluteString)
            return relay + String(urls.count)
        }
        return (String(decoding: data, as: UTF8.self), urls)
    }

    private func reject(_ source: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try DirectHLSPlaylist.rewrite(Data(source.utf8), baseURL: base) { _ in
            XCTFail("Invalid playlist registered a route", file: file, line: line)
            return relay + "1"
        }, file: file, line: line)
    }

    func testLziMasterAndMixedPlaylist() throws {
        let master = "#EXTM3U\r\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\r\n2000k/hls/mixed.m3u8\r\n"
        let variant = try rewrite("\u{FEFF}" + master)
        XCTAssertEqual(variant.text, "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\n\(relay)1\n")
        XCTAssertEqual(variant.urls, ["https://v.lzcdn31.com/show/episode/2000k/hls/mixed.m3u8"])
        let mixed = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:8
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:7.50,
        /show/episode/2000k/hls/000.ts?a=a%2Fb+c&n=2
        #EXT-X-DISCONTINUITY
        #EXTINF:6.25,第二段
        https://v.lzcdn31.com/other/001.ts
        #EXT-X-ENDLIST
        """
        let media = try rewrite(mixed)
        XCTAssertEqual(media.urls, ["https://v.lzcdn31.com/show/episode/2000k/hls/000.ts?a=a%2Fb+c&n=2",
                                    "https://v.lzcdn31.com/other/001.ts"])
        XCTAssertTrue(media.text.contains("#EXTINF:7.50,\n\(relay)1\n#EXT-X-DISCONTINUITY"))
        XCTAssertTrue(media.text.hasSuffix("#EXTINF:6.25,第二段\n\(relay)2\n#EXT-X-ENDLIST"))
        XCTAssertFalse(media.text.contains("#EXT-X-KEY"))
    }

    func testMasterAttributesPreserveQuotedCommasAndInlineAudio() throws {
        let master = """
        #EXTM3U
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="A,B",URI="../audio.m3u8?x=1,2&y=a=b",DEFAULT=YES
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="b",NAME="Original"
        #EXT-X-I-FRAME-STREAM-INF:URI="/frames.m3u8",BANDWIDTH=1234
        #EXT-X-SESSION-DATA:DATA-ID="org.example.data",URI="info.json"
        #EXT-X-STREAM-INF:BANDWIDTH=2500000,CODECS="avc1.640028,mp4a.40.2",AUDIO="a"
        video.m3u8
        """
        let result = try rewrite(master)
        XCTAssertEqual(result.urls, ["https://v.lzcdn31.com/show/audio.m3u8?x=1,2&y=a=b",
                                     "https://v.lzcdn31.com/frames.m3u8",
                                     "https://v.lzcdn31.com/show/episode/info.json",
                                     "https://v.lzcdn31.com/show/episode/video.m3u8"])
        XCTAssertEqual(result.text, master.replacingOccurrences(of: "../audio.m3u8?x=1,2&y=a=b", with: relay + "1")
            .replacingOccurrences(of: "/frames.m3u8", with: relay + "2")
            .replacingOccurrences(of: "info.json", with: relay + "3")
            .replacingOccurrences(of: "video.m3u8", with: relay + "4"))
    }

    func testMapAndLowLatencyReferences() throws {
        let result = try rewrite("""
        #EXTM3U
        #EXT-X-VERSION:9
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="80@0"
        #EXTINF:2,
        #EXT-X-BYTERANGE:256@80
        file.mp4
        #EXT-X-PART:DURATION=0.5,URI="part.m4s"
        #EXT-X-PRELOAD-HINT:TYPE=PART,URI="next.m4s"
        #EXT-X-RENDITION-REPORT:URI="../alt.m3u8",LAST-MSN=12
        """)
        XCTAssertEqual(result.urls.count, 5)
        XCTAssertTrue(result.text.contains("#EXT-X-MAP:URI=\"\(relay)1\",BYTERANGE=\"80@0\""))
        XCTAssertTrue(result.text.contains("#EXT-X-BYTERANGE:256@80\n\(relay)2"))
        XCTAssertTrue(result.text.contains("URI=\"\(relay)5\",LAST-MSN=12"))
    }

    func testDateRangeRewritesVendorURIAndRejectsCrossOriginRenditions() throws {
        let result = try rewrite("""
        #EXTM3U
        #EXT-X-DATERANGE:ID="ad",START-DATE="2026-12-27T00:00:00Z",X-ASSET-URI="/ad.m3u8"
        #EXTINF:1,
        main.ts
        """)
        XCTAssertEqual(result.urls, ["https://v.lzcdn31.com/ad.m3u8", "https://v.lzcdn31.com/show/episode/main.ts"])
        XCTAssertTrue(result.text.contains("X-ASSET-URI=\"\(relay)1\""))
        reject("""
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Audio",URI="https://other.example/audio.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="a"
        video.m3u8
        """)
    }

    func testUnsafeAddressesInLinesAndAttributesAreRejectedBeforeMapping() throws {
        for uri in ["http://v.lzcdn31.com/a", "https://v.lzcdn31.com:8443/a", "https://other.example/a",
                    "https://user@v.lzcdn31.com/a", "//v.lzcdn31.com/a", "file:///a", "data:,a", "skd://a",
                    "https:foo", "a\\b", "a#fragment", "{$host}/a", "bad%GG", "a b", "a\u{0}b"] {
            reject("#EXTM3U\n#EXTINF:1,\ngood.ts\n#EXTINF:1,\n\(uri)")
            reject("#EXTM3U\n#EXT-X-MAP:URI=\"\(uri)\"\n#EXTINF:1,\nfile.mp4")
        }
        for origin in ["http://v.lzcdn31.com", "https://127.0.0.1", "https://localhost", "https://10.0.0.1"] {
            let data = Data("#EXTM3U\n#EXTINF:1,\na.ts".utf8)
            XCTAssertThrowsError(try DirectHLSPlaylist.rewrite(data, baseURL: try XCTUnwrap(URL(string: origin))) { _ in relay })
        }
    }

    func testKeysSteeringAndIndirectURIsNeverReachMapper() {
        for tag in ["#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"", "#EXT-X-KEY:METHOD=NONE,URI=\"key.bin\"",
                    "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"skd://asset\"", "#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"key.bin\"",
                    "#EXT-X-CONTENT-STEERING:SERVER-URI=\"steer.json\"", "#EXT-X-DEFINE:NAME=\"a\",VALUE=\"b\"",
                    "#EXT-X-DATERANGE:ID=\"ad\",X-ASSET-LIST=\"ads.json\"", "#EXT-X-UNKNOWN:URI=\"external\""] {
            reject("#EXTM3U\n#EXTINF:1,\ngood.ts\n\(tag)\n#EXTINF:1,\nnext.ts")
        }
    }

    func testMalformedOrDanglingPlaylists() {
        reject("<html>error</html>")
        for body in ["", "#EXTM3U", "orphan.ts", "#EXTINF:1,", "#EXT-X-STREAM-INF:BANDWIDTH=1",
                     "#EXTINF:1,\n#EXTINF:2,\na.ts", "#EXTINF:nan,\na.ts", "#EXTINF:-1,\na.ts",
                     "#EXTINF:1,\n#EXT-X-ENDLIST\na.ts", "#EXTINF:1,\na.ts\n#EXT-X-DISCONTINUITY",
                     "#EXTINF:1,\na.ts\n#EXT-X-STREAM-INF:BANDWIDTH=1\nb.m3u8",
                     "#EXT-X-MAP:URI=missingQuotes\n#EXTINF:1,\na.ts", "#EXT-X-MAP:URI=\"a\",URI=\"b\"\n#EXTINF:1,\na.ts",
                     "#EXT-X-MAP:URI=\"unfinished\n#EXTINF:1,\na.ts", "#EXT-X-MAP:URI=\"a\"\n#EXT-X-ENDLIST"] {
            reject("#EXTM3U\n" + body)
        }
        var data = Data("#EXTM3U\n#EXTINF:1,\na.ts\n#".utf8)
        data.append(0xff)
        XCTAssertThrowsError(try DirectHLSPlaylist.rewrite(data, baseURL: base) { _ in relay })
    }

    func testBoundsAndMapperContract() {
        reject("#EXTM3U\n#EXTINF:1,\n" + String(repeating: "a", count: 16_385))
        reject("#EXTM3U\n" + String(repeating: "#EXTINF:1,\na.ts\n", count: 10_001))
        reject("#EXTM3U\n" + String(repeating: "#", count: 2 * 1024 * 1024))
        let data = Data("#EXTM3U\n#EXTINF:1,\na.ts".utf8)
        for bad in ["relative", "https://other.example/a", "http://127.0.0.1.evil.example/a", relay + "a\nb"] {
            XCTAssertThrowsError(try DirectHLSPlaylist.rewrite(data, baseURL: base) { _ in bad })
        }
        XCTAssertThrowsError(try DirectHLSPlaylist.rewrite(data, baseURL: base) { _ in throw AppError.cancelled }) {
            XCTAssertEqual($0 as? AppError, .cancelled)
        }
    }
}
