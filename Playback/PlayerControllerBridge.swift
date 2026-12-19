import AVKit
import SwiftUI

/// The scene/composition root owns the session. Folding can replace this entire bridge.
@MainActor
struct PlayerControllerBridge: UIViewControllerRepresentable {
    let session: PlaybackSession

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.videoGravity = .resizeAspect
        bind(controller)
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
