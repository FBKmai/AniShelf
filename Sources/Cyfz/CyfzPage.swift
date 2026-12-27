import Foundation
import SwiftSoup

/// Keep SwiftSoup's mutable tree local to synchronous parsing.
struct CyfzPage {
    private let document: Document

    init(response: HTTPResponseDTO, sourceID: String) throws {
        let invalid = AppError.invalidSourceResponse(sourceID: sourceID, detail: "无法解析页面")
        guard let html = String(data: response.data, encoding: .utf8),
              let document = try? SwiftSoup.parse(html) else { throw invalid }
        self.document = document

        let challenge = "input[name=verify], input[name=verifycode], input[name=vcode], input[name=captcha], "
            + "img[src*=verify], img[src*=captcha], [data-sitekey], #captcha, .captcha, .g-recaptcha, "
            + ".cf-turnstile, #challenge-form, #cf-challenge-running, form[action*=verify]"
        let text = try document.text()
        let challengeText = text.contains(#/(?i)验证码|人机验证|安全验证|请完成验证|\bcaptcha\b|verify (?:that )?you are human|just a moment\.\.\./#)
        if try challengeText || html.contains("/cdn-cgi/challenge-platform/") || document.select(challenge).first() != nil {
            throw AppError.verificationRequired(sourceID: sourceID, url: response.url)
        }
        if try text.contains("请先登录") || document.select("form:has(input[type=password])").first() != nil {
            throw AppError.loginRequired(sourceID: sourceID)
        }
    }

    func detail(_ reference: SourceAnimeReference, descriptor: SourceDescriptor) throws -> SourceAnimeDetail {
        guard let title = try firstText([
            ".slide-info-title",
            ".page-title, .module-info-heading h1, .stui-content__detail .title, .myui-content__detail .title",
            "h1, .vod-title", "meta[property=og:title]"
        ]) else {
            throw AppError.invalidSourceResponse(sourceID: descriptor.id, detail: "缺少番剧标题")
        }
        let synopsis = try firstText([
            "#height_limit",
            ".module-info-introduction-content, .vod-content, .vod_content, .detail-content, .sketch, #desc",
            ".module-info-introduction, .stui-content__desc, .myui-content__desc, .description, .synopsis",
            "meta[name=description], meta[property=og:description]"
        ])
        let meta = SourceMetadataHeuristics.extract(vodName: title, vodYear: try firstText([".slide-info-remarks", ".module-info-tag, .vod-year"]))
        return SourceAnimeDetail(reference: reference, title: title, alternateTitles: [], synopsis: synopsis,
                                 coverURL: try cover(descriptor), year: meta.year, seasonNumber: meta.seasonNumber,
                                 workKind: meta.workKind, routes: try routes(reference, descriptor: descriptor))
    }

    private func firstText(_ selectors: [String]) throws -> String? {
        for selector in selectors {
            guard let element = try document.select(selector).first() else { continue }
            let raw = try element.hasAttr("content") ? element.attr("content") : element.text()
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { return value }
        }
        return nil
    }

    static func coverURL(_ raw: String?, for descriptor: SourceDescriptor) -> URL? {
        guard var path = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        // Keep image-only permissions separate from the site request policy.
        var images = descriptor
        if HostValidator.sameOrigin(descriptor.baseURL, CyfzSource.defaultDescriptor.baseURL) {
            images.allowedHosts.formUnion(["img.qkacg.top", "p.upyun.com"])
            if path.lowercased().hasPrefix("http://p.upyun.com/") {
                path = "https://" + path.dropFirst("http://".count)
            }
        }
        guard let url = SourceURLBuilder.coverURL(path, for: images), (url.port ?? 443) == 443 else { return nil }
        return url
    }

    private func cover(_ descriptor: SourceDescriptor) throws -> URL? {
        let selector = ".detail-pic img, .module-item-pic img, .module-info-poster img, .stui-content__thumb img, .myui-content__thumb img, "
            + ".vod-pic img, .cover img, img.cover, meta[property=og:image]"
        for element in try document.select(selector) {
            for key in ["data-original", "data-src", "src", "content"] {
                if let url = try Self.coverURL(element.attr(key), for: descriptor) { return url }
            }
        }
        return nil
    }

    private func routes(_ reference: SourceAnimeReference, descriptor: SourceDescriptor) throws -> [AnimeRoute] {
        var tabs = try document.select(".anthology-tab a, .anthology-tab .swiper-slide")
        if tabs.first() == nil { tabs = try document.select(".module-tab-item") }
        if tabs.first() == nil {
            tabs = try document.select(".nav-tabs a, .play-tabs a, .play-source a, .playlist-tabs a, a[data-toggle=tab]")
        }
        if tabs.first() == nil { tabs = try document.select(".play-tabs li, .playlist-tabs li, .play-source li") }
        var labels: [String] = []
        var targets: [String: String] = [:]
        for tab in tabs {
            // Anthology labels end in a number (e.g. B1); only remove the count badge.
            try tab.select(".badge, small").remove()
            let label = try tab.text().trimmingCharacters(in: .whitespacesAndNewlines)
            labels.append(label)
            let href = try tab.attr("href")
            if href.hasPrefix("#"), href.count > 1 { targets[String(href.dropFirst())] = label }
        }

        // Keep the outer panel even when it has no episodes, so tab indices stay aligned.
        var panels = try document.select(".anthology-list-play")
        if panels.first() == nil { panels = try document.select(".module-play-list") }
        if panels.first() == nil { panels = try document.select(".module-play-list-content") }
        if panels.first() == nil { panels = try document.select(".tab-pane") }
        if panels.first() == nil {
            panels = try document.select(".stui-content__playlist, .myui-content__list, .playlist, .play-list, .episode-list, #playlist")
        }
        var routes: [AnimeRoute] = []
        for (index, panel) in panels.enumerated() {
            let panelID = try panel.attr("id")
            let routeID = panelID.isEmpty ? "line:\(index)" : "panel:\(panelID)"
            let name = targets[panelID] ?? (index < labels.count ? labels[index] : "")
            var episodes: [SourceEpisodeReference] = []
            var seen: Set<URL> = []
            for anchor in try panel.select("a[href]") {
                let href = try anchor.attr("href").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !href.hasPrefix("#"),
                      let page = SourceURLBuilder.resolve(href, relativeTo: descriptor.baseURL,
                                                         allowedHosts: descriptor.allowedHosts),
                      HostValidator.sameOrigin(page, descriptor.baseURL),
                      !["mp4", "m3u8"].contains(page.pathExtension.lowercased()),
                      seen.insert(page).inserted else { continue }
                var title = try anchor.text().trimmingCharacters(in: .whitespacesAndNewlines)
                if title.isEmpty { title = try anchor.attr("title").trimmingCharacters(in: .whitespacesAndNewlines) }
                guard !title.isEmpty else { continue }
                episodes.append(SourceEpisodeReference(
                    sourceID: reference.sourceID, sourceAnimeID: reference.sourceAnimeID, routeID: routeID,
                    episodeID: "\(episodes.count):\(title)", episodeNumber: MacCMSPlaylistParser.episodeNumber(from: title),
                    title: title, rawURL: page.absoluteString, isDirectMedia: false
                ))
            }
            guard !episodes.isEmpty else { continue }
            routes.append(AnimeRoute(id: routeID, name: name.isEmpty ? "线路 \(index + 1)" : name,
                                     subtitleTag: nil, isWebShareOnly: true, episodes: episodes))
        }
        return routes
    }
}
