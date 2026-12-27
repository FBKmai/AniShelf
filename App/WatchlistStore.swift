import Foundation
import Observation

/// Persistent watchlist ("追番/收藏") stored as an atomic JSON file outside SwiftData.
/// Pass `fileURL: nil` for isolated in-memory testing.
@MainActor
@Observable
final class WatchlistStore {
    private let fileURL: URL?
    private(set) var items: [WatchlistItem]

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([WatchlistItem].self, from: data) {
            items = decoded.compactMap(Self.sanitized).sorted { $0.updatedAt > $1.updatedAt }
        } else {
            items = []
        }
    }

    func contains(sourceID: String, sourceAnimeID: String) -> Bool {
        item(sourceID: sourceID, sourceAnimeID: sourceAnimeID) != nil
    }

    func contains(canonicalID: String) -> Bool {
        item(canonicalID: canonicalID) != nil
    }

    func item(sourceID: String, sourceAnimeID: String) -> WatchlistItem? {
        items.first { $0.sourceID == sourceID && $0.sourceAnimeID == sourceAnimeID }
    }

    func item(canonicalID: String) -> WatchlistItem? {
        items.first { $0.canonicalID == canonicalID }
    }

    /// Toggles membership for the item's `[sourceID, sourceAnimeID]` identity.
    /// Returns `true` if the item is now in the watchlist, `false` if removed.
    @discardableResult
    func toggle(_ item: WatchlistItem) -> Bool {
        if contains(sourceID: item.sourceID, sourceAnimeID: item.sourceAnimeID) {
            remove(sourceID: item.sourceID, sourceAnimeID: item.sourceAnimeID)
            return false
        }
        upsert(item)
        return contains(sourceID: item.sourceID, sourceAnimeID: item.sourceAnimeID)
    }

    func upsert(_ item: WatchlistItem) {
        guard var clean = Self.sanitized(item) else { return }
        let now = Date()
        if let existing = self.item(sourceID: clean.sourceID, sourceAnimeID: clean.sourceAnimeID) {
            clean = WatchlistItem(
                canonicalID: clean.canonicalID,
                sourceID: clean.sourceID,
                sourceAnimeID: clean.sourceAnimeID,
                detailURL: clean.detailURL ?? existing.detailURL,
                title: clean.title,
                coverURL: clean.coverURL ?? existing.coverURL,
                year: clean.year ?? existing.year,
                seasonNumber: clean.seasonNumber ?? existing.seasonNumber,
                remarks: clean.remarks ?? existing.remarks,
                status: clean.status,
                addedAt: existing.addedAt,
                updatedAt: now
            )
            items.removeAll { $0.id == clean.id }
        } else {
            clean.updatedAt = now
        }
        items.insert(clean, at: 0)
        persist()
    }

    /// Repair a missing or rotated poster when the user opens an existing favorite.
    /// A metadata refresh is not a user edit: preserve watch status and sort order.
    func refreshPoster(for reference: SourceAnimeReference, url: URL?) {
        guard let url = PersistenceMetadata.cover(url),
              let index = items.firstIndex(where: { $0.id == reference.id }),
              items[index].coverURL != url else { return }
        items[index].coverURL = url
        persist()
    }

    func setStatus(_ status: WatchlistStatus, sourceID: String, sourceAnimeID: String) {
        guard let index = items.firstIndex(where: { $0.sourceID == sourceID && $0.sourceAnimeID == sourceAnimeID }) else {
            return
        }
        var updated = items[index]
        updated.status = status
        updated.updatedAt = Date()
        items.remove(at: index)
        items.insert(updated, at: 0)
        persist()
    }

    func remove(sourceID: String, sourceAnimeID: String) {
        let before = items.count
        items.removeAll { $0.sourceID == sourceID && $0.sourceAnimeID == sourceAnimeID }
        if items.count != before { persist() }
    }

    func clearAll() {
        guard !items.isEmpty else { return }
        items.removeAll()
        persist()
    }

    private static func sanitized(_ item: WatchlistItem) -> WatchlistItem? {
        let trimmedTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !item.canonicalID.isEmpty, !item.sourceID.isEmpty, !item.sourceAnimeID.isEmpty,
              !trimmedTitle.isEmpty else { return nil }
        do {
            try PersistenceMetadata.validate(item.canonicalID, item.sourceID, item.sourceAnimeID, trimmedTitle)
            if let remarks = item.remarks {
                try PersistenceMetadata.validate(remarks)
            }
        } catch {
            return nil
        }
        return WatchlistItem(
            canonicalID: item.canonicalID,
            sourceID: item.sourceID,
            sourceAnimeID: item.sourceAnimeID,
            detailURL: PersistenceMetadata.cover(item.detailURL),
            title: trimmedTitle,
            coverURL: PersistenceMetadata.cover(item.coverURL),
            year: item.year,
            seasonNumber: item.seasonNumber,
            remarks: item.remarks,
            status: item.status,
            addedAt: item.addedAt,
            updatedAt: item.updatedAt
        )
    }

    private func persist() {
        guard let fileURL else { return }
        do {
            let directory = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            return
        }
    }
}
