import Foundation

enum MediaKind: String, Sendable, Codable, Hashable, Identifiable {
    case hls, mp4, webOnly, unsupported
    var id: String { rawValue }
}

enum MediaIntent: String, Sendable, Codable, Hashable, Identifiable {
    case preview, offlineDownload
    var id: String { rawValue }
}

enum OfflineCapability: String, Sendable, Codable, Hashable, Identifiable {
    case nativeHLS, directFile, webOnly, unsupported, requiresVerification
    var id: String { rawValue }
}

struct SessionScope: Sendable, Hashable, Codable, Identifiable {
    let sourceID: String
    let origin: String
    let accountID: String
    var id: Self { self }
}

struct RequestPolicy: Sendable, Hashable, Codable, Identifiable {
    let allowedHosts: Set<String>
    let referer: URL?
    let origin: URL?
    let userAgent: String?
    let cookieScope: SessionScope?
    let timeoutSeconds: TimeInterval
    /// Explicit transport preference, never inferred from a missing login scope.
    var prefersDirect: Bool = false
    var maximumResponseBytes: Int? = nil
    var id: Self { self }
}

/// VOD manifests probed on the way to playback. No headers or cookies are retained.
struct DirectManifest: Sendable, Hashable, Codable {
    let requestURL: URL
    let responseURL: URL
    let data: Data
}

struct MediaTicket: Sendable, Hashable, Codable, Identifiable {
    let id: UUID
    let episodeRef: SourceEpisodeReference
    let kind: MediaKind
    let url: URL
    let expiresAt: Date?
    let requestPolicy: RequestPolicy
    let sessionScope: SessionScope?
    let offlineCapability: OfflineCapability
    var directManifests: [DirectManifest]? = nil
}
