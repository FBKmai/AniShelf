import Foundation
import Observation

/// Keep one instance per scene, above both of the shell's navigation destinations.
@MainActor
@Observable
final class SearchViewModel {
    enum ViewMode: Hashable { case aggregated, bySource }

    let router: SceneRouter
    private let search: any SearchCoordinating
    private(set) var sourceStatuses: [SourceSearchStatus] = []
    private(set) var wasCancelled = false
    var viewMode: ViewMode = .aggregated
    private var queryID: UUID?
    private var submittedQuery: String?
    private var preferredReference: SourceAnimeReference?
    @ObservationIgnored private var worker: Task<Void, Never>?

    let history: LocalHistory

    init(router: SceneRouter, search: any SearchCoordinating, history: LocalHistory = LocalHistory()) {
        self.history = history
        self.router = router
        self.search = search
        let text = router.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || !router.searchResults.isEmpty { submittedQuery = text }
    }

    var isSearching: Bool { queryID != nil }
    var groups: [AggregatedAnimeGroup] { router.searchResults }
    var selectedGroup: AggregatedAnimeGroup? {
        groups.first { $0.id == router.selectedAggregatedGroupID }
    }

    // A source may return several editions of the same work. Source ID alone is ambiguous.
    var selectedMatch: SourceSearchItem? {
        guard let matches = selectedGroup?.matches else { return nil }
        let sourceID = router.selectedSourceID
        return matches.first { $0.id == preferredReference?.id && $0.reference.sourceID == sourceID }
            ?? matches.first { $0.reference.sourceID == sourceID } ?? matches.first
    }

    func select(_ group: AggregatedAnimeGroup, match: SourceSearchItem? = nil) {
        guard let target = match ?? (group.id == selectedGroup?.id ? selectedMatch : nil) ?? group.matches.first else { return }
        if group.id != selectedGroup?.id || target.id != selectedMatch?.id {
            router.selectedDownloadEpisodeIDs.removeAll()
            router.selectedRouteID = nil
            router.selectedEpisodeID = nil
        }
        history.remember(router.searchQuery)
        preferredReference = target.reference
        router.selectedSourceID = target.reference.sourceID
        router.selectedAggregatedGroupID = group.id
        router.openDetail(.aggregatedGroup(group.id))
    }

    func sourceName(_ id: String) -> String {
        guard let name = sourceStatuses.first(where: { $0.sourceID == id })?.displayName,
              !name.isEmpty else { return id }
        return name.localizedCaseInsensitiveContains(id) ? name : "\(name) · \(id)"
    }

    func synchronizeQuery(force: Bool = false) {
        let text = router.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard force || text != submittedQuery else { return }
        submittedQuery = text
        // Superseding a request is not a user cancellation. Replace its ID directly
        // so consecutive edits never toggle the UI through stopped/idle states.
        cancelWorker()
        queryID = text.isEmpty ? nil : UUID()
        if wasCancelled { wasCancelled = false }
        if !sourceStatuses.isEmpty { sourceStatuses.removeAll() }
        if !router.searchResults.isEmpty { router.searchResults = [] }
        if case .aggregatedGroup(_)? = router.path(for: .search).last {
            router.setPath([], for: .search)
        }
        if router.selectedAggregatedGroupID != nil {
            router.selectedAggregatedGroupID = nil
            preferredReference = nil
            router.selectedDownloadEpisodeIDs.removeAll()
        }
        guard let id = queryID else { return }

        // The coordinator debounces. Keep consuming while the compact stack covers the list.
        worker = Task { [weak self, search] in
            guard !Task.isCancelled else { return }
            let stream = await search.search(query: text, queryID: id)
            for await event in stream {
                guard !Task.isCancelled, let self, self.queryID == id else { return }
                switch event {
                case .groupsUpdated(let results):
                    self.router.searchResults = results
                case .sourceStatusUpdated(let status):
                    if let index = self.sourceStatuses.firstIndex(where: { $0.id == status.id }) {
                        self.sourceStatuses[index] = status
                    } else {
                        self.sourceStatuses.append(status)
                    }
                case .completed(let completedID):
                    guard completedID == id else { continue }
                    if !self.groups.isEmpty { self.history.remember(text) }
                    self.queryID = nil
                    return
                }
            }
            // An interrupted stream has no completion event and is not a negative result.
            if let self, self.queryID == id {
                self.queryID = nil
                self.wasCancelled = true
                self.sourceStatuses.removeAll { $0.state == .querying }
            }
        }
    }

    func cancel() {
        guard isSearching else { return }
        cancelWorker()
        queryID = nil
        wasCancelled = true
        sourceStatuses.removeAll { $0.state == .querying }
    }

    private func cancelWorker() {
        guard let id = queryID else { return }
        worker?.cancel()
        Task { [search] in await search.cancel(queryID: id) }
    }
}
