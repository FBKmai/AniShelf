import Foundation

extension AuthProfileProtocol {
    /// Interactive probe. Does not publish a session, save credentials or retry.
    func testLogin(scope: SessionScope, credentials: CredentialPayload) async throws -> SessionSnapshot {
        try await login(scope: scope, credentials: credentials)
    }
}

/// Keep login traffic out of the live cookie jar. Only the broker may publish a
/// successful login after checking its generation. SiteHTTPClient enforces redirects.
struct AuthHTTP: Sendable {
    let client: any SiteHTTPClientProtocol
    let origin: URL
    let sourceID: String

    init(client: any SiteHTTPClientProtocol, sourceID: String, scope: SessionScope) throws {
        guard sourceID == scope.sourceID, let origin = URL(string: scope.origin),
              origin.host != nil, origin.scheme?.lowercased() == "https",
              origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
              origin.path.isEmpty || origin.path == "/" else { throw AppError.ruleRejected(reason: "无效的登录来源") }
        self.client = client
        self.origin = origin
        self.sourceID = sourceID
    }

    static func sameOrigin(_ url: URL, _ origin: URL) -> Bool {
        url.scheme?.lowercased() == "https" && origin.scheme?.lowercased() == "https" &&
        url.user == nil && url.password == nil && url.host != nil &&
        url.host?.lowercased() == origin.host?.lowercased() && (url.port ?? 443) == (origin.port ?? 443)
    }

    func endpoint(_ path: String, relativeTo base: URL? = nil) throws -> URL {
        guard let url = URL(string: path, relativeTo: base ?? origin)?.absoluteURL,
              Self.sameOrigin(url, origin) else { throw AppError.ruleRejected(reason: "登录地址必须同源") }
        return url
    }

    func send(to url: URL, body: Data? = nil, contentType: String? = nil, referer: URL? = nil,
              cookies: [StoredCookieDTO] = []) async throws -> HTTPResponseDTO {
        guard let host = origin.host?.lowercased(), Self.sameOrigin(url, origin) else {
            throw AppError.ruleRejected(reason: "登录地址必须同源")
        }
        let policy = RequestPolicy(allowedHosts: [host], referer: referer, origin: origin,
                                   userAgent: nil, cookieScope: nil, timeoutSeconds: 20)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let path = url.path.isEmpty ? "/" : url.path
        let selected = cookies.filter {
            ($0.expiresDate ?? .distantFuture) > Date() &&
            (path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/"))
        }.sorted { $0.path.count > $1.path.count }
        if !selected.isEmpty {
            let value = selected.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            request.setValue(value, forHTTPHeaderField: "Cookie")
        }
        try Task.checkCancellation()
        let response = try await client.send(request, policy: policy)
        guard Self.sameOrigin(response.url, origin) else { throw AppError.ruleRejected(reason: "登录跳转越界") }
        return response
    }

    func mergingCookies(from response: HTTPResponseDTO, into current: [StoredCookieDTO]) -> [StoredCookieDTO] {
        var result = current
        guard let host = origin.host?.lowercased() else { return [] }
        for (key, value) in response.headers where key.lowercased() == "set-cookie" {
            for line in value.split(whereSeparator: \.isNewline) {
                for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": String(line)], for: response.url) {
                    let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    guard host == domain || host.hasSuffix("." + domain) else { continue }
                    // Narrow parent-domain grants to this site's host.
                    let dto = StoredCookieDTO(name: cookie.name, value: cookie.value, domain: host, path: cookie.path,
                                              expiresDate: cookie.expiresDate, isSecure: cookie.isSecure,
                                              isHTTPOnly: cookie.isHTTPOnly)
                    result.removeAll { $0.id == dto.id }
                    if (dto.expiresDate ?? .distantFuture) > Date() { result.append(dto) }
                }
            }
        }
        return result
    }
}
