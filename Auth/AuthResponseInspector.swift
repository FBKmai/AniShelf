import Foundation

struct AuthResponseInspector: Sendable {
    private let loginPaths: Set<String>
    private let unauthenticatedCodes: Set<String>

    init(loginPaths: Set<String> = [],
         unauthenticatedCodes: Set<String> = ["401", "-101", "1001", "not_logged_in", "unauthorized", "login_required"]) {
        self.loginPaths = Set(loginPaths.map { $0.lowercased() })
        self.unauthenticatedCodes = Set(unauthenticatedCodes.map { $0.lowercased() })
    }

    func classify(_ response: AuthResponseContext, expectingLoginPage: Bool = false) -> AuthDecision {
        let body = (response.bodySnippet ?? "").lowercased()
        let status = response.statusCode
        let location = response.header("Location").flatMap { URL(string: $0, relativeTo: response.url)?.absoluteURL }
        let redirect = (300..<400).contains(status) ? location : nil
        if response.header("cf-mitigated")?.lowercased() == "challenge" ||
            containsAny(body, ["captcha", "turnstile", "challenges.cloudflare.com", "cf-chl-", "_cf_chl_opt",
                               "/cdn-cgi/challenge-platform", "验证码", "人机验证", "name=\"verify\"", "name='verify'"])
            || containsAny(redirect?.path.lowercased() ?? "", ["captcha", "turnstile", "/challenge"]) {
            return .challengeRequired(redirect ?? response.url)
        }
        if status == 429 { return .rateLimited(retryAfter: retryInterval(response.header("Retry-After"))) }

        let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any]
        let code = (json?["code"] ?? json?["error"] ?? json?["status"]).map { String(describing: $0) } ?? ""
        if containsAny(body, ["invalid_credentials", "invalid credentials", "incorrect password", "wrong password",
                              "密码错误", "密码不正确", "密码有误", "密码不对", "用户不存在", "账号不存在"]) {
            return .invalidCredentials
        }
        if status == 403 && containsAny(body, ["expiredtoken", "request has expired", "requestexpired",
                                               "signature expired", "signature has expired", "signaturedoesnotmatch",
                                               "url_expired", "url expired", "expired url", "link expired", "expired signature",
                                               "链接过期", "链接已过期", "签名过期"]) {
            return .mediaURLExpired
        }
        if status == 401 || code == "token_expired" || code == "session_expired" ||
            containsAny(body, ["登录已过期", "登录过期", "session expired", "token expired"]) { return .expired }
        if let redirect, isLogin(redirect) { return .loginRequired }
        if unauthenticatedCodes.contains(code) || containsAny(body, ["未登录", "请先登录", "请登录", "not logged in"]) {
            return .loginRequired
        }
        if status == 403 || code == "403" { return .permissionDenied }
        if !expectingLoginPage && (isLogin(response.url) ||
            (body.contains("<form") && containsAny(body, ["type=\"password\"", "type='password'", "type=password"]))) {
            return .loginRequired
        }
        return (200..<300).contains(status) ? .valid : .unknown
    }

    private func isLogin(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return loginPaths.contains(path) || path.split(separator: "/").contains {
            ["login", "signin", "sign-in"].contains(String($0.prefix { $0 != "." }))
        }
    }

    private func containsAny(_ text: String, _ markers: [String]) -> Bool {
        markers.contains { text.contains($0) }
    }

    private func retryInterval(_ value: String?) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }
}

extension AuthResponseContext {
    init(_ response: HTTPResponseDTO) {
        self.init(statusCode: response.statusCode, url: response.url, headers: response.headers,
                  bodySnippet: String(decoding: response.data.prefix(64 * 1024), as: UTF8.self))
    }

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

extension AuthDecision {
    func requireValid(sourceID: String) throws {
        switch self {
        case .valid: return
        case .expired: throw AppError.sessionExpired(sourceID: sourceID)
        case .loginRequired: throw AppError.loginRequired(sourceID: sourceID)
        case .challengeRequired(let url): throw AppError.verificationRequired(sourceID: sourceID, url: url)
        case .permissionDenied: throw AppError.permissionDenied(sourceID: sourceID)
        case .mediaURLExpired: throw AppError.mediaURLExpired
        case .rateLimited(let delay):
            throw AppError.circuitBreakerOpen(sourceID: sourceID, retryAfter: Date().addingTimeInterval(delay ?? 60))
        case .invalidCredentials: throw AppError.invalidCredentials(sourceID: sourceID)
        case .unknown: throw AppError.invalidSourceResponse(sourceID: sourceID, detail: "无法确认登录状态")
        }
    }
}
