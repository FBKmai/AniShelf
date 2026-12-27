import Foundation

struct CyfzSource: SourceProvider {
    static let defaultDescriptor = SourceDescriptor(
        id: "cyfz", displayName: "次元方舟", baseURL: URL(string: "https://www.cyfz.org")!,
        imageBaseURL: nil, apiBaseURL: nil, allowedHosts: ["www.cyfz.org"],
        capabilities: [.search, .detail, .webResolve, .onlinePlay],
        isEnabled: false, priority: 30, isBuiltIn: true, ruleVersion: "1", supportsConfigurableDomain: true
    )

    let descriptor: SourceDescriptor
    private let client: any SiteHTTPClientProtocol

    init(descriptor: SourceDescriptor = CyfzSource.defaultDescriptor, client: any SiteHTTPClientProtocol) {
        self.descriptor = descriptor
        self.client = client
    }

    func search(query: String, cursor: SearchCursor?) async throws -> SearchPage {
        let endpoint = try siteURL("index.php/ajax/suggest")
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { throw invalidResponse }
        parts.queryItems = [URLQueryItem(name: "mid", value: "1"), URLQueryItem(name: "wd", value: query),
                            URLQueryItem(name: "limit", value: "10")]
        // PHP interprets a literal '+' in the query as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw invalidResponse }
        let response = try await get(url)
        guard let result = try? JSONDecoder().decode(MacCMSResponseDTO.self, from: response.data),
              result.code != 0 else {
            // A challenge may replace the JSON even on a successful HTTP response.
            _ = try CyfzPage(response: response, sourceID: descriptor.id)
            throw invalidResponse
        }
        let items = try result.list.map { vod in
            let title = vod.vodName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw invalidResponse }
            let reference = SourceAnimeReference(sourceID: descriptor.id, sourceAnimeID: vod.vodID,
                                                 detailURL: try detailURL(id: vod.vodID))
            let meta = SourceMetadataHeuristics.extract(from: vod)
            return SourceSearchItem(reference: reference, title: title, alternateTitles: [],
                                    coverURL: CyfzPage.coverURL(vod.vodPic, for: descriptor),
                                    year: meta.year, seasonNumber: meta.seasonNumber, workKind: meta.workKind,
                                    remarks: vod.vodRemarks, episodeCountHint: nil)
        }
        return SearchPage(sourceID: descriptor.id, items: items, nextCursor: nil, totalCount: result.total ?? items.count)
    }

    func detail(reference: SourceAnimeReference) async throws -> SourceAnimeDetail {
        guard reference.sourceID == descriptor.id else { throw invalidResponse }
        // Rebuild persisted links against the current domain, not a previous setting.
        let response = try await get(detailURL(id: reference.sourceAnimeID))
        let current = SourceAnimeReference(sourceID: descriptor.id, sourceAnimeID: reference.sourceAnimeID,
                                           detailURL: response.url)
        return try CyfzPage(response: response, sourceID: descriptor.id).detail(current, descriptor: descriptor)
    }

    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket {
        try Task.checkCancellation()
        guard episode.sourceID == descriptor.id, !episode.isDirectMedia else {
            throw AppError.ruleRejected(reason: "仅支持本站分集网页。")
        }
        let page = try siteURL(episode.rawURL)
        guard !["mp4", "m3u8"].contains(page.pathExtension.lowercased()) else {
            throw AppError.ruleRejected(reason: "不支持直接媒体地址。")
        }
        // Let the browser load the top-level episode, including any login or verification.
        // Do not prefetch its iframe or promote an embedded player URL to native media.
        return MediaTicket(id: UUID(), episodeRef: episode, kind: .webOnly, url: page, expiresAt: nil,
                           requestPolicy: policy(referer: descriptor.baseURL), sessionScope: nil,
                           offlineCapability: .webOnly)
    }

    private var invalidResponse: AppError {
        .invalidSourceResponse(sourceID: descriptor.id, detail: "次元方舟响应格式无效")
    }

    private func detailURL(id: String) throws -> URL {
        guard id.wholeMatch(of: #/[0-9]{1,128}/#) != nil else { throw invalidResponse }
        return try siteURL("pages/\(id).html")
    }

    private func siteURL(_ path: String) throws -> URL {
        guard descriptor.isEnabled else { throw AppError.sourceUnavailable(sourceID: descriptor.id, reason: "来源未启用。") }
        guard !path.hasPrefix("#"),
              let url = SourceURLBuilder.resolve(path, relativeTo: descriptor.baseURL, allowedHosts: descriptor.allowedHosts),
              HostValidator.sameOrigin(url, descriptor.baseURL) else {
            throw AppError.ruleRejected(reason: "来源地址不在允许范围内")
        }
        return try HostValidator(allowedHosts: descriptor.allowedHosts).validate(url)
    }

    private func policy(referer: URL) -> RequestPolicy {
        RequestPolicy(allowedHosts: descriptor.allowedHosts, referer: referer, origin: descriptor.baseURL,
                      userAgent: nil, cookieScope: nil, timeoutSeconds: 15)
    }

    private func get(_ url: URL) async throws -> HTTPResponseDTO {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let response = try await client.send(request, policy: policy(referer: descriptor.baseURL))
        try Task.checkCancellation()
        func header(_ name: String) -> String? {
            response.headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        }
        var destination = try siteURL(response.url.absoluteString)
        if (300..<400).contains(response.statusCode), let location = header("Location"),
           let target = URL(string: location, relativeTo: response.url)?.absoluteURL {
            destination = try siteURL(target.absoluteString)
        }
        let path = destination.path.lowercased()
        if path.contains(#/\/(?:verify|captcha|challenge)(?:[./_-]|$)/#) || header("cf-mitigated")?.lowercased() == "challenge" {
            throw AppError.verificationRequired(sourceID: descriptor.id, url: destination)
        }
        if response.statusCode == 401 || path.contains(#/\/(?:login|signin)(?:[./_-]|$)/#) {
            throw AppError.loginRequired(sourceID: descriptor.id)
        }
        guard (200..<300).contains(response.statusCode) else {
            _ = try CyfzPage(response: response, sourceID: descriptor.id)
            throw AppError.sourceUnavailable(sourceID: descriptor.id, reason: "HTTP \(response.statusCode)")
        }
        return response
    }
}
