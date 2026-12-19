import Foundation

struct SourceCapabilities: OptionSet, Sendable, Codable, Hashable, Identifiable {
    let rawValue: Int
    var id: Int { rawValue }

    static let search = Self(rawValue: 1 << 0)
    static let detail = Self(rawValue: 1 << 1)
    static let directMedia = Self(rawValue: 1 << 2)
    static let webResolve = Self(rawValue: 1 << 3)
    static let onlinePlay = Self(rawValue: 1 << 4)
    static let offlineHLS = Self(rawValue: 1 << 5)
    static let offlineMP4 = Self(rawValue: 1 << 6)
    static let accountLogin = Self(rawValue: 1 << 7)
}

enum SourceHealthStatus: String, Sendable, Codable, Hashable, Identifiable {
    case healthy, degraded, unavailable, loginRequired, verificationRequired, ruleOutdated
    var id: String { rawValue }
}

struct SourceDescriptor: Sendable, Hashable, Codable, Identifiable {
    let id: String
    var displayName: String
    var baseURL: URL
    var imageBaseURL: URL?
    var apiBaseURL: URL?
    var allowedHosts: Set<String>
    var capabilities: SourceCapabilities
    var isEnabled: Bool
    var priority: Int
    var isBuiltIn: Bool
    var ruleVersion: String
    var supportsConfigurableDomain: Bool
}
