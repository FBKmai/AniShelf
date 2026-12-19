import Foundation
import XCTest
@testable import AniShelf

final class WebTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func cookie(_ domain: String, path: String = "/", secure: Bool = false,
                        expiry: Date? = nil) -> StoredCookieDTO {
        StoredCookieDTO(name: "sample", value: "fixture", domain: domain, path: path,
                        expiresDate: expiry, isSecure: secure, isHTTPOnly: true)
    }

    func testHostOnlyAndExplicitDomainGrants() throws {
        let origin = try XCTUnwrap(URL(string: "https://example.org/"))
        let subdomain = try XCTUnwrap(URL(string: "https://video.eu.example.org/play"))
        let hostOnly = cookie("example.org")
        let domain = cookie(".EXAMPLE.ORG")
        let all = [hostOnly, domain, cookie(".org"), cookie("..example.org"), cookie("")]
        XCTAssertEqual(CookieFilter.filter(all, for: origin), [hostOnly, domain])
        XCTAssertEqual(CookieFilter.filter(all, for: subdomain), [domain])
    }

    func testNoCrossSiteOrSuffixConfusion() throws {
        let fromA = [cookie("a.example.org"), cookie(".a.example.org")]
        for host in ["b.example.org", "nota.example.org", "a.example.org.evil.test", "example.org"] {
            let url = try XCTUnwrap(URL(string: "https://\(host)/watch"))
            XCTAssertTrue(CookieFilter.filter(fromA, for: url).isEmpty)
            XCTAssertTrue(CookieFilter.snapshot(fromA, host: host).isEmpty)
        }
    }

    func testPathRequiresBoundaryAndPreservesEscapedSlash() throws {
        let root = cookie("example.org")
        let play = cookie("example.org", path: "/play")
        let nested = cookie("example.org", path: "/play/")
        let all = [root, play, nested]
        func matches(_ suffix: String) throws -> [StoredCookieDTO] {
            let url = try XCTUnwrap(URL(string: "https://example.org" + suffix))
            return CookieFilter.filter(all, for: url)
        }
        XCTAssertEqual(try matches(""), [root])
        XCTAssertEqual(try matches("/play?episode=3"), [root, play])
        XCTAssertEqual(try matches("/play/"), all)
        XCTAssertEqual(try matches("/play/3"), all)
        XCTAssertEqual(try matches("/playlist"), [root])
        XCTAssertEqual(try matches("/Play/3"), [root])
        XCTAssertEqual(try matches("/play%2F3"), [root])
        XCTAssertEqual(CookieFilter.snapshot(all, host: "example.org"), all)
    }

    func testSecureSessionAndExpirationBoundary() throws {
        let session = cookie("example.org")
        let secure = cookie("example.org", secure: true, expiry: now.addingTimeInterval(1))
        let all = [session, secure, cookie("example.org", expiry: now),
                   cookie("example.org", expiry: now.addingTimeInterval(-1))]
        let https = try XCTUnwrap(URL(string: "https://example.org/"))
        let http = try XCTUnwrap(URL(string: "http://example.org/"))
        XCTAssertEqual(CookieFilter.filter(all, for: https, now: now), [session, secure])
        XCTAssertEqual(CookieFilter.filter(all, for: http, now: now), [session])
        XCTAssertEqual(CookieFilter.snapshot(all, host: "example.org", now: now), [session, secure])
    }

    func testFoundationRoundTripKeepsHttpOnlyAndSecure() throws {
        let dto = cookie(".example.org", path: "/account", secure: true)
        let converted = try XCTUnwrap(CookieBridge.httpCookie(dto))
        XCTAssertTrue(converted.isHTTPOnly)
        XCTAssertTrue(converted.isSecure)
        XCTAssertEqual(CookieBridge.storedCookie(converted), dto)
    }

    func testStoreIdentifierIncludesAllFieldsAndFramesBoundaries() {
        func id(_ source: String, _ origin: String, _ account: String) -> UUID {
            WebSessionPool.identifier(for: SessionScope(sourceID: source, origin: origin, accountID: account))
        }
        let origin = "https://a.example.org"
        let baseline = id("a", origin, "one")
        XCTAssertEqual(baseline, id("a", origin, "one"))
        XCTAssertNotEqual(baseline, id("b", origin, "one"))
        XCTAssertNotEqual(baseline, id("a", "https://b.example.org", "one"))
        XCTAssertNotEqual(baseline, id("a", origin, "two"))
        XCTAssertNotEqual(id("a:b", "c", "d"), id("a", "b:c", "d"))
        XCTAssertEqual(id("a", origin, "é"), id("a", origin, "e\u{301}"))
    }

    func testOnlySameOriginHTTPSPagesCanUseSession() throws {
        let scope = SessionScope(sourceID: "a", origin: "https://a.example.org", accountID: "one")
        let valid = try XCTUnwrap(URL(string: "https://A.example.org:443/login"))
        XCTAssertTrue(WebOrigin.permits(valid, for: scope))
        for target in ["http://a.example.org", "https://a.example.org:8443", "https://a.example.org.evil.test",
                       "https://other@a.example.org", "https://b.example.org", "file:///login"] {
            let url = try XCTUnwrap(URL(string: target))
            XCTAssertFalse(WebOrigin.permits(url, for: scope))
        }
    }

    func testChallengeMarkersTakePrecedenceOverMedia() {
        for html in [#"<div class="cf-turnstile"></div>"#,
                     #"<script src="https://challenges.cloudflare.com/turnstile/v0/api.js"></script>"#,
                     #"<form><input name="captcha"></form>"#, "<title>CAPTCHA</title>",
                     #"<div class="g-recaptcha"></div>"#, "<p>请完成人机验证</p>",
                     "<title>Verify you are human</title>", "<script>window._cf_chl_opt = {};</script>"] {
            XCTAssertTrue(WebChallengeDetector.containsChallenge(in: "<video></video>" + html))
        }
        for html in ["<video><source src='episode.mp4'></video>", "<title>正常播放页面</title>",
                     "<footer>Powered by Cloudflare</footer>", "<p>Episode 3: The Challenge</p>"] {
            XCTAssertFalse(WebChallengeDetector.containsChallenge(in: html))
        }
    }
}
