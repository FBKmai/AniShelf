import Foundation

struct GiriSource: SourceProvider {
    static let defaultDescriptor: SourceDescriptor = {
        let site = URL(string: "https://ani.girigirilove.com")!
        return SourceDescriptor(
            id: "girigirilove", displayName: "giriGiriLove", baseURL: site,
            imageBaseURL: URL(string: "https://jpg.girigirilove.com")!,
            apiBaseURL: URL(string: "https://m3u8.girigirilove.com")!,
            allowedHosts: ["ani.girigirilove.com", "m3u8.girigirilove.com", "jpg.girigirilove.com",
                           "akua.girigirilove.com", "ana.girigirilove.com"],
            capabilities: [.search, .detail, .directMedia, .onlinePlay, .offlineHLS, .offlineMP4, .accountLogin],
            isEnabled: true, priority: 10, isBuiltIn: true, ruleVersion: "1", supportsConfigurableDomain: true
        )
    }()

    let descriptor: SourceDescriptor
    private let client: any SiteHTTPClientProtocol
    private static let limit = 24

    init(descriptor: SourceDescriptor = GiriSource.defaultDescriptor, client: any SiteHTTPClientProtocol) {
        self.descriptor = descriptor
        self.client = client
    }

    func search(query: String, cursor: SearchCursor?) async throws -> SearchPage {
        let offset = cursor?.offset ?? 0
        let page = cursor?.page ?? 1
        guard offset >= 0, page >= 0, page < Int.max else {
            throw AppError.ruleRejected(reason: "无效的搜索游标")
        }
        let list: GiriDTO.List = try await get("get_list", query: [
            URLQueryItem(name: "vod_name", value: query),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(Self.limit))
        ])
        guard list.rows.count <= Int.max - offset, (list.total ?? 0) >= 0 else {
            throw AppError.invalidSourceResponse(sourceID: descriptor.id, detail: "无效的分页数据")
        }
        let items = list.rows.map { $0.searchItem(for: descriptor) }
        let nextOffset = offset + items.count
        let hasMore = !items.isEmpty && (list.total.map { nextOffset < $0 } ?? (items.count == Self.limit))
        return SearchPage(sourceID: descriptor.id, items: items,
                          nextCursor: hasMore ? SearchCursor(offset: nextOffset, page: page + 1, token: nil) : nil,
                          totalCount: list.total)
    }

    func detail(reference: SourceAnimeReference) async throws -> SourceAnimeDetail {
        guard reference.sourceID == descriptor.id else { throw AppError.ruleRejected(reason: "番剧来源不匹配") }
        let info: GiriDTO = try await get("get_detail", query: [
            URLQueryItem(name: "vod_id", value: reference.sourceAnimeID)
        ])
        guard info.vod.vodID == reference.sourceAnimeID else {
            throw AppError.invalidSourceResponse(sourceID: descriptor.id, detail: "详情 ID 不匹配")
        }
        return info.detail(for: descriptor, reference: reference)
    }

    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket {
        try Task.checkCancellation()
        guard episode.sourceID == descriptor.id else { throw AppError.ruleRejected(reason: "剧集来源不匹配") }
        let kind = MacCMSRouteClassifier.classify(episode.rawURL)
        let capability: OfflineCapability
        switch kind {
        case .hls: capability = .nativeHLS
        case .mp4: capability = .directFile
        case .webOnly, .unsupported:
            if intent == .offlineDownload { throw AppError.offlineNotSupported(reason: "此线路不是媒体直链") }
            throw AppError.unsupportedMedia(reason: "此线路不是媒体直链")
        }

        // Match SourceRegistry: a re-pointed rule must not inherit native CDN rotation.
        let canRotateCDN = descriptor.isBuiltIn && HostValidator.sameOrigin(descriptor.baseURL, Self.defaultDescriptor.baseURL)
        guard let url = URL(string: episode.rawURL, encodingInvalidCharacters: false),
              let host = url.host?.lowercased(),
              descriptor.allowedHosts.contains(where: { $0.lowercased() == host }) ||
                (canRotateCDN && host.hasSuffix(".girigirilove.com")) else {
            throw AppError.ruleRejected(reason: "媒体主机不受信任")
        }
        try HostValidator(allowedHosts: [host]).validate(url)
        return MediaTicket(id: UUID(), episodeRef: episode, kind: kind, url: url, expiresAt: nil,
                           requestPolicy: anonymousPolicy(host: host), sessionScope: nil, offlineCapability: capability)
    }

    private func anonymousPolicy(host: String) -> RequestPolicy {
        RequestPolicy(allowedHosts: [host], referer: nil, origin: nil, userAgent: nil,
                      cookieScope: nil, timeoutSeconds: 20)
    }

    private func get<Info: Decodable & Sendable>(_ action: String, query: [URLQueryItem]) async throws -> Info {
        let base = descriptor.apiBaseURL ?? descriptor.baseURL
        guard let endpoint = SourceURLBuilder.resolve("api.php/Vod/" + action, relativeTo: base,
                                                      allowedHosts: descriptor.allowedHosts),
              let host = endpoint.host?.lowercased(),
              var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw AppError.ruleRejected(reason: "无效的 Giri API 地址")
        }
        components.queryItems = query
        // PHP interprets a literal '+' in the query as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw AppError.ruleRejected(reason: "无效的 Giri 请求") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        try Task.checkCancellation()
        let response = try await client.send(request, policy: anonymousPolicy(host: host))
        try Task.checkCancellation()
        switch response.statusCode {
        case 200..<300: break
        case 401: throw AppError.loginRequired(sourceID: descriptor.id)
        case 403: throw AppError.permissionDenied(sourceID: descriptor.id)
        default: throw AppError.sourceUnavailable(sourceID: descriptor.id, reason: "HTTP \(response.statusCode)")
        }
        do {
            return try JSONDecoder().decode(GiriDTO.Response<Info>.self, from: response.data).info
        } catch {
            throw AppError.invalidSourceResponse(sourceID: descriptor.id, detail: "无效的 \(action) 响应")
        }
    }
}
