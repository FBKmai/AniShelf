import Foundation
import Security
import XCTest
@testable import AniShelf

private let primary = SessionScope(sourceID: "a", origin: "https://a.example.org", accountID: "one")
private let otherAccount = SessionScope(sourceID: "a", origin: primary.origin, accountID: "two")
private let otherSite = SessionScope(sourceID: "b", origin: "https://b.example.org", accountID: "one")

private func credentials() -> CredentialPayload {
    CredentialPayload(username: "fixture+name", password: UUID().uuidString)
}

private func response(_ status: Int, _ body: String = "", path: String = "/resource",
                      headers: [String: String] = [:]) -> HTTPResponseDTO {
    HTTPResponseDTO(statusCode: status, url: URL(string: primary.origin + path)!, headers: headers, data: Data(body.utf8))
}

/// A rendezvous, not a timing assumption. Cancellation deliberately does not release the wait.
private actor Gate {
    private var arrived = 0
    private var open = false
    private var pending: [CheckedContinuation<Void, Never>] = []
    private var observers: [(Int, CheckedContinuation<Void, Never>)] = []

    func pause() async {
        arrived += 1
        for (count, waiter) in observers where count <= arrived { waiter.resume() }
        observers.removeAll { $0.0 <= arrived }
        if !open { await withCheckedContinuation { pending.append($0) } }
    }

    func waitFor(_ count: Int = 1) async {
        if arrived < count { await withCheckedContinuation { observers.append((count, $0)) } }
    }

    func release() {
        open = true
        for waiter in pending { waiter.resume() }
        pending.removeAll()
    }
}

private actor ProfileStub: AuthProfileProtocol {
    nonisolated let sourceID: String
    nonisolated let method = AuthMethod.macCMSForm
    private let gate: Gate?
    private var errors: [AppError]
    private(set) var calls = 0

    init(sourceID: String = primary.sourceID, gate: Gate? = nil, errors: [AppError] = []) {
        self.sourceID = sourceID
        self.gate = gate
        self.errors = errors
    }

    nonisolated func classify(_ response: AuthResponseContext) -> AuthDecision {
        AuthResponseInspector().classify(response)
    }

    func login(scope: SessionScope, credentials: CredentialPayload) async throws -> SessionSnapshot {
        calls += 1
        await gate?.pause()
        if !errors.isEmpty { throw errors.removeFirst() }
        let item = StoredCookieDTO(name: "sid", value: UUID().uuidString, domain: URL(string: scope.origin)!.host!,
                                   path: "/", expiresDate: nil, isSecure: true, isHTTPOnly: true)
        return SessionSnapshot(scope: scope, generation: 0, cookies: [item], bearerToken: nil,
                               expiresAt: nil, validatedAt: Date())
    }
}

private actor CookieStub: CookieBridging {
    private var values: [SessionScope: [StoredCookieDTO]] = [:]
    private(set) var replacements = 0
    private let gate: Gate?

    init(gate: Gate? = nil) { self.gate = gate }

    func cookies(for scope: SessionScope) async throws -> [StoredCookieDTO] { values[scope] ?? [] }
    func replaceCookies(_ cookies: [StoredCookieDTO], for scope: SessionScope) async throws {
        replacements += 1
        await gate?.pause()
        values[scope] = cookies
    }
    func clearCookies(for scope: SessionScope) async throws { values[scope] = nil }
}

private actor HTTPStub: SiteHTTPClientProtocol {
    private var responses: [HTTPResponseDTO]
    private(set) var requests: [URLRequest] = []
    private(set) var policies: [RequestPolicy] = []

    init(_ responses: [HTTPResponseDTO]) { self.responses = responses }

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        requests.append(request)
        policies.append(policy)
        guard !responses.isEmpty else { throw AppError.networkUnavailable }
        return responses.removeFirst()
    }
}

private actor Counter {
    private(set) var count = 0
    func increment() { count += 1 }
}

private func expectError<T: Sendable>(_ expected: AppError, file: StaticString = #filePath, line: UInt = #line,
                                      _ operation: @Sendable () async throws -> T) async {
    do {
        _ = try await operation()
        XCTFail("Expected an error", file: file, line: line)
    } catch {
        XCTAssertTrue((error as? AppError) == expected, "Unexpected error", file: file, line: line)
    }
}

