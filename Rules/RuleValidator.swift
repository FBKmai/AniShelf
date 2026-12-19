import Foundation

struct RuleValidationResult: Sendable, Equatable {
    let requiresCredentialReset: Bool
}

enum RuleValidator {
    /// A separate origin is a privilege of the packaged rule, never of an imported allowlist.
    @discardableResult
    static func validate(_ rule: DeclarativeRule, previous: DeclarativeRule? = nil,
                         builtIn: DeclarativeRule? = nil) throws -> RuleValidationResult {
        guard rule.schemaVersion == 1, rule.revision >= 0, isIdentifier(rule.sourceID),
              !rule.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              rule.displayName.utf8.count <= 256, previous == nil || previous?.sourceID == rule.sourceID,
              builtIn == nil || builtIn?.sourceID == rule.sourceID else {
            throw AppError.ruleRejected(reason: "无效的版本、来源标识或名称。")
        }
        try checkText(rule.displayName)
        try checkText(rule.sourceID)
        let base = try RuleOrigin(rule.baseURL)
        let api = try RuleOrigin(rule.apiBaseURL ?? rule.baseURL)
        let image = try RuleOrigin(rule.imageBaseURL ?? rule.baseURL)
        let hosts = Set([base.host, api.host, image.host])
        guard (api == base || (builtIn != nil && builtIn?.apiBaseURL == rule.apiBaseURL)),
              (image == base || (builtIn != nil && builtIn?.imageBaseURL == rule.imageBaseURL)),
              rule.allowedHosts.count == hosts.count, Set(rule.allowedHosts.map { $0.lowercased() }) == hosts else {
            throw AppError.ruleRejected(reason: "禁止跨源基址或扩展域名白名单。")
        }
        let expected = (rule.searchEndpoint == nil ? [] : ["search"]) + (rule.detailEndpoint == nil ? [] : ["detail"])
        guard rule.capabilities.count == expected.count, rule.capabilities.sorted() == expected.sorted(),
              rule.searchEndpoint != nil || (rule.adapterType == .customTemplate && !rule.enabled && expected.isEmpty),
              rule.adapterType != .kazumiAPISubset || rule.detailEndpoint == nil else {
            throw AppError.ruleRejected(reason: "能力声明与支持的端点不匹配。")
        }
        if let search = rule.searchEndpoint {
            try validate(search, adapter: rule.adapterType, api: api, base: base, isSearch: true)
        }
        if let detail = rule.detailEndpoint {
            try validate(detail, adapter: rule.adapterType, api: api, base: base, isSearch: false)
        }
        guard let previous else { return RuleValidationResult(requiresCredentialReset: false) }
        let old = try [previous.baseURL, previous.apiBaseURL ?? previous.baseURL,
                       previous.imageBaseURL ?? previous.baseURL].map { try RuleOrigin($0) }
        return RuleValidationResult(requiresCredentialReset: old != [base, api, image])
    }

    private static func validate(_ endpoint: RuleEndpointConfig, adapter: RuleAdapterType,
                                 api: RuleOrigin, base: RuleOrigin, isSearch: Bool) throws {
        guard endpoint.method.uppercased() == "GET", endpoint.queryTemplate.count <= 32,
              let list = endpoint.listPath, let name = endpoint.namePath, let source = endpoint.sourcePath else {
            throw AppError.ruleRejected(reason: "仅支持 GET，且必须配置列表、标题和来源字段。")
        }
        // Keep substitutions out of the authority. The request layer encodes query values as URLQueryItems.
        let target = try api.resolve(endpoint.pathOrURL)
        guard target.query == nil else {
            throw AppError.ruleRejected(reason: "请将查询参数放入 queryTemplate。")
        }
        let variables = isSearch ? ["{query}", "{page}"] : ["{id}"]
        for (key, value) in endpoint.queryTemplate {
            try checkText(key)
            try checkText(value)
            guard isIdentifier(key), value.utf8.count <= 512,
                  variables.contains(value) || value.utf8.allSatisfy(isLiteralByte) else {
                throw AppError.ruleRejected(reason: "查询参数仅支持简单常量或指定占位符。")
            }
        }
        if adapter == .kazumiAPISubset, !endpoint.queryTemplate.values.contains("{query}") {
            throw AppError.ruleRejected(reason: "搜索参数缺少 @keyword。")
        }
        if let template = endpoint.sourceTemplate {
            try validateSourceTemplate(template, origin: base)
        }
        for field in [list, name, source, endpoint.coverPath].compactMap({ $0 }) { try checkText(field) }
        switch adapter {
        case .staticHTML, .customTemplate:
            try HTMLSelectorEvaluator.validate(endpoint)
        case .ajaxSuggest, .macCMSJSON, .kazumiAPISubset:
            for path in [list, name, source, endpoint.coverPath].compactMap({ $0 }) {
                try SafeJSONPathEvaluator.validate(path)
            }
        }
    }

    static func validateSourceTemplate(_ template: String, origin: RuleOrigin) throws {
        guard template.utf8.count <= 4096 else { throw AppError.ruleRejected(reason: "来源模板过长。") }
        let parts = template.components(separatedBy: "{id}")
        guard parts.count == 2, !template.contains("@"),
              parts[0].hasPrefix("/") || parts[0].dropFirst(8).contains("/") || parts[0].contains("?") else {
            throw AppError.ruleRejected(reason: "来源模板仅允许路径或查询值中的一个标识符。")
        }
        if let mark = parts[0].firstIndex(of: "?"),
           parts[0][mark...].split(separator: "&", omittingEmptySubsequences: false).last?.contains("=") != true {
            throw AppError.ruleRejected(reason: "不允许替换查询参数名。")
        }
        _ = try origin.resolve(parts.joined(separator: "1"))
    }

    /// Never interpolate an untrusted result as a URL or a second path component.
    static func sourceURL(template: String, id: String, baseURL: String) throws -> URL {
        let origin = try RuleOrigin(baseURL)
        try validateSourceTemplate(template, origin: origin)
        guard isIdentifier(id), let url = try origin.resolve(template.replacingOccurrences(of: "{id}", with: id)).url
        else { throw AppError.ruleRejected(reason: "无效的来源标识符。") }
        return url
    }

    private static func isIdentifier(_ text: String) -> Bool {
        (1...128).contains(text.utf8.count) && text != "." && text != ".." && text.utf8.allSatisfy(isLiteralByte)
    }

    private static func isLiteralByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 65...90, 97...122, 48...57, 45, 95, 46: true
        default: false
        }
    }

    static func checkText(_ text: String) throws {
        let value = text.lowercased()
        guard !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !["keychain", "authorization", "cookie", "javascript:", "<script", "eval(", "js:", "file:",
                "data:", "http:", "x-api-key", "bearer "].contains(where: { value.contains($0) }) else {
            throw AppError.ruleRejected(reason: "禁止脚本、敏感请求头、凭据引用和不安全的协议。")
        }
    }
}
