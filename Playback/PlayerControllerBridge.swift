import AVKit
import SwiftUI

/// The scene/composition root owns the session. Folding can replace this entire bridge.
@MainActor
struct PlayerControllerBridge: UIViewControllerRepresentable {
    let session: PlaybackSession

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        controller.videoGravity = .resizeAspect
        bind(controller)
        session.displayAttached()
        Task { @MainActor [weak controller] in
            try? await Task.sleep(for: .seconds(3))
            guard let controller, let player = controller.player, let item = player.currentItem else { return }
            DeviceLog.shared.record(controller.isReadyForDisplay ? .videoReady : .videoNotReady,
                                    value: Int64(exactly: player.currentTime().seconds.rounded()),
                                    code: item.status.rawValue, cause: player.timeControlStatus.rawValue)
        }
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        bind(controller)
    }

    func bind(_ controller: AVPlayerViewController) {
        if controller.player !== session.player {
            controller.player = session.player
        }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player = nil
    }
}
