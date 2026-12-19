import Foundation

/// Owned by SessionBroker, so checking the gate and starting a flight never suspend.
struct LoginCircuitBreaker: Sendable {
    private enum State: Sendable {
        case failedOnce
        case cooldown(Date)
        case manual(AppError)
    }

    private var states: [SessionScope: State] = [:]

    mutating func check(_ scope: SessionScope, now: Date = Date()) throws {
        switch states[scope] {
        case .manual(let reason): throw reason
        case .cooldown(let until):
            guard now >= until else {
                throw AppError.circuitBreakerOpen(sourceID: scope.sourceID, retryAfter: until)
            }
            reset(scope)
        case .failedOnce, nil: break
        }
    }

    /// Return the error to deliver to all waiters, counting a failed flight only once.
    mutating func recordFailure(_ error: AppError, for scope: SessionScope, now: Date = Date()) -> AppError {
        switch error {
        case .invalidCredentials, .verificationRequired:
            states[scope] = .manual(error)
        case .cancelled, .loginRequired, .persistenceFailed: break
        case .circuitBreakerOpen(_, let until): states[scope] = .cooldown(until)
        default:
            if case .failedOnce = states[scope] {
                let until = now.addingTimeInterval(600)
                states[scope] = .cooldown(until)
                return .circuitBreakerOpen(sourceID: scope.sourceID, retryAfter: until)
            }
            if states[scope] == nil { states[scope] = .failedOnce }
        }
        return error
    }

    mutating func reset(_ scope: SessionScope) {
        states[scope] = nil
    }
}
