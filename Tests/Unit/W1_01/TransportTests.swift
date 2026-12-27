import Foundation
import Synchronization
import XCTest
@testable import AniShelf

/// A distinct path per XCTest invocation keeps parallel scripts and captured requests separate.
private final class TransportMock: URLProtocol {
    enum Step: Sendable {
        case http(Int, [String: String] = [:])
        case failure(URLError.Code)
        case chunks
        case redirect(URL)
    }

    private struct Script: Sendable {
        var steps: [Step]
        var requests: [URLRequest] = []
    }

    private static let scripts = Mutex<[String: Script]>([:])

    static func install(_ steps: [Step], at url: URL) {
        scripts.withLock { $0[url.path] = Script(steps: steps) }
    }

    static func requests(at url: URL) -> [URLRequest] {
        scripts.withLock { $0[url.path]?.requests ?? [] }
    }

    static func remove(at url: URL) {
        scripts.withLock { $0[url.path] = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let client else { return }
        let received = request
        let step: Step? = Self.scripts.withLock { scripts in
            guard var script = scripts[url.path] else { return nil }
            script.requests.append(received)
            defer { scripts[url.path] = script }
            return script.steps.isEmpty ? nil : script.steps.removeFirst()
        }
        switch step {
        case .http(let code, let headers):
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1",
                                           headerFields: headers)!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data("fixture".utf8))
            client.urlProtocolDidFinishLoading(self)
        case .redirect(let target):
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            var proposed = request
            proposed.url = target
            client.urlProtocol(self, wasRedirectedTo: proposed, redirectResponse: response)
        case .chunks:
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data(repeating: 0x47, count: 20))
            client.urlProtocol(self, didLoad: Data(repeating: 0x04, count: 100))
            client.urlProtocolDidFinishLoading(self)
        case .failure(let code):
            client.urlProtocol(self, didFailWithError: URLError(code))
        case nil:
            client.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
        }
    }
}

private actor DelayRecorder {
    private(set) var values: [TimeInterval] = []
    func record(_ delay: TimeInterval) { values.append(delay) }
}

final class TransportTests: XCTestCase {
    private let url = URL(string: "https://api.example.org/" + UUID().uuidString)!
    private let delays = DelayRecorder()
    private let scope = SessionScope(sourceID: "a", origin: "https://api.example.org", accountID: "first")

    override func tearDown() {
        TransportMock.remove(at: url)
        super.tearDown()
    }

    private func makeClient(_ steps: [TransportMock.Step]) -> SiteHTTPClient {
        TransportMock.install(steps, at: url)
        return SiteHTTPClient(protocolClasses: [TransportMock.self]) { [delays] delay in
            await delays.record(delay)
        }
    }

    private func policy(hosts: Set<String> = ["api.example.org"], scope: SessionScope? = nil,
                        referer: URL? = nil, origin: URL? = nil) -> RequestPolicy {
        RequestPolicy(allowedHosts: hosts, referer: referer, origin: origin, userAgent: "AniShelfTest/1",
                      cookieScope: scope, timeoutSeconds: 12)
    }

    func testProbeStopsAfter32BytesEvenWhenRangeIsIgnored() async throws {
        let client = makeClient([.chunks])
        var probe = policy()
        probe.maximumResponseBytes = 32
        var request = URLRequest(url: url)
        request.setValue("bytes=0-31", forHTTPHeaderField: "Range")
        let result = try await client.send(request, policy: probe)
        XCTAssertEqual(result.data, Data(repeating: 0x47, count: 20) + Data(repeating: 0x04, count: 12))
    }

    func testBoundedReadAndSizeRejectionUsingTaskDelegate() async throws {
        let client = makeClient([.http(200), .http(200)])
        var small = policy()
        small.prefersDirect = true
        small.maximumResponseBytes = 7
        let result = try await client.send(URLRequest(url: url), policy: small)
        XCTAssertEqual(result.data, Data("fixture".utf8))
        small.maximumResponseBytes = 4
        do {
            _ = try await client.send(URLRequest(url: url), policy: small)
            XCTFail("Oversized response accepted")
        } catch AppError.sourceUnavailable { }
    }

