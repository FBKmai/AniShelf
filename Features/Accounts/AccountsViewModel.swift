import Foundation
import Observation

struct AccountDraft {
    var username = ""
    var password = ""
    var savePassword = false
    var autoRelogin = false
    var allowLocked = false
}

extension SessionStatus {
    var accountTitle: String {
        switch self {
        case .guest: "游客"
        case .authenticated: "已登录"
        case .expiredWillAutoRelogin: "已过期，将自动续登"
        case .invalidCredentials: "密码错误，已熔断"
        case .verificationRequired: "需人工验证"
        case .circuitBreakerOpen: "登录暂时熔断"
        case .loggedOut: "已注销"
        }
    }
}

@MainActor @Observable
final class AccountsViewModel {
    enum Action { case save, test, refresh, clear, logout }
    let sessions: AccountSessions
    private(set) var accounts: [SiteAccountDTO] = []
    private(set) var busyID: UUID?
    private(set) var loadError: String?
    private(set) var feedback: [UUID: String] = [:]
    var selectedID: UUID?
    private var revision = 0

    init(sessions: AccountSessions) { self.sessions = sessions }

    func load() async {
        guard busyID == nil else { return }
        revision += 1
        let ticket = revision
        do {
            let rules = try await sessions.catalog.rules()
            let saved = try await sessions.store.accounts()
            var rows: [SiteAccountDTO] = []
            for rule in rules {
                guard try await sessions.catalog.requiresCredentialReset(sourceID: rule.id) == false else { continue }
                let origin = try rule.accountOrigin()
                let old = saved.first { $0.sourceID == rule.id && $0.origin == origin }
                // Only expose legacy Lzi rows for clearing old WebKit data.
                if rule.id == LziSource.defaultDescriptor.id, old == nil { continue }
                let placeholder = accounts.first { $0.sourceID == rule.id && $0.origin == origin && !$0.savePasswordEnabled }
                var row = SiteAccountDTO(id: old?.id ?? placeholder?.id ?? UUID(), sourceID: rule.id,
                    displayName: rule.displayName, origin: origin, username: old?.username ?? "",
                    authMethod: sessions.profile(for: rule.id)?.method ?? .webView,
                    savePasswordEnabled: old?.savePasswordEnabled ?? false,
                    autoReloginEnabled: old?.autoReloginEnabled ?? false,
                    allowLockedBackgroundRelogin: old?.allowLockedBackgroundRelogin ?? false,
                    sessionStatus: old?.sessionStatus ?? .guest, lastVerifiedAt: old?.lastVerifiedAt)
                if let snapshot = try await sessions.vault.loadSession(for: row.credentialScope)?.snapshot {
                    row.lastVerifiedAt = snapshot.validatedAt
                    if row.sessionStatus != .invalidCredentials && row.sessionStatus != .verificationRequired {
                        row.sessionStatus = (snapshot.expiresAt ?? .distantFuture) > Date() ? .authenticated : expired(row)
                    }
                } else if row.sessionStatus == .authenticated { row.sessionStatus = .guest }
                if old != nil, let failure = sessions.context(for: row.credentialScope).failure {
                    row.sessionStatus = failure
                }
                rows.append(row)
            }
            guard revision == ticket else { return }
            accounts = rows
            loadError = nil
            if !rows.contains(where: { $0.id == selectedID }) { selectedID = rows.first?.id }
        } catch {
            guard revision == ticket else { return }
            loadError = "无法读取账户，请解锁设备后重试。"
        }
    }

    private func expired(_ row: SiteAccountDTO) -> SessionStatus {
        row.autoReloginEnabled && row.savePasswordEnabled ? .expiredWillAutoRelogin : .guest
    }

    func draft(for row: SiteAccountDTO) async throws -> AccountDraft {
        let username = try await sessions.vault.load(for: row.credentialScope)?.username ?? ""
        return AccountDraft(username: username, savePassword: row.savePasswordEnabled,
                            autoRelogin: row.autoReloginEnabled, allowLocked: row.allowLockedBackgroundRelogin)
    }

    private func credentials(_ draft: AccountDraft, for row: SiteAccountDTO) async throws -> CredentialPayload {
        let username = draft.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !username.isEmpty && !draft.password.isEmpty {
            return CredentialPayload(username: username, password: draft.password)
        }
        if row.savePasswordEnabled, let saved = try await sessions.vault.load(for: row.credentialScope),
           saved.username == username { return saved }
        throw AppError.loginRequired(sourceID: row.sourceID)
    }

