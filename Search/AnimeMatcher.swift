import Foundation

struct AnimeMatcher: AnimeMatching {
    private let canonicalNames: [String: String]
    // Keyed by SourceSearchItem.id, never by URL or by an unscoped sourceAnimeID.
    private let manualOverrides: [[String]: String]

    init(aliases: [String: [String]]? = nil, manualOverrides: [[String]: String] = [:]) {
        let table = aliases ?? Self.bundledAliases
        var names: [String: String] = [:]
        for title in table.keys.sorted() {
            for alias in [title] + (table[title] ?? []) {
                let key = TitleNormalizer.normalize(alias).baseTitle
                if !key.isEmpty { names[key] = title }
            }
        }
        canonicalNames = names
        self.manualOverrides = manualOverrides
    }

    private static let bundledAliases: [String: [String]] = {
        guard let url = Bundle.main.url(forResource: "AnimeAliases", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let aliases = try? JSONDecoder().decode([String: [String]].self, from: data)
        else { return [:] }
        return aliases
    }()

    func group(_ items: [SourceSearchItem]) -> [AggregatedAnimeGroup] {
        var buckets: [Bucket] = []
        var seen = Set<SourceSearchItem.ID>()
        for item in items where seen.insert(item.id).inserted {
            let entry = Entry(item, names: canonicalNames, manualID: manualOverrides[item.id])
            // Prefer an exact primary title to a weaker alternate-title match.
            let index = buckets.firstIndex { $0.accepts(entry, primaryOnly: true) }
                ?? buckets.firstIndex { $0.accepts(entry, primaryOnly: false) }
            if let index {
                buckets[index].append(entry)
            } else {
                buckets.append(Bucket(entry))
            }
        }
        return buckets.map { $0.result }
    }

    private struct Entry {
        let item: SourceSearchItem
        let manualID: String?
        let primary: String
        let keys: Set<String>
        let season: Int?
        let year: Int?
        let kind: WorkKind
        let ambiguous: Bool

        init(_ item: SourceSearchItem, names: [String: String], manualID: String?) {
            self.item = item
            self.manualID = manualID
            let info = TitleNormalizer.normalize(item.title)
            let alternates = item.alternateTitles.map(TitleNormalizer.normalize)
            primary = names[info.baseTitle] ?? info.baseTitle
            keys = Set(([info] + alternates).map { names[$0.baseTitle] ?? $0.baseTitle }).subtracting([""])

            let titles = [info] + alternates
            let seasons = Set(([item.seasonNumber] + titles.map(\.seasonNumber)).compactMap { $0 })
            let years = Set(([item.year] + titles.map(\.year)).compactMap { $0 })
            let kinds = Set(([item.workKind] + titles.map(\.workKind)).filter { $0 != .unknown })
            season = item.seasonNumber ?? info.seasonNumber ?? seasons.min()
            year = item.year ?? info.year ?? years.min()
            kind = item.workKind != .unknown ? item.workKind : (kinds.count == 1 ? kinds.first ?? .unknown : info.workKind)
            ambiguous = seasons.count > 1 || years.count > 1 || kinds.count > 1
                || titles.contains(where: \.hasConflictingMetadata)
        }
    }

    private struct Bucket {
        let first: Entry
        var commonKeys: Set<String>
        var season: Int?
        var year: Int?
        var kind: WorkKind
        var matches: [SourceSearchItem]
        var confidence: MatchConfidence

        init(_ entry: Entry) {
            first = entry
            commonKeys = entry.keys
            season = entry.season
            year = entry.year
            kind = entry.kind
            matches = [entry.item]
            confidence = entry.manualID == nil ? .low : .manual
        }

        func accepts(_ entry: Entry, primaryOnly: Bool) -> Bool {
            // Only explicit membership in the same manual group bypasses conflict checks.
            if first.manualID != nil || entry.manualID != nil { return first.manualID == entry.manualID }
            guard !first.ambiguous, !entry.ambiguous else { return false }
            if let season, let other = entry.season, season != other { return false }
            if let year, let other = entry.year, year != other { return false }
            if kind != .unknown && entry.kind != .unknown && kind != entry.kind { return false }
            if primaryOnly { return entry.primary == first.primary && commonKeys.contains(entry.primary) }
            return !commonKeys.isDisjoint(with: entry.keys)
        }

        mutating func append(_ entry: Entry) {
            matches.append(entry.item)
            if confidence != .manual {
                // A missing season/kind or a chain of alternate titles must not bridge incompatible works.
                commonKeys.formIntersection(entry.keys)
                if confidence != .medium {
                    confidence = entry.primary == first.primary && commonKeys.contains(entry.primary) ? .high : .medium
                }
            }
            season = season ?? entry.season
            year = year ?? entry.year
            if kind == .unknown { kind = entry.kind }
        }

        var result: AggregatedAnimeGroup {
            let title = first.item.title
            var seen = Set([title])
            let aliases = matches.flatMap { [$0.title] + $0.alternateTitles }.filter { seen.insert($0).inserted }
            // Anchor the ID to the first match: later streamed metadata cannot change it.
            let ref = first.item.reference
            let id = "source:\(ref.sourceID.utf8.count):\(ref.sourceID):\(ref.sourceAnimeID)"
            return AggregatedAnimeGroup(
                canonicalID: first.manualID ?? id, primaryTitle: title, aliases: aliases,
                coverURL: matches.lazy.compactMap(\.coverURL).first,
                year: year, seasonNumber: season, workKind: kind,
                confidence: confidence, matches: matches
            )
        }
    }
}
