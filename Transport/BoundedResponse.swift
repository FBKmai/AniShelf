import Foundation
import Synchronization

/// Limit decoded bytes, even for a missing or inaccurate Content-Length. In
/// particular, a server ignoring a 32-byte media probe must not deliver a full MP4.
final class BoundedResponse: NSObject, URLSessionDataDelegate {
    private typealias Completion = CheckedContinuation<(Data, URLResponse), Error>
    private struct State {
        var data = Data()
        var completion: Completion?
    }
    private let state = Mutex(State())
    private let policy: RedirectPolicy
    private let limit: Int
    private let sample: Bool

    init(delegate: RedirectPolicy, limit: Int, sample: Bool) {
        self.policy = delegate
        self.limit = limit
        self.sample = sample
    }

    func load(_ request: URLRequest, in session: URLSession) async throws -> (Data, URLResponse) {
        let task = session.dataTask(with: request)
        task.delegate = self
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock { $0.completion = continuation }
                if Task.isCancelled { finish(task, error: CancellationError()) }
                else { task.resume() }
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(policy.redirect(request, from: response, in: session))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let stop = state.withLock { state in
            guard state.completion != nil else { return false }
            let room = limit - state.data.count
            state.data.append(data.prefix(room))
            return sample ? data.count >= room : data.count > room
        }
        if stop {
            finish(dataTask, error: sample ? nil : URLError(.dataLengthExceedsMaximum))
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(task, error: error)
    }

    private func finish(_ task: URLSessionTask, error: Error?) {
        state.withLock { state in
            guard let completion = state.completion else { return }
            state.completion = nil
            if let error { completion.resume(throwing: error) }
            else if let response = task.response { completion.resume(returning: (state.data, response)) }
            else { completion.resume(throwing: URLError(.badServerResponse)) }
        }
    }
}
