import Foundation
import SwiftData

enum AniShelfSchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(1, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [AnimeWorkEntity.self, AnimeEpisodeEntity.self, DownloadJobEntity.self,
         OfflineAssetEntity.self, PlaybackProgressEntity.self, SiteAccountEntity.self,
         SourceSettingEntity.self]
    }
}

enum AniShelfMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [AniShelfSchemaV1.self] }
    static var stages: [MigrationStage] { [] }
}

// All joins use value keys. In particular, episodeID alone is not unique across routes.
@Model final class AnimeWorkEntity {
    @Attribute(.unique) var canonicalID: String
    var id: UUID
    var title: String
    var coverRemoteURL: URL?
    var isFavorite = false
    var isRemoving = false

    init(canonicalID: String, title: String) {
        self.canonicalID = canonicalID
        id = UUID()
        self.title = title
    }
}

@Model final class AnimeEpisodeEntity {
    @Attribute(.unique) var episodeKey: String
    var id: UUID
    var workID: UUID
    var sourceID: String
    var sourceAnimeID: String
    var routeID: String
    var routeName: String
    var episodeID: String
    var title: String
    var episodeNumber: Double?

    init(key: String, workID: UUID, asset: OfflineAssetDescriptor, routeName: String) {
        episodeKey = key
        id = UUID()
        self.workID = workID
        sourceID = asset.sourceID
        sourceAnimeID = asset.sourceAnimeID
        routeID = asset.routeID
        self.routeName = routeName
        episodeID = asset.episodeID
        title = asset.episodeTitle
        episodeNumber = asset.episodeNumber
    }
}

// Allowlist the recoverable request fields. Never archive a DownloadRequest, a media
// ticket, or an arbitrary backend error. A restored request needs fresh resolution.
@Model final class DownloadJobEntity {
    @Attribute(.unique) var jobID: UUID
    var canonicalAnimeID: String
    var animeTitle: String
    var sourceID: String
    var sourceName: String
    var sourceAnimeID: String
    var routeID: String
    var routeName: String
    var episodeID: String
    var episodeTitle: String
    var episodeNumber: Double?
    var isDirectMedia: Bool
    var coverURL: URL?
    var requestCreatedAt: Date
    var stateRaw: String
    var progress: Double
    var downloadedBytes: Int64
    var expectedBytes: Int64?
    var retryCount: Int
    var updatedAt: Date
    var createdAt: Date
    var assetTypeRaw: String?
    var handleID: UUID?
    var engineKindRaw: String?
    var systemTaskIdentifier: Int?
    var handleCreatedAt: Date?
    var savedAt: Date

    init(job: DownloadJobSnapshot, request: DownloadRequest, now: Date) {
        jobID = job.id
        canonicalAnimeID = job.canonicalAnimeID
        animeTitle = job.animeTitle
        sourceID = job.sourceID
        sourceName = job.sourceName
        sourceAnimeID = request.episodeRef.sourceAnimeID
        routeID = job.routeID
        routeName = job.routeName
        episodeID = job.episodeID
        episodeTitle = job.episodeTitle
        episodeNumber = job.episodeNumber
        isDirectMedia = request.episodeRef.isDirectMedia
        requestCreatedAt = request.createdAt
        stateRaw = job.state.rawValue
        progress = job.progress
        downloadedBytes = job.downloadedBytes
        expectedBytes = job.expectedBytes
        retryCount = job.retryCount
        updatedAt = job.updatedAt
        createdAt = job.createdAt
        assetTypeRaw = job.assetType?.rawValue
        savedAt = now
    }
}

@Model final class OfflineAssetEntity {
    @Attribute(.unique) var episodeKey: String
    @Attribute(.unique) var jobID: UUID
    @Attribute(.unique) var id: UUID
    var workID: UUID
    var canonicalAnimeID: String
    var sourceID: String
    var sourceAnimeID: String
    var routeID: String
    var episodeID: String
    var episodeTitle: String
    var episodeNumber: Double?
    var assetTypeRaw: String
    var relativeLocation: String
    var bookmarkData: Data?
    var sizeBytes: Int64
    var isPlayableOffline: Bool
    var verifiedAt: Date
    var isMissing: Bool
    var isRemoving = false

    init(key: String, workID: UUID, asset: OfflineAssetDescriptor) {
        episodeKey = key
        self.workID = workID
        jobID = asset.jobID
        id = asset.id
        canonicalAnimeID = asset.canonicalAnimeID
        sourceID = asset.sourceID
        sourceAnimeID = asset.sourceAnimeID
        routeID = asset.routeID
        episodeID = asset.episodeID
        episodeTitle = asset.episodeTitle
        episodeNumber = asset.episodeNumber
        assetTypeRaw = asset.assetType.rawValue
        relativeLocation = asset.relativeLocation
        bookmarkData = asset.bookmarkData
        sizeBytes = asset.sizeBytes
        isPlayableOffline = asset.isPlayableOffline
        verifiedAt = asset.verifiedAt
        isMissing = asset.isMissing
    }
}

@Model final class PlaybackProgressEntity {
    @Attribute(.unique) var episodeKey: String
    var reportedKey: String
    var workID: UUID
    var episodeID: String
    var assetID: UUID?
    var positionSeconds: Double
    var durationSeconds: Double
    var isCompleted: Bool
    var lastPlayedAt: Date

    init(key: String, progress: PlaybackProgressDTO) {
        episodeKey = key
        reportedKey = progress.episodeKey
        workID = progress.workID
        episodeID = progress.episodeID
        assetID = progress.assetID
        positionSeconds = progress.positionSeconds
        durationSeconds = progress.durationSeconds
        isCompleted = progress.isCompleted
        lastPlayedAt = progress.lastPlayedAt
    }
}

@Model final class SiteAccountEntity {
    @Attribute(.unique) var id: UUID
    var sourceID: String
    var origin: String
    var displayName: String
    var maskedUsername: String
    var methodRaw: String
    var savePasswordEnabled: Bool
    var autoReloginEnabled: Bool
    var allowLockedBackgroundRelogin: Bool
    var statusRaw: String
    var lastVerifiedAt: Date?

    init(metadata: SiteAccountDTO) {
        id = metadata.id
        sourceID = metadata.sourceID
        origin = metadata.origin
        displayName = metadata.displayName
        maskedUsername = metadata.username
        methodRaw = metadata.authMethod.rawValue
        savePasswordEnabled = metadata.savePasswordEnabled
        autoReloginEnabled = metadata.autoReloginEnabled
        allowLockedBackgroundRelogin = metadata.allowLockedBackgroundRelogin
        statusRaw = metadata.sessionStatus.rawValue
        lastVerifiedAt = metadata.lastVerifiedAt
    }
}

@Model final class SourceSettingEntity {
    @Attribute(.unique) var sourceID: String
    var isEnabled: Bool
    var priority: Int

    init(sourceID: String, isEnabled: Bool, priority: Int) {
        self.sourceID = sourceID
        self.isEnabled = isEnabled
        self.priority = priority
    }
}
