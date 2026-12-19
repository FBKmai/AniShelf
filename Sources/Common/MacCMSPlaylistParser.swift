import Foundation

enum MacCMSPlaylistParser: Sendable {
    /// Zero-based positions in the original fields. Never include playback URLs in diagnostics.
    enum Warning: Sendable, Equatable {
        case routeCountMismatch(names: Int, playlists: Int)
        case missingRouteName(route: Int)
        case invalidEpisode(route: Int, episode: Int)
        case noValidEpisodes(route: Int)
    }

    struct Result: Sendable, Equatable {
        let routes: [AnimeRoute]
        let warnings: [Warning]
    }

    static func parse(vodPlayFrom: String, vodPlayURL: String, reference: SourceAnimeReference) -> Result {
        let names = slots(vodPlayFrom)
        let playlists = slots(vodPlayURL)
        var warnings: [Warning] = []
        if names.count != playlists.count {
            warnings.append(.routeCountMismatch(names: names.count, playlists: playlists.count))
        }

        var routes: [AnimeRoute] = []
        var routeOccurrences: [String: Int] = [:]
        for (index, pair) in zip(names, playlists).enumerated() {
            let (name, playlist) = pair
            guard !name.isEmpty else {
                warnings.append(.missingRouteName(route: index))
                continue
            }
            let routeID = identifier(name, occurrences: &routeOccurrences)
            var episodeOccurrences: [String: Int] = [:]
            var episodes: [SourceEpisodeReference] = []
            var onlyShares = true
            for (position, entry) in playlist.split(separator: "#", omittingEmptySubsequences: false).enumerated() {
                guard let separator = entry.firstIndex(of: "$") else {
                    if !entry.isEmpty { warnings.append(.invalidEpisode(route: index, episode: position)) }
                    continue
                }
                let title = entry[..<separator].trimmingCharacters(in: .whitespacesAndNewlines)
                let rawURL = entry[entry.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty, let kind = MacCMSRouteClassifier.playlistKind(rawURL) else {
                    warnings.append(.invalidEpisode(route: index, episode: position))
                    continue
                }
                onlyShares = onlyShares && kind == .webOnly
                episodes.append(SourceEpisodeReference(
                    sourceID: reference.sourceID, sourceAnimeID: reference.sourceAnimeID,
                    routeID: routeID, episodeID: identifier(title, occurrences: &episodeOccurrences),
                    episodeNumber: episodeNumber(from: title), title: title, rawURL: rawURL,
                    isDirectMedia: kind == .hls || kind == .mp4
                ))
            }
            guard !episodes.isEmpty else {
                warnings.append(.noValidEpisodes(route: index))
                continue
            }
            routes.append(AnimeRoute(id: routeID, name: name, subtitleTag: subtitleTag(for: name),
                                     isWebShareOnly: onlyShares, episodes: episodes))
        }
        return Result(routes: routes, warnings: warnings)
    }

    // Removing an interior gap would silently attach every following playlist to the wrong name.
    private static func slots(_ field: String) -> [String] {
        var values = field.components(separatedBy: "$$$").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        while values.last == "" { values.removeLast() }
        return values
    }

    // Stable across refreshed signatures and reordering of distinct labels; duplicates remain distinct.
    private static func identifier(_ label: String, occurrences: inout [String: Int]) -> String {
        let ordinal = occurrences[label, default: 0]
        occurrences[label] = ordinal + 1
        return "\(ordinal):\(label)"
    }

    static func episodeNumber(from title: String) -> Double? {
        guard let match = title.wholeMatch(of: #/(?i)\s*(?:第\s*|ep\s*)?([0-9]+(?:\.[0-9]+)?)\s*[集话話]?\s*/#),
              let number = Double(match.1), number.isFinite else { return nil }
        return number
    }

    private static func subtitleTag(for name: String) -> String? {
        switch name.lowercased() {
        case "cht": "繁体中文"
        case "chs": "简体中文"
        case "lzm3u8": "HLS 直链"
        default: nil
        }
    }
}
