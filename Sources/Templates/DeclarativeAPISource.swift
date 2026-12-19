import Foundation

struct DeclarativeAPISource: SourceProvider {
    let descriptor: SourceDescriptor
    private let rule: DeclarativeRule
    private let client: any SiteHTTPClientProtocol

    init(rule: DeclarativeRule, client: any SiteHTTPClientProtocol) throws {
        // Only a packaged baseline can authorize a separate API or image origin.
        let baseline = try Self.builtIn(for: rule.sourceID)
        try RuleValidator.validate(rule, builtIn: baseline)
        guard let base = URL(string: rule.baseURL) else { throw AppError.ruleRejected(reason: "无效的规则基址。") }
        var capabilities: SourceCapabilities = []
        if rule.capabilities.contains("search") { capabilities.insert(.search) }
        if rule.capabilities.contains("detail") { capabilities.insert(.detail) }
        self.descriptor = SourceDescriptor(
            id: rule.sourceID, displayName: rule.displayName, baseURL: base,
            imageBaseURL: rule.imageBaseURL.flatMap { URL(string: $0) }, apiBaseURL: rule.apiBaseURL.flatMap { URL(string: $0) },
            allowedHosts: Set(rule.allowedHosts), capabilities: capabilities, isEnabled: rule.enabled,
            priority: rule.priority, isBuiltIn: baseline != nil, ruleVersion: String(rule.revision), supportsConfigurableDomain: true
        )
        self.rule = rule
        self.client = client
    }

    private static func builtIn(for id: String) throws -> DeclarativeRule? {
        guard ["lzizy", "girigirilove", "yinghua_template"].contains(id),
              let url = Bundle.main.url(forResource: id, withExtension: "json")
                ?? Bundle.main.url(forResource: id, withExtension: "json", subdirectory: "BuiltInRules") else { return nil }
        return try JSONDecoder().decode(DeclarativeRule.self, from: Data(contentsOf: url))
    }

    func search(query: String, cursor: SearchCursor?) async throws -> SearchPage {
        guard descriptor.capabilities.contains(.search), let endpoint = rule.searchEndpoint else {
            throw AppError.unsupportedMedia(reason: "请先配置来源域名及搜索端点。")
        }
        let current = cursor ?? SearchCursor(offset: 0, page: 1, token: nil)
        guard current.page > 0, current.offset >= 0 else { throw AppError.ruleRejected(reason: "无效的搜索游标。") }
        let data = try await get(endpoint, values: ["{query}": query, "{page}": String(current.page)])
        let page = try DeclarativePage(data: data, endpoint: endpoint, rule: rule, descriptor: descriptor)
        return try page.search(cursor: current)
    }

    func detail(reference: SourceAnimeReference) async throws -> SourceAnimeDetail {
        guard descriptor.capabilities.contains(.detail), let endpoint = rule.detailEndpoint else {
            throw AppError.unsupportedMedia(reason: "此规则未声明详情能力，不能请求番剧详情。")
        }
        guard reference.sourceID == descriptor.id, DeclarativePage.validID(reference.sourceAnimeID) else {
            throw AppError.ruleRejected(reason: "无效的番剧来源或标识。")
        }
        // Never use a result link or a caller-provided URL as an API endpoint.
        let data = try await get(endpoint, values: ["{id}": reference.sourceAnimeID])
        return try DeclarativePage(data: data, endpoint: endpoint, rule: rule, descriptor: descriptor).detail(reference)
    }

    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket {
        // RuleValidator v1 admits only search and detail, even if a result looks like a direct link.
        switch intent {
        case .preview: throw AppError.unsupportedMedia(reason: "此规则未声明剧集解析或播放能力。")
        case .offlineDownload: throw AppError.offlineNotSupported(reason: "此规则未声明离线下载能力。")
        }
    }

    private func get(_ endpoint: RuleEndpointConfig, values: [String: String]) async throws -> Data {
        guard descriptor.isEnabled else { throw AppError.sourceUnavailable(sourceID: descriptor.id, reason: "来源未启用。") }
        let origin = try RuleOrigin(rule.apiBaseURL ?? rule.baseURL)
        var parts = try origin.resolve(endpoint.pathOrURL)
        if !endpoint.queryTemplate.isEmpty {
            parts.queryItems = endpoint.queryTemplate.sorted { $0.key < $1.key }.map { key, value in
                URLQueryItem(name: key, value: values[value] ?? value)
            }
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw AppError.ruleRejected(reason: "无效的请求地址。") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        let html = rule.adapterType == .customTemplate || rule.adapterType == .staticHTML
        request.setValue(html ? "text/html" : "application/json", forHTTPHeaderField: "Accept")
        let policy = RequestPolicy(allowedHosts: [origin.host], referer: nil, origin: nil, userAgent: nil,
                                   cookieScope: nil, timeoutSeconds: 15)
        try Task.checkCancellation()
        let response = try await client.send(request, policy: policy)
        try Task.checkCancellation()
        guard HostValidator.sameOrigin(url, response.url), response.url.user == nil, response.url.password == nil else {
            throw AppError.ruleRejected(reason: "禁止跨源重定向。")
        }
        switch response.statusCode {
        case 200..<300: return response.data
        case 401: throw AppError.loginRequired(sourceID: descriptor.id)
        case 403: throw AppError.verificationRequired(sourceID: descriptor.id, url: response.url)
        default: throw AppError.sourceUnavailable(sourceID: descriptor.id, reason: "HTTP \(response.statusCode)")
        }
    }
}
