import Foundation

/// Clear HLS only. Validate the entire input before registering any routes with the relay.
enum DirectHLSPlaylist {
    private static let invalid = AppError.unsupportedMedia(reason: "无效或不完整的 HLS 清单")
    private static let oversized = AppError.unsupportedMedia(reason: "HLS 清单超出中继限制")
    private static let unsafeReference = AppError.ruleRejected(reason: "不安全的 HLS 引用")

    static func rewrite(_ data: Data, baseURL: URL, map: (URL) throws -> String) throws -> Data {
        guard data.count <= 2 * 1024 * 1024 else { throw oversized }
        guard var text = String(data: data, encoding: .utf8) else { throw invalid }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard !text.unicodeScalars.contains(where: {
            $0 != "\n" && (CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) || $0 == "\u{FEFF}")
        }), !text.contains("{$") else { throw invalid }

        let lines = text.split(separator: "\n", maxSplits: 40_000, omittingEmptySubsequences: false)
        guard lines.count <= 40_000, baseURL.absoluteString.utf8.count <= 8192 else { throw oversized }
        guard lines.first == "#EXTM3U", let host = baseURL.host, baseURL.fragment == nil else { throw invalid }
        let validator = HostValidator(allowedHosts: [host])
        try validator.validate(baseURL)
        var parser = Parser(base: baseURL, validator: validator)
        for line in lines.dropFirst() where !line.isEmpty {
            guard line.utf8.count <= 16_384 else { throw oversized }
            try parser.consume(line)
        }
        guard parser.hasEntry, parser.pending == nil, !parser.needsSegment else { throw invalid }

