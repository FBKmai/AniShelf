import Foundation
import Network

/// Offline checks only. Transport must also validate DNS results and every redirect.
struct RuleOrigin: Equatable, Sendable {
    let host: String
    private let port: Int

    init(_ baseURL: String) throws {
        let parts = try Self.components(baseURL)
        guard parts.query == nil else { throw Self.invalidURL }
        try self.init(parts)
    }

    private init(_ parts: URLComponents) throws {
        guard parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
              parts.user == nil, parts.password == nil, Self.isPublicHost(host),
              (1...65535).contains(parts.port ?? 443) else { throw Self.invalidURL }
        self.host = host
        port = parts.port ?? 443
    }

    /// Only absolute HTTPS URLs or root-relative paths, never network-path references.
    func resolve(_ reference: String) throws -> URLComponents {
        guard !reference.hasPrefix("//"), reference.utf8.count <= 4096 else { throw Self.invalidURL }
        let parts = try Self.components(reference.hasPrefix("/") ? base + reference : reference)
        guard try RuleOrigin(parts) == self else {
            throw AppError.ruleRejected(reason: "目标必须与规则基址同源（含端口）。")
        }
        return parts
    }

    private var base: String { "https://" + host + (port == 443 ? "" : ":\(port)") }

    private static var invalidURL: AppError {
        .ruleRejected(reason: "仅允许无用户信息的公网 HTTPS 地址或同源绝对路径。")
    }

    private static func components(_ text: String) throws -> URLComponents {
        guard text.utf8.count <= 4096, text.prefix(8).lowercased() == "https://",
              let authority = text.dropFirst(8).split(omittingEmptySubsequences: false, whereSeparator: {
                  $0 == "/" || $0 == "?" || $0 == "#"
              }).first, !authority.isEmpty, !authority.hasSuffix(":"),
              authority.utf8.allSatisfy({ $0 < 128 }), !authority.contains("%"), !authority.contains("@"),
              let parts = URLComponents(string: text, encodingInvalidCharacters: false),
              let host = parts.host, authority.lowercased() == host.lowercased() + (parts.port.map { ":\($0)" } ?? ""),
              parts.url != nil, parts.fragment == nil, !parts.path.hasPrefix("//"),
              let decoded = text.removingPercentEncoding, !decoded.contains("%"), !decoded.contains("\\"),
              !decoded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !decoded.dropFirst(8).contains("://") else { throw invalidURL }
        try RuleValidator.checkText(decoded)
        return parts
    }

    private static func isPublicHost(_ host: String) -> Bool {
        if host.hasPrefix("["), host.hasSuffix("]") {
            guard let address = IPv6Address(String(host.dropFirst().dropLast())) else { return false }
            let bytes = Array(address.rawValue)
            // Global unicast only; exclude protocol assignments, documentation and 6to4.
            return bytes[0] & 0xe0 == 0x20 && !(bytes[0] == 0x20 && bytes[1] == 1 && bytes[2] < 2)
                && !bytes.starts(with: [0x20, 1, 0x0d, 0xb8]) && !bytes.starts(with: [0x20, 2])
                && !(bytes[0] == 0x3f && bytes[1] == 0xff && bytes[2] < 0x10)
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, let last = labels.last,
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                      label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else { return false }
        if last.allSatisfy(\.isNumber) {
            let bytes = labels.compactMap { UInt8($0) }
            guard labels.count == 4, bytes.count == 4, bytes.map({ String($0) }).joined(separator: ".") == host
            else { return false } // Reject alternate numeric forms, including octal and abbreviated IPv4.
            let a = bytes[0], b = bytes[1], c = bytes[2]
            switch (a, b, c) {
            case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _),
                 (172, 16...31, _), (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _),
                 (198, 18...19, _), (198, 51, 100), (203, 0, 113), (224..., _, _): return false
            default: return true
            }
        }
        guard last.allSatisfy(\.isLetter), last.count >= 2 else { return false }
        return !["localhost", "local", "lan", "internal", "home", "arpa", "localdomain", "onion", "invalid"]
            .contains(String(last))
    }
}
