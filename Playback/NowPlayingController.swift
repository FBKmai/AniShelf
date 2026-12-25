import Foundation
import MediaPlayer
import UIKit

/// Publishes metadata to MPNowPlayingInfoCenter and binds MPRemoteCommandCenter actions
/// for Lock Screen, Control Center, Dynamic Island, and Bluetooth/headphone controls.
@MainActor
final class NowPlayingController {
    var onPlay: (@MainActor () -> Void)?
    var onPause: (@MainActor () -> Void)?
    var onTogglePlayPause: (@MainActor () -> Void)?
    var onSeek: (@MainActor (Double) -> Void)?
    var onSkipForward: (@MainActor (Double) -> Void)?
    var onSkipBackward: (@MainActor (Double) -> Void)?
    var onNextTrack: (@MainActor () -> Void)?
    var onPreviousTrack: (@MainActor () -> Void)?
    var onChangeRate: (@MainActor (Float) -> Void)?

    var skipIntervalSeconds: Int = 10 {
        didSet {
            guard isInstalled else { return }
            let interval = NSNumber(value: max(5, skipIntervalSeconds))
            let center = MPRemoteCommandCenter.shared()
            center.skipForwardCommand.preferredIntervals = [interval]
            center.skipBackwardCommand.preferredIntervals = [interval]
        }
    }

    private var isInstalled = false
    private var commandTargets: [(MPRemoteCommand, Any)] = []
    private var cachedArtwork: MPMediaItemArtwork?

    func install() {
        guard !isInstalled else { return }
        isInstalled = true
        let center = MPRemoteCommandCenter.shared()

        let interval = NSNumber(value: max(5, skipIntervalSeconds))
        center.skipForwardCommand.preferredIntervals = [interval]
        center.skipBackwardCommand.preferredIntervals = [interval]
        center.changePlaybackRateCommand.supportedPlaybackRates = [
            0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0
        ].map { NSNumber(value: $0) }

        register(center.playCommand) { [weak self] _ in
            Task { @MainActor in self?.onPlay?() }
            return .success
        }
        register(center.pauseCommand) { [weak self] _ in
            Task { @MainActor in self?.onPause?() }
            return .success
        }
        register(center.togglePlayPauseCommand) { [weak self] _ in
            Task { @MainActor in self?.onTogglePlayPause?() }
            return .success
        }
        register(center.changePlaybackPositionCommand) { [weak self] event in
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor in
                guard let self, let position, position.isFinite else { return }
                self.onSeek?(position)
            }
            return .success
        }
        register(center.skipForwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval
            Task { @MainActor in
                guard let self else { return }
                self.onSkipForward?(interval ?? Double(self.skipIntervalSeconds))
            }
            return .success
        }
        register(center.skipBackwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval
            Task { @MainActor in
                guard let self else { return }
                self.onSkipBackward?(interval ?? Double(self.skipIntervalSeconds))
            }
            return .success
        }
        register(center.nextTrackCommand) { [weak self] _ in
            Task { @MainActor in self?.onNextTrack?() }
            return .success
        }
        register(center.previousTrackCommand) { [weak self] _ in
            Task { @MainActor in self?.onPreviousTrack?() }
            return .success
        }
        register(center.changePlaybackRateCommand) { [weak self] event in
            let rate = (event as? MPChangePlaybackRateCommandEvent)?.playbackRate
            Task { @MainActor in
                guard let self, let rate, rate.isFinite else { return }
                self.onChangeRate?(rate)
            }
            return .success
        }
    }

    func setArtwork(_ image: CGImage?) {
        guard let image else {
            cachedArtwork = nil
            return
        }
        let rendered = UIImage(cgImage: image)
        cachedArtwork = MPMediaItemArtwork(boundsSize: rendered.size) { @Sendable _ in rendered }
    }

    func update(
        title: String,
        workTitle: String?,
        position: Double,
        duration: Double,
        rate: Float,
        isPlaying: Bool,
        hasNext: Bool,
        hasPrevious: Bool
    ) {
        if !isInstalled { install() }
        let center = MPRemoteCommandCenter.shared()
        center.nextTrackCommand.isEnabled = hasNext
        center.previousTrackCommand.isEnabled = hasPrevious

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position.isFinite ? max(0, position) : 0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate)
        ]
        if let workTitle, !workTitle.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = workTitle
        }
        if duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let cachedArtwork {
            info[MPMediaItemPropertyArtwork] = cachedArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func clear() {
        cachedArtwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func tearDown() {
        clear()
        for (command, target) in commandTargets {
            command.removeTarget(target)
        }
        commandTargets.removeAll()
        isInstalled = false
    }

    private func register(
        _ command: MPRemoteCommand,
        handler: @escaping @Sendable (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus
    ) {
        command.isEnabled = true
        let target = command.addTarget(handler: handler)
        commandTargets.append((command, target))
    }
}