        var result = Data()
        var start = text.startIndex
        for (field, remote) in parser.edits {
            result.append(contentsOf: text[start..<field.startIndex].utf8)
            if let remote {
                let local = try map(remote)
                guard isLoopback(local) else { throw unsafeReference }
                result.append(contentsOf: local.utf8)
            }
            guard result.count <= 8 * 1024 * 1024 else { throw oversized }
            start = field.endIndex
            if remote == nil, start < text.endIndex { start = text.index(after: start) }
        }
        result.append(contentsOf: text[start...].utf8)
        guard result.count <= 8 * 1024 * 1024 else { throw oversized }
        return result
    }

    private static func isLoopback(_ raw: String) -> Bool {
        guard raw.utf8.count <= 8192, !raw.contains("\\"), !raw.contains("\""),
              let url = URLComponents(string: raw, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.percentEncodedHost?.lowercased(), ["127.0.0.1", "[::1]", "localhost"].contains(host),
              url.user == nil, url.password == nil, url.fragment == nil,
              (1...65535).contains(url.port ?? 80), url.url != nil else { return false }
        return true
    }

    private struct Parser {
        enum Kind { case master, media }
        let base: URL
        let validator: HostValidator
        var kind: Kind?
        var pending: Kind?
        var needsSegment = false
        var hasEntry = false
        var ended = false
        var referenceBytes = 0
        // Slices share the input's indices. A nil URL removes an explicit METHOD=NONE reset.
        var edits: [(Substring, URL?)] = []

        mutating func require(_ expected: Kind) throws {
            guard kind == nil || kind == expected else { throw invalid }
            kind = expected
        }

        mutating func reference(_ raw: Substring) throws {
            guard edits.count < 10_000, raw.utf8.count <= 8192 else { throw oversized }
            guard !raw.isEmpty, !raw.hasPrefix("//"), !raw.contains("\\"), !raw.contains("#"),
                  let parts = URLComponents(string: String(raw), encodingInvalidCharacters: false),
                  parts.scheme == nil || parts.host != nil,
                  let url = parts.url(relativeTo: base)?.absoluteURL,
                  HostValidator.sameOrigin(url, base) else { throw unsafeReference }
            try validator.validate(url)
            referenceBytes += url.absoluteString.utf8.count
            guard referenceBytes <= 8 * 1024 * 1024 else { throw oversized }
            edits.append((raw, url))
        }

        mutating func consume(_ line: Substring) throws {
            guard line.first == "#" else {
                guard pending != nil, !ended else { throw invalid }
                try reference(line)
                pending = nil
                needsSegment = false
                hasEntry = true
                return
            }
            guard line.prefix(4).uppercased() == "#EXT" else { return } // ordinary comment
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let tag = pair[0]
            let value: Substring = pair.count == 2 ? pair[1] : ""
            guard !ended, pending != .master else { throw invalid }
            switch tag {
            case "#EXT-X-KEY", "#EXT-X-SESSION-KEY":
                guard line == "#EXT-X-KEY:METHOD=NONE" else {
                    throw AppError.unsupportedMedia(reason: "中继不支持 HLS 密钥或 DRM")
                }
                try require(.media)
                guard edits.count < 10_000 else { throw oversized }
                edits.append((line, nil))
            case "#EXT-X-CONTENT-STEERING", "#EXT-X-DEFINE":
                throw AppError.unsupportedMedia(reason: "中继不支持内容导向或变量替换")
            case "#EXTINF":
                try require(.media)
                guard pending == nil, let comma = value.firstIndex(of: ","),
                      value[..<comma].utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
                      let duration = Double(value[..<comma]), duration.isFinite else { throw invalid }
                pending = .media
            case "#EXT-X-STREAM-INF":
                try require(.master)
                let fields = try attributes(value)
                guard let bandwidth = fields["BANDWIDTH"], let rate = UInt64(bandwidth), rate > 0 else { throw invalid }
                pending = .master
            case "#EXT-X-MEDIA", "#EXT-X-I-FRAME-STREAM-INF", "#EXT-X-IMAGE-STREAM-INF", "#EXT-X-SESSION-DATA":
                try require(.master)
                let fields = try attributes(value)
                if tag == "#EXT-X-MEDIA" {
                    guard let type = fields["TYPE"], ["AUDIO", "VIDEO", "SUBTITLES", "CLOSED-CAPTIONS"].contains(String(type)),
                          type != "SUBTITLES" || fields["URI"] != nil,
                          type != "CLOSED-CAPTIONS" || fields["URI"] == nil else { throw invalid }
                } else if tag == "#EXT-X-SESSION-DATA" {
                    guard (fields["URI"] == nil) != (fields["VALUE"] == nil) else { throw invalid }
                } else {
                    guard fields["URI"] != nil else { throw invalid }
                    hasEntry = true
                }
            case "#EXT-X-MAP", "#EXT-X-PART", "#EXT-X-PRELOAD-HINT", "#EXT-X-RENDITION-REPORT":
                try require(.media)
                let fields = try attributes(value)
                guard fields["URI"] != nil else { throw invalid }
                if tag == "#EXT-X-MAP" { needsSegment = true }
                if tag == "#EXT-X-PART" { hasEntry = true; needsSegment = false }
            case "#EXT-X-ENDLIST":
                try require(.media)
                guard pair.count == 1, pending == nil, !needsSegment else { throw invalid }
                ended = true
            case "#EXT-X-DISCONTINUITY", "#EXT-X-GAP":
                try require(.media)
                guard pair.count == 1 else { throw invalid }
                needsSegment = true
            case "#EXT-X-BYTERANGE", "#EXT-X-PROGRAM-DATE-TIME", "#EXT-X-BITRATE":
                try require(.media)
                guard !value.isEmpty, !value.contains("=") else { throw invalid }
                if tag == "#EXT-X-BYTERANGE" {
                    let range = value.split(separator: "@", omittingEmptySubsequences: false)
                    guard (1...2).contains(range.count), let length = UInt64(range[0]), length > 0,
                          range.count == 1 || UInt64(range[1]) != nil else { throw invalid }
                }
                needsSegment = true
            case "#EXT-X-INDEPENDENT-SEGMENTS", "#EXT-X-I-FRAMES-ONLY":
                guard pair.count == 1 else { throw invalid }
            case "#EXT-X-VERSION", "#EXT-X-TARGETDURATION", "#EXT-X-MEDIA-SEQUENCE", "#EXT-X-DISCONTINUITY-SEQUENCE":
                if tag != "#EXT-X-VERSION" { try require(.media) }
                guard let number = UInt64(value), number > 0 || tag.hasSuffix("-SEQUENCE") else { throw invalid }
            case "#EXT-X-PLAYLIST-TYPE", "#EXT-X-ALLOW-CACHE":
                try require(.media)
                let valid = tag == "#EXT-X-PLAYLIST-TYPE" ? (value == "VOD" || value == "EVENT") : (value == "YES" || value == "NO")
                guard valid else { throw invalid }
            case "#EXT-X-START", "#EXT-X-DATERANGE", "#EXT-X-PART-INF", "#EXT-X-SERVER-CONTROL", "#EXT-X-SKIP":
                if tag != "#EXT-X-START" { try require(.media) }
                _ = try attributes(value)
            default:
                // Never pass through an unparsed extension that could initiate a separate request.
                throw AppError.unsupportedMedia(reason: "中继不支持此 HLS 标签")
            }
        }

        // Split on commas outside quotes; leave spelling, order and signed query bytes intact.
        mutating func attributes(_ value: Substring) throws -> [Substring: Substring] {
            var quoted = false
            let pairs = value.split(omittingEmptySubsequences: false) { character in
                if character == "\"" { quoted.toggle() }
                return character == "," && !quoted
            }
            guard !quoted, pairs.count <= 128 else { throw invalid }
            var fields: [Substring: Substring] = [:]
            for pair in pairs {
                guard let equal = pair.firstIndex(of: "=") else { throw invalid }
                let name = pair[..<equal]
                let field = pair[pair.index(after: equal)...]
                guard !name.isEmpty, name.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 45 }),
                      fields[name] == nil, !field.isEmpty else { throw invalid }
                let isQuoted = field.first == "\""
                if isQuoted {
                    guard field.count >= 2, field.last == "\"", !field.dropFirst().dropLast().utf8.contains(34) else { throw invalid }
                } else {
                    guard !field.utf8.contains(34), !field.contains(where: \.isWhitespace) else { throw invalid }
                }
                guard name != "X-ASSET-LIST", name != "KEYFORMAT", name != "SERVER-URI" else { throw unsafeReference }
                if name.hasSuffix("URI") {
                    guard isQuoted else { throw unsafeReference }
                    try reference(field.dropFirst().dropLast())
                }
                fields[name] = field
            }
            return fields
        }
    }
}
