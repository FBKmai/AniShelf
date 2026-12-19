import Foundation
import SwiftData
import XCTest
@testable import AniShelf

final class AuthAndDownloadRecoveryIntegrationTests: XCTestCase {
    func testTenExpiredRequestsReplayOnceThroughOneLogin() async throws {
        let fixture = try await RecoveryFixture(.success)
        let barrier = ExpiredBatch()
        let generations = try await withThrowingTaskGroup(of: Int.self) { group in
            for index in 0..<10 {
                group.addTask {
                    try await fixture.broker.withSession(for: fixture.scope, replaySafe: true) { snapshot in
                        if snapshot.generation == fixture.original.generation {
                            // No request may start recovery until all ten hold the same stale generation.
                            try await barrier.arrive(index)
                            throw AppError.sessionExpired(sourceID: snapshot.scope.sourceID)
                        }
                        return snapshot.generation
                    }
                }
            }
            var values: [Int] = []
            for try await value in group { values.append(value) }
            return values
        }
        let attempts = await barrier.arrivals
        let logins = await fixture.server.logins
        let saved = try await fixture.vault.loadSession(for: fixture.scope)
        XCTAssertEqual(attempts.sorted(), Array(0..<10))
        XCTAssertEqual(logins, 1)
        XCTAssertEqual(generations, Array(repeating: fixture.original.generation + 1, count: 10))
        XCTAssertEqual(saved?.snapshot.generation, fixture.original.generation + 1)
        XCTAssertNotEqual(saved?.snapshot.bearerToken, fixture.original.bearerToken)
    }

    func testLogoutDiscardsSuccessfulLoginCallbackFromOldGeneration() async throws {
        let fixture = try await RecoveryFixture(.held)
        let refresh = Task {
            try await fixture.broker.refresh(for: fixture.scope, failedGeneration: fixture.original.generation)
        }
        do {
            _ = try await integrationFirst(fixture.server.started)
            try await fixture.broker.logout(scope: fixture.scope)
        } catch {
            await fixture.server.releaseLogin()
            throw error
        }
        await fixture.server.releaseLogin()
        do {
            _ = try await refresh.value
            XCTFail("A stale login result escaped after logout")
        } catch let error as AppError {
            XCTAssertEqual(error, .cancelled)
        }
        let session = try await fixture.vault.loadSession(for: fixture.scope)
        let credentials = try await fixture.vault.load(for: fixture.scope)
        XCTAssertNil(session)
        XCTAssertNil(credentials)
        do {
            _ = try await fixture.broker.session(for: fixture.scope)
            XCTFail("Logout must also invalidate the in-memory session")
        } catch let error as AppError {
            XCTAssertEqual(error, .loginRequired(sourceID: fixture.scope.sourceID))
        }
        let logins = await fixture.server.logins
        XCTAssertEqual(logins, 1)
    }

    func testDownloadReprobesAfter401WithOneNewGeneration() async throws {
        let fixture = try await RecoveryFixture(.success)
        let request = IntegrationTransfer.request()
        let queue = await fixture.makeQueue()
        try await queue.enqueue(request)
        try await IntegrationTransfer.wait(for: .downloading, jobID: request.jobID, in: queue)
        let logins = await fixture.server.logins
        let probes = await fixture.server.probes
        let current = try await fixture.broker.session(for: fixture.scope)
        let jobs = try await fixture.repository.jobs()
        XCTAssertEqual(logins, 1)
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(current.generation, fixture.original.generation + 1)
        XCTAssertEqual(jobs.map(\.state), [.downloading])
        XCTAssertEqual(jobs.first?.retryCount, 0)
        try await queue.cancel(jobID: request.jobID)
    }

    func testCaptchaDuringDownloadRecoveryBlocksLoginAndSameSourceQueue() async throws {
        let fixture = try await RecoveryFixture(.captcha)
        let challenges = await fixture.challenges.requests()
        let queue = await fixture.makeQueue()
        let first = IntegrationTransfer.request(), next = IntegrationTransfer.request(number: 2)
        try await queue.enqueue([first, next])
        try await IntegrationTransfer.wait(for: .waitingForVerification, jobID: first.jobID, in: queue)
        let challenge = try await integrationFirst(challenges)
        XCTAssertEqual(challenge.sourceID, fixture.scope.sourceID)
        XCTAssertEqual(challenge.challengeURL.absoluteString, fixture.scope.origin + "/api/login")

        // Exercise the broker's real LoginCircuitBreaker, not just the scheduler's source gate.
        for _ in 0..<3 {
            do {
                _ = try await fixture.broker.refresh(for: fixture.scope, failedGeneration: fixture.original.generation)
                XCTFail("CAPTCHA must require manual intervention")
            } catch let error as AppError {
                XCTAssertEqual(error, .verificationRequired(sourceID: fixture.scope.sourceID, url: challenge.challengeURL))
            }
        }
        let jobs = try await fixture.repository.jobs()
        let blocked = try XCTUnwrap(jobs.first { $0.id == first.jobID })
        XCTAssertEqual(blocked.state, .waitingForVerification)
        XCTAssertEqual(blocked.retryCount, 0)
        XCTAssertEqual(jobs.first { $0.id == next.jobID }?.state, .queued)
        let logins = await fixture.server.logins
        let probes = await fixture.server.probes
        XCTAssertEqual(logins, 1)
        XCTAssertEqual(probes, 1)
        await fixture.challenges.complete(id: challenge.id, result: .failure(.cancelled))
    }
}

