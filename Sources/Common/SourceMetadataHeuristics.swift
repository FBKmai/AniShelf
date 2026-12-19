import Foundation

enum SourceMetadataHeuristics: Sendable {
    struct Metadata: Sendable, Equatable {
        let year: Int?
        let seasonNumber: Int?
        let workKind: WorkKind
    }

    static func extract(from vod: MacCMSVodDTO) -> Metadata {
        extract(vodName: vod.vodName, vodRemarks: vod.vodRemarks, vodYear: vod.vodYear, typeName: vod.typeName)
    }

    static func extract(vodName: String, vodRemarks: String? = nil, vodYear: String? = nil,
                        typeName: String? = nil) -> Metadata {
        let fields = [vodName, vodRemarks ?? "", typeName ?? ""]
        let year = ([vodYear ?? ""] + fields).lazy.compactMap { text -> Int? in
            guard let match = text.firstMatch(of: #/(?:^|[^0-9])((?:19|20)[0-9]{2})(?![0-9])/#) else { return nil }
            return Int(match.1)
        }.first
        let season = fields.lazy.compactMap { seasonNumber(in: $0) }.first
        let text = fields.joined(separator: " ")
        let kind: WorkKind
        if text.contains(#/(?i)剧场版|劇場版|电影|電影|\bmovie\b/#) {
            kind = .movie
        } else if text.contains(#/(?i)(?:^|[^a-z])(?:ova|oad)(?![a-z])/#) {
            kind = .ova
        } else if text.contains(#/(?i)特别篇|特別篇|番外|特典|(?:^|[^a-z])(?:sp|special)(?![a-z])/#) {
            kind = .special
        } else if season != nil || text.contains(#/(?i)番剧|番劇|连续剧|連續劇|电视剧|電視劇|(?:^|[^a-z])tv(?![a-z])|[0-9]+\s*[集话話]/#) {
            kind = .tv
        } else {
            kind = .unknown
        }
        return Metadata(year: year, seasonNumber: season, workKind: kind)
    }

    private static func seasonNumber(in text: String) -> Int? {
        if let match = text.firstMatch(of: #/第\s*([一二两兩三四五六七八九十]+)\s*季/#) {
            let digits: [Character: Int] = ["一": 1, "二": 2, "两": 2, "兩": 2, "三": 3, "四": 4,
                                            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
            let parts = match.1.split(separator: "十", omittingEmptySubsequences: false)
            func digit(_ part: Substring) -> Int? {
                guard part.count == 1, let first = part.first else { return nil }
                return digits[first]
            }
            if parts.count == 1 { return digit(parts[0]) }
            guard parts.count == 2,
                  let tens = parts[0].isEmpty ? 1 : digit(parts[0]),
                  let units = parts[1].isEmpty ? 0 : digit(parts[1]) else { return nil }
            return tens * 10 + units
        }
        if let match = text.firstMatch(of: #/第\s*([0-9]{1,3})\s*季/#) {
            return Int(match.1).flatMap { $0 > 0 ? $0 : nil }
        }
        if let match = text.firstMatch(of: #/(?i)(?:^|[^a-z0-9])s(?:eason)?\s*([0-9]{1,3})(?![0-9])/#) {
            return Int(match.1).flatMap { $0 > 0 ? $0 : nil }
        }
        return nil
    }
}
