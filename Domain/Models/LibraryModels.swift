import Foundation

struct LibraryWorkDTO: Sendable, Hashable, Codable, Identifiable {
    let id: UUID
    let canonicalID: String
    let title: String
    let alternateTitles: [String]
    let synopsis: String?
    let coverLocalPath: String?
    let coverRemoteURL: URL?
    let sourceIDs: [String]
    let downloadedEpisodeCount: Int
    let knownEpisodeCount: Int
    let totalSizeBytes: Int64
    let lastWatchedEpisodeID: String?
    let lastWatchedTitle: String?
    let lastWatchedAt: Date?
    let lastDownloadedAt: Date?
    let isFavorite: Bool
    let hasMissingAssets: Bool
}

struct LibraryEpisodeDTO: Sendable, Hashable, Codable, Identifiable {
    let id: UUID
    let workID: UUID
    let sourceID: String
    let sourceAnimeID: String
    let routeID: String
    let routeName: String
    let episodeID: String
    let title: String
    let episodeNumber: Double?
    let asset: OfflineAssetDescriptor?
    let progress: PlaybackProgressDTO?
}

struct PlaybackProgressDTO: Sendable, Hashable, Codable, Identifiable {
    let episodeKey: String
    let workID: UUID
    let episodeID: String
    let assetID: UUID?
    let positionSeconds: Double
    let durationSeconds: Double
    let isCompleted: Bool
    let lastPlayedAt: Date
    var id: String { episodeKey }
}

struct StorageSummaryDTO: Sendable, Hashable, Codable, Identifiable {
    let totalOfflineBytes: Int64
    let coverCacheBytes: Int64
    let availableDiskBytes: Int64
    let workSizes: [UUID: Int64]
    var id: Self { self }
}
