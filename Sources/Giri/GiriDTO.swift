import Foundation

/// Giri wraps both endpoints in `info`; only get_list adds a `rows` level.
struct GiriDTO: Decodable, Sendable {
    struct Response<Info: Decodable & Sendable>: Decodable, Sendable {
        let info: Info
    }

    struct List: Decodable, Sendable {
        let rows: [GiriDTO]
        let total: Int?

        private enum CodingKeys: String, CodingKey { case rows, total }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            rows = try fields.decode([GiriDTO].self, forKey: .rows)
            total = try fields.macCMSInt(.total)
        }
    }

    let vod: MacCMSVodDTO
    let blurb: String?

    private enum CodingKeys: String, CodingKey { case blurb = "vod_blurb" }

    init(from decoder: Decoder) throws {
        vod = try MacCMSVodDTO(from: decoder)
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        blurb = try fields.decodeIfPresent(String.self, forKey: .blurb)
        guard !vod.vodName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Missing VOD title"))
        }
    }

    func searchItem(for source: SourceDescriptor) -> SourceSearchItem {
        let metadata = SourceMetadataHeuristics.extract(from: vod)
        let reference = SourceAnimeReference(sourceID: source.id, sourceAnimeID: vod.vodID, detailURL: nil)
        return SourceSearchItem(reference: reference, title: vod.vodName, alternateTitles: [],
                                coverURL: SourceURLBuilder.coverURL(vod.vodPic, for: source),
                                year: metadata.year, seasonNumber: metadata.seasonNumber, workKind: metadata.workKind,
                                remarks: vod.vodRemarks, episodeCountHint: nil)
    }

    func detail(for source: SourceDescriptor, reference: SourceAnimeReference) -> SourceAnimeDetail {
        let item = searchItem(for: source)
        let synopsis = SourceURLBuilder.plainText(from: vod.vodContent) ?? SourceURLBuilder.plainText(from: blurb)
        return SourceAnimeDetail(reference: reference, title: item.title, alternateTitles: item.alternateTitles,
                                 synopsis: synopsis, coverURL: item.coverURL, year: item.year,
                                 seasonNumber: item.seasonNumber, workKind: item.workKind,
                                 routes: vod.playlist(sourceID: source.id).routes)
    }
}
