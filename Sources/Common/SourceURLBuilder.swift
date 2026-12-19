import Foundation
import SwiftSoup

enum SourceURLBuilder: Sendable {
    static func coverURL(_ path: String?, for source: SourceDescriptor) -> URL? {
        guard let path else { return nil }
        return resolve(path, relativeTo: source.imageBaseURL ?? source.baseURL, allowedHosts: source.allowedHosts)
    }

    /// Treat a configured base path as a directory. A leading slash refers to the host root.
    /// The host allowlist is exact, not a suffix match, and applies even to absolute inputs.
    static func resolve(_ path: String, relativeTo baseURL: URL, allowedHosts: Set<String>) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("//"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !path.contains(where: { $0.isWhitespace }),
              let input = URLComponents(string: path),
              input.scheme == nil || input.host != nil,
              var base = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
              isAllowed(base, hosts: allowedHosts) else { return nil }

        base.query = nil
        base.fragment = nil
        if !base.percentEncodedPath.hasSuffix("/") { base.percentEncodedPath += "/" }
        guard let directory = base.url,
              let resolved = input.url(relativeTo: directory)?.absoluteURL,
              let components = URLComponents(url: resolved, resolvingAgainstBaseURL: true),
              isAllowed(components, hosts: allowedHosts) else { return nil }
        return resolved
    }

    private static func isAllowed(_ url: URLComponents, hosts: Set<String>) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty, url.percentEncodedHost?.contains("%") == false,
              (1...65535).contains(url.port ?? 443) else { return false }
        return hosts.contains { $0.lowercased() == host.lowercased() }
    }

    /// SwiftSoup parses locally, decodes entities and preserves word boundaries at block tags.
    static func plainText(from html: String?) -> String? {
        guard let html, let document = try? SwiftSoup.parse(html) else { return nil }
        do {
            try document.select("script, style, noscript").remove()
            let text = try document.text().trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch {
            return nil
        }
    }
}
