import Foundation

/// Return grants, never write them from the profile: a logout may race the response.
protocol TokenGrantProfile: AuthProfileProtocol {
    func loginGrant(scope: SessionScope, credentials: CredentialPayload) async throws -> StoredSession
    func refresh(scope: SessionScope, refreshToken: String) async throws -> StoredSession
}

struct JSONTokenAuthProfile: TokenGrantProfile {
    let sourceID: String
    let method = AuthMethod.jsonToken
    private let client: any SiteHTTPClientProtocol
    private let loginPath: String
    private let refreshPath: String
    private let inspector: AuthResponseInspector

    init(sourceID: String, client: any SiteHTTPClientProtocol, loginPath: String = "/api/login",
         refreshPath: String = "/api/refresh", inspector: AuthResponseInspector = AuthResponseInspector()) {
        self.sourceID = sourceID
        self.client = client
        self.loginPath = loginPath
        self.refreshPath = refreshPath
        self.inspector = inspector
    }

    func classify(_ response: AuthResponseContext) -> AuthDecision {
        inspector.classify(response)
    }

    func login(scope: SessionScope, credentials: CredentialPayload) async throws -> SessionSnapshot {
        try await loginGrant(scope: scope, credentials: credentials).snapshot
    }

    func loginGrant(scope: SessionScope, credentials: CredentialPayload) async throws -> StoredSession {
        try await exchange(scope: scope, path: loginPath, body: JSONEncoder().encode(credentials), previous: nil)
    }

    func refresh(scope: SessionScope, refreshToken: String) async throws -> StoredSession {
        let body = try JSONEncoder().encode(["grant_type": "refresh_token", "refresh_token": refreshToken])
        return try await exchange(scope: scope, path: refreshPath, body: body, previous: refreshToken)
    }

    private struct Grant: Decodable {
        let accessToken: String?
        let token: String?
        let refreshToken: String?
        let expiresIn: TimeInterval?
    }

    private struct Envelope: Decodable { let data: Grant }

    private func exchange(scope: SessionScope, path: String, body: Data, previous: String?) async throws -> StoredSession {
        let http = try AuthHTTP(client: client, sourceID: sourceID, scope: scope)
        let response = try await http.send(to: http.endpoint(path), body: body, contentType: "application/json")
        let context = AuthResponseContext(response)
        let decision = inspector.classify(context, expectingLoginPage: true)
        switch decision {
        case .expired, .loginRequired:
            if previous != nil { throw AppError.sessionExpired(sourceID: sourceID) }
            throw AppError.invalidCredentials(sourceID: sourceID)
        case .unknown where previous != nil && response.statusCode == 400 &&
            context.bodySnippet?.contains("invalid_grant") == true:
            throw AppError.sessionExpired(sourceID: sourceID)
        default: try decision.requireValid(sourceID: sourceID)
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let grant = (try? decoder.decode(Envelope.self, from: response.data))?.data
            ?? (try? decoder.decode(Grant.self, from: response.data))
        guard let grant, let access = grant.accessToken ?? grant.token, !access.isEmpty,
              !access.contains(where: { $0.isWhitespace || $0.isNewline }),
              grant.expiresIn.map({ $0 > 0 && $0.isFinite }) ?? true else {
            throw AppError.invalidSourceResponse(sourceID: sourceID, detail: "无效的登录授权")
        }
        let now = Date()
        let snapshot = SessionSnapshot(scope: scope, generation: 0, cookies: http.mergingCookies(from: response, into: []),
                                       bearerToken: access, expiresAt: grant.expiresIn.map { now.addingTimeInterval($0) },
                                       validatedAt: now)
        return StoredSession(snapshot: snapshot, refreshToken: grant.refreshToken ?? previous)
    }
}
