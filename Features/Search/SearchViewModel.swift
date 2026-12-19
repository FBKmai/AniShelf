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

    init(router: SceneRouter, search: any SearchCoordinating) {
        self.router = router
        self.search = search
        let text = router.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || !router.searchResults.isEmpty { submittedQuery = text }
    }

    var searchQuery: String {
        get { router.searchQuery }
        set {
            router.searchQuery = newValue
            synchronizeQuery()
        }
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
        let text = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard force || text != submittedQuery else { return }
        submittedQuery = text
        cancel()
        wasCancelled = false
        sourceStatuses.removeAll()
        router.searchResults = []
        if case .aggregatedGroup(_)? = router.path(for: .search).last {
            router.setPath([], for: .search)
        }
        if router.selectedAggregatedGroupID != nil {
            router.selectedAggregatedGroupID = nil
            preferredReference = nil
            router.selectedDownloadEpisodeIDs.removeAll()
        }
        guard !text.isEmpty else { return }

        // The coordinator debounces. Keep consuming while the compact stack covers the list.
        let id = UUID()
        queryID = id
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
        guard let id = queryID else { return }
        queryID = nil
        wasCancelled = true
        worker?.cancel()
        sourceStatuses.removeAll { $0.state == .querying }
        Task { [search] in await search.cancel(queryID: id) }
    }
}
