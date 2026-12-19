import Foundation

/// A converter, not a Kazumi runtime. No unknown request/response option is forwarded.
struct KazumiAPIRuleImporter: Sendable {
    private typealias Object = [String: Any]
    private static let limitations = ["此规则当前仅支持搜索，不支持自动解析剧集、播放或离线下载。"]

    func preview(data: Data) -> RuleImportPreview {
        do {
            let rule = try convert(data)
            return RuleImportPreview(rule: rule, supportedCapabilities: .search,
                                     unsupportedNotes: Self.limitations, warnings: ["导入后默认关闭，请核实来源后启用。"],
                                     isSafe: true, rejectionReason: nil)
        } catch AppError.ruleRejected(let reason) {
            return Self.rejected(reason)
        } catch {
            return Self.rejected("无法解析 KazumiRules JSON。")
        }
    }

    static func rejected(_ reason: String) -> RuleImportPreview {
        // The contract requires a rule even on rejection. Never echo unsafe input or return an importable rule.
        let invalid = DeclarativeRule(schemaVersion: 0, sourceID: "", displayName: "未通过校验", revision: 0,
                                      adapterType: .kazumiAPISubset, baseURL: "", allowedHosts: [], enabled: false,
                                      priority: 0, searchEndpoint: nil, detailEndpoint: nil, capabilities: [])
        return RuleImportPreview(rule: invalid, supportedCapabilities: [], unsupportedNotes: Self.limitations,
                                 warnings: [], isSafe: false, rejectionReason: reason)
    }

