import Foundation

enum MacCMSRouteClassifier: Sendable {
    /// Classifies the path only. Neither classification nor player decoding authorizes a request.
    static func classify(_ rawURL: String) -> MediaKind {
        playlistKind(rawURL) ?? .unsupported
    }

    /// Distinguish malformed entries (skip) from valid but unrecognized player endpoints (retain).
    static func playlistKind(_ rawURL: String) -> MediaKind? {
        guard let components = URLComponents(string: rawURL, encodingInvalidCharacters: false),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              components.host?.isEmpty == false, components.user == nil, components.password == nil,
              (1...65535).contains(components.port ?? 443), components.url != nil else { return nil }
        let path = components.percentEncodedPath.lowercased()
        if path.contains("/share/") { return .webOnly }
        if path.hasSuffix(".m3u8") { return .hls }
        if path.hasSuffix(".mp4") { return .mp4 }
        return .unsupported
    }

    /// Reads a JSON assignment, never evaluates JavaScript. Decode exactly one layer so that
    /// signed query values retain their original escapes and literal '+' characters.
    static func playerURL(from html: String) -> String? {
        guard let assignment = html.firstMatch(of: #/(?:^|[^\w$])player_aaaa\s*=\s*/#),
              let data = jsonObject(atStartOf: html[assignment.range.upperBound...]),
              let player = try? JSONDecoder().decode(Player.self, from: data),
              !player.url.isEmpty else { return nil }
        switch player.encrypt {
        case 0: return player.url
        case 1: return player.url.removingPercentEncoding
        case 2:
            guard let bytes = Data(base64Encoded: player.url),
                  let encoded = String(data: bytes, encoding: .utf8) else { return nil }
            return encoded.removingPercentEncoding
        default: return nil
        }
    }

    private struct Player: Decodable, Sendable {
        let url: String
        let encrypt: Int

        enum CodingKeys: String, CodingKey { case url, encrypt }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            url = try fields.decode(String.self, forKey: .url)
            guard let mode = try fields.macCMSInt(.encrypt) else {
                throw DecodingError.dataCorruptedError(forKey: .encrypt, in: fields, debugDescription: "Missing mode")
            }
            encrypt = mode
        }
    }

    // Object boundaries may occur inside nested configuration, strings or escaped quotes.
    private static func jsonObject(atStartOf script: Substring) -> Data? {
        let bytes = script.utf8
        guard bytes.first == 0x7B else { return nil }
        var depth = 0
        var inString = false
        var escaped = false
        for index in bytes.indices {
            let byte = bytes[index]
            if escaped {
                escaped = false
            } else if inString && byte == 0x5C {
                escaped = true
            } else if byte == 0x22 {
                inString.toggle()
            } else if !inString && byte == 0x7B {
                depth += 1
            } else if !inString && byte == 0x7D {
                depth -= 1
                if depth == 0 { return Data(bytes[...index]) }
            }
        }
        return nil
    }
}
