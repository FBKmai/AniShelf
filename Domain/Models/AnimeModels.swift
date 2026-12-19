import Foundation

enum WorkKind: String, Sendable, Codable, Hashable, Identifiable {
    case tv, movie, ova, special, unknown
    var id: String { rawValue }
}

enum MatchConfidence: String, Sendable, Codable, Hashable, Identifiable {
    case high, medium, low, manual
    var id: String { rawValue }
}

struct SourceAnimeReference: Sendable, Hashable, Codable, Identifiable {
    let sourceID: String
    let sourceAnimeID: String
    let detailURL: URL?
    var id: [String] { [sourceID, sourceAnimeID] }
}

struct SourceEpisodeReference: Sendable, Hashable, Codable, Identifiable {
    let sourceID: String
    let sourceAnimeID: String
    let routeID: String
    let episodeID: String
    let episodeNumber: Double?
    let title: String
    let rawURL: String
    let isDirectMedia: Bool
    var id: [String] { [sourceID, sourceAnimeID, routeID, episodeID] }
}

struct AnimeRoute: Sendable, Hashable, Codable, Identifiable {
    let id: String
    let name: String
    let subtitleTag: String?
    let isWebShareOnly: Bool
    let episodes: [SourceEpisodeReference]
}

struct SourceSearchItem: Sendable, Hashable, Codable, Identifiable {
    let reference: SourceAnimeReference
    let title: String
    let alternateTitles: [String]
    let coverURL: URL?
    let year: Int?
    let seasonNumber: Int?
    let workKind: WorkKind
    let remarks: String?
    let episodeCountHint: Int?
    var id: [String] { reference.id }
}

struct SearchCursor: Sendable, Hashable, Codable, Identifiable {
    let offset: Int
    let page: Int
    let token: String?
    var id: Self { self }
}

struct SearchPage: Sendable, Hashable, Codable, Identifiable {
    let sourceID: String
    let items: [SourceSearchItem]
    let nextCursor: SearchCursor?
    let totalCount: Int?
    var id: Self { self }
}

struct SourceAnimeDetail: Sendable, Hashable, Codable, Identifiable {
    let reference: SourceAnimeReference
    let title: String
    let alternateTitles: [String]
    let synopsis: String?
    let coverURL: URL?
    let year: Int?
    let seasonNumber: Int?
    let workKind: WorkKind
    let routes: [AnimeRoute]
    var id: [String] { reference.id }
}

struct AggregatedAnimeGroup: Sendable, Hashable, Codable, Identifiable {
    let canonicalID: String
    let primaryTitle: String
    let aliases: [String]
    let coverURL: URL?
    let year: Int?
    let seasonNumber: Int?
    let workKind: WorkKind
    let confidence: MatchConfidence
    let matches: [SourceSearchItem]
    var id: String { canonicalID }
}

enum SourceQueryState: String, Sendable, Codable, Hashable, Identifiable {
    case querying, found, notFound, loginRequired, verificationRequired, failed, unsupported
    var id: String { rawValue }
}

struct SourceSearchStatus: Sendable, Hashable, Codable, Identifiable {
    let sourceID: String
    let displayName: String
    let state: SourceQueryState
    let resultCount: Int
    let errorMessage: String?
    var id: String { sourceID }
}
