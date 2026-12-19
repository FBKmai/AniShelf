actor MediaResolver: MediaResolving {
    private let registry: SourceRegistry
    private let validator: MediaValidator

    init(registry: SourceRegistry, validator: MediaValidator) {
        self.registry = registry
        self.validator = validator
    }

    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket {
        try Task.checkCancellation()
        guard let provider = await registry.provider(for: episode.sourceID), provider.descriptor.isEnabled else {
            throw AppError.sourceUnavailable(sourceID: episode.sourceID, reason: "Source not registered or disabled")
        }
        let candidate = try await provider.resolve(episode: episode, intent: intent)
        guard candidate.episodeRef.id == episode.id else {
            throw AppError.invalidSourceResponse(sourceID: episode.sourceID, detail: "Unexpected episode ticket")
        }
        let ticket = try await validator.validate(candidate)
        if intent == .offlineDownload, ticket.offlineCapability != .nativeHLS, ticket.offlineCapability != .directFile {
            throw AppError.offlineNotSupported(reason: "No verified offline format")
        }
        return ticket
    }
}