    /// Reject stale editors, including ones still open in a second scene after a domain change.
    private func validate(_ row: SiteAccountDTO) async throws {
        try await sessions.checkOrigin(row.credentialScope)
        let current = try await sessions.store.accounts().first { $0.sourceID == row.sourceID && $0.origin == row.origin }
        if let current {
            guard current.id == row.id, current.savePasswordEnabled == row.savePasswordEnabled,
                  current.autoReloginEnabled == row.autoReloginEnabled,
                  current.allowLockedBackgroundRelogin == row.allowLockedBackgroundRelogin else { throw AppError.cancelled }
        } else if row.savePasswordEnabled { throw AppError.cancelled }
    }

    @discardableResult
    func perform(_ action: Action, for account: SiteAccountDTO, draft: AccountDraft = .init()) async -> Bool {
        guard busyID == nil, let index = accounts.firstIndex(where: { $0.id == account.id }) else { return false }
        var row = accounts[index]
        let scope = row.credentialScope
        busyID = row.id
        revision += 1
        feedback[row.id] = nil
        defer { busyID = nil }
        do { try sessions.beginEditing() }
        catch {
            feedback[row.id] = "其他窗口正在更新账户或源站，请稍后重试。"
            return false
        }
        defer { sessions.endEditing() }
        let context = sessions.context(for: scope)
        var probing = false
        do {
            try await validate(row)
            let provider: any SessionProviding = context.broker
            switch action {
            case .logout, .clear:
                if action == .clear, let saved = try await sessions.vault.load(for: scope) {
                    row.sessionStatus = .guest
                    row.lastVerifiedAt = nil
                    try await sessions.replace(saved, account: row)
                    feedback[row.id] = "会话已清除，保留已保存的密码。"
                } else {
                    try await sessions.logout(scope: scope)
                    row = SiteAccountDTO(id: UUID(), sourceID: row.sourceID, displayName: row.displayName,
                        origin: row.origin, username: "", authMethod: row.authMethod, savePasswordEnabled: false,
                        autoReloginEnabled: false, allowLockedBackgroundRelogin: false,
                        sessionStatus: action == .logout ? .loggedOut : .guest)
                    if selectedID == account.id { selectedID = row.id }
                    feedback[row.id] = action == .logout ? "已注销，会话与凭据已清除。" : "已清除网页会话。"
                }
            case .save:
                guard draft.savePassword else { throw AppError.cancelled }
                let payload = try await credentials(draft, for: row)
                row.savePasswordEnabled = true
                row.autoReloginEnabled = draft.autoRelogin
                row.allowLockedBackgroundRelogin = draft.autoRelogin && draft.allowLocked
                row.sessionStatus = .guest
                row.lastVerifiedAt = nil
                try await sessions.replace(payload, account: row)
                feedback[row.id] = "已保存到 Keychain，旧会话已清除。"
            case .test, .refresh:
                let snapshot: SessionSnapshot
                if action == .test {
                    let input = try await credentials(draft, for: row)
                    if !draft.password.isEmpty || !row.savePasswordEnabled {
                        guard let profile = sessions.profile(for: row.sourceID) else {
                            throw AppError.sourceUnavailable(sourceID: row.sourceID, reason: "")
                        }
                        // No user authorization to publish the draft as a live credential.
                        probing = true
                        let probe = try await profile.testLogin(scope: scope, credentials: input)
                        guard probe.scope == scope else { throw AppError.permissionDenied(sourceID: row.sourceID) }
                        feedback[row.id] = "测试登录成功。未保存输入或替换当前会话。"
                        return true
                    }
                    // Test the saved password, not a cached session or rotating token.
                    // Respect a broker lockout until the user explicitly updates credentials.
                    guard row.sessionStatus != .invalidCredentials && row.sessionStatus != .circuitBreakerOpen &&
                            row.sessionStatus != .verificationRequired else {
                        feedback[row.id] = "请先更新密码、完成人工验证，或等待冷却后刷新会话。"
                        return false
                    }
                    row.sessionStatus = .guest
                    row.lastVerifiedAt = nil
                    try await sessions.replace(input, account: row)
                    snapshot = try await provider.session(for: scope)
                } else if let previous = try await sessions.vault.loadSession(for: scope) {
                    snapshot = try await provider.refresh(for: scope, failedGeneration: previous.snapshot.generation)
                } else {
                    snapshot = try await provider.session(for: scope)
                }
                guard snapshot.scope == scope else { throw AppError.permissionDenied(sourceID: row.sourceID) }
                context.failure = nil
                row.sessionStatus = .authenticated
                row.lastVerifiedAt = snapshot.validatedAt
                try await sessions.store.save(row)
                feedback[row.id] = action == .test ? "测试登录成功。" : "会话已刷新。"
            }
            accounts[index] = row
            return true
        } catch {
            let failure = (error as? AppError) ?? .networkUnavailable
            feedback[row.id] = failure.errorDescription
            switch failure {
            case .verificationRequired(_, let url):
                row.sessionStatus = .verificationRequired
                if probing {
                    // The interactive probe does not itself enqueue a broker challenge.
                    await enqueueWeb(row, target: url)
                } else {
                    context.needsVerification = true
                    resumeVerification(context, scope: scope)
                }
            case .invalidCredentials:
                if probing {
                    feedback[row.id] = "测试失败：用户名或密码错误，未更改已保存账户。"
                    return false
                }
                row.sessionStatus = .invalidCredentials
            case .circuitBreakerOpen: row.sessionStatus = .circuitBreakerOpen
            case .sessionExpired: row.sessionStatus = expired(row)
            case .loginRequired: feedback[row.id] = "请填写用户名和密码；更换用户名时需重新输入密码。"
            case .cancelled: feedback[row.id] = "账户或源站正在变更，请刷新后重试。"
            default: break
            }
            if accounts[index].sessionStatus != row.sessionStatus {
                accounts[index].sessionStatus = row.sessionStatus
                if row.savePasswordEnabled && (action == .test || action == .refresh) {
                    try? await sessions.store.save(row)
                }
            }
            return false
        }
    }

