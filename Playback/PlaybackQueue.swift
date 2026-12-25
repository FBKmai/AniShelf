import Foundation

/// A value snapshot. The session commits a new selection only after resolving its source.
struct PlaybackQueue: Sendable {
    let episodes: [LibraryEpisodeDTO]
    private(set) var currentIndex: Int?
    var autoPlayNext: Bool
    var allowsStreaming: Bool
    private(set) var onlineTitle: String?
    private(set) var availableRoutes: [AnimeRoute] = []
    private(set) var onlineDetail: SourceAnimeDetail?

    init(detail: SourceAnimeDetail, route: AnimeRoute, selected: SourceEpisodeReference, autoPlayNext: Bool) throws {
        let workID = UUID()
        let rows = route.episodes.map { episode in
            LibraryEpisodeDTO(id: UUID(), workID: workID, sourceID: episode.sourceID,
                              sourceAnimeID: episode.sourceAnimeID, routeID: episode.routeID, routeName: route.name,
                              episodeID: episode.episodeID, title: episode.title, episodeNumber: episode.episodeNumber,
                              asset: nil, progress: nil)
        }
        guard let index = route.episodes.firstIndex(where: { $0.id == selected.id }),
              detail.reference.id == [selected.sourceID, selected.sourceAnimeID], route.id == selected.routeID else {
            throw AppError.unsupportedMedia(reason: "Episode not found")
        }
        self.init(episodes: rows, startingAt: index, autoPlayNext: autoPlayNext, allowsStreaming: true)
        onlineTitle = detail.title
        onlineDetail = detail
        availableRoutes = detail.routes.filter { !$0.isWebShareOnly && !$0.episodes.isEmpty }
    }

    init(episodes: [LibraryEpisodeDTO] = [], startingAt index: Int = 0,
         autoPlayNext: Bool = true, allowsStreaming: Bool = false) {
        self.episodes = episodes
        currentIndex = episodes.indices.contains(index) ? index : nil
        self.autoPlayNext = autoPlayNext
        self.allowsStreaming = allowsStreaming
    }

    var currentEpisode: LibraryEpisodeDTO? { currentIndex.map { episodes[$0] } }
    var currentRouteID: String? { currentEpisode?.routeID }
    var canSwitchRoute: Bool { availableRoutes.count > 1 && onlineDetail != nil }

    var hasNext: Bool {
        guard let index = currentIndex, episodes.indices.contains(index + 1) else { return false }
        return episodes[index + 1].workID == episodes[index].workID
    }

    var hasPrevious: Bool {
        guard let index = currentIndex, episodes.indices.contains(index - 1) else { return false }
        return episodes[index - 1].workID == episodes[index].workID
    }

    func switchingRoute(to route: AnimeRoute) throws -> PlaybackQueue {
        guard let detail = onlineDetail, !route.isWebShareOnly, !route.episodes.isEmpty else {
            throw AppError.unsupportedMedia(reason: "Route unavailable")
        }
        let target: SourceEpisodeReference
        if let number = currentEpisode?.episodeNumber,
           let matched = route.episodes.first(where: { $0.episodeNumber == number }) {
            target = matched
        } else {
            let clamped = min(max(0, currentIndex ?? 0), route.episodes.count - 1)
            target = route.episodes[clamped]
        }
        return try PlaybackQueue(detail: detail, route: route, selected: target, autoPlayNext: autoPlayNext)
    }

    @discardableResult
    mutating func next() -> LibraryEpisodeDTO? { move(by: 1) }

    @discardableResult
    mutating func previous() -> LibraryEpisodeDTO? { move(by: -1) }

    private mutating func move(by offset: Int) -> LibraryEpisodeDTO? {
        guard let index = currentIndex, episodes.indices.contains(index + offset),
              episodes[index + offset].workID == episodes[index].workID else { return nil }
        currentIndex = index + offset
        return currentEpisode
    }

    mutating func select(sourceID: String, sourceAnimeID: String, routeID: String, episodeID: String) {
        currentIndex = episodes.firstIndex {
            $0.sourceID == sourceID && $0.sourceAnimeID == sourceAnimeID &&
            $0.routeID == routeID && $0.episodeID == episodeID
        }
    }

    /// A known download is authoritative even if missing. Never resolve a ticket on failure.
    func preferredAsset() throws -> OfflineAssetDescriptor? {
        guard let episode = currentEpisode else {
            throw AppError.unsupportedMedia(reason: "No episode selected")
        }
        if let asset = episode.asset { return asset }
        if let missingID = episode.progress?.assetID { throw AppError.assetMissing(assetID: missingID) }
        guard allowsStreaming else { throw AppError.assetMissing(assetID: episode.id) }
        return nil
    }
}
