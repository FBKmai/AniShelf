import AVFoundation
import Combine
import Foundation

/// Activates AVAudioSession on demand for movie playback and handles audio interruptions
/// and output route changes (such as headphone unplugs) without interrupting other apps on launch.
@MainActor
final class PlaybackAudioSessionController {
    var onPauseRequested: (@MainActor () -> Void)?
    var onResumeRequested: (@MainActor () -> Void)?
    var isCurrentlyPlaying: (@MainActor () -> Bool)?

    private var observations = Set<AnyCancellable>()
    private var isActive = false
    private var resumeAfterInterruption = false

    func activate() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            isActive = true
        } catch {
            // Playback still proceeds even if the simulator or host rejects category activation.
        }
        startObservingIfNeeded()
    }

    func deactivate(notifyOthers: Bool = false) {
        observations.removeAll()
        resumeAfterInterruption = false
        guard isActive else { return }
        isActive = false
        let options: AVAudioSession.SetActiveOptions = notifyOthers ? [.notifyOthersOnDeactivation] : []
        try? AVAudioSession.sharedInstance().setActive(false, options: options)
    }

    private func startObservingIfNeeded() {
        guard observations.isEmpty else { return }
        let center = NotificationCenter.default
        center.publisher(for: AVAudioSession.interruptionNotification)
            .sink { @Sendable [weak self] notification in
                let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
                Task { @MainActor in
                    self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw)
                }
            }
            .store(in: &observations)

        center.publisher(for: AVAudioSession.routeChangeNotification)
            .sink { @Sendable [weak self] notification in
                let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                Task { @MainActor in
                    self?.handleRouteChange(reasonRaw: reasonRaw)
                }
            }
            .store(in: &observations)
    }

    private func handleInterruption(typeRaw: UInt?, optionsRaw: UInt?) {
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            resumeAfterInterruption = isCurrentlyPlaying?() ?? false
            DeviceLog.shared.record(.audioInterrupted, code: Int(typeRaw))
            onPauseRequested?()
        case .ended:
            let shouldResume: Bool
            if let optionsRaw {
                shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
            } else {
                shouldResume = false
            }
            let wasPlaying = resumeAfterInterruption
            resumeAfterInterruption = false
            if wasPlaying && shouldResume {
                onResumeRequested?()
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reasonRaw: UInt?) {
        guard let reasonRaw, let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) else { return }
        if reason == .oldDeviceUnavailable {
            onPauseRequested?()
        }
    }
}
