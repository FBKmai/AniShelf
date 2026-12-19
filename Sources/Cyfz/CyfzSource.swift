import Foundation

struct CyfzSource: SourceProvider {
    static let defaultDescriptor = SourceDescriptor(
        id: "cyfz", displayName: "次元方舟", baseURL: URL(string: "https://www.cyfz.org")!,
        imageBaseURL: nil, apiBaseURL: nil, allowedHosts: ["www.cyfz.org"],
        capabilities: [.search, .detail, .webResolve, .directMedia, .onlinePlay, .offlineHLS, .offlineMP4],
        isEnabled: true, priority: 30, isBuiltIn: true, ruleVersion: "1", supportsConfigurableDomain: true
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
                            URLQueryItem(name: "limit", value: "30")]
        // PHP interprets a literal '+' in the query as a space.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw invalidResponse }
        let response = try await get(url)
        guard let result = try? JSONDecoder().decode(MacCMSResponseDTO.self, from: response.data) else {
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
                                    coverURL: SourceURLBuilder.coverURL(vod.vodPic, for: descriptor),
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
        guard episode.sourceID == descriptor.id else { throw invalidResponse }
        let response = try await get(siteURL(episode.rawURL))
        let page = try CyfzPage(response: response, sourceID: descriptor.id)
        var url = response.url
        var kind = MediaKind.webOnly
        var offline = OfflineCapability.webOnly
        if let raw = MacCMSRouteClassifier.playerURL(from: page.html),
           let media = SourceURLBuilder.resolve(raw, relativeTo: descriptor.baseURL, allowedHosts: descriptor.allowedHosts) {
            let candidate = MacCMSRouteClassifier.classify(media.absoluteString)
            if candidate == .hls || candidate == .mp4 {
                url = media
                kind = candidate
                offline = candidate == .hls ? .nativeHLS : .directFile
            }
        }
        return MediaTicket(id: UUID(), episodeRef: episode, kind: kind, url: url, expiresAt: nil,
                           requestPolicy: policy(referer: response.url), sessionScope: nil, offlineCapability: offline)
    }

    private var invalidResponse: AppError {
        .invalidSourceResponse(sourceID: descriptor.id, detail: "次元方舟响应格式无效")
    }

    private func detailURL(id: String) throws -> URL {
        guard id.wholeMatch(of: #/[A-Za-z0-9_-]+/#) != nil else { throw invalidResponse }
        return try siteURL("index.php/vod/detail/id/\(id).html")
    }

    private func siteURL(_ path: String) throws -> URL {
        guard let url = SourceURLBuilder.resolve(path, relativeTo: descriptor.baseURL,
                                                 allowedHosts: descriptor.allowedHosts) else {
            throw AppError.ruleRejected(reason: "来源地址不在允许范围内")
        }
        return url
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
        var destination = response.url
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
