import Foundation

enum WatchlistStatus: String, Codable, CaseIterable, Sendable, Identifiable {
    case watching
    case planToWatch
    case completed

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .watching: "在追"
        case .planToWatch: "想看"
        case .completed: "已看完"
        }
    }

    var systemImage: String {
        switch self {
        case .watching: "play.tv"
        case .planToWatch: "bookmark"
        case .completed: "checkmark.circle"
        }
    }
}

struct WatchlistItem: Codable, Identifiable, Equatable, Hashable, Sendable {
    let canonicalID: String
    let sourceID: String
    let sourceAnimeID: String
    let detailURL: URL?
    var title: String
    var coverURL: URL?
    var year: Int?
    var seasonNumber: Int?
    var remarks: String?
    var status: WatchlistStatus
    let addedAt: Date
    var updatedAt: Date

    var id: [String] { [sourceID, sourceAnimeID] }

    var reference: SourceAnimeReference {
        SourceAnimeReference(sourceID: sourceID, sourceAnimeID: sourceAnimeID, detailURL: detailURL)
    }

    init(
        canonicalID: String,
        sourceID: String,
        sourceAnimeID: String,
        detailURL: URL? = nil,
        title: String,
        coverURL: URL? = nil,
        year: Int? = nil,
        seasonNumber: Int? = nil,
        remarks: String? = nil,
        status: WatchlistStatus = .watching,
        addedAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.canonicalID = canonicalID
        self.sourceID = sourceID
        self.sourceAnimeID = sourceAnimeID
        self.detailURL = detailURL
        self.title = title
        self.coverURL = coverURL
        self.year = year
        self.seasonNumber = seasonNumber
        self.remarks = remarks
        self.status = status
        self.addedAt = addedAt
        self.updatedAt = updatedAt
    }
}

struct EpisodeWatchProgress: Codable, Equatable, Hashable, Sendable {
    let position: Double
    let duration: Double
    let watchedAt: Date

    var fraction: Double {
        guard duration.isFinite, duration > 0, position.isFinite else { return 0 }
        return min(1, max(0, position / duration))
    }

    var isCompleted: Bool {
        guard duration.isFinite, duration > 0, position.isFinite else { return false }
        return position >= duration - 1 || fraction >= 0.95
    }

    var resumeAt: Double {
        guard position.isFinite, position > 0 else { return 0 }
        return isCompleted ? 0 : position
    }
}
