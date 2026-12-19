import Foundation

enum RuleAdapterType: String, Sendable, Codable, Hashable, Identifiable {
    case macCMSJSON, ajaxSuggest, staticHTML, kazumiAPISubset, customTemplate
    var id: String { rawValue }
}

struct DeclarativeRule: Sendable, Hashable, Codable, Identifiable {
    let schemaVersion: Int
    let sourceID: String
    let displayName: String
    let revision: Int
    let adapterType: RuleAdapterType
    var baseURL: String
    var apiBaseURL: String?
    var imageBaseURL: String?
    var allowedHosts: [String]
    var enabled: Bool
    var priority: Int
    let searchEndpoint: RuleEndpointConfig?
    let detailEndpoint: RuleEndpointConfig?
    let capabilities: [String]
    var id: String { sourceID }
}

struct RuleEndpointConfig: Sendable, Hashable, Codable, Identifiable {
    let method: String
    let pathOrURL: String
    let queryTemplate: [String: String]
    let listPath: String?
    let namePath: String?
    let sourcePath: String?
    let sourceTemplate: String?
    let coverPath: String?
    var id: Self { self }
}

struct RuleImportPreview: Sendable, Hashable, Codable, Identifiable {
    let rule: DeclarativeRule
    let supportedCapabilities: SourceCapabilities
    let unsupportedNotes: [String]
    let warnings: [String]
    let isSafe: Bool
    let rejectionReason: String?
    var id: String { rule.sourceID }
}
