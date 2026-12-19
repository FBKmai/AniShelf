import Foundation
import SwiftSoup

struct AGESource: SourceProvider {
    static let defaultDescriptor = SourceDescriptor(
        id: "age", displayName: "AGE 动漫", baseURL: URL(string: "https://www.agedm.io")!,
        imageBaseURL: nil, apiBaseURL: nil, allowedHosts: ["www.agedm.io"],
        capabilities: [.search, .detail, .directMedia, .webResolve, .onlinePlay, .offlineHLS, .offlineMP4],
        isEnabled: true, priority: 40, isBuiltIn: true, ruleVersion: "1", supportsConfigurableDomain: true
    )

    let descriptor: SourceDescriptor
    private let client: any SiteHTTPClientProtocol

    init(descriptor: SourceDescriptor = AGESource.defaultDescriptor, client: any SiteHTTPClientProtocol) {
        self.descriptor = descriptor
        self.client = client
    }

    func search(query: String, cursor: SearchCursor?) async throws -> SearchPage {
        let current = cursor ?? SearchCursor(offset: 0, page: 1, token: nil)
        guard current.page > 0, current.offset >= 0,
              var parts = URLComponents(url: try siteURL("search"), resolvingAgainstBaseURL: false) else {
            throw AppError.ruleRejected(reason: "无效的 AGE 搜索参数。")
        }
        parts.queryItems = [URLQueryItem(name: "query", value: query), URLQueryItem(name: "page", value: String(current.page))]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw AppError.ruleRejected(reason: "无效的 AGE 搜索地址。") }
        let response = try await get(url)
        return try AGEPage(response, descriptor: descriptor).searchPage(cursor: current)
    }

    func detail(reference: SourceAnimeReference) async throws -> SourceAnimeDetail {
        let id = reference.sourceAnimeID
        guard reference.sourceID == descriptor.id, id.wholeMatch(of: #/[A-Za-z0-9_-]{1,128}/#) != nil else {
            throw AppError.ruleRejected(reason: "无效的 AGE 番剧标识。")
        }
        // Keep a site's link format, but never send a request to a previously configured domain.
        let url: URL
        if let link = reference.detailURL, HostValidator.sameOrigin(link, descriptor.baseURL),
           AGEPage.animeID(link) == id {
            url = try siteURL(link.absoluteString)
        } else {
            url = try siteURL("detail/\(id)")
        }
        let response = try await get(url)
        let current = SourceAnimeReference(sourceID: descriptor.id, sourceAnimeID: id, detailURL: response.url)
        return try AGEPage(response, descriptor: descriptor).detail(reference: current)
    }

    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket {
        try Task.checkCancellation()
        guard episode.sourceID == descriptor.id else { throw AppError.ruleRejected(reason: "剧集来源不匹配。") }
        let link = try siteURL(episode.rawURL)
        var referer = descriptor.baseURL
        let media: URL?
        if AGEPage.isDirect(link) {
            media = link
        } else {
            let response = try await get(link)
            referer = response.url
            media = try AGEPage(response, descriptor: descriptor).staticMedia()
        }
        // The resolver probes direct candidates. A dynamic player remains a visible web page, never a download.
        let kind = media.map { MacCMSRouteClassifier.classify($0.absoluteString) } ?? .webOnly
        return MediaTicket(id: UUID(), episodeRef: episode, kind: kind, url: media ?? referer, expiresAt: nil,
                           requestPolicy: policy(referer: referer), sessionScope: nil,
                           offlineCapability: kind == .hls ? .nativeHLS : (kind == .mp4 ? .directFile : .webOnly))
    }

    private func siteURL(_ raw: String) throws -> URL {
        guard descriptor.isEnabled else { throw AppError.sourceUnavailable(sourceID: descriptor.id, reason: "来源未启用。") }
        guard !raw.hasPrefix("#"),
              let url = SourceURLBuilder.resolve(raw, relativeTo: descriptor.baseURL, allowedHosts: descriptor.allowedHosts) else {
            throw AppError.ruleRejected(reason: "AGE 地址不在允许范围内。")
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
        try HostValidator(allowedHosts: descriptor.allowedHosts).validate(response.url)
        let mitigated = response.headers.first { $0.key.lowercased() == "cf-mitigated" }?.value.lowercased()
        if response.statusCode == 403 || mitigated == "challenge" || response.url.path.contains("/cdn-cgi/challenge") {
            throw AppError.verificationRequired(sourceID: descriptor.id, url: response.url)
        }
        return response
    }
}
