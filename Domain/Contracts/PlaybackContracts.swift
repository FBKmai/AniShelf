@MainActor
protocol PlaybackControlling: AnyObject, Sendable {
    var isPlaying: Bool { get }
    var positionSeconds: Double { get }
    var durationSeconds: Double { get }
    func play(ticket: MediaTicket) async throws
    func play(asset: OfflineAssetDescriptor, resumeAt seconds: Double?) async throws
    func pause()
    func resume()
    func seek(to seconds: Double) async
    func stop()
}
