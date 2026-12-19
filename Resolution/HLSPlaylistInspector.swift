import Foundation

struct HLSInspectionResult: Sendable {
    enum Encryption: Sendable, Equatable {
        case none, aes128, fairPlayOrDRM
    }

    let preferredVariantURL: URL?
    let firstSegmentURL: URL?
    let isVOD: Bool
    let encryption: Encryption

    var isMaster: Bool { preferredVariantURL != nil }
    var isMedia: Bool { firstSegmentURL != nil }
    var isHTMLOrInvalid: Bool { !isMaster && !isMedia }
    var isLive: Bool { isMedia && !isVOD }
    var hasStandardSegmentExtension: Bool {
        guard let firstSegmentURL else { return false }
        return ["ts", "m4s", "mp4"].contains(firstSegmentURL.pathExtension.lowercased())
    }

    static let invalid = Self(preferredVariantURL: nil, firstSegmentURL: nil, isVOD: false, encryption: .none)
}

enum HLSPlaylistInspector {
    private struct Variant {
        let height: Int
        let bandwidth: Int

        // Prefer 1080p, then the highest available resolution; break ties by bitrate.
        var rank: (Int, Int, Int) { (height == 1080 ? 1 : 0, height, bandwidth) }

        init(_ fields: [String: String]) {
            let dimensions = fields["RESOLUTION"]?.lowercased().split(separator: "x")
            height = dimensions?.last.flatMap { Int($0) } ?? 0
            bandwidth = Int(fields["BANDWIDTH"] ?? "") ?? 0
        }
    }

    static func inspect(_ text: String, baseURL: URL) -> HLSInspectionResult {
        let lines = text.split(whereSeparator: \.isNewline)
        let whitespace = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{FEFF}"))
        guard lines.first?.trimmingCharacters(in: whitespace) == "#EXTM3U" else { return .invalid }

        var preferred: (variant: Variant, url: URL)?
        var pendingVariant: Variant?
        var awaitingSegment = false
        var firstSegment: URL?
        var vod = false
        var encryption = HLSInspectionResult.Encryption.none

        for raw in lines.dropFirst() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if !line.hasPrefix("#") {
                guard !line.contains("<"), !line.contains(">"),
                      let url = URL(string: line, relativeTo: baseURL)?.absoluteURL,
                      let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      url.host != nil, url.user == nil, url.password == nil else { return .invalid }
                if let variant = pendingVariant {
                    if preferred.map({ variant.rank > $0.variant.rank }) ?? true {
                        preferred = (variant, url)
                    }
                    pendingVariant = nil
                } else if awaitingSegment {
                    if firstSegment == nil { firstSegment = url }
                    awaitingSegment = false
                } else {
                    return .invalid
                }
                continue
            }

            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let value = parts.count == 2 ? parts[1] : ""
            switch parts[0] {
            case "#EXT-X-STREAM-INF":
                guard firstSegment == nil, !awaitingSegment, pendingVariant == nil,
                      let fields = attributes(value), !fields.isEmpty else { return .invalid }
                pendingVariant = Variant(fields)
            case "#EXTINF":
                guard preferred == nil, pendingVariant == nil, !awaitingSegment,
                      let duration = Double(value.prefix { $0 != "," }), duration.isFinite, duration >= 0 else {
                    return .invalid
                }
                awaitingSegment = true
            case "#EXT-X-ENDLIST":
                guard line == "#EXT-X-ENDLIST", !awaitingSegment else { return .invalid }
                vod = true
            case "#EXT-X-PLAYLIST-TYPE":
                if value == "VOD" { vod = true }
            case "#EXT-X-KEY", "#EXT-X-SESSION-KEY":
                guard let fields = attributes(value), let method = fields["METHOD"] else { return .invalid }
                // A later METHOD=NONE only clears subsequent segments, not the whole asset.
                let format = fields["KEYFORMAT"]?.lowercased() ?? "identity"
                if format != "identity" || !["NONE", "AES-128"].contains(method) {
                    encryption = .fairPlayOrDRM
                } else if method == "AES-128", encryption == .none {
                    encryption = .aes128
                }
            case "#EXTM3U": return .invalid
            default: continue
            }
        }
        guard pendingVariant == nil, !awaitingSegment, preferred != nil || firstSegment != nil else {
            return .invalid
        }
        return HLSInspectionResult(preferredVariantURL: preferred?.url, firstSegmentURL: firstSegment,
                                   isVOD: firstSegment != nil && vod, encryption: encryption)
    }

    // CODECS and key URIs may contain commas or '=' inside a quoted attribute.
    private static func attributes(_ value: Substring) -> [String: String]? {
        var quoted = false
        let pairs = value.split { character in
            if character == "\"" { quoted.toggle() }
            return character == "," && !quoted
        }
        guard !quoted else { return nil }
        var fields: [String: String] = [:]
        for pair in pairs {
            let field = pair.split(separator: "=", maxSplits: 1)
            guard field.count == 2 else { return nil }
            let name = field[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, fields[name] == nil else { return nil }
            fields[name] = field[1].trimmingCharacters(in: CharacterSet(charactersIn: " \t\""))
        }
        return fields
    }
}
