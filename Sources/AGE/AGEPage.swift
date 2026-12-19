import Foundation
import SwiftSoup

/// The mutable DOM is created and consumed synchronously, after the HTTP await.
struct AGEPage {
    private let descriptor: SourceDescriptor
    private let document: Document
    private let html: String

    init(_ response: HTTPResponseDTO, descriptor: SourceDescriptor) throws {
        let invalid = AppError.invalidSourceResponse(sourceID: descriptor.id, detail: "无法解析 AGE 页面。")
        guard response.data.count <= 2_097_152, let html = String(data: response.data, encoding: .utf8) else { throw invalid }
        // A challenge can replace a successful response or a 503 error page.
        if html.contains(#/(?i)cf-turnstile|cf-challenge|challenge-form|_cf_chl_opt|cdn-cgi\/challenge-platform|challenges\.cloudflare\.com\/turnstile|just a moment(?:\.\.\.|…)|attention required!\s*\|\s*cloudflare|verify (?:that )?you are human|人机验证|安全验证/#) {
            throw AppError.verificationRequired(sourceID: descriptor.id, url: response.url)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw AppError.sourceUnavailable(sourceID: descriptor.id, reason: "HTTP \(response.statusCode)")
        }
        guard let document = try? SwiftSoup.parse(html) else { throw invalid }
        self.document = document
        self.descriptor = descriptor
        self.html = html
    }

