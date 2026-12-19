protocol SourceProvider: Sendable {
    var descriptor: SourceDescriptor { get }
    func search(query: String, cursor: SearchCursor?) async throws -> SearchPage
    func detail(reference: SourceAnimeReference) async throws -> SourceAnimeDetail
    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket
}
