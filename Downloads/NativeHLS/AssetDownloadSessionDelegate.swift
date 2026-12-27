import AVFoundation
import Foundation

/// Only stable identifiers and display metadata belong in taskDescription. In particular,
/// neither the signed manifest URL nor SourceEpisodeReference.rawURL is restart metadata.
struct HLSTaskMetadata: Codable, Sendable, Equatable {
    let jobID: UUID
    let createdAt: Date
    let canonicalAnimeID: String
    let sourceID: String
    let sourceAnimeID: String
    let routeID: String
    let episodeID: String
    let episodeTitle: String
    let episodeNumber: Double?
    var relativeLocation: String?

    init(request: DownloadRequest) {
        let ref = request.episodeRef
        jobID = request.jobID
        createdAt = request.createdAt
        canonicalAnimeID = request.canonicalAnimeID
        sourceID = ref.sourceID
        sourceAnimeID = ref.sourceAnimeID
        routeID = ref.routeID
        episodeID = ref.episodeID
        episodeTitle = ref.title
        episodeNumber = ref.episodeNumber
    }

    func encoded() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }

    static func decode(_ description: String?) -> Self? {
        guard let description else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(description.utf8))
    }

    func handle(taskID: Int?) -> TransferHandle {
        TransferHandle(id: jobID, engineKind: .nativeHLS, systemTaskIdentifier: taskID, createdAt: createdAt)
    }
}

/// A serial delegate queue and one stream consumer preserve location → completion → drain order.
final class AssetDownloadSessionDelegate: NSObject, AVAssetDownloadDelegate {
    enum Event: Sendable {
        case location(Int, HLSTaskMetadata, URL)
        case segmentBytes(Int, HLSTaskMetadata, Int64)
        case progress(Int, HLSTaskMetadata, fraction: Double, received: Int64, expected: Int64?)
        case complete(Int, HLSTaskMetadata, AppError?)
        case drained
    }

    private let validator: HLSAssetValidator
    private let output: AsyncStream<Event>.Continuation
    let events: AsyncStream<Event>

    init(validator: HLSAssetValidator) {
        self.validator = validator
        (events, output) = AsyncStream.makeStream(of: Event.self)
        super.init()
    }

    deinit { output.finish() }

    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                    willDownloadTo location: URL) {
        record(location, for: assetDownloadTask)
    }

    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                    didFinishDownloadingTo location: URL) {
        record(location, for: assetDownloadTask)
    }

    private func record(_ location: URL, for task: URLSessionTask) {
        guard var metadata = HLSTaskMetadata.decode(task.taskDescription) else { return }
        // The process may be relaunched between willDownloadTo and didCompleteWithError.
        metadata.relativeLocation = try? validator.relativeLocation(of: location)
        DeviceLog.shared.record(.hlsLocation, job: metadata.jobID, code: metadata.relativeLocation == nil ? 0 : 1)
        if let description = try? metadata.encoded() { task.taskDescription = description }
        output.yield(.location(task.taskIdentifier, metadata, location))
    }

    func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask,
                    didLoad timeRange: CMTimeRange, totalTimeRangesLoaded loaded: [NSValue],
                    timeRangeExpectedToLoad expected: CMTimeRange) {
        report(assetDownloadTask, loaded: loaded, expected: expected)
    }

    func urlSession(_ session: URLSession, aggregateAssetDownloadTask: AVAggregateAssetDownloadTask,
                    didLoad timeRange: CMTimeRange, totalTimeRangesLoaded loaded: [NSValue],
                    timeRangeExpectedToLoad expected: CMTimeRange, for mediaSelection: AVMediaSelection) {
        report(aggregateAssetDownloadTask, loaded: loaded, expected: expected)
    }

    #if compiler(>=6.2)
    // HLS can leave the parent task's byte counters at zero. Count only media
    // response bodies, not playlist requests, redirects, or cached reads.
    @available(iOS 26.0, *)
    func urlSession(_ session: URLSession, assetDownloadTask task: AVAssetDownloadTask,
                    didReceive metricEvent: AVMetricEvent) {
        guard let segment = metricEvent as? AVMetricHLSMediaSegmentRequestEvent,
              let resource = segment.mediaResourceRequestEvent, !resource.wasReadFromCache,
              resource.errorEvent == nil,
              let transaction = resource.networkTransactionMetrics?.transactionMetrics.last,
              let response = transaction.response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              transaction.countOfResponseBodyBytesReceived > 0,
              let metadata = HLSTaskMetadata.decode(task.taskDescription) else { return }
        output.yield(.segmentBytes(task.taskIdentifier, metadata, transaction.countOfResponseBodyBytesReceived))
    }
    #endif

    private func report(_ task: URLSessionTask, loaded: [NSValue], expected: CMTimeRange) {
        guard let metadata = HLSTaskMetadata.decode(task.taskDescription) else { return }
        let fraction = Self.progress(loaded: loaded.map(\.timeRangeValue), expected: expected)
        let bytes = task.countOfBytesExpectedToReceive
        output.yield(.progress(task.taskIdentifier, metadata, fraction: fraction,
                               received: max(0, task.countOfBytesReceived), expected: bytes > 0 ? bytes : nil))
    }

    /// Count only the union of valid loaded ranges inside the expected timeline.
    static func progress(loaded: [CMTimeRange], expected: CMTimeRange) -> Double {
        let duration = expected.duration.seconds
        let start = expected.start.seconds
        guard start.isFinite, duration.isFinite, duration > 0 else { return 0 }
        var cursor = start
        var covered = 0.0
        for range in loaded.filter({ $0.start.seconds.isFinite }).sorted(by: { $0.start.seconds < $1.start.seconds }) {
            let length = range.duration.seconds
            guard length.isFinite, length > 0 else { continue }
            let end = min(start + duration, range.start.seconds + length)
            covered += max(0, end - max(cursor, range.start.seconds))
            cursor = max(cursor, end)
        }
        return min(1, max(0, covered / duration))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let metadata = HLSTaskMetadata.decode(task.taskDescription) else { return }
        if let issue = error as NSError? {
            DeviceLog.shared.record(.hlsTransferError, job: metadata.jobID, code: issue.code,
                                    cause: (issue.userInfo[NSUnderlyingErrorKey] as? NSError)?.code)
        } else {
            DeviceLog.shared.record(.hlsFinished, job: metadata.jobID)
        }
        let failure = error.map { Self.transferError($0 as NSError, sourceID: metadata.sourceID) }
        output.yield(.complete(task.taskIdentifier, metadata, failure))
    }

    // AVFoundation can wrap URL loading failures. Preserve the coordinator's bounded
    // retries without forwarding NSError.userInfo (which can contain signed URLs).
    static func transferError(_ error: NSError, sourceID: String) -> AppError {
        var current = error
        for _ in 0..<8 {
            if current.domain == NSURLErrorDomain {
                switch URLError.Code(rawValue: current.code) {
                case .cancelled: return .cancelled
                case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
                     .dnsLookupFailed, .dataNotAllowed, .backgroundSessionWasDisconnected: return .networkUnavailable
                case .timedOut: return .sourceTimeout(sourceID: sourceID)
                default: break
                }
            }
            guard let cause = current.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            current = cause
        }
        return .hlsTransferFailed(code: error.code, underlyingCode: current === error ? nil : current.code)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        output.yield(.drained)
    }
}
