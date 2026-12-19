import Foundation
import Network

/// Validates URL authorities, not DNS answers. A hostname is never a wildcard or suffix rule.
struct HostValidator: Sendable {
    private let allowedHosts: Set<String>

    init(allowedHosts: Set<String>) {
        self.allowedHosts = Set(allowedHosts.map(Self.normalized))
    }

    @discardableResult
    func validate(_ url: URL?) throws -> URL {
        guard let url, url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              (1...65535).contains(url.port ?? 443),
              let rawHost = url.host(percentEncoded: true), !rawHost.contains("%") else {
            throw AppError.ruleRejected(reason: "Invalid HTTPS authority")
        }
        let host = Self.normalized(rawHost)
        guard allowedHosts.contains(host), Self.isPublicHost(host) else {
            throw AppError.ruleRejected(reason: "Host not permitted")
        }
        return url
    }

    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        a.scheme?.lowercased() == b.scheme?.lowercased() &&
        a.host?.lowercased() == b.host?.lowercased() && (a.port ?? 443) == (b.port ?? 443)
    }

    private static func normalized(_ raw: String) -> String {
        var host = raw.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        return host
    }

    private static func isPublicHost(_ host: String) -> Bool {
        if let ip = IPv4Address(host) {
            let bytes = Array(ip.rawValue)
            guard bytes.map({ String($0) }).joined(separator: ".") == host else { return false }
            return isPublicIPv4(bytes)
        }
        if let ip = IPv6Address(host) {
            let bytes = Array(ip.rawValue)
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
                return isPublicIPv4(Array(bytes.suffix(4)))
            }
            // Global unicast only. Exclude special protocols, documentation and 6to4.
            guard bytes[0] & 0xe0 == 0x20 else { return false }
            switch (bytes[0], bytes[1], bytes[2], bytes[3]) {
            case (0x20, 0x01, 0...1, _), (0x20, 0x01, 0x0d, 0xb8),
                 (0x20, 0x02, _, _), (0x3f, 0xff, 0...15, _): return false
            default: return true
            }
        }

        let localSuffixes = ["localhost", "local", "localdomain", "lan", "internal", "home.arpa"]
        guard !localSuffixes.contains(where: { host == $0 || host.hasSuffix("." + $0) }),
              host.utf8.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        // Never let an abbreviated, octal, hexadecimal or integer IP fall through as DNS.
        guard labels.count >= 2, let last = labels.last, !last.allSatisfy(\.isNumber),
              !(last.hasPrefix("0x") && last.dropFirst(2).allSatisfy(\.isHexDigit)) else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    private static func isPublicIPv4(_ bytes: [UInt8]) -> Bool {
        switch (bytes[0], bytes[1], bytes[2]) {
        case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _),
             (169, 254, _), (172, 16...31, _), (192, 0, 0), (192, 0, 2),
             (192, 88, 99), (192, 168, _), (198, 18...19, _), (198, 51, 100),
             (203, 0, 113), (224...255, _, _): false
        default: true
        }
    }
}
