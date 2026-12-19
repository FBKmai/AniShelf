import Foundation

actor ChallengeCoordinator: ChallengeCoordinating {
    private struct Pending {
        let request: ChallengeRequest
        let waiter: CheckedContinuation<Void, any Error>
    }

    private var pending: [UUID: Pending] = [:]
    private var observers: [UUID: AsyncStream<ChallengeRequest>.Continuation] = [:]

    func requests() async -> AsyncStream<ChallengeRequest> {
        let id = UUID()
        let (stream, observer) = AsyncStream.makeStream(of: ChallengeRequest.self)
        observer.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        observers[id] = observer
        // A view may subscribe after the network request has already failed.
        for item in pending.values { observer.yield(item.request) }
        return stream
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    func requestVerification(_ request: ChallengeRequest) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled, pending[request.id] == nil else {
                    waiter.resume(throwing: AppError.cancelled)
                    return
                }
                pending[request.id] = Pending(request: request, waiter: waiter)
                for observer in observers.values { observer.yield(request) }
            }
        } onCancel: {
            Task { await self.complete(id: request.id, result: .failure(.cancelled)) }
        }
    }

    func complete(id: UUID, result: Result<Void, AppError>) async {
        guard let item = pending.removeValue(forKey: id) else { return }
        switch result {
        case .success: item.waiter.resume()
        case .failure(let error): item.waiter.resume(throwing: error)
        }
    }
}
