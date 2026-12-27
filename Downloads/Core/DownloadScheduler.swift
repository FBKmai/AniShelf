import Foundation

struct DownloadScheduler: Sendable {
    var configuration: DownloadConfiguration

    var globalLimit: Int { max(1, min(6, configuration.maxConcurrentJobs)) }
    var sourceLimit: Int { max(1, min(globalLimit, configuration.maxConcurrentPerSource)) }

    // SourceEpisodeReference.id is the four-component identity, not the expiring URL.
    static func validate(_ requests: [DownloadRequest], against jobs: [DownloadJob]) throws {
        var ids = Set(jobs.map(\.request.jobID))
        var episodes = Set(jobs.compactMap { job -> [String]? in
            switch job.snapshot.state {
            case .cancelled, .failed, .missing: nil
            default: job.request.episodeRef.id
            }
        })
        for request in requests {
            let ref = request.episodeRef
            guard request.sourceID == ref.sourceID, request.routeID == ref.routeID,
                  ids.insert(request.jobID).inserted, episodes.insert(ref.id).inserted else {
                throw AppError.downloadFailed(reason: "重复或不匹配的下载任务")
            }
        }
    }

    func select(_ queue: [DownloadJobSnapshot], reserved: Set<UUID> = [],
                delayed: Set<UUID> = []) -> [UUID] {
        let active = queue.filter {
            reserved.contains($0.id) || [DownloadState.resolving, .downloading, .verifying].contains($0.state)
        }
        let blocked = Set(queue.filter { $0.state == .waitingForVerification }.map(\.sourceID))
        var counts = Dictionary(grouping: active, by: \.sourceID).mapValues(\.count)
        var selected: [UUID] = []
        for job in queue where job.state == .queued {
            if active.count + selected.count >= globalLimit { break }
            guard !reserved.contains(job.id), !delayed.contains(job.id), !blocked.contains(job.sourceID),
                  counts[job.sourceID, default: 0] < sourceLimit else { continue }
            selected.append(job.id)
            counts[job.sourceID, default: 0] += 1
        }
        return selected
    }
}
