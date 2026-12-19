import Foundation

@MainActor
final class PlaybackProgressTracker {
    typealias Writer = @Sendable (PlaybackProgressDTO) async throws -> Void

    private let write: Writer?
    private var pendingWrite: Task<Void, Never>?
    private var latest: [UUID: PlaybackProgressDTO] = [:]
    private var lastSaveTime: TimeInterval?
    var onFailure: ((AppError) -> Void)?

    init(write: Writer?) {
        self.write = write
    }

    static func resumePosition(_ seconds: Double?) -> Double {
        guard let seconds, seconds.isFinite, seconds >= 10 else { return 0 }
        return seconds
    }

    func progress(for episode: LibraryEpisodeDTO) -> PlaybackProgressDTO? {
        latest[episode.id] ?? episode.progress
    }

    /// Measure elapsed playback on the monotonic clock, not media time (rate and seeks vary).
    func start(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lastSaveTime = time
    }

    func isDue(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let lastSaveTime else { return false }
        return time - lastSaveTime >= 5
    }

    @discardableResult
    func save(episode: LibraryEpisodeDTO, assetID: UUID?, position: Double, duration: Double,
              at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> PlaybackProgressDTO {
        lastSaveTime = time
        let length = duration.isFinite ? max(0, duration) : 0
        let seconds = position.isFinite ? max(0, position) : 0
        let clamped = length > 0 ? min(length, seconds) : seconds
        // Preserve the library's key when present; otherwise encode the four-part source identity.
        let key = episode.progress?.episodeKey ?? [episode.sourceID, episode.sourceAnimeID,
            episode.routeID, episode.episodeID].map { "\($0.utf8.count):\($0)" }.joined()
        let snapshot = PlaybackProgressDTO(
            episodeKey: key, workID: episode.workID, episodeID: episode.episodeID, assetID: assetID,
            positionSeconds: clamped, durationSeconds: length,
            isCompleted: length > 0 && clamped / length >= 0.95, lastPlayedAt: Date()
        )
        latest[episode.id] = snapshot
        if let write {
            // A slow periodic write must not overwrite a later seek, pause or stop.
            let previous = pendingWrite
            pendingWrite = Task { [weak self] in
                await previous?.value
                do {
                    try await write(snapshot)
                } catch {
                    self?.onFailure?(.persistenceFailed(reason: "Playback progress"))
                }
            }
        }
        return snapshot
    }

    func waitForPendingWrites() async {
        await pendingWrite?.value
    }
}
