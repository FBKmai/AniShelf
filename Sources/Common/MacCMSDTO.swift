import Foundation

// MacCMS alternates between JSON numbers and strings for the same fields. Preserve leading
// zeros in textual IDs and reject objects/booleans rather than stringifying arbitrary JSON.
extension KeyedDecodingContainer {
    func macCMSString(_ key: Key) throws -> String? {
        guard contains(key), try !decodeNil(forKey: key) else { return nil }
        if let number = try? decode(Int64.self, forKey: key) { return String(number) }
        return try decode(String.self, forKey: key)
    }

    func macCMSInt(_ key: Key) throws -> Int? {
        guard let text = try macCMSString(key)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        guard let value = Int(text) else {
            throw DecodingError.dataCorruptedError(forKey: key, in: self, debugDescription: "Expected integer")
        }
        return value
    }
}

struct MacCMSResponseDTO: Codable, Sendable, Equatable {
    let code: Int?
    let page: Int?
    let pageCount: Int?
    let total: Int?
    let list: [MacCMSVodDTO]

    private enum CodingKeys: String, CodingKey {
        case code, page, total, list
        case pageCount = "pagecount"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        code = try fields.macCMSInt(.code)
        page = try fields.macCMSInt(.page)
        pageCount = try fields.macCMSInt(.pageCount)
        total = try fields.macCMSInt(.total)
        list = try fields.decode([MacCMSVodDTO].self, forKey: .list)
    }
}

struct MacCMSVodDTO: Codable, Sendable, Equatable {
    let vodID: String
    let vodName: String
    let vodPic: String?
    let vodRemarks: String?
    let vodYear: String?
    let typeName: String?
    let vodContent: String?
    let vodPlayFrom: String?
    let vodPlayURL: String?

    private enum CodingKeys: String, CodingKey {
        case vodID = "vod_id", vodName = "vod_name", vodPic = "vod_pic"
        case vodRemarks = "vod_remarks", vodYear = "vod_year", typeName = "type_name"
        case vodContent = "vod_content", vodPlayFrom = "vod_play_from", vodPlayURL = "vod_play_url"
    }

    // ajax/suggest uses short keys; synthesized encoding always emits canonical vod_* keys.
    private enum SuggestKeys: String, CodingKey { case id, name, pic }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let suggest = try decoder.container(keyedBy: SuggestKeys.self)
        guard let id = try fields.macCMSString(.vodID) ?? suggest.macCMSString(.id),
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .vodID, in: fields, debugDescription: "Missing VOD ID")
        }
        vodID = id
        vodName = try fields.decodeIfPresent(String.self, forKey: .vodName) ?? suggest.decode(String.self, forKey: .name)
        vodPic = try fields.decodeIfPresent(String.self, forKey: .vodPic) ?? suggest.decodeIfPresent(String.self, forKey: .pic)
        vodRemarks = try fields.macCMSString(.vodRemarks)
        vodYear = try fields.macCMSString(.vodYear)
        typeName = try fields.decodeIfPresent(String.self, forKey: .typeName)
        vodContent = try fields.decodeIfPresent(String.self, forKey: .vodContent)
        vodPlayFrom = try fields.decodeIfPresent(String.self, forKey: .vodPlayFrom)
        vodPlayURL = try fields.decodeIfPresent(String.self, forKey: .vodPlayURL)
    }

    func playlist(sourceID: String) -> MacCMSPlaylistParser.Result {
        MacCMSPlaylistParser.parse(vodPlayFrom: vodPlayFrom ?? "", vodPlayURL: vodPlayURL ?? "",
                                   reference: SourceAnimeReference(sourceID: sourceID, sourceAnimeID: vodID, detailURL: nil))
    }
}
