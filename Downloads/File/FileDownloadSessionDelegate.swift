import Foundation

/// The session's serial delegate queue feeds a single consumer, so the background
/// drain marker cannot overtake a staging move or a checkpoint write.
final class FileDownloadSessionDelegate: NSObject, URLSessionDownloadDelegate {
    struct TaskKey: Sendable, Hashable {
        let jobID: UUID
        let taskID: Int

        init?(task: URLSessionTask) {
            guard let description = task.taskDescription, let id = UUID(uuidString: description) else { return nil }
            jobID = id
            taskID = task.taskIdentifier
        }
    }

    enum Event: Sendable {
        case progress(TaskKey, written: Int64, expected: Int64)
        case staged(TaskKey, Result<URL, AppError>)
        case complete(TaskKey, HTTPURLResponse?, error: AppError?, resumeData: Data?)
        case drained
    }

    private let directory: URL
    private let output: AsyncStream<Event>.Continuation
    let events: AsyncStream<Event>

    init(root: URL) {
        directory = root.appending(path: "DownloadStaging", directoryHint: .isDirectory)
        (events, output) = AsyncStream<Event>.makeStream()
        super.init()
    }

    deinit { output.finish() }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let key = TaskKey(task: downloadTask) else { return }
        // URLSession unlinks location as soon as this callback returns. No actor
        // hop, Task or dispatch is allowed until the file belongs to us.
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try ResumeDataStore.excludeFromBackup(directory)
            let staged = directory.appending(path: "\(UUID().uuidString).part")
            try DirectFileValidator.moveAtomically(location, to: staged)
            output.yield(.staged(key, .success(staged)))
        } catch {
            output.yield(.staged(key, .failure(.persistenceFailed(reason: "无法接管下载临时文件"))))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let key = TaskKey(task: downloadTask) else { return }
        output.yield(.progress(key, written: totalBytesWritten, expected: totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let key = TaskKey(task: task) else { return }
        // Only the engine can decide whether this attempt is still current. A
        // late cancellation must not recreate a deleted or superseded checkpoint.
        let data = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let failure: AppError? = error.map { error in
            (error as? URLError)?.code == .cancelled ? .cancelled : .downloadFailed(reason: "文件传输失败")
        }
        output.yield(.complete(key, task.response as? HTTPURLResponse, error: failure, resumeData: data))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        output.yield(.drained)
    }
}
