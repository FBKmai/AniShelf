import Foundation

protocol CredentialVaultProtocol: Sendable {
    func save(_ credentials: CredentialPayload, for scope: SessionScope,
              allowLockedBackgroundRelogin: Bool) async throws
    func load(for scope: SessionScope) async throws -> CredentialPayload?
    func delete(for scope: SessionScope) async throws
}

protocol AuthProfileProtocol: Sendable {
    var sourceID: String { get }
    var method: AuthMethod { get }
    func classify(_ response: AuthResponseContext) -> AuthDecision
    func login(scope: SessionScope, credentials: CredentialPayload) async throws -> SessionSnapshot
}

protocol SessionProviding: Sendable {
    func session(for scope: SessionScope) async throws -> SessionSnapshot
    /// Concurrent failures of one generation must share one refresh, never invalidate a newer generation.
    func refresh(for scope: SessionScope, failedGeneration: Int) async throws -> SessionSnapshot
    func logout(scope: SessionScope) async throws
}

protocol CookieBridging: Sendable {
    func cookies(for scope: SessionScope) async throws -> [StoredCookieDTO]
    func replaceCookies(_ cookies: [StoredCookieDTO], for scope: SessionScope) async throws
    func clearCookies(for scope: SessionScope) async throws
}

protocol ChallengeCoordinating: Sendable {
    func requests() async -> AsyncStream<ChallengeRequest>
    /// Suspends until the user completes or cancels verification.
    func requestVerification(_ request: ChallengeRequest) async throws
    func complete(id: UUID, result: Result<Void, AppError>) async
}