    func testDirectSessionRejectsPortChangeBeforeNextRequest() async throws {
        let target = try XCTUnwrap(URL(string: "https://api.example.org:8443" + url.path))
        let client = makeClient([.redirect(target), .http(200)])
        var direct = policy()
        direct.prefersDirect = true
        direct.maximumResponseBytes = 4096
        do {
            _ = try await client.send(URLRequest(url: url), policy: direct)
            XCTFail("Followed a change of origin")
        } catch AppError.ruleRejected { }
        XCTAssertEqual(TransportMock.requests(at: url).count, 1)
    }

    func testExactAllowlistAndHTTPSAuthority() throws {
        let validator = HostValidator(allowedHosts: ["API.EXAMPLE.ORG.", "8.8.8.8", "2606:4700:4700::1111"])
        for good in [url.absoluteString, "https://8.8.8.8", "https://[2606:4700:4700::1111]"] {
            XCTAssertNoThrow(try validator.validate(URL(string: good)), good)
        }
        for bad in ["http://api.example.org", "ftp://api.example.org", "https://user@api.example.org",
                    "https://api.example.org:0", "https://sub.api.example.org", "https://api.example.org.evil.net"] {
            XCTAssertThrowsError(try validator.validate(URL(string: bad)), bad)
        }
        XCTAssertThrowsError(try HostValidator(allowedHosts: []).validate(url))
    }

    func testNonPublicAndAmbiguousAddressesRejectedEvenWhenListed() throws {
        let hosts = ["localhost", "a.localhost.", "printer.local", "corp.internal", "0.0.0.0", "127.3.2.1",
                     "10.20.30.1", "172.16.0.1", "172.31.255.254", "192.168.0.1", "169.254.169.254",
                     "100.64.0.1", "198.18.0.1", "224.0.0.1", "255.255.255.255", "2130706433", "127.1",
                     "0177.0.0.1", "0x7f000001", "[::]", "[::1]", "[fc00::1]", "[fdff::1]", "[fe80::1]",
                     "[febf::1]", "[ff02::1]", "[2001:db8::1]", "[::ffff:127.0.0.1]", "[::ffff:c0a8:1]"]
        for host in hosts {
            let target = try XCTUnwrap(URL(string: "https://\(host)/"))
            let validator = HostValidator(allowedHosts: [host, try XCTUnwrap(target.host)])
            XCTAssertThrowsError(try validator.validate(target), host)
        }
    }

    func testRejectsBeforeSendingIncludingUnlistedPolicyHeaders() async throws {
        let client = makeClient([])
        let outside = URL(string: "https://outside.example.org")!
        for invalid in [policy(hosts: []), policy(referer: outside), policy(origin: outside)] {
            do {
                _ = try await client.send(URLRequest(url: url), policy: invalid)
                XCTFail("Expected policy rejection")
            } catch AppError.ruleRejected { }
        }
        XCTAssertTrue(TransportMock.requests(at: url).isEmpty)
    }