    private func convert(_ data: Data) throws -> DeclarativeRule {
        guard data.count <= 262_144, let root = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw AppError.ruleRejected(reason: "需要不超过 256 KiB 的单条规则。")
        }
        guard (root["searchMode"] as? String)?.lowercased() == "api",
              let config = root["searchApiConfig"] as? Object, let request = config["request"] as? Object,
              (request["method"] as? String)?.uppercased() == "GET" else {
            throw AppError.ruleRejected(reason: "仅支持 searchMode=api 的 GET 请求，不支持 POST 或 XPath。")
        }
        let responseKeys: Set<String> = ["type", "listPath", "namePath", "sourcePath", "sourceTemplate", "coverPath"]
        var response: Object
        if let fields = config["response"] as? Object {
            try checkKeys(config, allowed: ["request", "response", "sourceTemplate"])
            response = fields
            if let template = config["sourceTemplate"] {
                guard fields["sourceTemplate"] == nil else { throw AppError.ruleRejected(reason: "重复的来源模板。") }
                response["sourceTemplate"] = template
            }
        } else {
            response = config
            response.removeValue(forKey: "request")
        }
        try checkKeys(response, allowed: responseKeys)
        guard let name = root["name"] as? String, let baseURL = root["baseURL"] as? String,
              let list = response["listPath"] as? String, let title = response["namePath"] as? String,
              let source = response["sourcePath"] as? String else {
            throw AppError.ruleRejected(reason: "缺少名称、基址或 searchApiConfig.response 字段。")
        }
        let origin = try RuleOrigin(baseURL)
        try checkMetadata(root, origin: origin)
        try checkKeys(request, allowed: ["method", "url", "path", "headers", "params", "query", "body"])
        if let type = response["type"], (type as? String)?.lowercased() != "json" {
            throw AppError.ruleRejected(reason: "仅支持 JSON 响应。")
        }
        if let headers = request["headers"] {
            guard let fields = headers as? [String: String], fields.allSatisfy({
                $0.key.lowercased() == "accept" && $0.value.lowercased() == "application/json"
            }) else { throw AppError.ruleRejected(reason: "不支持自定义请求头或敏感 Header。") }
        }
        if let body = request["body"], (body as? String) != "", (body as? Object)?.isEmpty != true {
            throw AppError.ruleRejected(reason: "GET 不允许请求体。")
        }
        let urls = [request["url"], request["path"]].compactMap { $0 }
        guard urls.count <= 1, let url = (urls.first ?? root["searchURL"]) as? String,
              request["params"] == nil || request["query"] == nil else {
            throw AppError.ruleRejected(reason: "缺少或重复的请求地址或参数。")
        }
        let target = try origin.resolve(url)
        var query: [String: String] = [:]
        for item in target.queryItems ?? [] {
            guard let value = item.value, query.updateValue(value, forKey: item.name) == nil else {
                throw AppError.ruleRejected(reason: "查询参数重复或缺少值。")
            }
        }
        if let raw = request["params"] ?? request["query"] {
            guard let params = raw as? [String: String], Set(params.keys).isDisjoint(with: query.keys) else {
                throw AppError.ruleRejected(reason: "查询参数必须是唯一的字符串键值对。")
            }
            query.merge(params) { first, _ in first }
        }
        guard query.values.contains("@keyword") else {
            throw AppError.ruleRejected(reason: "搜索参数缺少 @keyword。")
        }
        query = query.mapValues { value in
            switch value {
            case "@keyword": "{query}"
            case "@page": "{page}"
            default: value
            }
        }
        var template: String?
        if let raw = try optionalString(response, "sourceTemplate") {
            let normalized = raw.replacingOccurrences(of: "@source", with: "{id}")
                .replacingOccurrences(of: "@value", with: "{id}")
                .replacingOccurrences(of: "{value}", with: "{id}")
                .replacingOccurrences(of: "{source}", with: "{id}")
                .replacingOccurrences(of: "@id", with: "{id}")
            try RuleValidator.validateSourceTemplate(normalized, origin: origin)
            // Store a relative template only after verifying the original authority.
            if normalized.hasPrefix("/") {
                template = normalized
            } else {
                let suffix = normalized.dropFirst(8).drop { $0 != "/" && $0 != "?" }
                template = (suffix.first == "?" ? "/" : "") + String(suffix)
            }
        }
        let endpoint = RuleEndpointConfig(method: "GET", pathOrURL: target.percentEncodedPath.isEmpty ? "/" : target.percentEncodedPath,
                                          queryTemplate: query, listPath: list, namePath: title, sourcePath: source,
                                          sourceTemplate: template, coverPath: try optionalString(response, "coverPath"))
        let rule = DeclarativeRule(schemaVersion: 1, sourceID: "kazumi." + origin.host, displayName: name,
                                   revision: 1, adapterType: .kazumiAPISubset, baseURL: baseURL,
                                   allowedHosts: [origin.host], enabled: false, priority: 100,
                                   searchEndpoint: endpoint, detailEndpoint: nil, capabilities: ["search"])
        try RuleValidator.validate(rule)
        return rule
    }

    private func optionalString(_ object: Object, _ key: String) throws -> String? {
        guard let raw = object[key], !(raw is NSNull) else { return nil }
        guard let text = raw as? String else { throw AppError.ruleRejected(reason: "可选字段必须为字符串。") }
        return text.isEmpty ? nil : text
    }

    private func checkKeys(_ object: Object, allowed: Set<String>) throws {
        guard Set(object.keys).isSubset(of: allowed) else {
            throw AppError.ruleRejected(reason: "包含安全子集以外的字段，不支持脚本、XPath 或额外请求配置。")
        }
    }

    private func checkMetadata(_ root: Object, origin: RuleOrigin) throws {
        let metadata: Set<String> = ["name", "baseURL", "searchMode", "searchApiConfig", "searchURL", "version",
                                     "api", "author", "description", "type", "multiSources", "useWebview", "useNativePlayer", "usePost",
                                     "useLegacyParser", "referer", "userAgent"]
        let legacy: Set<String> = ["searchList", "searchName", "searchResult", "chapterRoads", "chapterResult",
                                   "chapterTitle", "episodeResult", "episodeSource", "episodeName"]
        try checkKeys(root, allowed: metadata.union(legacy))
        for (key, value) in root where key != "searchApiConfig" {
            if legacy.contains(key) || key == "userAgent" {
                guard (value as? String) == "" else { throw AppError.ruleRejected(reason: "不执行 XPath 或自定义请求头。") }
            } else if key == "usePost" {
                guard (value as? Bool) == false else { throw AppError.ruleRejected(reason: "不支持 POST。") }
            } else if let text = value as? String {
                try RuleValidator.checkText(text)
                if (key == "searchURL" || key == "referer" || text.contains("://") || text.hasPrefix("//")) && !text.isEmpty {
                    _ = try origin.resolve(text)
                }
            } else if !(value is NSNumber) {
                throw AppError.ruleRejected(reason: "无效的规则元数据。")
            }
        }
    }
}
