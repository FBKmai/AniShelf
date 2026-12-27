import Foundation

/// Both Lzi endpoints return the standard MacCMS V10 envelope, including numeric strings.
struct LziDTO: Decodable, Sendable {
    private let response: MacCMSResponseDTO

    init(from decoder: Decoder) throws {
        response = try MacCMSResponseDTO(from: decoder)
        if let code = response.code, code != 1 {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "MacCMS error"))
        }
    }

    func searchPage(for source: SourceDescriptor, cursor: SearchCursor) throws -> SearchPage {
        let page = response.page ?? cursor.page
        let (offset, overflow) = cursor.offset.addingReportingOverflow(response.list.count)
        guard page == cursor.page, !overflow else {
            throw AppError.invalidSourceResponse(sourceID: source.id, detail: "无效的搜索分页")
        }
        let hasMore = response.pageCount.map { page < $0 } ?? response.total.map { offset < $0 } ?? false
        let next = hasMore && !response.list.isEmpty && page < Int.max
            ? SearchCursor(offset: offset, page: page + 1, token: nil) : nil

        // Keep ambiguous titles and the server's order within each group, including anime films.
        func isCommentary(_ vod: MacCMSVodDTO) -> Bool {
            vod.vodName.contains("[电影解说]") || vod.typeName == "电影解说"
        }
        let ranked = response.list.sorted { !isCommentary($0) && isCommentary($1) }
        return SearchPage(sourceID: source.id, items: ranked.map { searchItem($0, for: source) },
                          nextCursor: next, totalCount: response.total)
    }

    private func searchItem(_ vod: MacCMSVodDTO, for source: SourceDescriptor) -> SourceSearchItem {
        let metadata = SourceMetadataHeuristics.extract(from: vod)
        let reference = SourceAnimeReference(sourceID: source.id, sourceAnimeID: vod.vodID, detailURL: nil)
        return SourceSearchItem(reference: reference, title: vod.vodName, alternateTitles: [],
                                coverURL: Self.poster(vod.vodPic, for: source),
                                year: metadata.year, seasonNumber: metadata.seasonNumber, workKind: metadata.workKind,
                                remarks: vod.vodRemarks, episodeCountHint: nil)
    }

    // Image permissions are independent of media. Re-pointed sources never inherit
    // the built-in poster CDN, and relative paths still resolve on the site origin.
    private static func poster(_ path: String?, for source: SourceDescriptor) -> URL? {
        var images = source
        if source.isBuiltIn, HostValidator.sameOrigin(source.baseURL, LziSource.defaultDescriptor.baseURL) {
            images.allowedHosts.subtract(LziSource.mediaHosts)
            images.allowedHosts.formUnion(LziSource.posterHosts)
        }
        return SourceURLBuilder.coverURL(path, for: images)
    }

    func detail(for source: SourceDescriptor, reference: SourceAnimeReference) throws -> SourceAnimeDetail {
        guard let vod = response.list.first(where: { $0.vodID == reference.sourceAnimeID }) else {
            throw AppError.invalidSourceResponse(sourceID: source.id, detail: "详情中未找到请求的番剧")
        }
        let item = searchItem(vod, for: source)
        // Pair the original slots before promoting HLS. Never reorder the two raw fields separately.
        let playlist = MacCMSPlaylistParser.parse(vodPlayFrom: vod.vodPlayFrom ?? "",
                                                  vodPlayURL: vod.vodPlayURL ?? "", reference: reference)
        let routes = playlist.routes.map(Self.normalizeShare).sorted {
            $0.name.lowercased() == "lzm3u8" && $1.name.lowercased() != "lzm3u8"
        }
        return SourceAnimeDetail(reference: reference, title: item.title, alternateTitles: item.alternateTitles,
                                 synopsis: SourceURLBuilder.plainText(from: vod.vodContent), coverURL: item.coverURL,
                                 year: item.year, seasonNumber: item.seasonNumber, workKind: item.workKind, routes: routes)
    }

    // The common parser classifies paths. Even a mislabeled media URL on liangzi is share-only.
    private static func normalizeShare(_ route: AnimeRoute) -> AnimeRoute {
        guard route.name.lowercased() == "liangzi", !route.isWebShareOnly else { return route }
        let episodes = route.episodes.map {
            SourceEpisodeReference(sourceID: $0.sourceID, sourceAnimeID: $0.sourceAnimeID, routeID: $0.routeID,
                                   episodeID: $0.episodeID, episodeNumber: $0.episodeNumber, title: $0.title,
                                   rawURL: $0.rawURL, isDirectMedia: false)
        }
        return AnimeRoute(id: route.id, name: route.name, subtitleTag: route.subtitleTag,
                          isWebShareOnly: true, episodes: episodes)
    }
}
