import Foundation

enum DownloadState: String, Sendable, Codable, Hashable, Identifiable {
    case queued, resolving, downloading, paused, waitingForLogin, waitingForVerification
    case verifying, completed, failed, cancelled, missing, removing
    var id: String { rawValue }
}

enum OfflineAssetType: String, Sendable, Codable, Hashable, Identifiable {
    case nativeHLS, directMP4
    var id: String { rawValue }
}

struct DownloadRequest: Sendable, Hashable, Codable, Identifiable {
    let jobID: UUID
    let canonicalAnimeID: String
    let animeTitle: String
    let coverURL: URL?
    let sourceID: String
    let sourceName: String
    let routeID: String
    let routeName: String
    let episodeRef: SourceEpisodeReference
    let createdAt: Date
    var id: UUID { jobID }
}

struct TransferHandle: Sendable, Hashable, Codable, Identifiable {
    let id: UUID
    let engineKind: OfflineAssetType
    let systemTaskIdentifier: Int?
    let createdAt: Date
}

struct DownloadJobSnapshot: Sendable, Hashable, Codable, Identifiable {
    let id: UUID
    let canonicalAnimeID: String
    let animeTitle: String
    let sourceID: String
    let sourceName: String
    let routeID: String
    let routeName: String
    let episodeID: String
    let episodeTitle: String
    let episodeNumber: Double?
    var state: DownloadState
    var progress: Double
    var downloadedBytes: Int64
    var expectedBytes: Int64?
    var retryCount: Int
    var errorMessage: String?
    var updatedAt: Date
    let createdAt: Date
    var assetType: OfflineAssetType?
}

struct OfflineAssetDescriptor: Sendable, Hashable, Codable, Identifiable {
    let id: UUID
    let jobID: UUID
    let canonicalAnimeID: String
    let sourceID: String
    let sourceAnimeID: String
    let routeID: String
    let episodeID: String
    let episodeTitle: String
    let episodeNumber: Double?
    let assetType: OfflineAssetType
    let relativeLocation: String
    let bookmarkData: Data?
    let sizeBytes: Int64
    var isPlayableOffline: Bool
    var verifiedAt: Date
    var isMissing: Bool
}