private actor ExpiredBatch {
    private(set) var arrivals: [Int] = []
    private var waiting: [AsyncStream<Void>.Continuation] = []

    func arrive(_ index: Int) async throws {
        let (stream, signal) = AsyncStream<Void>.makeStream()
        arrivals.append(index)
        waiting.append(signal)
        if arrivals.count == 10 {
            for waiter in waiting { waiter.yield(()); waiter.finish() }
            waiting.removeAll()
        }
        try await integrationFirst(stream)
    }
}

private struct RecoveryFixture: Sendable {
    let scope = SessionScope(sourceID: GiriSource.defaultDescriptor.id,
                             origin: "https://ani.girigirilove.com", accountID: "offline")
    let server: RecoveryServer
    let vault = InMemoryCredentialVault()
    let challenges = ChallengeCoordinator()
    let original: SessionSnapshot
    let broker: SessionBroker
    let repository: SwiftDataLibraryRepository

    init(_ response: RecoveryServer.LoginResponse) async throws {
        server = RecoveryServer(response)
        repository = SwiftDataLibraryRepository(modelContainer: try DatabaseContainer.makeContainer(isStoredInMemoryOnly: true))
        original = SessionSnapshot(scope: scope, generation: 7, cookies: [], bearerToken: UUID().uuidString,
                                   expiresAt: nil, validatedAt: Date())
        let profile = JSONTokenAuthProfile(sourceID: scope.sourceID, client: server)
        broker = SessionBroker(profiles: [profile], vault: vault, challengeCoordinator: challenges)
        try await vault.save(CredentialPayload(username: scope.accountID, password: UUID().uuidString), for: scope)
        try await vault.saveSession(StoredSession(snapshot: original, refreshToken: nil), for: scope)
        let restored = try await broker.session(for: scope)
        XCTAssertEqual(restored.generation, original.generation)
    }

    func makeQueue() async -> DownloadCoordinator {
        await IntegrationTransfer().coordinator(client: server, repository: repository, broker: broker, scope: scope)
    }
}

private actor RecoveryServer: SiteHTTPClientProtocol {
    enum LoginResponse: Sendable { case success, held, captcha }
    private let response: LoginResponse
    private(set) var logins = 0
    private(set) var probes = 0
    nonisolated let started: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private var held: CheckedContinuation<Void, Never>?
    private var released = false

    init(_ response: LoginResponse) {
        self.response = response
        let channel = AsyncStream<Void>.makeStream()
        started = channel.stream
        signal = channel.continuation
    }

    func releaseLogin() {
        released = true
        held?.resume()
        held = nil
    }

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        let url = try XCTUnwrap(request.url)
        switch (request.httpMethod, url.host, url.path) {
        case ("POST", "ani.girigirilove.com", "/api/login"):
            logins += 1
            switch response {
            case .held:
                // Deliberately ignore cancellation like a late delegate callback.
                if !released {
                    await withCheckedContinuation { continuation in
                        held = continuation
                        signal.yield(())
                    }
                }
            case .captcha:
                return HTTPResponseDTO(statusCode: 403, url: url, headers: [:], data: Data("CAPTCHA".utf8))
            case .success: break
            }
            let grant = try JSONEncoder().encode(["access_token": UUID().uuidString])
            return HTTPResponseDTO(statusCode: 200, url: url, headers: [:], data: grant)
        case ("GET", "akua.girigirilove.com", "/27203/1.mp4"):
            probes += 1
            XCTAssertEqual(request.value(forHTTPHeaderField: "Range"), "bytes=0-31")
            if probes == 1 { return HTTPResponseDTO(statusCode: 401, url: url, headers: [:], data: Data()) }
            let header = Data([0, 0, 0, 32]) + Data("ftypisom".utf8) + Data(repeating: 0, count: 20)
            return HTTPResponseDTO(statusCode: 206, url: url, headers: ["Content-Range": "bytes 0-31/1024"], data: header)
        default: throw URLError(.badURL)
        }
    }
}
