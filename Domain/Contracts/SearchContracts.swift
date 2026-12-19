import Foundation

protocol AnimeMatching: Sendable {
    func group(_ items: [SourceSearchItem]) -> [AggregatedAnimeGroup]
}

protocol SearchCoordinating: Sendable {
    /// One stream per query. A single source failure is a status update, not a stream failure.
    func search(query: String, queryID: UUID) async -> AsyncStream<SearchEvent>
    func cancel(queryID: UUID) async
}
