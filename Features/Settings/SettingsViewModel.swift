import Foundation
import Observation

/// The base contract does not expose the catalog's edit and reset gates.
protocol SettingsRuleCatalog: RuleCatalogProtocol {
    func setPriority(_ priority: Int, sourceID: String) async throws
    func setBaseURL(_ baseURL: String, sourceID: String) async throws -> RuleValidationResult
    func restoreBuiltIns() async throws -> Set<String>
    func requiresCredentialReset(sourceID: String) async throws -> Bool
    func confirmCredentialReset(sourceID: String, baseURL: String) async throws
}

extension RuleCatalog: SettingsRuleCatalog {}

enum SettingsCategory: String, CaseIterable {
    case accounts = "网站账户与自动登录"
    case playback = "播放设置"
    case sources = "源站与规则管理"
    case downloads = "下载与存储设置"
    case about = "关于与诊断"

    var symbol: String {
        switch self {
        case .accounts: "person.badge.key"
        case .playback: "play.rectangle.on.rectangle"
        case .sources: "globe"
        case .downloads: "internaldrive"
        case .about: "info.circle"
        }
    }
}

@MainActor @Observable
final class SettingsViewModel {
    let accounts: AccountsViewModel
    let playbackPreferences: PlaybackPreferencesStore
    let history: LocalHistory
    private let catalog: any SettingsRuleCatalog
    private let library: any LibraryServicing
    private let saveDownloads: @MainActor (DownloadConfiguration) -> Void
    var category = SettingsCategory.accounts
    private(set) var rules: [DeclarativeRule] = []
    private(set) var pendingResets: Set<String> = []
    private(set) var editing = false
    private(set) var storage: StorageSummaryDTO?
    private(set) var storageBusy = false
    private(set) var storageError: String?
    var notice: String?
    var downloads: DownloadConfiguration {
        didSet { saveDownloads(downloads) }
    }
    private var revision = 0

    init(
        sessions: AccountSessions,
        library: any LibraryServicing,
        downloads: DownloadConfiguration,
        playbackPreferences: PlaybackPreferencesStore? = nil,
        history: LocalHistory? = nil,
        saveDownloads: @escaping @MainActor (DownloadConfiguration) -> Void
    ) {
        self.accounts = AccountsViewModel(sessions: sessions)
        self.catalog = sessions.catalog
        self.library = library
        self.playbackPreferences = playbackPreferences ?? PlaybackPreferencesStore()
        self.history = history ?? LocalHistory()
        self.saveDownloads = saveDownloads
        self.downloads = downloads
    }

    private func readRules() async throws {
        revision += 1
        let ticket = revision
        let rows = try await catalog.rules()
        var pending: Set<String> = []
        for rule in rows {
            if try await catalog.requiresCredentialReset(sourceID: rule.id) { pending.insert(rule.id) }
        }
        guard ticket == revision else { return }
        notice = nil
        rules = rows
        pendingResets = pending
    }

    func load() async {
        guard !editing else { return }
        do { try await readRules() }
        catch { notice = "无法加载源站，请稍后重试。" }
        await accounts.load()
    }

    @discardableResult
    private func edit(_ change: () async throws -> Void) async -> Bool {
        guard !editing else { return false }
        editing = true
        revision += 1
        defer { editing = false }
        do {
            try accounts.sessions.beginEditing()
            defer { accounts.sessions.endEditing() }
            try await change()
            try await readRules()
            await accounts.load()
            return true
        } catch {
            try? await readRules()
            await accounts.load()
            if !pendingResets.isEmpty {
                notice = "清理尚未完成，相关源站已停用。请解锁设备并重试清理。"
            } else if case AppError.ruleRejected(let reason) = error {
                notice = reason
            } else {
                notice = "操作未完成，请刷新并重试。"
            }
            return false
        }
    }

    func setEnabled(_ enabled: Bool, rule: DeclarativeRule) async {
        await edit {
            try await requireCurrent(rule)
            try await catalog.setEnabled(enabled, sourceID: rule.id)
        }
    }

    func move(_ rule: DeclarativeRule, by offset: Int) async {
        guard let index = rules.firstIndex(of: rule), offset == 1 || offset == -1,
              rules.indices.contains(index + offset) else { return }
        var ordered = rules
        ordered.swapAt(index, index + offset)
        await edit {
            guard try await catalog.rules() == rules else { throw AppError.cancelled }
            // Multiple imports start at priority 100. Swapping their numbers alone has no effect.
            for (position, item) in ordered.enumerated() where item.priority != (position + 1) * 10 {
                try await catalog.setPriority((position + 1) * 10, sourceID: item.id)
            }
        }
    }

    private func requireCurrent(_ rule: DeclarativeRule) async throws {
        guard try await catalog.rules().contains(rule) else { throw AppError.cancelled }
    }

    func changeDomain(_ rule: DeclarativeRule, to baseURL: String) async {
        await edit {
            try await requireCurrent(rule)
            _ = try RuleOrigin(baseURL)
            let result = try await catalog.setBaseURL(baseURL, sourceID: rule.id)
            if result.requiresCredentialReset { try await clean(rule.id, expectedURL: baseURL) }
        }
    }

    func restoreBuiltIns() async {
        await edit {
            let affected = try await catalog.restoreBuiltIns()
            let updated = try await catalog.rules()
            for item in updated where affected.contains(item.id) {
                try await clean(item.id, expectedURL: item.baseURL)
            }
        }
    }

    func retryCleanup(_ rule: DeclarativeRule) async {
        await edit {
            try await requireCurrent(rule)
            try await clean(rule.id, expectedURL: rule.baseURL)
        }
    }

    // The catalog first persists a disabled, pending rule. Use the original persisted
    // account scopes, not the new URL, even when resuming after a crash or locked device.
    private func clean(_ sourceID: String, expectedURL: String) async throws {
        guard try await catalog.requiresCredentialReset(sourceID: sourceID) else { throw AppError.cancelled }
        let provider: any SessionProviding = accounts.sessions
        let rows = try await accounts.sessions.store.accounts()
        for account in rows where account.sourceID == sourceID {
            try await provider.logout(scope: account.credentialScope)
        }
        try await catalog.confirmCredentialReset(sourceID: sourceID, baseURL: expectedURL)
    }

    func preview(_ data: Data) async throws -> RuleImportPreview {
        try await catalog.preview(data: data)
    }

    func confirmImport(_ preview: RuleImportPreview, data: Data) async -> Bool {
        guard preview.isSafe, preview.rejectionReason == nil else { return false }
        return await edit {
            let checked = try await catalog.preview(data: data)
            guard checked == preview, checked.isSafe else {
                throw AppError.ruleRejected(reason: checked.rejectionReason ?? "规则已变化，请重新预览。")
            }
            try await catalog.importRule(checked.rule)
        }
    }

    func refreshStorage(reconcile: Bool = false) async {
        guard !storageBusy else { return }
        storageBusy = true
        storageError = nil
        defer { storageBusy = false }
        do {
            if reconcile { try await library.reconcileAssets() }
            storage = try await library.storageSummary()
        } catch { storageError = "无法完成存储检查，请稍后重试。" }
    }
}
