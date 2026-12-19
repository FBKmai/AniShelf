import Foundation

enum SearchEvent: Sendable {
    case sourceStatusUpdated(SourceSearchStatus)
    case groupsUpdated([AggregatedAnimeGroup])
    case completed(queryID: UUID)
}

enum TransferEvent: Sendable {
    case progress(jobID: UUID, progress: Double, downloadedBytes: Int64, expectedBytes: Int64?)
    case stateChanged(jobID: UUID, state: DownloadState, message: String?)
    case completed(jobID: UUID, asset: OfflineAssetDescriptor)
    case failed(jobID: UUID, error: AppError)
}

struct ChallengeRequest: Sendable, Identifiable, Hashable, Codable {
    let id: UUID
    let sourceID: String
    let sourceName: String
    let challengeURL: URL
    let reason: String
}