    static func animeID(_ url: URL) -> String? {
        guard let match = url.path.firstMatch(of: #/\/(?:detail|anime|video)\/([A-Za-z0-9_-]{1,128})(?:\.html)?\/?$/#) else { return nil }
        return String(match.1)
    }

    func searchPage(cursor: SearchCursor) throws -> SearchPage {
        var cards = try document.select(".cata_video_item, .search-result-item, .search-item, .video-item, .video_item, .result-item, .search-list li, .result li, .card")
        if cards.first() == nil { cards = try document.select(".search-list .item, .search-result .item, .result .item") }
        if cards.first() == nil { cards = try document.select("a[href*=/detail/], a[href*=/anime/], a[href*=/video/]") }
        var items: [SourceSearchItem] = []
        var seen: Set<String> = []
        for card in cards.prefix(500) {
            guard let anchor = try card.select("a[href*=/detail/], a[href*=/anime/], a[href*=/video/]").first(),
                  let link = try linkURL(anchor.attr("href")), HostValidator.sameOrigin(link, descriptor.baseURL),
                  let id = Self.animeID(link), !seen.contains(id) else { continue }
            let image = try card.select("img").first()
            let heading = try text(card, ".cata_video_title, .cata_video_item_title, .cata_video_item_name, .video_item--title, .title, .card-title, h3, h4, h5")
            let values: [String?] = [heading, try anchor.attr("title"), try image?.attr("alt"), try anchor.text()]
            guard let title = values.compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty }) else { continue }
            seen.insert(id)
            let remarks = try text(card, ".cata_video_item_info, .video_item--info, .remarks, .remark, .status, .badge, .note, .pic-text")
            let year = try text(card, ".year, .video_year") ?? card.text()
            let meta = SourceMetadataHeuristics.extract(vodName: title, vodRemarks: remarks, vodYear: year)
            let reference = SourceAnimeReference(sourceID: descriptor.id, sourceAnimeID: id, detailURL: link)
            items.append(SourceSearchItem(reference: reference, title: title, alternateTitles: [],
                                          coverURL: try cover(image), year: meta.year, seasonNumber: meta.seasonNumber,
                                          workKind: meta.workKind, remarks: remarks, episodeCountHint: nil))
        }
        if items.isEmpty {
            let empty = try document.select(".no-results, .search-empty, .empty-result").first() != nil
            guard try empty || document.text().contains(#/无搜索结果|没有找到|未找到|暂无结果|没有相关|共\s*0\s*条/#) else {
                throw AppError.invalidSourceResponse(sourceID: descriptor.id, detail: "未识别 AGE 静态搜索列表，请查看网页。")
            }
        }
        let more = try document.select("a[rel=next], .pagination .next a, a.next, .pagination a:contains(下一页)").first() != nil
        let (offset, overflow) = cursor.offset.addingReportingOverflow(items.count)
        let next = more && !items.isEmpty && !overflow && cursor.page < Int.max
            ? SearchCursor(offset: offset, page: cursor.page + 1, token: nil) : nil
        return SearchPage(sourceID: descriptor.id, items: items, nextCursor: next, totalCount: nil)
    }

    func detail(reference: SourceAnimeReference) throws -> SourceAnimeDetail {
        guard let title = try text(document, "h1, .video_detail_title, .video_detail_info h2, .detail-title, .detail_imform_name, .anime-title") else {
            throw AppError.invalidSourceResponse(sourceID: descriptor.id, detail: "缺少 AGE 番剧标题。")
        }
        let synopsis = try text(document, ".video_detail_desc, .video_detail_description, .detail_imform_desc, .description, .synopsis, #desc")
        let info = try text(document, ".video_detail_info, .detail_imform_list, .detail-info, .year")
        let meta = SourceMetadataHeuristics.extract(vodName: title, vodRemarks: info)
        let image = try document.select(".video_detail_cover img, .video_detail_pic img, .detail_imform_img img, .cover img, img.cover, .poster img, meta[property=og:image]").first()
        return SourceAnimeDetail(reference: reference, title: title, alternateTitles: [], synopsis: synopsis,
                                 coverURL: try cover(image), year: meta.year, seasonNumber: meta.seasonNumber,
                                 workKind: meta.workKind, routes: try routes(reference))
    }

    private func routes(_ reference: SourceAnimeReference) throws -> [AnimeRoute] {
        var tabs = try document.select(".nav-tabs a, .nav-tabs button, .play-tabs a, .playlist-tabs a, [data-bs-toggle=tab], [data-toggle=tab]")
        if tabs.first() == nil { tabs = try document.select(".nav-tabs li, .play-tabs li, .playlist-tabs li, .menu0 li, .tabs li") }
        var labels: [String] = []
        var targets: [String: String] = [:]
        for tab in tabs {
            let label = try tab.text()
            labels.append(label)
            for key in ["data-bs-target", "data-target", "href"] {
                let target = try tab.attr(key)
                if target.hasPrefix("#"), target.count > 1 { targets[String(target.dropFirst())] = label; break }
            }
        }
        var panels = try document.select(".tab-pane")
        if panels.first() == nil {
            panels = try document.select(".tab-content ul, .video_detail_playlist ul, .playlist ul, .play-list ul, .movurl ul, #main0 ul, ul.playlist, ul.play-list, ul.episode-list")
        }
        var routes: [AnimeRoute] = []
        for (index, panel) in panels.enumerated() {
            let id = try panel.attr("id")
            let routeID = id.isEmpty ? "line:\(index)" : "panel:\(id)"
            let name = targets[id] ?? (index < labels.count ? labels[index] : "")
            var episodes: [SourceEpisodeReference] = []
            var seen: Set<URL> = []
            for anchor in try panel.select("a[href]") {
                let label = try anchor.text()
                let title = label.isEmpty ? try anchor.attr("title") : label
                guard !title.isEmpty, let link = try linkURL(anchor.attr("href")), seen.insert(link).inserted else { continue }
                episodes.append(SourceEpisodeReference(
                    sourceID: reference.sourceID, sourceAnimeID: reference.sourceAnimeID, routeID: routeID,
                    episodeID: "\(episodes.count):\(title)", episodeNumber: MacCMSPlaylistParser.episodeNumber(from: title),
                    title: title, rawURL: link.absoluteString, isDirectMedia: Self.isDirect(link)
                ))
            }
            guard !episodes.isEmpty else { continue }
            routes.append(AnimeRoute(id: routeID, name: name.isEmpty ? "线路 \(index + 1)" : name,
                                     subtitleTag: nil, isWebShareOnly: false, episodes: episodes))
        }
        return routes
    }

    static func isDirect(_ url: URL) -> Bool {
        let kind = MacCMSRouteClassifier.classify(url.absoluteString)
        return kind == .hls || kind == .mp4
    }

    func staticMedia() throws -> URL? {
        for element in try document.select("video[src], video source[src]") {
            if let link = try linkURL(element.attr("src")), Self.isDirect(link) { return link }
        }
        if let raw = MacCMSRouteClassifier.playerURL(from: html), let link = linkURL(raw), Self.isDirect(link) { return link }
        return nil
    }

    private func linkURL(_ raw: String) -> URL? {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.hasPrefix("#") else { return nil }
        return SourceURLBuilder.resolve(path, relativeTo: descriptor.baseURL, allowedHosts: descriptor.allowedHosts)
    }

    private func cover(_ element: Element?) throws -> URL? {
        guard let element else { return nil }
        for key in ["data-original", "data-src", "data-echo", "src", "content"] {
            if let url = try SourceURLBuilder.coverURL(element.attr(key), for: descriptor) { return url }
        }
        return nil
    }

    private func text(_ element: Element, _ selector: String) throws -> String? {
        guard let value = try element.select(selector).first()?.text(), !value.isEmpty else { return nil }
        return value
    }
}