    func testPolicyHeadersAndResponseDTO() async throws {
        let client = makeClient([.http(200, ["X-Result": "ok"])])
        let page = URL(string: "https://www.example.org/page?q=2#section")!
        let policy = policy(hosts: ["api.example.org", "www.example.org"], referer: page, origin: page)
        let response = try await client.send(URLRequest(url: url), policy: policy)
        let sent = try XCTUnwrap(TransportMock.requests(at: url).first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "User-Agent"), "AniShelfTest/1")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Referer"), "https://www.example.org/page?q=2")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Origin"), "https://www.example.org")
        XCTAssertEqual(sent.timeoutInterval, 12)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.url, url)
        XCTAssertEqual(response.data, Data("fixture".utf8))
        XCTAssertEqual(response.headers.first { $0.key.lowercased() == "x-result" }?.value, "ok")
    }

    func testCrossOriginRedirectDoesNotRestoreCredentialsFromCookieJar() async throws {
        let target = URL(string: "https://cdn.example.org" + url.path)!
        let parentField = "id=\(UUID().uuidString); Domain=example.org; Path=/; Secure"
        let client = makeClient([.http(200, ["Set-Cookie": parentField]),
                                 .redirect(target), .http(200)])
        let policy = policy(hosts: ["api.example.org", "cdn.example.org"], scope: scope, referer: url, origin: url)
        _ = try await client.send(URLRequest(url: url), policy: policy)
        var request = URLRequest(url: url)
        request.setValue(UUID().uuidString, forHTTPHeaderField: "Authorization")
        let result = try await client.send(request, policy: policy)
        XCTAssertEqual(result.url, target)
        let requests = TransportMock.requests(at: url)
        XCTAssertEqual(requests.count, 3)
        let initial = try XCTUnwrap(requests.dropFirst().first)
        XCTAssertNotNil(initial.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNotNil(initial.value(forHTTPHeaderField: "Authorization"))
        let next = try XCTUnwrap(requests.last)
        for name in ["Cookie", "Authorization", "Referer", "Origin"] {
            XCTAssertNil(next.value(forHTTPHeaderField: name), name)
        }
        XCTAssertFalse(next.httpShouldHandleCookies)
    }

    func testRejectedRedirectNeverReachesTarget() async throws {
        let target = URL(string: "https://outside.example.org" + url.path)!
        let client = makeClient([.redirect(target), .http(200)])
        do {
            _ = try await client.send(URLRequest(url: url), policy: policy())
            XCTFail("Expected blocked redirect")
        } catch AppError.ruleRejected { }
        XCTAssertEqual(TransportMock.requests(at: url).count, 1)
    }

    func testRedirectValidatesEveryHopAndDoesNotReplayForms() throws {
        let validator = HostValidator(allowedHosts: ["api.example.org", "cdn.example.org", "10.0.0.1"])
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil))
        var original = URLRequest(url: url)
        for name in ["Cookie", "Authorization", "Referer"] {
            original.setValue(UUID().uuidString, forHTTPHeaderField: name)
        }
        let delegate = RedirectPolicy(validator: validator, request: original)
        let same = try XCTUnwrap(delegate.redirect(original, from: response, in: session))
        XCTAssertNotNil(same.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNotNil(same.value(forHTTPHeaderField: "Cookie"))
        var proposed = original
        proposed.url = URL(string: "https://api.example.org:8443/other")
        let changed = try XCTUnwrap(delegate.redirect(proposed, from: response, in: session))
        XCTAssertNil(changed.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(changed.value(forHTTPHeaderField: "Cookie"))
        let later = try XCTUnwrap(delegate.redirect(original, from: response, in: session))
        XCTAssertNil(later.value(forHTTPHeaderField: "Referer"))
        for target in ["https://10.0.0.1", "http://api.example.org", "https://other.example.org"] {
            proposed.url = URL(string: target)
            let check = RedirectPolicy(validator: validator, request: original)
            XCTAssertNil(check.redirect(proposed, from: response, in: session))
            XCTAssertTrue(check.rejected)
        }
        proposed.url = URL(string: "https://cdn.example.org")
        proposed.httpMethod = "POST"
        proposed.httpBody = Data([1])
        XCTAssertNil(delegate.redirect(proposed, from: response, in: session))
    }

    func testGETRetriesOnceAndReturnsFinalServerError() async throws {
        let client = makeClient([.http(503), .http(502), .http(200)])
        let result = try await client.send(URLRequest(url: url), policy: policy())
        XCTAssertEqual(result.statusCode, 502)
        XCTAssertEqual(TransportMock.requests(at: url).count, 2)
        let waits = await delays.values
        XCTAssertEqual(waits, [0.5])
    }

    func testTransientFailureRecoversButOfflineAndTrustErrorsDoNotRetry() async throws {
        let client = makeClient([.failure(.networkConnectionLost), .http(200),
                                 .failure(.notConnectedToInternet), .failure(.serverCertificateUntrusted)])
        let request = URLRequest(url: url)
        let result = try await client.send(request, policy: policy())
        XCTAssertEqual(result.statusCode, 200)
        do {
            _ = try await client.send(request, policy: policy())
            XCTFail("Expected offline error")
        } catch let error as AppError {
            XCTAssertEqual(error, .networkUnavailable)
        }
        do {
            _ = try await client.send(request, policy: policy(scope: scope))
            XCTFail("Expected trust failure")
        } catch AppError.sourceUnavailable { }
        let waits = await delays.values
        XCTAssertEqual(waits, [0.5])
        XCTAssertEqual(TransportMock.requests(at: url).count, 4)
    }

    func testHEADRetriesTransientErrorWithSharedRetryBudget() async throws {
        let client = makeClient([.failure(.timedOut), .http(429, ["Retry-After": "2"]), .http(200)])
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let result = try await client.send(request, policy: policy())
        XCTAssertEqual(result.statusCode, 429)
        XCTAssertEqual(TransportMock.requests(at: url).count, 2)
        let waits = await delays.values
        XCTAssertEqual(waits, [0.5])
    }

    func testNoRetryOnClientErrorsPOSTOrUnusableRateLimit() async throws {
        let client = makeClient([.http(401), .http(403), .http(404), .http(429),
                                 .http(429, ["Retry-After": "3600"]), .http(503),
                                 .http(429, ["Retry-After": "1"]), .failure(.timedOut)])
        var request = URLRequest(url: url)
        for code in [401, 403, 404, 429, 429, 503, 429] {
            if code == 503 { request.httpMethod = "POST" }
            let result = try await client.send(request, policy: policy())
            XCTAssertEqual(result.statusCode, code)
        }
        do {
            _ = try await client.send(request, policy: policy(scope: scope))
            XCTFail("Expected POST timeout")
        } catch let error as AppError {
            XCTAssertEqual(error, .sourceTimeout(sourceID: scope.sourceID))
        }
        let waits = await delays.values
        XCTAssertTrue(waits.isEmpty)
        XCTAssertEqual(TransportMock.requests(at: url).count, 8)
    }

    func testRetryAfterParsingAndBackoff() async throws {
        let epoch = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(RetryPolicy.retryAfter(" 15 "), 15)
        XCTAssertEqual(RetryPolicy.retryAfter("Thu, 01 Jan 1970 00:01:00 GMT", now: epoch), 60)
        XCTAssertEqual(RetryPolicy.retryAfter("Wed, 31 Dec 1969 23:59:00 GMT", now: epoch), 0)
        for invalid in ["-1", "+2", "1.5", "", "junk", "99999999999999999999999"] {
            XCTAssertNil(RetryPolicy.retryAfter(invalid), invalid)
        }
        let client = makeClient([.http(429, ["retry-after": "7"]), .http(200)])
        let result = try await client.send(URLRequest(url: url), policy: policy())
        XCTAssertEqual(result.statusCode, 200)
        let waits = await delays.values
        XCTAssertEqual(waits, [7])
    }

    func testCancellationStopsBackoff() async throws {
        TransportMock.install([.http(503), .http(200)], at: url)
        let client = SiteHTTPClient(protocolClasses: [TransportMock.self]) { _ in throw CancellationError() }
        do {
            _ = try await client.send(URLRequest(url: url), policy: policy())
            XCTFail("Expected cancellation")
        } catch is CancellationError { }
        XCTAssertEqual(TransportMock.requests(at: url).count, 1)
    }

    func testCookieIsolationBySourceOriginAndAccountAndStatelessRequests() async throws {
        let pair = "id=\(UUID().uuidString)"
        let guest = "id=\(UUID().uuidString); Path=/; Secure"
        let client = makeClient([.http(200, ["Set-Cookie": pair + "; Path=/; Secure; HttpOnly"]),
                                 .http(200), .http(200), .http(200), .http(200),
                                 .http(200, ["Set-Cookie": guest]), .http(200), .http(200)])
        let scopes: [SessionScope?] = [
            scope, scope,
            SessionScope(sourceID: "b", origin: scope.origin, accountID: scope.accountID),
            SessionScope(sourceID: scope.sourceID, origin: "https://www.example.org", accountID: scope.accountID),
            SessionScope(sourceID: scope.sourceID, origin: scope.origin, accountID: "second"),
            nil, nil, scope
        ]
        for item in scopes {
            _ = try await client.send(URLRequest(url: url), policy: policy(scope: item))
        }
        let fields = TransportMock.requests(at: url).map { $0.value(forHTTPHeaderField: "Cookie") }
        XCTAssertEqual(fields, [nil, pair, nil, nil, nil, nil, nil, pair])
    }

    func testDownloadGateIsWifiOnlyByDefaultAndOfflineAlwaysPauses() {
        let wifi = NetworkMonitor.Status(connected: true, wifi: true, cellular: false)
        let mobile = NetworkMonitor.Status(connected: true, wifi: false, cellular: true)
        let offline = NetworkMonitor.Status(connected: false, wifi: true, cellular: false)
        let other = NetworkMonitor.Status(connected: true, wifi: false, cellular: false)
        XCTAssertEqual([wifi, mobile, offline, other], [.wifi, .cellular, .offline, .other])
        XCTAssertTrue(wifi.allowsDownloads())
        XCTAssertFalse(mobile.allowsDownloads())
        XCTAssertFalse(other.allowsDownloads())
        XCTAssertTrue(mobile.allowsDownloads(wifiOnly: false))
        XCTAssertFalse(offline.allowsDownloads(wifiOnly: false))
    }
}
