import AVFoundation
import Foundation

@MainActor
enum PlaybackSource {
    static func offline(_ descriptor: OfflineAssetDescriptor, root: URL) async throws -> AVURLAsset {
        let missing = AppError.assetMissing(assetID: descriptor.id)
        guard !descriptor.isMissing else { throw missing }
        if descriptor.assetType == .nativeHLS {
            // MP4 uses Application Support; system packages are relative to the sandbox.
            let library = root.lastPathComponent == "Application Support"
                ? root.deletingLastPathComponent() : root.appending(path: "Library", directoryHint: .isDirectory)
            let store = OfflineAssetStore(paths: LibraryPaths(library: library))
            return try await HLSAssetValidator.openOfflinePackage(at: store.playableURL(for: descriptor))
        }

        var candidates: [URL] = []
        var stale = false
        if let data = descriptor.bookmarkData,
           let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                              bookmarkDataIsStale: &stale), url.isFileURL {
            candidates.append(url)
        }
        let path = descriptor.relativeLocation
        if root.isFileURL, !path.isEmpty, !path.hasPrefix("/"),
           !path.contains(where: { ":\\?#".contains($0) }), !path.split(separator: "/").contains("..") {
            let base = root.standardizedFileURL.resolvingSymlinksInPath()
            let url = base.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
            if url.pathComponents.starts(with: base.pathComponents), url != base {
                candidates.append(url)
            }
        }
        guard let url = candidates.first(where: { url in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
                && !directory.boolValue
        }) else { throw missing }
        guard descriptor.isPlayableOffline else {
            throw AppError.corruptedAsset(reason: "Unverified download")
        }
        return AVURLAsset(url: url)
    }

    static func online(_ ticket: MediaTicket, cookieBridge: (any CookieBridging)?) async throws -> AVURLAsset {
        guard ticket.kind == .hls || ticket.kind == .mp4 else {
            throw AppError.unsupportedMedia(reason: "Not a native stream")
        }
        let url = ticket.url
        let policy = ticket.requestPolicy
        let denied = AppError.permissionDenied(sourceID: ticket.episodeRef.sourceID)
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil,
              policy.allowedHosts.contains(where: { $0.lowercased() == host }) else { throw denied }
        if let expiry = ticket.expiresAt, expiry <= Date() { throw AppError.mediaURLExpired }

        var cookies: [HTTPCookie] = []
        if let scope = policy.cookieScope {
            guard scope.sourceID == ticket.episodeRef.sourceID,
                  ticket.sessionScope == nil || ticket.sessionScope == scope,
                  let originHost = URL(string: scope.origin)?.host?.lowercased() else { throw denied }
            guard let cookieBridge else { throw AppError.loginRequired(sourceID: scope.sourceID) }
            let stored = try await cookieBridge.cookies(for: scope)
            cookies = stored.compactMap { cookie($0, host: host, origin: originHost, path: url.path) }
        }
        return AVURLAsset(url: url, options: [AVURLAssetHTTPCookiesKey: cookies])
    }

    private static func cookie(_ stored: StoredCookieDTO, host: String, origin: String, path: String) -> HTTPCookie? {
        let domain = stored.domain.lowercased()
        func matches(_ name: String) -> Bool {
            domain.hasPrefix(".") ? (name == String(domain.dropFirst()) || name.hasSuffix(domain)) : name == domain
        }
        let requestPath = path.isEmpty ? "/" : path
        let prefix = stored.path.hasSuffix("/") ? stored.path : stored.path + "/"
        guard matches(host), matches(origin), stored.path.hasPrefix("/"),
              requestPath == stored.path || requestPath.hasPrefix(prefix),
              stored.expiresDate.map({ $0 > Date() }) ?? true,
              !stored.name.isEmpty, !stored.name.contains("="),
              [stored.name, stored.value, domain, stored.path].allSatisfy({
                  $0.rangeOfCharacter(from: .controlCharacters) == nil && !$0.contains(";")
              }) else { return nil }
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: stored.name, .value: stored.value, .domain: domain, .path: stored.path
        ]
        properties[.expires] = stored.expiresDate
        if stored.isSecure { properties[.secure] = "TRUE" }
        if stored.isHTTPOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        return HTTPCookie(properties: properties)
    }
}
