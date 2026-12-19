import Foundation

actor SearchCache {
    struct Key: Hashable, Sendable {
        let sourceID: String
        let normalizedQuery: String
        let cursor: SearchCursor?
    }

    private struct Entry {
        let page: SearchPage
        let expires: ContinuousClock.Instant
        var lastAccess: UInt64
    }

    private let capacity: Int
    private let ttl: Duration
    private var entries: [Key: Entry] = [:]
    private var access: UInt64 = 0

    init(capacity: Int = 200, ttl: Duration = .seconds(600)) {
        self.capacity = max(0, capacity)
        self.ttl = ttl
    }

    func page(for key: Key, now: ContinuousClock.Instant = ContinuousClock().now) -> SearchPage? {
        guard let entry = entries[key] else { return nil }
        guard entry.expires > now else {
            entries.removeValue(forKey: key)
            return nil
        }
        access += 1
        entries[key]?.lastAccess = access
        return entry.page
    }

    func insert(_ page: SearchPage, for key: Key, now: ContinuousClock.Instant = ContinuousClock().now) {
        guard capacity > 0, ttl > .zero, !Task.isCancelled else { return }
        access += 1
        entries[key] = Entry(page: page, expires: now.advanced(by: ttl), lastAccess: access)
        if entries.count > capacity {
            entries = entries.filter { $0.value.expires > now }
            if entries.count > capacity,
               let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess }) {
                entries.removeValue(forKey: oldest.key)
            }
        }
    }
}
