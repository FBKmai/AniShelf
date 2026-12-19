import Foundation

enum DownloadStateMachine {
    // Recovery goes back through the queue. No engine notification alone can complete a job.
    static func canTransition(from: DownloadState, to: DownloadState) -> Bool {
        switch from {
        case .queued:
            [DownloadState.resolving, .paused, .waitingForVerification, .failed, .cancelled].contains(to)
        case .resolving:
            [DownloadState.downloading, .queued, .paused, .waitingForLogin, .waitingForVerification, .failed, .cancelled].contains(to)
        case .downloading:
            [DownloadState.verifying, .queued, .paused, .waitingForLogin, .waitingForVerification, .failed, .cancelled].contains(to)
        case .verifying:
            [DownloadState.completed, .queued, .waitingForLogin, .waitingForVerification, .failed, .cancelled].contains(to)
        case .paused, .waitingForLogin, .waitingForVerification, .failed, .missing:
            [DownloadState.queued, .cancelled, .removing].contains(to)
        case .completed:
            to == .missing || to == .removing
        case .cancelled:
            to == .removing
        case .removing:
            false
        }
    }
}

struct DownloadJob: Sendable {
    let request: DownloadRequest
    var snapshot: DownloadJobSnapshot
    var handle: TransferHandle?
    var renewedURL = false
    var refreshedSession = false
    var refreshPending = false
    var scope: SessionScope?
    var generation: Int?

    init(request: DownloadRequest, snapshot: DownloadJobSnapshot? = nil, handle: TransferHandle? = nil) {
        self.request = request
        self.handle = handle
        let ref = request.episodeRef
        self.snapshot = snapshot ?? DownloadJobSnapshot(
            id: request.jobID, canonicalAnimeID: request.canonicalAnimeID, animeTitle: request.animeTitle,
            sourceID: request.sourceID, sourceName: request.sourceName, routeID: request.routeID,
            routeName: request.routeName, episodeID: ref.episodeID, episodeTitle: ref.title,
            episodeNumber: ref.episodeNumber, state: .queued, progress: 0, downloadedBytes: 0,
            expectedBytes: nil, retryCount: 0, errorMessage: nil, updatedAt: Date(),
            createdAt: request.createdAt, assetType: nil)
    }

    mutating func transition(to state: DownloadState, message: String? = nil) throws {
        guard DownloadStateMachine.canTransition(from: snapshot.state, to: state) else {
            throw AppError.downloadFailed(reason: "下载任务状态已改变")
        }
        snapshot.state = state
        snapshot.errorMessage = message
        snapshot.updatedAt = Date()
    }
}
