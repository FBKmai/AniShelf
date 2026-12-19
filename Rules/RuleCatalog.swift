import Foundation

actor RuleCatalog: RuleCatalogProtocol {
    private struct Override: Codable, Sendable {
        var enabled: Bool?
        var priority: Int?
        var baseURL: String?
    }

    private struct State: Codable, Sendable {
        var overrides: [String: Override] = [:]
        var imports: [String: DeclarativeRule] = [:]
        var pendingResets: Set<String> = []
    }

    private let bundle: Bundle
    private let fileURL: URL
    private var baseline: [String: DeclarativeRule] = [:]
    private var cached: State?

    init(bundle: Bundle = .main, directory: URL = URL.applicationSupportDirectory.appending(path: "Rules")) {
        self.bundle = bundle
        fileURL = directory.appending(path: "user_overrides.json")
    }

    func rules() async throws -> [DeclarativeRule] {
        try merged(load()).values.sorted { ($0.priority, $0.sourceID) < ($1.priority, $1.sourceID) }
    }

    func preview(data: Data) async throws -> RuleImportPreview {
        let preview = KazumiAPIRuleImporter().preview(data: data)
        guard preview.isSafe else { return preview }
        let state = try load()
        if contains(preview.rule.sourceID, in: state) {
            return KazumiAPIRuleImporter.rejected("来源标识已存在，不能覆盖现有规则。")
        }
        return preview
    }

    func importRule(_ rule: DeclarativeRule) async throws {
        try RuleValidator.validate(rule)
        var state = try load()
        guard !contains(rule.sourceID, in: state) else {
            throw AppError.ruleRejected(reason: "来源标识已存在，不能覆盖现有规则。")
        }
        if let removed = state.pendingResets.first(where: { $0.lowercased() == rule.sourceID.lowercased() }) {
            state.pendingResets.remove(removed)
            state.pendingResets.insert(rule.sourceID)
        }
        var imported = rule
        imported.enabled = false
        state.imports[rule.sourceID] = imported
        try save(state)
    }

    func setEnabled(_ enabled: Bool, sourceID: String) async throws {
        var state = try load()
        _ = try current(sourceID, in: state)
        if enabled && state.pendingResets.contains(sourceID) {
            throw AppError.ruleRejected(reason: "域名已更改，请先清除原站凭据和 Cookie。")
        }
        state.overrides[sourceID, default: Override()].enabled = enabled
        try save(state)
    }

    func setPriority(_ priority: Int, sourceID: String) throws {
        var state = try load()
        _ = try current(sourceID, in: state)
        state.overrides[sourceID, default: Override()].priority = priority
        try save(state)
    }

    func setBaseURL(_ baseURL: String, sourceID: String) throws -> RuleValidationResult {
        var state = try load()
        let previous = try current(sourceID, in: state)
        state.overrides[sourceID, default: Override()].baseURL = baseURL
        return try saveChange(state, previous: previous)
    }

    func restoreBuiltIn(sourceID: String) throws -> RuleValidationResult {
        var state = try load()
        guard baseline[sourceID] != nil else { throw AppError.ruleRejected(reason: "不是内置来源。") }
        let previous = try current(sourceID, in: state)
        state.overrides.removeValue(forKey: sourceID)
        return try saveChange(state, previous: previous)
    }

    /// Restore all shipped defaults in one write without deleting user imports.
    @discardableResult
    func restoreBuiltIns() throws -> Set<String> {
        var state = try load()
        let before = try merged(state)
        for (id, rule) in baseline {
            state.overrides.removeValue(forKey: id)
            if try RuleValidator.validate(rule, previous: before[id], builtIn: rule).requiresCredentialReset {
                state.pendingResets.insert(id)
            }
        }
        try save(state)
        return state.pendingResets.intersection(baseline.keys)
    }

    func remove(sourceID: String) async throws {
        var state = try load()
        guard state.imports.removeValue(forKey: sourceID) != nil else {
            throw AppError.ruleRejected(reason: "仅允许删除已导入的来源。")
        }
        state.overrides.removeValue(forKey: sourceID)
        // Reusing an ID after deletion must not bypass the change-of-origin gate.
        state.pendingResets.insert(sourceID)
        try save(state)
    }

    func requiresCredentialReset(sourceID: String) throws -> Bool {
        try load().pendingResets.contains(sourceID)
    }

    /// Call only after clearing this source's credentials and cookies. Reject stale acknowledgements.
    func confirmCredentialReset(sourceID: String, baseURL: String) throws {
        var state = try load()
        guard state.pendingResets.contains(sourceID), try current(sourceID, in: state).baseURL == baseURL else {
            throw AppError.ruleRejected(reason: "来源地址已变更。")
        }
        state.pendingResets.remove(sourceID)
        try save(state)
    }

    private func saveChange(_ proposed: State, previous: DeclarativeRule) throws -> RuleValidationResult {
        var state = proposed
        let id = previous.sourceID
        let next = try current(id, in: state)
        if try RuleValidator.validate(next, previous: previous, builtIn: baseline[id]).requiresCredentialReset {
            state.pendingResets.insert(id)
            state.overrides[id]?.enabled = false
        }
        try save(state)
        return RuleValidationResult(requiresCredentialReset: state.pendingResets.contains(id))
    }

    private func contains(_ id: String, in state: State) -> Bool {
        let key = id.lowercased()
        return baseline.keys.contains { $0.lowercased() == key } || state.imports.keys.contains { $0.lowercased() == key }
    }

    private func current(_ id: String, in state: State) throws -> DeclarativeRule {
        guard let rule = try merged(state)[id] else { throw AppError.ruleRejected(reason: "未知来源。") }
        return rule
    }

    private func merged(_ state: State) throws -> [String: DeclarativeRule] {
        var result = baseline
        var identifiers = Set(baseline.keys.map { $0.lowercased() })
        for (id, rule) in state.imports {
            guard rule.sourceID == id, identifiers.insert(id.lowercased()).inserted else {
                throw AppError.ruleRejected(reason: "导入来源标识冲突。")
            }
            try RuleValidator.validate(rule)
            result[id] = rule
        }
        for (id, change) in state.overrides {
            guard var rule = result[id] else { throw AppError.ruleRejected(reason: "未知来源覆盖。") }
            if let baseURL = change.baseURL {
                let oldOrigin = try RuleOrigin(rule.baseURL)
                if let api = rule.apiBaseURL, try RuleOrigin(api) == oldOrigin { rule.apiBaseURL = baseURL }
                if let image = rule.imageBaseURL, try RuleOrigin(image) == oldOrigin { rule.imageBaseURL = baseURL }
                rule.baseURL = baseURL
                let urls = [rule.baseURL, rule.apiBaseURL, rule.imageBaseURL].compactMap { $0 }
                rule.allowedHosts = try Set(urls.map { try RuleOrigin($0).host }).sorted()
            }
            rule.enabled = change.enabled ?? rule.enabled
            rule.priority = change.priority ?? rule.priority
            try RuleValidator.validate(rule, builtIn: baseline[id])
            result[id] = rule
        }
        for id in state.pendingResets { result[id]?.enabled = false }
        return result
    }

    private func load() throws -> State {
        if let cached { return cached }
        // XcodeGen copies individual JSON files into the flat app bundle.
        let names = ["girigirilove", "lzizy", "cyfz", "age", "yinghua_template"]
        let decoder = JSONDecoder()
        for name in names {
            guard let url = bundle.url(forResource: name, withExtension: "json")
                    ?? bundle.url(forResource: name, withExtension: "json", subdirectory: "BuiltInRules") else {
                throw AppError.persistenceFailed(reason: "缺少内置规则。")
            }
            let rule = try decoder.decode(DeclarativeRule.self, from: Data(contentsOf: url))
            guard rule.sourceID == name else { throw AppError.ruleRejected(reason: "内置规则标识不匹配。") }
            try RuleValidator.validate(rule, builtIn: rule)
            baseline[name] = rule
        }
        var state = State()
        if FileManager.default.fileExists(atPath: fileURL.path) {
            state = try decoder.decode(State.self, from: Data(contentsOf: fileURL))
        }
        _ = try merged(state)
        cached = state
        return state
    }

    private func save(_ state: State) throws {
        _ = try merged(state)
        do {
            let data = try JSONEncoder().encode(state)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            cached = state
        } catch {
            throw AppError.persistenceFailed(reason: "无法保存用户规则。")
        }
    }
}