final class AuthTests: XCTestCase {
    func testKeychainAccessibilityAndAtomicReplacement() async throws {
        let service = "org.example.AniShelf.tests." + UUID().uuidString
        let vault = KeychainCredentialVault(service: service)
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service, kSecAttrAccount as String: primary.key]
        defer { _ = SecItemDelete(item as CFDictionary) }
        for background in [false, true, false] {
            let payload = credentials()
            try await vault.save(payload, for: primary, allowLockedBackgroundRelogin: background)
            let loaded = try await vault.load(for: primary)
            let stale = try await vault.loadSession(for: primary)
            XCTAssertTrue(loaded == payload && stale == nil)
            let snapshot = SessionSnapshot(scope: primary, generation: 1, cookies: [], bearerToken: UUID().uuidString,
                                           expiresAt: nil, validatedAt: Date(timeIntervalSince1970: 100))
            let grant = StoredSession(snapshot: snapshot, refreshToken: UUID().uuidString)
            try await vault.saveSession(grant, for: primary)
            let saved = try await vault.loadSession(for: primary)
            XCTAssertTrue(saved == grant)
            var query = item
            query[kSecReturnAttributes as String] = true
            var attributes: CFTypeRef?
            XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &attributes), errSecSuccess)
            let actual = (attributes as? [String: Any])?[kSecAttrAccessible as String] as? String
            let expected = background ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            XCTAssertEqual(actual, expected as String)
        }
        try await vault.delete(for: primary)
        try await vault.delete(for: primary)
        let erased = try await vault.load(for: primary) == nil
        XCTAssertTrue(erased)
    }

    func testSixteenExpiredRequestsShareOneLoginAndReplayOnce() async throws {
        let vault = InMemoryCredentialVault()
        try await vault.save(credentials(), for: primary)
        let seed = SessionSnapshot(scope: primary, generation: 7, cookies: [], bearerToken: nil,
                                   expiresAt: nil, validatedAt: Date())
        try await vault.saveSession(StoredSession(snapshot: seed, refreshToken: nil), for: primary)
        let profile = ProfileStub()
        let broker = SessionBroker(profiles: [profile], vault: vault)
        let gate = Gate()
        let attempts = Counter()
        let generations = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    try await broker.withSession(for: primary, replaySafe: true) { current in
                        await attempts.increment()
                        if current.generation == 7 {
                            await gate.pause()
                            throw AppError.sessionExpired(sourceID: primary.sourceID)
                        }
                        return current.generation
                    }
                }
            }
            await gate.waitFor(16)
            await gate.release()
            var results: [Int] = []
            for try await value in group { results.append(value) }
            return results
        }
        let stale = try await broker.refresh(for: primary, failedGeneration: 7)
        let logins = await profile.calls
        let total = await attempts.count
        XCTAssertEqual(generations, Array(repeating: 8, count: 16))
        XCTAssertEqual(stale.generation, 8)
        XCTAssertEqual(logins, 1)
        XCTAssertEqual(total, 32)
    }

    func testLogoutRejectsLateUncancellableLoginBeforeAnyWrite() async throws {
        let gate = Gate()
        let vault = InMemoryCredentialVault()
        try await vault.save(credentials(), for: primary)
        let profile = ProfileStub(gate: gate)
        let cookies = CookieStub()
        let broker = SessionBroker(profiles: [profile], vault: vault, cookieBridge: cookies)
        let pending = Task { try await broker.session(for: primary) }
        await gate.waitFor()
        try await broker.logout(scope: primary)
        await gate.release()
        await expectError(.cancelled) { try await pending.value }
        await expectError(.loginRequired(sourceID: primary.sourceID)) { try await broker.session(for: primary) }
        let saved = try await vault.loadSession(for: primary)
        let passwordGone = try await vault.load(for: primary) == nil
        let replacements = await cookies.replacements
        XCTAssertTrue(saved == nil && passwordGone)
        XCTAssertEqual(replacements, 0)
    }

    func testLogoutDrainsSuspendedCookieCommit() async throws {
        let gate = Gate()
        let cookies = CookieStub(gate: gate)
        let vault = InMemoryCredentialVault()
        try await vault.save(credentials(), for: primary)
        let broker = SessionBroker(profiles: [ProfileStub()], vault: vault, cookieBridge: cookies)
        let pending = Task { try await broker.session(for: primary) }
        await gate.waitFor()
        let logout = Task { try await broker.logout(scope: primary) }
        await gate.release()
        try await logout.value
        _ = await pending.result
        let remaining = try await cookies.cookies(for: primary)
        let saved = try await vault.loadSession(for: primary)
        XCTAssertTrue(remaining.isEmpty && saved == nil)
        await expectError(.loginRequired(sourceID: "a")) { try await broker.session(for: primary) }
    }

    func testScopeIsolationAndCookieRestoration() async throws {
        let a = ProfileStub()
        let b = ProfileStub(sourceID: otherSite.sourceID)
        let vault = InMemoryCredentialVault()
        let cookies = CookieStub()
        let broker = SessionBroker(profiles: [a, b], vault: vault, cookieBridge: cookies)
        for scope in [primary, otherSite, otherAccount] {
            try await vault.save(credentials(), for: scope)
            let result = try await broker.session(for: scope)
            let bridged = try await cookies.cookies(for: scope)
            XCTAssertEqual(result.scope, scope)
            XCTAssertTrue(!bridged.isEmpty && bridged == result.cookies)
        }
        try await broker.logout(scope: primary)
        let fresh = SessionBroker(profiles: [a, b], vault: vault, cookieBridge: cookies)
        for scope in [otherSite, otherAccount] {
            let saved = try await fresh.session(for: scope)
            XCTAssertEqual(saved.scope, scope)
        }
        let cleared = try await cookies.cookies(for: primary)
        let callsA = await a.calls
        let callsB = await b.calls
        XCTAssertTrue(cleared.isEmpty)
        XCTAssertEqual(callsA, 2)
        XCTAssertEqual(callsB, 1)
        XCTAssertNotEqual(primary.key, otherAccount.key)
        XCTAssertNotEqual(primary.key, SessionScope(sourceID: "a", origin: otherSite.origin, accountID: "one").key)
        XCTAssertNotEqual(SessionScope(sourceID: "a:b", origin: "c", accountID: "d").key,
                          SessionScope(sourceID: "a", origin: "b:c", accountID: "d").key)
    }

    func testCooldownAndManualStops() throws {
        var breaker = LoginCircuitBreaker()
        let now = Date(timeIntervalSince1970: 100)
        let until = now.addingTimeInterval(600)
        XCTAssertEqual(breaker.recordFailure(.networkUnavailable, for: primary, now: now), .networkUnavailable)
        try breaker.check(primary, now: now)
        XCTAssertEqual(breaker.recordFailure(.networkUnavailable, for: primary, now: now),
                       .circuitBreakerOpen(sourceID: primary.sourceID, retryAfter: until))
        XCTAssertThrowsError(try breaker.check(primary, now: until.addingTimeInterval(-1)))
        try breaker.check(otherAccount, now: now)
        try breaker.check(primary, now: until)
        for stop in [AppError.invalidCredentials(sourceID: "a"), .verificationRequired(sourceID: "a", url: nil)] {
            _ = breaker.recordFailure(stop, for: primary, now: now)
            XCTAssertThrowsError(try breaker.check(primary, now: .distantFuture)) { error in
                XCTAssertTrue(error as? AppError == stop)
            }
            breaker.reset(primary)
            try breaker.check(primary)
        }
    }

    func testTwoFailedFlightsOpenCircuit() async throws {
        let profile = ProfileStub(errors: [.networkUnavailable, .networkUnavailable])
        let vault = InMemoryCredentialVault()
        try await vault.save(credentials(), for: primary)
        let broker = SessionBroker(profiles: [profile], vault: vault)
        await expectError(.networkUnavailable) { try await broker.session(for: primary) }
        for _ in 0..<2 {
            do {
                _ = try await broker.session(for: primary)
                XCTFail("Expected cooldown")
            } catch AppError.circuitBreakerOpen(let id, let until) {
                XCTAssertEqual(id, primary.sourceID)
                XCTAssertGreaterThan(until.timeIntervalSinceNow, 590)
            }
        }
        let calls = await profile.calls
        XCTAssertEqual(calls, 2)
    }

    func testBadPasswordBlocksUntilReplacement() async throws {
        let stop = AppError.invalidCredentials(sourceID: primary.sourceID)
        let profile = ProfileStub(errors: [stop])
        let broker = SessionBroker(profiles: [profile], vault: InMemoryCredentialVault())
        try await broker.updateCredentials(credentials(), for: primary)
        for _ in 0..<3 { await expectError(stop) { try await broker.session(for: primary) } }
        let before = await profile.calls
        XCTAssertEqual(before, 1)
        try await broker.updateCredentials(credentials(), for: primary)
        _ = try await broker.session(for: primary)
        let after = await profile.calls
        XCTAssertEqual(after, 2)
    }

    func testGETReplaysAtMostOnceAndPOSTNeverReplays() async throws {
        let profile = ProfileStub()
        let vault = InMemoryCredentialVault()
        try await vault.save(credentials(), for: primary)
        let broker = SessionBroker(profiles: [profile], vault: vault)
        for (method, expected) in [("POST", 1), ("GET", 2)] {
            let attempts = Counter()
            await expectError(.sessionExpired(sourceID: primary.sourceID)) {
                try await broker.perform(for: primary, method: method) { _ in
                    await attempts.increment()
                    return response(401)
                }
            }
            let count = await attempts.count
            XCTAssertEqual(count, expected)
        }
        let calls = await profile.calls
        XCTAssertEqual(calls, 2)
    }

    func testInspectorDecisions() {
        let inspector = AuthResponseInspector()
        let cases: [(HTTPResponseDTO, AuthDecision)] = [
            (response(401), .expired), (response(403), .permissionDenied),
            (response(403, "Request has expired"), .mediaURLExpired),
            (response(429, headers: ["retry-AFTER": "15"]), .rateLimited(retryAfter: 15)),
            (response(302, headers: ["location": "/user/login.html"]), .loginRequired),
            (response(200, path: "/login"), .loginRequired),
            (response(200, #"{"code":401}"#), .loginRequired), (response(200, "请先登录"), .loginRequired),
            (response(401, "密码错误"), .invalidCredentials), (response(204), .valid), (response(500), .unknown)
        ]
        for (input, expected) in cases { XCTAssertEqual(inspector.classify(AuthResponseContext(input)), expected) }
        for input in [response(403, "cf-turnstile"), response(401, "CAPTCHA"), response(200, "验证码"),
                      response(503, headers: ["CF-Mitigated": "challenge"])] {
            XCTAssertEqual(inspector.classify(AuthResponseContext(input)), .challengeRequired(input.url))
        }
    }

    func testTurnstileRequestsManualVerificationWithoutRelogin() async throws {
        let profile = ProfileStub()
        let coordinator = ChallengeCoordinator()
        let broker = SessionBroker(profiles: [profile], vault: InMemoryCredentialVault(), challengeCoordinator: coordinator)
        try await broker.updateCredentials(credentials(), for: primary)
        let input = response(403, "cf-turnstile")
        let stop = AppError.verificationRequired(sourceID: primary.sourceID, url: input.url)
        await expectError(stop) {
            try await broker.perform(for: primary, method: "GET") { _ in input }
        }
        await expectError(stop) { try await broker.session(for: primary) }
        var events = await coordinator.requests().makeAsyncIterator()
        let first = await events.next()
        let request = try XCTUnwrap(first)
        XCTAssertEqual(request.challengeURL, input.url)
        await coordinator.complete(id: request.id, result: .success(()))
        try await broker.verifyManually(for: primary)
        _ = try await broker.session(for: primary)
        let count = await profile.calls
        XCTAssertEqual(count, 1)
    }

    func testCoordinatorCancellationAndDuplicateCompletion() async throws {
        let coordinator = ChallengeCoordinator()
        var events = await coordinator.requests().makeAsyncIterator()
        for explicit in [true, false] {
            let request = ChallengeRequest(id: UUID(), sourceID: "a", sourceName: "A",
                                           challengeURL: response(200).url, reason: "verify")
            let waiter = Task { try await coordinator.requestVerification(request) }
            let event = await events.next()
            XCTAssertEqual(event?.id, request.id)
            if explicit { await coordinator.complete(id: request.id, result: .failure(.cancelled)) }
            else { waiter.cancel() }
            await expectError(.cancelled) { try await waiter.value }
            await coordinator.complete(id: request.id, result: .success(()))
        }
    }

    func testMacCMSFormPreservesHiddenFieldsAndChecksStatus() async throws {
        let form = #"<form action="/submit"><input type="hidden" name="csrf" value="a&amp;b"><input name="user_name"><input type="password" name="user_pwd"></form>"#
        let value = UUID().uuidString
        let header = "sid=\(value); Path=/; Secure; HttpOnly"
        let client = HTTPStub([response(200, form, path: "/login"),
                               response(200, #"{"code":1}"#, headers: ["Set-Cookie": header]),
                               response(200, #"<a href="/user/logout">Exit</a>"#, path: "/user/index")])
        let profile = MacCMSFormAuthProfile(sourceID: "a", client: client)
        let session = try await profile.testLogin(scope: primary, credentials: credentials())
        let requests = await client.requests
        let policies = await client.policies
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "GET"])
        guard requests.count == 3 else { return }
        XCTAssertEqual(requests[1].url?.path, "/submit")
        let body = String(decoding: requests[1].httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(body.contains("csrf=a%26b") && body.contains("user_name=fixture%2Bname"))
        XCTAssertTrue(requests[2].value(forHTTPHeaderField: "Cookie") == "sid=\(value)")
        XCTAssertTrue(session.cookies.first?.value == value && session.cookies.first?.isHTTPOnly == true)
        XCTAssertTrue(policies.allSatisfy { $0.allowedHosts == ["a.example.org"] && $0.cookieScope == nil })
    }

    func testMacCMSNeverSubmitsChallengeOrCrossOriginForm() async throws {
        let input = response(200, #"<div class="g-recaptcha"></div>"#, path: "/login")
        let client = HTTPStub([input])
        let profile = MacCMSFormAuthProfile(sourceID: "a", client: client)
        await expectError(.verificationRequired(sourceID: "a", url: input.url)) {
            try await profile.login(scope: primary, credentials: credentials())
        }
        let count = await client.requests.count
        XCTAssertEqual(count, 1)
        let form = #"<form action="https://b.example.org/submit"><input name="username"><input type="password" name="password"></form>"#
        let cross = HTTPStub([response(200, form, path: "/login")])
        do {
            _ = try await MacCMSFormAuthProfile(sourceID: "a", client: cross).login(scope: primary, credentials: credentials())
            XCTFail("Cross-origin form accepted")
        } catch AppError.ruleRejected { }
        let submissions = await cross.requests.count
        XCTAssertEqual(submissions, 1)
    }

    func testJSONRefreshRotatesAndPersistsGrant() async throws {
        let first = UUID().uuidString, second = UUID().uuidString
        let original = UUID().uuidString, rotated = UUID().uuidString
        func grant(_ access: String, _ refresh: String) throws -> HTTPResponseDTO {
            let data = try JSONSerialization.data(withJSONObject: ["access_token": access, "refresh_token": refresh, "expires_in": 300])
            return response(200, String(decoding: data, as: UTF8.self), path: "/api/login")
        }
        let client = HTTPStub([try grant(first, original), try grant(second, rotated)])
        let profile = JSONTokenAuthProfile(sourceID: "a", client: client)
        let vault = InMemoryCredentialVault()
        try await vault.save(credentials(), for: primary)
        let broker = SessionBroker(profiles: [profile], vault: vault)
        let initial = try await broker.session(for: primary)
        let next = try await broker.refresh(for: primary, failedGeneration: initial.generation)
        let stored = try await vault.loadSession(for: primary)
        let requests = await client.requests
        XCTAssertTrue(initial.bearerToken == first && next.bearerToken == second)
        XCTAssertTrue(stored?.refreshToken == rotated && stored?.snapshot == next)
        XCTAssertEqual(requests.map { $0.url?.path }, ["/api/login", "/api/refresh"])
        let data = try XCTUnwrap(requests.last?.httpBody)
        let fields = try JSONDecoder().decode([String: String].self, from: data)
        XCTAssertTrue(fields["refresh_token"] == original && fields["password"] == nil)
        try await broker.logout(scope: primary)
        let erased = try await vault.loadSession(for: primary) == nil
        XCTAssertTrue(erased)
    }
}
