import Foundation

enum AuthMethod: String, Sendable, Codable, Hashable, Identifiable {
    case guest, macCMSForm, jsonToken, webView
    var id: String { rawValue }
}

enum AuthDecision: Sendable, Equatable, Codable, Hashable, Identifiable {
    case valid, expired, loginRequired, challengeRequired(URL?), permissionDenied, mediaURLExpired
    case rateLimited(retryAfter: TimeInterval?)
    case invalidCredentials, unknown
    var id: Self { self }
}

enum SessionStatus: String, Sendable, Codable, Hashable, Identifiable {
    case guest, authenticated, expiredWillAutoRelogin, invalidCredentials
    case verificationRequired, circuitBreakerOpen, loggedOut
    var id: String { rawValue }
}

struct SiteAccountDTO: Sendable, Hashable, Codable, Identifiable {
    let id: UUID
    let sourceID: String
    let displayName: String
    let origin: String
    let username: String
    let authMethod: AuthMethod
    var savePasswordEnabled: Bool
    var autoReloginEnabled: Bool
    var allowLockedBackgroundRelogin: Bool
    var sessionStatus: SessionStatus
    var lastVerifiedAt: Date?
    var lastErrorMessage: String?
}

// Only the credential vault may persist this payload. Never log it or use it as a view ID.
struct CredentialPayload: Sendable, Hashable, Codable, Identifiable {
    let username: String
    let password: String
    var id: String { username }
}

struct AuthResponseContext: Sendable, Hashable, Codable, Identifiable {
    let statusCode: Int
    let url: URL
    let headers: [String: String]
    let bodySnippet: String?
    var id: Self { self }
}

struct SessionSnapshot: Sendable, Hashable, Codable, Identifiable {
    let scope: SessionScope
    let generation: Int
    let cookies: [StoredCookieDTO]
    let bearerToken: String?
    let expiresAt: Date?
    let validatedAt: Date
    var id: SessionScope { scope }
}

struct StoredCookieDTO: Sendable, Hashable, Codable, Identifiable {
    let name: String
    let value: String
    let domain: String
    let path: String
    let expiresDate: Date?
    let isSecure: Bool
    let isHTTPOnly: Bool
    var id: [String] { [domain, path, name] }
}
