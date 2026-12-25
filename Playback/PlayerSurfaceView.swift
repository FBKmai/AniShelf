import AVFoundation
import SwiftUI
import UIKit

@MainActor
final class PlayerLayerContainerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
    var onBrightnessTargetReady: (@MainActor (UIScreen?) -> Void)?
    var shouldKeepPlayerOnDismantle: (@MainActor () -> Bool)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onBrightnessTargetReady?(window?.windowScene?.screen)
    }
}

/// Renders an AVPlayer on a dedicated AVPlayerLayer without AVKit's built-in gesture
/// recognizers, supporting custom overlays, PiP, aspect ratios, and Duo fold continuity.
@MainActor
struct PlayerSurfaceView: UIViewRepresentable {
    let player: AVPlayer
    let videoGravity: AVLayerVideoGravity
    var isDetachedForBackground: Bool = false
    var isPictureInPictureActive: @MainActor () -> Bool = { false }
    let onLayerAttached: @MainActor (AVPlayerLayer) -> Void
    let onDisplayAttached: @MainActor () -> Void
    var onBrightnessTargetReady: (@MainActor (UIScreen?) -> Void)? = nil

    func makeUIView(context: Context) -> PlayerLayerContainerView {
        let view = PlayerLayerContainerView(frame: .zero)
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        configure(view)
        if let playerLayer = view.playerLayer {
            onLayerAttached(playerLayer)
        }
        onDisplayAttached()
        Task { @MainActor [weak view] in
            try? await Task.sleep(for: .seconds(3))
            guard let view, let playerLayer = view.playerLayer,
                  let attachedPlayer = playerLayer.player,
                  let item = attachedPlayer.currentItem else { return }
            let seconds = attachedPlayer.currentTime().seconds
            let value = seconds.isFinite ? Int64(exactly: seconds.rounded()) : nil
            DeviceLog.shared.record(
                playerLayer.isReadyForDisplay ? .videoReady : .videoNotReady,
                value: value,
                code: item.status.rawValue,
                cause: attachedPlayer.timeControlStatus.rawValue
            )
        }
        return view
    }

    func updateUIView(_ uiView: PlayerLayerContainerView, context: Context) {
        configure(uiView)
        if let screen = uiView.window?.windowScene?.screen {
            onBrightnessTargetReady?(screen)
        }
    }

    private func configure(_ view: PlayerLayerContainerView) {
        view.onBrightnessTargetReady = onBrightnessTargetReady
        view.shouldKeepPlayerOnDismantle = isPictureInPictureActive
        guard let playerLayer = view.playerLayer else { return }
        if playerLayer.videoGravity != videoGravity {
            playerLayer.videoGravity = videoGravity
        }
        if isDetachedForBackground && !isPictureInPictureActive() {
            if playerLayer.player != nil {
                playerLayer.player = nil
            }
        } else if playerLayer.player !== player {
            playerLayer.player = player
        }
    }

    static func dismantleUIView(_ uiView: PlayerLayerContainerView, coordinator: ()) {
        let keepAttached = uiView.shouldKeepPlayerOnDismantle?() ?? false
        uiView.onBrightnessTargetReady = nil
        uiView.shouldKeepPlayerOnDismantle = nil
        if !keepAttached {
            uiView.playerLayer?.player = nil
        }
    }
}
