import Foundation

/// Only changes that invalidate a drag belong here, never the ticking playback clock.
struct PlayerScrubContext: Equatable {
    let itemID: ObjectIdentifier
    let stageSize: CGSize
}

struct PlayerScrubPreviewState: Equatable, Sendable {
    let targetSeconds: Double
    let durationSeconds: Double
    let deltaSeconds: Double
    let isCancelling: Bool

    var seekTarget: Double? {
        isCancelling || deltaSeconds == 0 ? nil : targetSeconds
    }
}

/// One immutable anchor per touch. Preview and release use the same mapping, with
/// neither clock drift, accumulated rounding nor velocity-based extrapolation.
struct PlayerScrub: Sendable {
    enum Direction: Equatable { case horizontal, vertical }

    private let origin: Double
    private let duration: Double
    private let secondsPerPoint: Double
    private let cancelDistance: CGFloat

    init?(position: Double, duration: Double, size: CGSize) {
        guard position.isFinite, duration.isFinite, duration > 0,
              size.width.isFinite, size.width > 0, size.height.isFinite, size.height > 0 else { return nil }
        self.origin = min(duration, max(0, position))
        self.duration = duration
        let span = min(duration, min(180, max(60, duration * 0.25)))
        self.secondsPerPoint = span / max(120, Double(size.width))
        self.cancelDistance = min(96, max(44, size.height * 0.2))
    }

    /// Wait for a clear direction before locking the axis for the rest of the pan.
    static func direction(for translation: CGPoint) -> Direction? {
        let x = abs(translation.x), y = abs(translation.y)
        guard x.isFinite, y.isFinite, max(x, y) >= 12 else { return nil }
        if x >= y * 1.2 { return .horizontal }
        if y >= x * 1.2 { return .vertical }
        return nil
    }

    func preview(for translation: CGPoint) -> PlayerScrubPreviewState? {
        guard translation.x.isFinite, translation.y.isFinite else { return nil }
        let target = min(duration, max(0, origin + Double(translation.x) * secondsPerPoint))
        return PlayerScrubPreviewState(
            targetSeconds: target, durationSeconds: duration, deltaSeconds: target - origin,
            isCancelling: abs(translation.y) >= cancelDistance
        )
    }
}