    func openWeb(_ row: SiteAccountDTO) async {
        guard row.sourceID != LziSource.defaultDescriptor.id, busyID == nil else { return }
        do {
            try sessions.beginEditing()
            defer { sessions.endEditing() }
            try await validate(row)
            let context = sessions.context(for: row.credentialScope)
            if context.needsVerification {
                resumeVerification(context, scope: row.credentialScope)
            } else {
                await enqueueWeb(row, target: nil)
            }
        } catch { feedback[row.id] = "无法打开此站点，请刷新后重试。" }
    }

    private func resumeVerification(_ context: AccountSessions.Context, scope: SessionScope) {
        Task {
            do {
                try await context.broker.verifyManually(for: scope)
                context.needsVerification = false
            } catch { /* Cancellation keeps the broker blocked until the next explicit tap. */ }
        }
    }

    private func enqueueWeb(_ row: SiteAccountDTO, target: URL?) async {
        let scope = row.credentialScope
        guard let origin = URL(string: scope.origin) else { return }
        let url = target.flatMap { WebOrigin.permits($0, for: scope) ? $0 : nil } ?? origin
        // Even a guest web session needs a durable scope for logout after relaunch.
        do { try await sessions.store.save(row) }
        catch { feedback[row.id] = "无法登记网页会话。"; return }
        let context = sessions.context(for: scope)
        let coordinator = context.challenges
        let request = ChallengeRequest(id: UUID(), sourceID: row.sourceID, sourceName: row.displayName,
            challengeURL: url, reason: "请核对域名后完成网页登录或验证。")
        context.manualRequest?.cancel()
        context.manualRequest = Task { try? await coordinator.requestVerification(request) }
    }

    func acceptWeb(_ scope: SessionScope, cookies: [StoredCookieDTO]) async throws {
        try sessions.beginEditing()
        defer { sessions.endEditing() }
        guard let row = accounts.first(where: { $0.credentialScope == scope }) else { throw AppError.cancelled }
        try await validate(row)
        try await sessions.updateNative(scope, cookies)
        let context = sessions.context(for: scope)
        context.needsVerification = false
        if context.failure == .verificationRequired { context.failure = nil }
        if row.sessionStatus == .verificationRequired {
            var verified = row
            verified.sessionStatus = .guest // Completing a CAPTCHA alone is not proof of login.
            try await sessions.store.save(verified)
            if let index = accounts.firstIndex(where: { $0.id == row.id }) { accounts[index] = verified }
        }
        feedback[row.id] = "网页会话已同步。请重试原操作以确认登录状态。"
    }
}
