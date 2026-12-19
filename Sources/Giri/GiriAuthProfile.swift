import Foundation

struct GiriAuthProfile: AuthProfileProtocol {
    private let descriptor: SourceDescriptor
    private let form: MacCMSFormAuthProfile

    var sourceID: String { descriptor.id }
    var method: AuthMethod { form.method }

    init(descriptor: SourceDescriptor = GiriSource.defaultDescriptor, client: any SiteHTTPClientProtocol) {
        self.descriptor = descriptor
        form = MacCMSFormAuthProfile(sourceID: descriptor.id, client: client,
                                     loginPath: "/user/login.html", statusPath: "/user/index.html")
    }

    func classify(_ response: AuthResponseContext) -> AuthDecision {
        form.classify(response)
    }

    func login(scope: SessionScope, credentials: CredentialPayload) async throws -> SessionSnapshot {
        // An allowed API or CDN host is not a valid destination for the login form.
        let site = try HostValidator(allowedHosts: descriptor.allowedHosts).validate(descriptor.baseURL)
        guard scope.sourceID == sourceID, let origin = URL(string: scope.origin),
              AuthHTTP.sameOrigin(origin, site) else {
            throw AppError.ruleRejected(reason: "登录来源与 Giri 站点不匹配")
        }
        return try await form.login(scope: scope, credentials: credentials)
    }
}
