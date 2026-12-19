import CoreFoundation
import Foundation

/// Interpret field paths relative to each result, so a missing field never shifts adjacent rows.
struct DeclarativePage {
    private struct Row {
        let title: String
        let source: String
        let cover: URL?
        var vodID: String?
        var remarks: String?
        var year: String?
        var synopsis: String?
        var playFrom: String?

        var metadata: SourceMetadataHeuristics.Metadata {
            SourceMetadataHeuristics.extract(vodName: title, vodRemarks: remarks, vodYear: year)
        }
    }

    private let rows: [Row]
    private let rule: DeclarativeRule
    private let endpoint: RuleEndpointConfig
    private let total: Int?
    private let pageCount: Int?

    init(data: Data, endpoint: RuleEndpointConfig, rule: DeclarativeRule, descriptor: SourceDescriptor) throws {
        self.rule = rule
        self.endpoint = endpoint
        if rule.adapterType == .customTemplate || rule.adapterType == .staticHTML {
            let results = try HTMLSelectorEvaluator.evaluate(data, endpoint: endpoint, baseURL: rule.baseURL)
            rows = results.map { Row(title: $0.title, source: $0.link.absoluteString, cover: $0.image) }
            total = nil
            pageCount = nil
            return
        }

        guard data.count <= 2_097_152, let root = try? JSONSerialization.jsonObject(with: data),
              let listPath = endpoint.listPath, let namePath = endpoint.namePath, let sourcePath = endpoint.sourcePath else {
            throw AppError.invalidSourceResponse(sourceID: rule.sourceID, detail: "无效或过大的 JSON 响应。")
        }
        let values = try SafeJSONPathEvaluator.evaluate(listPath, in: root)
        // Bundled MacCMS paths select the array itself; Kazumi paths often end in [*].
        let list = values.count == 1 ? (values.first as? [Any] ?? values) : values
        guard list.count <= 10_000 else { throw AppError.ruleRejected(reason: "JSON 列表过长。") }
        let mac = rule.adapterType == .macCMSJSON
        total = try Self.scalar("total", in: root).flatMap { Int($0) }
        pageCount = try Self.scalar("pagecount", in: root).flatMap { Int($0) }
        rows = try list.compactMap { object in
            guard let title = try Self.scalar(namePath, in: object),
                  let source = try Self.scalar(sourcePath, in: object) else { return nil }
            var cover: URL?
            if let path = endpoint.coverPath, let raw = try Self.scalar(path, in: object),
               let url = SourceURLBuilder.coverURL(raw, for: descriptor),
               HostValidator.sameOrigin(url, descriptor.imageBaseURL ?? descriptor.baseURL) { cover = url }
            var row = Row(title: title, source: source, cover: cover)
            if mac {
                row.vodID = try Self.scalar("vod_id", in: object)
                row.remarks = try Self.scalar("vod_remarks", in: object)
                row.year = try Self.scalar("vod_year", in: object)
                row.synopsis = try Self.scalar("vod_content", in: object)
                row.playFrom = try Self.scalar("vod_play_from", in: object)
            }
            return row
        }
    }

    private static func scalar(_ path: String, in object: Any) throws -> String? {
        guard let value = try SafeJSONPathEvaluator.evaluate(path, in: object).first else { return nil }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { return number.stringValue }
        return nil
    }

    static func validID(_ id: String) -> Bool {
        id != "." && id != ".." && id.wholeMatch(of: #/[a-zA-Z0-9._-]{1,128}/#) != nil
    }

    private func reference(_ source: String) -> SourceAnimeReference? {
        let id: String
        let link: URL?
        if let template = endpoint.sourceTemplate {
            guard let url = try? RuleValidator.sourceURL(template: template, id: source, baseURL: rule.baseURL) else { return nil }
            id = source
            link = url
        } else if Self.validID(source) {
            id = source
            link = nil
        } else {
            guard let url = try? RuleOrigin(rule.baseURL).resolve(source).url else { return nil }
            id = url.deletingPathExtension().lastPathComponent
            guard Self.validID(id) else { return nil }
            link = url
        }
        return SourceAnimeReference(sourceID: rule.sourceID, sourceAnimeID: id, detailURL: link)
    }

    func search(cursor: SearchCursor) throws -> SearchPage {
        let items: [SourceSearchItem] = rows.compactMap { row in
            guard let reference = reference(row.source) else { return nil }
            let meta = row.metadata
            return SourceSearchItem(reference: reference, title: row.title, alternateTitles: [], coverURL: row.cover,
                                    year: meta.year, seasonNumber: meta.seasonNumber, workKind: meta.workKind,
                                    remarks: row.remarks, episodeCountHint: nil)
        }
        let (offset, overflow) = cursor.offset.addingReportingOverflow(rows.count)
        guard !overflow else { throw AppError.ruleRejected(reason: "搜索游标超出范围。") }
        let more = pageCount.map { cursor.page < $0 } ?? total.map { offset < $0 } ?? false
        let next = endpoint.queryTemplate.values.contains("{page}") && more && !items.isEmpty && cursor.page < Int.max
            ? SearchCursor(offset: offset, page: cursor.page + 1, token: nil) : nil
        return SearchPage(sourceID: rule.sourceID, items: items, nextCursor: next, totalCount: total)
    }

    func detail(_ requested: SourceAnimeReference) throws -> SourceAnimeDetail {
        let row = rows.first { row in
            if let id = row.vodID { return id == requested.sourceAnimeID }
            return reference(row.source)?.sourceAnimeID == requested.sourceAnimeID
        }
        guard let row else {
            throw AppError.invalidSourceResponse(sourceID: rule.sourceID, detail: "详情中未找到请求的番剧。")
        }
        let meta = row.metadata
        let isPlaylist = rule.adapterType == .macCMSJSON && (endpoint.sourcePath == "vod_play_url" || endpoint.sourcePath == "$.vod_play_url")
        let resultLink = isPlaylist ? nil : reference(row.source)?.detailURL
        let ref = SourceAnimeReference(sourceID: rule.sourceID, sourceAnimeID: requested.sourceAnimeID, detailURL: resultLink)
        var routes: [AnimeRoute] = []
        if isPlaylist, let names = row.playFrom {
            let playlist = MacCMSPlaylistParser.parse(vodPlayFrom: names, vodPlayURL: row.source, reference: ref)
            let origin = try RuleOrigin(rule.baseURL)
            routes = playlist.routes.compactMap { route in
                let episodes = route.episodes.filter { (try? origin.resolve($0.rawURL)) != nil }
                guard !episodes.isEmpty else { return nil }
                return AnimeRoute(id: route.id, name: route.name, subtitleTag: route.subtitleTag,
                                  isWebShareOnly: route.isWebShareOnly, episodes: episodes)
            }
        }
        return SourceAnimeDetail(reference: ref, title: row.title, alternateTitles: [],
                                 synopsis: SourceURLBuilder.plainText(from: row.synopsis), coverURL: row.cover,
                                 year: meta.year, seasonNumber: meta.seasonNumber, workKind: meta.workKind, routes: routes)
    }
}
