import Foundation

struct LziSource: SourceProvider {
    // Exact CDN authorities observed on the built-in catalog. Different episodes of
    // a single season can have different hosts. A ticket still grants just one host.
    static let mediaHosts: Set<String> = [
        "v.lzcdn31.com", "v.lzv40.com", "v.lfthirtytwo.com", "v.lzcdn27.com", "v.lzv22.com",
        "v.cdnlz14.com", "v.cdnlz9.com", "v.cdnlz21.com", "v.cdnlz12.com", "vip1.lz-cdn5.com",
        "v.cdnlz3.com", "v.cdnlz11.com", "v.cdnlz13.com", "v.cdnlz17.com", "v.cdnlz18.com",
        "v.cdnlz19.com", "v.cdnlz20.com", "v.cdnlz28.com", "v.cdnlz30.com", "lzcdn33v1.com",
        "v.lzcdn23.com", "v.lzcdn24.com", "v.lzcdn25.com", "v.lzcdn26.com", "lzv34.com",
        "vip.lz-cdn3.com", "vip.lz-cdn4.com", "vip.lz-cdn9.com", "vip.lz-cdn14.com",
        "vip.lz-cdn17.com", "vip1.lz-cdn1.com", "vip1.lz-cdn6.com", "vip.lzcdn2.com",
        "vip.lzcdn10.com", "v.lz15uu.com", "vip.lz15uu.com", "lzcdnv35.com", "lzcdnv8.com"
    ]
    static let posterHosts: Set<String> = ["p.lzp261224.com"]
    static let directHosts = mediaHosts.union(posterHosts).union(["lzizy.net"])

    static let defaultDescriptor = SourceDescriptor(
        id: "lzizy", displayName: "量子资源", baseURL: URL(string: "https://lzizy.net")!,
        imageBaseURL: nil, apiBaseURL: nil, allowedHosts: mediaHosts.union(["lzizy.net"]),
        capabilities: [.search, .detail, .directMedia, .onlinePlay, .offlineHLS],
        isEnabled: true, priority: 20, isBuiltIn: true, ruleVersion: "1", supportsConfigurableDomain: true
    )

    let descriptor: SourceDescriptor
    private let client: any SiteHTTPClientProtocol

    init(descriptor: SourceDescriptor = LziSource.defaultDescriptor, client: any SiteHTTPClientProtocol) {
        self.descriptor = descriptor
        self.client = client
    }

    func search(query: String, cursor: SearchCursor?) async throws -> SearchPage {
        let current = cursor ?? SearchCursor(offset: 0, page: 1, token: nil)
        guard current.page > 0, current.offset >= 0 else {
            throw AppError.ruleRejected(reason: "无效的搜索游标")
        }
        let result = try await get([
            URLQueryItem(name: "wd", value: query), URLQueryItem(name: "pg", value: String(current.page))
        ])
        return try result.searchPage(for: descriptor, cursor: current)
    }

    func detail(reference: SourceAnimeReference) async throws -> SourceAnimeDetail {
        guard reference.sourceID == descriptor.id else { throw AppError.ruleRejected(reason: "番剧来源不匹配") }
        let result = try await get([URLQueryItem(name: "ids", value: reference.sourceAnimeID)])
        return try result.detail(for: descriptor, reference: reference)
    }

    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket {
        try Task.checkCancellation()
        guard episode.sourceID == descriptor.id else { throw AppError.ruleRejected(reason: "剧集来源不匹配") }
        let validator = HostValidator(allowedHosts: descriptor.allowedHosts.subtracting(Self.posterHosts))
        let url = try validator.validate(URL(string: episode.rawURL, encodingInvalidCharacters: false))
        guard let host = url.host, url.port == nil || url.port == 443 else { throw AppError.ruleRejected(reason: "无效的媒体地址") }

        // Parser IDs are ordinal:label. Recheck the path even for restored direct-media references.
        let label = episode.routeID.split(separator: ":", maxSplits: 1).last?.lowercased()
        let kind = MacCMSRouteClassifier.classify(episode.rawURL)
        let media: MediaKind
        let capability: OfflineCapability
        if label == "liangzi" || kind == .webOnly {
            media = .webOnly
            capability = .webOnly
        } else if kind == .hls && episode.isDirectMedia {
            media = .hls
            // Candidate only: MediaValidator must still inspect the playlist and first segment.
            capability = .nativeHLS
        } else {
            throw AppError.unsupportedMedia(reason: "未识别的量子资源线路")
        }
        let policy = RequestPolicy(allowedHosts: [host], referer: nil, origin: nil, userAgent: nil,
                                   cookieScope: nil, timeoutSeconds: 20, prefersDirect: true)
        return MediaTicket(id: UUID(), episodeRef: episode, kind: media, url: url, expiresAt: nil,
                           requestPolicy: policy, sessionScope: nil, offlineCapability: capability)
    }

    /// An HTML error page from the public catalog or its CDN is not a login form.
    static func checkAvailability(_ response: HTTPResponseDTO) throws {
        if response.statusCode == 404 || response.statusCode == 410 {
            throw AppError.sourceUnavailable(sourceID: defaultDescriptor.id, reason: "notFound")
        }
        if response.requiresMediaVerification || response.statusCode == 451 {
            throw AppError.permissionDenied(sourceID: defaultDescriptor.id)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw AppError.sourceUnavailable(sourceID: defaultDescriptor.id, reason: "HTTP \(response.statusCode)")
        }
    }

    private func get(_ query: [URLQueryItem]) async throws -> LziDTO {
        let base = descriptor.apiBaseURL ?? descriptor.baseURL
        let hosts = descriptor.allowedHosts
        guard let endpoint = SourceURLBuilder.resolve("api.php/provide/vod/", relativeTo: base, allowedHosts: hosts),
              let referer = SourceURLBuilder.resolve("/", relativeTo: descriptor.baseURL, allowedHosts: hosts),
              let apiHost = endpoint.host, let siteHost = referer.host,
              var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw AppError.ruleRejected(reason: "无效的量子资源 API 地址")
        }
        components.queryItems = [URLQueryItem(name: "ac", value: "detail")] + query
        // PHP treats unescaped plus signs in search terms as spaces.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw AppError.ruleRejected(reason: "无效的量子资源请求") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(referer.absoluteString, forHTTPHeaderField: "Referer")
        let policy = RequestPolicy(allowedHosts: [apiHost, siteHost], referer: referer, origin: nil,
                                   userAgent: nil, cookieScope: nil, timeoutSeconds: 20, prefersDirect: true)
        try Task.checkCancellation()
        let response = try await client.send(request, policy: policy)
        try Task.checkCancellation()
        try Self.checkAvailability(response)
        do {
            return try JSONDecoder().decode(LziDTO.self, from: response.data)
        } catch {
            throw AppError.invalidSourceResponse(sourceID: descriptor.id, detail: "无效的量子资源响应")
        }
    }
}
