import Foundation

extension SiteAccountDTO {
    var credentialScope: SessionScope {
        SessionScope(sourceID: sourceID, origin: origin, accountID: id.uuidString)
    }
}

extension DeclarativeRule {
    /// Only the site origin is a login destination, never an API or CDN allowlist entry.
    func accountOrigin() throws -> String {
        let validated = try RuleOrigin(baseURL)
        let port = URLComponents(string: baseURL)?.port ?? 443
        return "https://" + validated.host + (port == 443 ? "" : ":\(port)")
    }
}

/// Use this provider (not a bare broker) for unattended requests. Keeping a password
/// in Keychain is NOT permission to use it when a cookie expires.
@MainActor
final class AccountSessions: SessionProviding {
    @MainActor
    final class Context {
        let broker: SessionBroker
        let challenges: ChallengeCoordinator
        var manualRequest: Task<Void, Never>?
        var needsVerification = false
        var failure: SessionStatus?

        init(broker: SessionBroker, challenges: ChallengeCoordinator) {
            self.broker = broker
            self.challenges = challenges
        }
    }

    let catalog: any SettingsRuleCatalog
    let store: SiteAccountStore
    let vault: any SessionVault
    let bridge: CookieBridge
    let updateNative: @MainActor (SessionScope, [StoredCookieDTO]) async throws -> Void
    private let profiles: [String: any AuthProfileProtocol]
    private var contexts: [SessionScope: Context] = [:]
    private var blocked: Set<SessionScope> = []
    // Shared by all windows; a domain reset must not interleave with an editor commit.
    private var editing = false

    func beginEditing() throws {
        guard !editing else { throw AppError.cancelled }
        editing = true
    }

    func endEditing() { editing = false }

    init(catalog: any SettingsRuleCatalog, store: SiteAccountStore, profiles: [any AuthProfileProtocol],
         vault: any SessionVault = KeychainCredentialVault(), bridge: CookieBridge = CookieBridge(),
         updateNative: @escaping @MainActor (SessionScope, [StoredCookieDTO]) async throws -> Void) {
        self.updateNative = updateNative
        self.catalog = catalog
        self.store = store
        self.profiles = Dictionary(profiles.map { ($0.sourceID, $0) }, uniquingKeysWith: { _, last in last })
        self.vault = vault
        self.bridge = bridge
    }

    func profile(for sourceID: String) -> (any AuthProfileProtocol)? { profiles[sourceID] }

    // ChallengeRequest doesn't carry an account ID. Never multiplex different accounts
    // on one stream and guess which cookie jar should receive a challenge.
    func context(for scope: SessionScope) -> Context {
        if let current = contexts[scope] { return current }
        let challenges = ChallengeCoordinator()
        let broker = SessionBroker(profiles: Array(profiles.values), vault: vault,
                                   cookieBridge: bridge, challengeCoordinator: challenges)
        let current = Context(broker: broker, challenges: challenges)
        contexts[scope] = current
        return current
    }

    func checkOrigin(_ scope: SessionScope) async throws {
        guard let rule = try await catalog.rules().first(where: { $0.id == scope.sourceID }),
              try rule.accountOrigin() == scope.origin,
              try await catalog.requiresCredentialReset(sourceID: scope.sourceID) == false else {
            throw AppError.permissionDenied(sourceID: scope.sourceID)
        }
    }

    private func policy(for scope: SessionScope) async throws -> SiteAccountDTO {
        try await checkOrigin(scope)
        guard let id = UUID(uuidString: scope.accountID), let account = try await store.account(id: id),
              account.credentialScope == scope, !blocked.contains(scope) else {
            throw AppError.loginRequired(sourceID: scope.sourceID)
        }
        return account
    }

    func session(for scope: SessionScope) async throws -> SessionSnapshot {
        let account = try await policy(for: scope)
        if account.autoReloginEnabled && account.savePasswordEnabled {
            return try await automaticSession(for: account, failedGeneration: nil)
        }
        guard let saved = try await vault.loadSession(for: scope)?.snapshot,
              saved.scope == scope, (saved.expiresAt ?? .distantFuture) > Date(), !blocked.contains(scope) else {
            throw AppError.loginRequired(sourceID: scope.sourceID)
        }
        return saved
    }

    func refresh(for scope: SessionScope, failedGeneration: Int) async throws -> SessionSnapshot {
        let account = try await policy(for: scope)
        guard account.autoReloginEnabled && account.savePasswordEnabled else {
            throw AppError.sessionExpired(sourceID: scope.sourceID)
        }
        return try await automaticSession(for: account, failedGeneration: failedGeneration)
    }

    private func automaticSession(for account: SiteAccountDTO, failedGeneration: Int?) async throws -> SessionSnapshot {
        let scope = account.credentialScope
        let current = context(for: scope)
        if account.sessionStatus == .invalidCredentials { throw AppError.invalidCredentials(sourceID: scope.sourceID) }
        if account.sessionStatus == .verificationRequired {
            throw AppError.verificationRequired(sourceID: scope.sourceID, url: nil)
        }
        do {
            let snapshot: SessionSnapshot
            if let failedGeneration {
                snapshot = try await current.broker.refresh(for: scope, failedGeneration: failedGeneration)
            } else {
                snapshot = try await current.broker.session(for: scope)
            }
            current.failure = nil
            return snapshot
        } catch let error as AppError {
            switch error {
            case .verificationRequired:
                current.needsVerification = true
                current.failure = .verificationRequired
            case .invalidCredentials: current.failure = .invalidCredentials
            case .circuitBreakerOpen: current.failure = .circuitBreakerOpen
            case .sessionExpired: current.failure = .expiredWillAutoRelogin
            default: break
            }
            throw error
        }
    }

    func replace(_ payload: CredentialPayload, account: SiteAccountDTO) async throws {
        let scope = account.credentialScope
        blocked.insert(scope)
        // Persist the lookup key before creating a Keychain entry. On failure, leave
        // automatic access disabled and the scope discoverable for cleanup.
        var pending = account
        pending.autoReloginEnabled = false
        pending.allowLockedBackgroundRelogin = false
        try await store.save(pending)
        let current = context(for: scope)
        current.manualRequest?.cancel()
        current.needsVerification = false
        current.failure = nil
        try await current.broker.updateCredentials(payload, for: scope,
            allowLockedBackgroundRelogin: account.allowLockedBackgroundRelogin)
        try await store.save(account)
        blocked.remove(scope)
    }

    func logout(scope: SessionScope) async throws {
        blocked.insert(scope)
        // Broker drains in-flight writes, deletes the vault entry and clears WebKit.
        let current = context(for: scope)
        current.manualRequest?.cancel()
        try await current.broker.logout(scope: scope)
        if let id = UUID(uuidString: scope.accountID),
           try await store.credentialScope(id: id) == scope { try await store.remove(id: id) }
        contexts[scope] = nil
        blocked.remove(scope)
    }
}
