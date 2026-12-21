import Foundation
import Observation

/// Only stable catalog IDs are retained. Resolve a new ticket for every online resume.
struct RecentStream: Codable, Identifiable, Equatable {
    let sourceID: String
    let sourceAnimeID: String
    let title: String
    let routeID: String
    let episodeID: String
    let episodeTitle: String
    let position: Double
    let duration: Double
    let watchedAt: Date
    var id: [String] { [sourceID, sourceAnimeID] }
    var completed: Bool { duration > 0 && position >= duration - 1 }
    var resumeAt: Double { completed ? 0 : position }

    func matches(_ episode: LibraryEpisodeDTO) -> Bool {
        id == [episode.sourceID, episode.sourceAnimeID] && routeID == episode.routeID && episodeID == episode.episodeID
    }
}

@MainActor @Observable
final class LocalHistory {
    private let defaults: UserDefaults?
    private static let searchKey = "recentSearches.v1"
    private static let watchKey = "recentStreams.v1"
    private(set) var searches: [String]
    private(set) var streams: [RecentStream]

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        searches = defaults?.stringArray(forKey: Self.searchKey) ?? []
        streams = defaults?.data(forKey: Self.watchKey).flatMap { try? JSONDecoder().decode([RecentStream].self, from: $0) } ?? []
    }

    func remember(_ query: String) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 200, searches.first != text else { return }
        searches.removeAll { $0.caseInsensitiveCompare(text) == .orderedSame }
        searches.insert(text, at: 0)
        searches = Array(searches.prefix(20))
        defaults?.set(searches, forKey: Self.searchKey)
    }

    func removeSearch(_ query: String? = nil) {
        searches.removeAll { query == nil || $0 == query }
        defaults?.set(searches, forKey: Self.searchKey)
    }

    func record(_ episode: LibraryEpisodeDTO, title: String, position: Double, duration: Double) {
        guard position.isFinite, position >= 1, duration.isFinite, duration >= 0,
              (try? PersistenceMetadata.validate(episode.sourceID, episode.sourceAnimeID, episode.routeID,
                                                  episode.episodeID, title, episode.title)) != nil else { return }
        let entry = RecentStream(sourceID: episode.sourceID, sourceAnimeID: episode.sourceAnimeID, title: title,
                                 routeID: episode.routeID, episodeID: episode.episodeID, episodeTitle: episode.playerTitle,
                                 position: position, duration: duration, watchedAt: Date())
        streams.removeAll { $0.id == entry.id }
        streams.insert(entry, at: 0)
        streams = Array(streams.prefix(30))
        persistStreams()
    }

    func removeStream(_ entry: RecentStream) {
        streams.removeAll { $0.id == entry.id }
        persistStreams()
    }

    private func persistStreams() {
        if let data = try? JSONEncoder().encode(streams) { defaults?.set(data, forKey: Self.watchKey) }
    }
}
