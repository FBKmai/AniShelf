import Foundation

/// Only field access and array projection. Bare paths are used by the bundled rules.
struct SafeJSONPathEvaluator: Sendable {
    private enum Step {
        case field(String)
        case project
    }

    private static func parse(_ path: String) throws -> [Step] {
        let invalid = AppError.ruleRejected(reason: "JSONPath 仅支持字段和 [*] 数组投影。")
        guard !path.isEmpty, path.utf8.count <= 256 else { throw invalid }
        var tail = path[...]
        if tail.first == "$" {
            tail.removeFirst()
            if tail.first == "." { tail.removeFirst() }
            else if !tail.hasPrefix("[*]") { throw invalid }
        }
        guard !tail.isEmpty else { throw invalid }
        var steps: [Step] = []
        for part in tail.split(separator: ".", omittingEmptySubsequences: false) {
            let projection = part.hasSuffix("[*]")
            let field = projection ? part.dropLast(3) : part
            if !field.isEmpty {
                guard field.utf8.allSatisfy({ byte in
                    switch byte {
                    case 65...90, 97...122, 48...57, 45, 95: true
                    default: false
                    }
                }) else { throw invalid }
                steps.append(.field(String(field)))
            } else if !steps.isEmpty || !path.hasPrefix("$[*]") {
                throw invalid
            }
            if projection { steps.append(.project) }
            guard steps.count <= 24 else { throw invalid }
        }
        return steps
    }

    static func validate(_ path: String) throws {
        _ = try parse(path)
    }

    static func evaluate(_ path: String, in data: Data) throws -> [Any] {
        guard data.count <= 2_097_152 else {
            throw AppError.ruleRejected(reason: "JSON 文档超过大小限制。")
        }
        return try evaluate(path, in: JSONSerialization.jsonObject(with: data))
    }

    /// Values stay local to the caller; no dynamic expression evaluation or recursive descent.
    static func evaluate(_ path: String, in root: Any) throws -> [Any] {
        var values = [root]
        for step in try parse(path) {
            var next: [Any] = []
            for value in values {
                switch step {
                case .field(let key):
                    if let item = (value as? [String: Any])?[key], !(item is NSNull) {
                        next.append(item)
                    }
                case .project:
                    guard let items = value as? [Any] else { continue }
                    guard items.count <= 10_000 - next.count else {
                        throw AppError.ruleRejected(reason: "JSONPath 投影结果过多。")
                    }
                    next.append(contentsOf: items)
                }
            }
            values = next
        }
        return values
    }
}
