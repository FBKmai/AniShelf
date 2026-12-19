import Foundation

struct NormalizedTitleInfo: Sendable, Equatable {
    let baseTitle: String
    let seasonNumber: Int?
    let workKind: WorkKind
    let year: Int?
    let hasConflictingMetadata: Bool
}

enum TitleNormalizer {
    // Keep Latin markers out of words such as SPY, Moviegoer and Hawaii.
    private static let marker = [
        #"第\s*[0-9零〇一二两三四五六七八九十]+\s*季"#,
        #"(?<![a-z0-9])(?:season|s)\s*[0-9]{1,2}(?![a-z0-9])"#,
        #"(?<![a-z0-9])(?:ii|iii|iv|vi|vii|viii|ix)(?![a-z0-9])"#,
        #"剧场版|电影版|特别篇|总集篇"#,
        #"(?<![a-z0-9])(?:movie|ova|oad|sp|tv)(?![a-z0-9])(?:版)?"#,
        #"(?<![0-9])(?:19|20)[0-9]{2}(?![0-9])年?"#
    ].joined(separator: "|")

    private static let roman = ["ii": 2, "iii": 3, "iv": 4, "vi": 6, "vii": 7, "viii": 8, "ix": 9]

    private static func fold(_ text: String) -> String {
        let nfkc = text.precomposedStringWithCompatibilityMapping.lowercased()
        return nfkc.applyingTransform(StringTransform(rawValue: "Traditional-Simplified"), reverse: false) ?? nfkc
    }

    private static func compact(_ text: String) -> String {
        text.filter { $0.isLetter || $0.isNumber }
    }

    // Unlike the matching key, a cache key must retain season, kind and year.
    static func normalizedQuery(_ query: String) -> String {
        compact(fold(query))
    }

    static func normalize(_ title: String) -> NormalizedTitleInfo {
        var text = fold(title)
        var seasons = Set<Int>()
        var kinds = Set<WorkKind>()
        var years = Set<Int>()
        while let range = text.range(of: marker, options: .regularExpression) {
            let token = compact(String(text[range]))
            text.replaceSubrange(range, with: " ")
            switch token {
            case "tv", "tv版": kinds.insert(.tv)
            case "剧场版", "电影版", "movie", "movie版": kinds.insert(.movie)
            case "ova", "oad", "ova版", "oad版": kinds.insert(.ova)
            case "sp", "sp版", "特别篇", "总集篇": kinds.insert(.special)
            default:
                if token.first?.isNumber == true, let year = Int(token.prefix(4)) {
                    years.insert(year)
                } else if let season = seasonNumber(token) {
                    seasons.insert(season)
                }
            }
        }
        let base = compact(text)
        // A title such as “86” or “1984” must still have a nonempty matching key.
        return NormalizedTitleInfo(
            baseTitle: base.isEmpty ? normalizedQuery(title) : base, seasonNumber: seasons.min(),
            workKind: kinds.count == 1 ? (kinds.first ?? .unknown) : .unknown, year: years.min(),
            hasConflictingMetadata: seasons.count > 1 || kinds.count > 1 || years.count > 1
        )
    }

    private static func seasonNumber(_ token: String) -> Int? {
        if let number = roman[token] { return number }
        let digits = token.filter { $0.isNumber && $0.isASCII }
        if let number = Int(digits) { return number }
        let chinese = token.dropFirst().dropLast()
        if let ten = chinese.firstIndex(of: "十") {
            let tens = chinese[..<ten].first?.wholeNumberValue ?? 1
            let ones = chinese[chinese.index(after: ten)...].first?.wholeNumberValue ?? 0
            return tens * 10 + ones
        }
        if chinese == "两" { return 2 }
        return chinese.first?.wholeNumberValue
    }
}
