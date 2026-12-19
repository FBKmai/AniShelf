import Foundation

actor SessionBroker: SessionProviding {
    private let profiles: [String: any AuthProfileProtocol]
    private let vault: any CredentialVaultProtocol
    private let cookieBridge: (any CookieBridging)?
    let challengeCoordinator: any ChallengeCoordinating

    private var sessions: [SessionScope: SessionSnapshot] = [:]
    private var generations: [SessionScope: Int] = [:]
    private var inFlightRecovery: [SessionScope: Task<SessionSnapshot, Error>] = [:]
    private var refreshTokens: [SessionScope: String] = [:]
    private var breaker = LoginCircuitBreaker()
    private var verification: [SessionScope: Task<Void, Error>] = [:]
    private var loggedOut: Set<SessionScope> = []
    // Serialize external writes, not network waits. A logout drains a started commit
    // before deleting, but never waits for an uncooperative login to return.
    private var writes: [SessionScope: Task<Void, Error>] = [:]

    init(profiles: [any AuthProfileProtocol], vault: any CredentialVaultProtocol = KeychainCredentialVault(),
         cookieBridge: (any CookieBridging)? = nil,
         challengeCoordinator: any ChallengeCoordinating = ChallengeCoordinator()) {
        self.profiles = Dictionary(profiles.map { ($0.sourceID, $0) }, uniquingKeysWith: { _, last in last })
        self.vault = vault
        self.cookieBridge = cookieBridge
        self.challengeCoordinator = challengeCoordinator
    }

    deinit {
        for task in verification.values { task.cancel() }
    }

    func session(for scope: SessionScope) async throws -> SessionSnapshot {
        try await resolve(scope, failedGeneration: nil)
    }

    func refresh(for scope: SessionScope, failedGeneration: Int) async throws -> SessionSnapshot {
        try await resolve(scope, failedGeneration: failedGeneration)
    }

    private func resolve(_ scope: SessionScope, failedGeneration: Int?) async throws -> SessionSnapshot {
        try Task.checkCancellation()
        guard !loggedOut.contains(scope), let profile = profiles[scope.sourceID] else {
            throw AppError.loginRequired(sourceID: scope.sourceID)
        }
        try breaker.check(scope)
        if let current = sessions[scope], (current.expiresAt ?? .distantFuture) > Date(),
           failedGeneration == nil || failedGeneration != current.generation { return current }

        let task: Task<SessionSnapshot, Error>
        if let existing = inFlightRecovery[scope] {
            task = existing
        } else {
            let cold = generations[scope] == nil
            let generation = generations[scope] ?? 0
            if !cold, let failedGeneration, failedGeneration < generation, sessions[scope] == nil {
                // An old request must not start a new login after an account change.
                throw AppError.cancelled
            }
            sessions[scope] = nil
            task = Task {
                try await self.recover(scope, profile: profile, generation: generation,
                                       cold: cold, failedGeneration: failedGeneration)
            }
            inFlightRecovery[scope] = task
        }
        let snapshot = try await task.value
        try Task.checkCancellation()
        guard sessions[scope]?.generation == snapshot.generation else { throw AppError.cancelled }
        return snapshot
    }

    private func recover(_ scope: SessionScope, profile: any AuthProfileProtocol, generation: Int,
                         cold: Bool, failedGeneration: Int?) async throws -> SessionSnapshot {
        do {
            let store = vault as? any SessionVault
            let saved = cold ? try await store?.loadSession(for: scope) : nil
            try ensureCurrent(scope, generation)
            if let saved, saved.snapshot.scope != scope { throw AppError.persistenceFailed(reason: "会话不匹配") }
            let restored = saved?.snapshot
            let grant: StoredSession
            let restoring: Bool
            if let saved, (saved.snapshot.expiresAt ?? .distantFuture) > Date(),
               failedGeneration.map({ $0 < saved.snapshot.generation }) ?? true {
                grant = saved
                restoring = true
            } else {
                let result = try await authenticate(scope, profile: profile, generation: generation,
                                                    refreshToken: saved?.refreshToken ?? refreshTokens[scope])
                try ensureCurrent(scope, generation)
                guard result.snapshot.scope == scope else {
                    throw AppError.invalidSourceResponse(sourceID: scope.sourceID, detail: "会话不匹配")
                }
                let next = max(generation, restored?.generation ?? 0, cold ? failedGeneration ?? 0 : 0)
                guard next < Int.max else { throw AppError.persistenceFailed(reason: "无效的会话代次") }
                let snapshot = SessionSnapshot(scope: scope, generation: next + 1, cookies: result.snapshot.cookies,
                                               bearerToken: result.snapshot.bearerToken, expiresAt: result.snapshot.expiresAt,
                                               validatedAt: result.snapshot.validatedAt)
                grant = StoredSession(snapshot: snapshot, refreshToken: result.refreshToken)
                restoring = false
            }

            let commit = Task {
                try Task.checkCancellation()
                try await cookieBridge?.replaceCookies(grant.snapshot.cookies, for: scope)
                do {
                    try Task.checkCancellation()
                    if !restoring { try await store?.saveSession(grant, for: scope) }
                } catch {
                    try? await cookieBridge?.clearCookies(for: scope)
                    throw error
                }
            }
            writes[scope] = commit
            try await commit.value
            try ensureCurrent(scope, generation)
            writes[scope] = nil
            sessions[scope] = grant.snapshot
            refreshTokens[scope] = grant.refreshToken
            generations[scope] = grant.snapshot.generation
            breaker.reset(scope)
            inFlightRecovery[scope] = nil
            return grant.snapshot
        } catch {
            try ensureCurrent(scope, generation)
            writes[scope] = nil
            inFlightRecovery[scope] = nil
            if error is CancellationError { throw AppError.cancelled }
            let reason = (error as? AppError) ?? .networkUnavailable
            let failure = breaker.recordFailure(reason, for: scope)
            if case .verificationRequired(_, let url) = failure { startVerification(scope, url: url) }
            throw failure
        }
    }

    private func ensureCurrent(_ scope: SessionScope, _ generation: Int) throws {
        guard !Task.isCancelled, (generations[scope] ?? 0) == generation, !loggedOut.contains(scope) else {
            throw AppError.cancelled
        }
    }

    private func authenticate(_ scope: SessionScope, profile: any AuthProfileProtocol, generation: Int,
                              refreshToken: String?) async throws -> StoredSession {
        let tokens = profile as? any TokenGrantProfile
        if let tokens, let refreshToken {
            do { return try await tokens.refresh(scope: scope, refreshToken: refreshToken) }
            catch AppError.sessionExpired { try ensureCurrent(scope, generation) }
        }
        let credentials = try await vault.load(for: scope)
        try ensureCurrent(scope, generation)
        guard let credentials else { throw AppError.loginRequired(sourceID: scope.sourceID) }
        if let tokens { return try await tokens.loginGrant(scope: scope, credentials: credentials) }
        let snapshot = try await profile.login(scope: scope, credentials: credentials)
        return StoredSession(snapshot: snapshot, refreshToken: nil)
    }

    func logout(scope: SessionScope) async throws {
        try await changeCredentials(nil, for: scope, allowLockedBackgroundRelogin: false)
    }

    func updateCredentials(_ credentials: CredentialPayload, for scope: SessionScope,
                           allowLockedBackgroundRelogin: Bool = false) async throws {
        try await changeCredentials(credentials, for: scope, allowLockedBackgroundRelogin: allowLockedBackgroundRelogin)
    }

    private func changeCredentials(_ credentials: CredentialPayload?, for scope: SessionScope,
                                   allowLockedBackgroundRelogin: Bool) async throws {
        let next = (generations[scope] ?? 0) &+ 1
        generations[scope] = next
        loggedOut.insert(scope)
        sessions[scope] = nil
        refreshTokens[scope] = nil
        inFlightRecovery.removeValue(forKey: scope)?.cancel()
        verification.removeValue(forKey: scope)?.cancel()
        let previous = writes[scope]
        let change = Task<Void, Error> {
            _ = await previous?.result
            // Attempt both cleanups even when one store fails. Don't let a failed
            // vault operation implicitly cancel a child task clearing WebKit.
            do {
                if let credentials {
                    try await vault.save(credentials, for: scope, allowLockedBackgroundRelogin: allowLockedBackgroundRelogin)
                } else {
                    try await vault.delete(for: scope)
                }
            } catch {
                try? await cookieBridge?.clearCookies(for: scope)
                throw error
            }
            try await cookieBridge?.clearCookies(for: scope)
        }
        writes[scope] = change
        defer { if generations[scope] == next { writes[scope] = nil } }
        try await change.value
        guard generations[scope] == next else { throw AppError.cancelled }
        breaker.reset(scope)
        if credentials != nil { loggedOut.remove(scope) }
    }

    /// The operation must use only its supplied snapshot. Replay is opt-in; a
    /// second failure, a challenge, or a non-idempotent operation is never retried.
    func withSession<Value: Sendable>(for scope: SessionScope, replaySafe: Bool = false,
                                      operation: @Sendable (SessionSnapshot) async throws -> Value) async throws -> Value {
        var snapshot = try await session(for: scope)
        for attempt in 0...1 {
            do { return try await operation(snapshot) }
            catch let error as AppError {
                switch error {
                case .sessionExpired(let id), .loginRequired(let id):
                    guard id == scope.sourceID, replaySafe, attempt == 0 else { throw error }
                    snapshot = try await refresh(for: scope, failedGeneration: snapshot.generation)
                case .verificationRequired(let id, let url) where id == scope.sourceID:
                    if sessions[scope]?.generation == snapshot.generation {
                        _ = breaker.recordFailure(error, for: scope)
                        startVerification(scope, url: url)
                    }
                    throw error
                case .invalidCredentials(let id) where id == scope.sourceID:
                    if sessions[scope]?.generation == snapshot.generation { _ = breaker.recordFailure(error, for: scope) }
                    throw error
                default: throw error
                }
            }
        }
        throw AppError.sessionExpired(sourceID: scope.sourceID)
    }

    func perform(for scope: SessionScope, method: String,
                 operation: @Sendable (SessionSnapshot) async throws -> HTTPResponseDTO) async throws -> HTTPResponseDTO {
        guard let profile = profiles[scope.sourceID] else { throw AppError.loginRequired(sourceID: scope.sourceID) }
        return try await withSession(for: scope, replaySafe: ["GET", "HEAD"].contains(method.uppercased())) { snapshot in
            let response = try await operation(snapshot)
            let decision = profile.classify(AuthResponseContext(response))
            if decision != .unknown { try decision.requireValid(sourceID: scope.sourceID) }
            return response
        }
    }

    private func startVerification(_ scope: SessionScope, url: URL?) {
        guard verification[scope] == nil, let origin = URL(string: scope.origin),
              AuthHTTP.sameOrigin(origin, origin) else { return }
        let target = url.flatMap { AuthHTTP.sameOrigin($0, origin) ? $0 : nil } ?? origin
        let request = ChallengeRequest(id: UUID(), sourceID: scope.sourceID, sourceName: scope.sourceID,
                                       challengeURL: target, reason: "请手动完成站点验证")
        let coordinator = challengeCoordinator
        verification[scope] = Task { [weak self] in
            do {
                try await coordinator.requestVerification(request)
                try Task.checkCancellation()
                await self?.finishVerification(scope, succeeded: true)
            } catch {
                if !Task.isCancelled { await self?.finishVerification(scope, succeeded: false) }
                throw error
            }
        }
    }

    private func finishVerification(_ scope: SessionScope, succeeded: Bool) {
        guard !Task.isCancelled else { return }
        verification[scope] = nil
        if succeeded { breaker.reset(scope) }
    }

    /// Explicit user action only. A cancelled challenge stays blocked until retried.
    func verifyManually(for scope: SessionScope) async throws {
        do { try breaker.check(scope) }
        catch AppError.verificationRequired(_, let url) {
            startVerification(scope, url: url)
            guard let task = verification[scope] else { throw AppError.verificationRequired(sourceID: scope.sourceID, url: url) }
            try await task.value
        }
    }
}
