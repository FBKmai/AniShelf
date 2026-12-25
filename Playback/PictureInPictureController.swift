import AVFoundation
import AVKit
import Combine
import Observation

/// Manages AVPictureInPictureController lifecycle on the main actor without relying on
/// AVPlayerViewController's built-in controls.
@MainActor
@Observable
final class PictureInPictureController {
    private(set) var isPossible = false
    private(set) var isActive = false
    private(set) var isStarting = false

    var autoStartFromInline: Bool = false {
        didSet {
            controller?.canStartPictureInPictureAutomaticallyFromInline = autoStartFromInline
        }
    }

    @ObservationIgnored var onRestoreUserInterface: (@MainActor () -> Void)?
    @ObservationIgnored var onStateChanged: (@MainActor (Bool) -> Void)?

    @ObservationIgnored private var controller: AVPictureInPictureController?
    @ObservationIgnored private weak var attachedLayer: AVPlayerLayer?
    @ObservationIgnored private var possibleObservation: AnyCancellable?
    @ObservationIgnored private var delegateProxy: DelegateProxy?

    init() {
        delegateProxy = DelegateProxy(owner: self)
    }

    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    func attach(to playerLayer: AVPlayerLayer) {
        guard Self.isSupported else {
            isPossible = false
            return
        }
        if attachedLayer === playerLayer, let existing = controller {
            existing.canStartPictureInPictureAutomaticallyFromInline = autoStartFromInline
            isPossible = existing.isPictureInPicturePossible
            return
        }
        if isActive || isStarting {
            return
        }
        detach()
        guard let pip = AVPictureInPictureController(playerLayer: playerLayer) else {
            isPossible = false
            return
        }
        attachedLayer = playerLayer
        pip.delegate = delegateProxy
        pip.canStartPictureInPictureAutomaticallyFromInline = autoStartFromInline
        controller = pip
        isPossible = pip.isPictureInPicturePossible
        possibleObservation = pip.publisher(for: \.isPictureInPicturePossible)
            .sink { @Sendable [weak self] possible in
                Task { @MainActor in
                    self?.isPossible = possible
                }
            }
    }

    func toggle() {
        if isActive {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard let controller, controller.isPictureInPicturePossible, !isActive, !isStarting else { return }
        isStarting = true
        controller.startPictureInPicture()
    }

    func stop() {
        guard let controller, isActive else { return }
        controller.stopPictureInPicture()
    }

    func detach() {
        possibleObservation?.cancel()
        possibleObservation = nil
        if let controller {
            if controller.isPictureInPictureActive {
                controller.stopPictureInPicture()
            }
            controller.delegate = nil
        }
        controller = nil
        attachedLayer = nil
        isPossible = false
        isStarting = false
        if isActive {
            isActive = false
            onStateChanged?(false)
        }
    }

    fileprivate func handleWillStart() {
        isStarting = true
    }

    fileprivate func handleDidStart() {
        isStarting = false
        isActive = true
        DeviceLog.shared.record(.pipStarted)
        onStateChanged?(true)
    }

    fileprivate func handleFailedToStart() {
        isStarting = false
        isActive = false
        onStateChanged?(false)
    }

    fileprivate func handleWillStop() {
        isStarting = false
    }

    fileprivate func handleDidStop() {
        isStarting = false
        isActive = false
        DeviceLog.shared.record(.pipStopped)
        onStateChanged?(false)
    }

    fileprivate func handleRestoreUserInterface() {
        onRestoreUserInterface?()
    }
}

@MainActor
private final class DelegateProxy: NSObject, AVPictureInPictureControllerDelegate {
    private weak var owner: PictureInPictureController?

    init(owner: PictureInPictureController) {
        self.owner = owner
        super.init()
    }

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.owner?.handleWillStart()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.owner?.handleDidStart()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: any Error
    ) {
        Task { @MainActor in
            self.owner?.handleFailedToStart()
        }
    }

    nonisolated func pictureInPictureControllerWillStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.owner?.handleWillStop()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.owner?.handleDidStop()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        MainActor.assumeIsolated {
            self.owner?.handleRestoreUserInterface()
        }
        completionHandler(true)
    }
}
