import Foundation

enum OfflineCapabilityEvaluator {
    /// MediaValidator verifies the body signature before submitting a successful probe.
    static func evaluate(_ ticket: MediaTicket, response: HTTPResponseDTO? = nil,
                         inspection: HLSInspectionResult? = nil) -> OfflineCapability {
        if ticket.offlineCapability == .requiresVerification || response?.requiresMediaVerification == true {
            return .requiresVerification
        }
        if ticket.kind == .webOnly { return .webOnly }
        guard let response, (200..<300).contains(response.statusCode),
              !response.mediaContentType.hasPrefix("image/") else { return .unsupported }

        // A successful foreground request does not guarantee the system downloader can
        // reproduce a scoped session or custom headers on all subsequent requests.
        let policy = ticket.requestPolicy
        guard policy.cookieScope == nil, policy.referer == nil, policy.origin == nil,
              policy.userAgent == nil, ticket.sessionScope == nil else { return .unsupported }

        switch ticket.kind {
        case .hls:
            guard let inspection, inspection.isMedia, inspection.isVOD,
                  inspection.encryption == .none, inspection.hasStandardSegmentExtension,
                  ["", "application/vnd.apple.mpegurl", "application/x-mpegurl", "application/mpegurl",
                   "audio/mpegurl", "audio/x-mpegurl", "application/octet-stream", "text/plain"]
                    .contains(response.mediaContentType) else { return .unsupported }
            return .nativeHLS
        case .mp4:
            guard ["", "video/mp4", "application/mp4", "application/octet-stream"].contains(response.mediaContentType),
                  supportsByteRanges(response) else { return .unsupported }
            return .directFile
        case .webOnly, .unsupported: return .unsupported
        }
    }

    private static func supportsByteRanges(_ response: HTTPResponseDTO) -> Bool {
        let ranges = response.mediaHeader("Accept-Ranges")?.lowercased()
        if let ranges, ranges != "bytes" { return false }
        let length = response.mediaHeader("Content-Length")
        if let length, (Int64(length) ?? 0) <= 0 { return false }
        // Content-Length on a 206 describes the slice, not the whole file.
        if response.statusCode == 206, let range = response.mediaHeader("Content-Range")?.lowercased() {
            guard range.hasPrefix("bytes 0-") else { return false }
            let parts = range.dropFirst("bytes 0-".count).split(separator: "/")
            guard parts.count == 2, let end = Int64(parts[0]), let total = Int64(parts[1]),
                  end >= 7, total > end else { return false }
            return true
        }
        return ranges == "bytes" && length != nil
    }
}

extension HTTPResponseDTO {
    func mediaHeader(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var mediaContentType: String {
        mediaHeader("Content-Type")?.split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
    }

    var requiresMediaVerification: Bool {
        if statusCode == 401 || statusCode == 403 || mediaContentType == "text/html" ||
            mediaContentType == "application/xhtml+xml" || mediaHeader("cf-mitigated")?.lowercased() == "challenge" {
            return true
        }
        let prefix = String(decoding: data.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .lowercased()
        return prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
    }
}
