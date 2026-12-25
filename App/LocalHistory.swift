import Foundation
import Observation

/// Only stable catalog IDs are retained. Resolve a new ticket for every online resume.
struct RecentStream: Codable, Identifiable, Equatable, Hashable, Sendable {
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

private struct WatchHistoryArchive: Codable, Sendable {
    let version: Int
    let streams: [RecentStream]
    let episodeProgress: [String: EpisodeWatchProgress]
}

@MainActor @Observable
final class LocalHistory {
    private let defaults: UserDefaults?
    private let fileURL: URL?
    private static let searchKey = "recentSearches.v1"
    private static let watchKey = "recentStreams.v1"
    private static let maxStreams = 200
    private static let maxEpisodeProgress = 1000
    private(set) var searches: [String]
    private(set) var streams: [RecentStream]
    private(set) var episodeProgress: [String: EpisodeWatchProgress]

    init(defaults: UserDefaults? = nil, fileURL: URL? = nil) {
        self.defaults = defaults
        self.fileURL = fileURL
        self.searches = defaults?.stringArray(forKey: Self.searchKey) ?? []

        let initialStreams: [RecentStream]
        let initialProgress: [String: EpisodeWatchProgress]
        let shouldPersistMigrated: Bool
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let archive = try? JSONDecoder().decode(WatchHistoryArchive.self, from: data) {
            initialStreams = Array(archive.streams.prefix(Self.maxStreams))
            initialProgress = Self.prunedProgress(archive.episodeProgress)
            shouldPersistMigrated = false
        } else {
            let legacy = defaults?.data(forKey: Self.watchKey)
                .flatMap { try? JSONDecoder().decode([RecentStream].self, from: $0) } ?? []
            initialStreams = Array(legacy.prefix(Self.maxStreams))
            var seeded: [String: EpisodeWatchProgress] = [:]
            for entry in initialStreams {
                let key = Self.episodeProgressKey(
                    sourceID: entry.sourceID,
                    sourceAnimeID: entry.sourceAnimeID,
                    routeID: entry.routeID,
                    episodeID: entry.episodeID
                )
                seeded[key] = EpisodeWatchProgress(
                    position: entry.position,
                    duration: entry.duration,
                    watchedAt: entry.watchedAt
                )
            }
            initialProgress = Self.prunedProgress(seeded)
            shouldPersistMigrated = fileURL != nil && !initialStreams.isEmpty
        }
        self.streams = initialStreams
        self.episodeProgress = initialProgress
        if shouldPersistMigrated {
            persistStreams()
        }
    }

    static func episodeProgressKey(sourceID: String, sourceAnimeID: String, routeID: String, episodeID: String) -> String {
        "\(sourceID)::\(sourceAnimeID)::\(routeID)::\(episodeID)"
    }

    func progress(sourceID: String, sourceAnimeID: String, routeID: String, episodeID: String) -> EpisodeWatchProgress? {
        episodeProgress[Self.episodeProgressKey(
            sourceID: sourceID,
            sourceAnimeID: sourceAnimeID,
            routeID: routeID,
            episodeID: episodeID
        )]
    }

    func progress(for episode: SourceEpisodeReference) -> EpisodeWatchProgress? {
        progress(
            sourceID: episode.sourceID,
            sourceAnimeID: episode.sourceAnimeID,
            routeID: episode.routeID,
            episodeID: episode.episodeID
        )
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
        let now = Date()
        let entry = RecentStream(sourceID: episode.sourceID, sourceAnimeID: episode.sourceAnimeID, title: title,
                                 routeID: episode.routeID, episodeID: episode.episodeID, episodeTitle: episode.playerTitle,
                                 position: position, duration: duration, watchedAt: now)
        streams.removeAll { $0.id == entry.id }
        streams.insert(entry, at: 0)
        if streams.count > Self.maxStreams {
            streams = Array(streams.prefix(Self.maxStreams))
        }
        let key = Self.episodeProgressKey(
            sourceID: episode.sourceID,
            sourceAnimeID: episode.sourceAnimeID,
            routeID: episode.routeID,
            episodeID: episode.episodeID
        )
        episodeProgress[key] = EpisodeWatchProgress(position: position, duration: duration, watchedAt: now)
        if episodeProgress.count > Self.maxEpisodeProgress {
            episodeProgress = Self.prunedProgress(episodeProgress)
        }
        persistStreams()
    }

    func removeStream(_ entry: RecentStream) {
        streams.removeAll { $0.id == entry.id }
        persistStreams()
    }

    func clearAllStreams() {
        streams.removeAll()
        episodeProgress.removeAll()
        persistStreams()
    }

    private static func prunedProgress(_ map: [String: EpisodeWatchProgress]) -> [String: EpisodeWatchProgress] {
        guard map.count > maxEpisodeProgress else { return map }
        let kept = map.sorted { $0.value.watchedAt > $1.value.watchedAt }.prefix(maxEpisodeProgress)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }

    private func persistStreams() {
        if let fileURL {
            do {
                let directory = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let archive = WatchHistoryArchive(version: 1, streams: streams, episodeProgress: episodeProgress)
                let data = try JSONEncoder().encode(archive)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                // Keep in-memory state if disk write fails transiently.
            }
        }
        if let defaults {
            let legacySlice = Array(streams.prefix(30))
            if let data = try? JSONEncoder().encode(legacySlice) {
                defaults.set(data, forKey: Self.watchKey)
            }
        }
    }
}
