protocol MediaResolving: Sendable {
    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket
}
