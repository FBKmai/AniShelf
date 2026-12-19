import Foundation
import SwiftSoup

struct MacCMSFormAuthProfile: AuthProfileProtocol {
    let sourceID: String
    let method = AuthMethod.macCMSForm
    private let client: any SiteHTTPClientProtocol
    private let loginPath: String
    private let statusPath: String
    private let authenticatedSelector: String
    private let inspector: AuthResponseInspector

    init(sourceID: String, client: any SiteHTTPClientProtocol,
         loginPath: String = "/index.php/user/login.html", statusPath: String = "/index.php/user/index.html",
         authenticatedSelector: String = "a[href*=logout], a[href*=loginout], .user-logout, [data-authenticated=true]",
         inspector: AuthResponseInspector = AuthResponseInspector()) {
        self.sourceID = sourceID
        self.client = client
        self.loginPath = loginPath
        self.statusPath = statusPath
        self.authenticatedSelector = authenticatedSelector
        self.inspector = inspector
    }

    func classify(_ response: AuthResponseContext) -> AuthDecision {
        inspector.classify(response)
    }

    func login(scope: SessionScope, credentials: CredentialPayload) async throws -> SessionSnapshot {
        let http = try AuthHTTP(client: client, sourceID: sourceID, scope: scope)
        let page = try await http.send(to: http.endpoint(loginPath))
        try inspector.classify(AuthResponseContext(page), expectingLoginPage: true).requireValid(sourceID: sourceID)
        let form = try parseForm(page, credentials: credentials)
        let action = try http.endpoint(form.action, relativeTo: page.url)
        var cookies = http.mergingCookies(from: page, into: [])
        let submit = try await http.send(to: action, body: form.body,
                                         contentType: "application/x-www-form-urlencoded; charset=utf-8",
                                         referer: page.url, cookies: cookies)
        let decision = inspector.classify(AuthResponseContext(submit), expectingLoginPage: true)
        switch decision {
        case .unknown where (300..<400).contains(submit.statusCode): break // Check the status page independently.
        case .expired, .loginRequired: throw AppError.invalidCredentials(sourceID: sourceID)
        default: try decision.requireValid(sourceID: sourceID)
        }
        cookies = http.mergingCookies(from: submit, into: cookies)
        let status = try await http.send(to: http.endpoint(statusPath), referer: page.url, cookies: cookies)
        let result = classify(AuthResponseContext(status))
        if result == .loginRequired || result == .expired { throw AppError.invalidCredentials(sourceID: sourceID) }
        try result.requireValid(sourceID: sourceID)
        cookies = http.mergingCookies(from: status, into: cookies)
        guard !cookies.isEmpty, authenticated(status.data) else {
            throw AppError.invalidSourceResponse(sourceID: sourceID, detail: "未找到登录成功标记")
        }
        return SessionSnapshot(scope: scope, generation: 0, cookies: cookies, bearerToken: nil,
                               expiresAt: cookies.compactMap(\.expiresDate).min(), validatedAt: Date())
    }

    // SwiftSoup nodes stay within synchronous parsing; never transfer them across actors.
    private func parseForm(_ page: HTTPResponseDTO, credentials: CredentialPayload) throws -> (action: String, body: Data) {
        let invalidForm = AppError.invalidSourceResponse(sourceID: sourceID, detail: "登录表单无效")
        do {
            let document = try SwiftSoup.parse(String(decoding: page.data, as: UTF8.self))
            if try document.select("input[name=verify], input[name=verifycode], input[name=vcode], img[src*=verify], [data-sitekey]").first() != nil {
                throw AppError.verificationRequired(sourceID: sourceID, url: page.url)
            }
            guard let form = try document.select("form:has(input[type=password])").first(),
                  let user = try form.select("input[name=user_name], input[name=username], input[name=account], input[type=text][name]").first(),
                  let secret = try form.select("input[type=password][name]").first() else { throw invalidForm }
            let userField = try user.attr("name")
            let passwordField = try secret.attr("name")
            guard !userField.isEmpty, !passwordField.isEmpty, userField != passwordField else { throw invalidForm }
            var fields = [(userField, credentials.username), (passwordField, credentials.password)]
            for hidden in try form.select("input[type=hidden][name]") {
                let name = try hidden.attr("name")
                if name != userField && name != passwordField && !hidden.hasAttr("disabled") {
                    fields.append((name, try hidden.attr("value")))
                }
            }
            let action = try form.attr("action").trimmingCharacters(in: .whitespacesAndNewlines)
            let encoded = fields.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&")
            return (action.isEmpty ? page.url.absoluteString : action, Data(encoded.utf8))
        } catch let error as AppError { throw error }
        catch { throw invalidForm }
    }

    private func authenticated(_ data: Data) -> Bool {
        guard let doc = try? SwiftSoup.parse(String(decoding: data, as: UTF8.self)) else { return false }
        return (try? doc.select(authenticatedSelector).first()) != nil || (try? doc.text().contains("退出登录")) == true
    }

    private func encode(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._*")
        return (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "").replacingOccurrences(of: "%20", with: "+")
    }
}
