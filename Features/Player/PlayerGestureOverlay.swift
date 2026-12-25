import MediaPlayer
import SwiftUI
import UIKit

enum PlayerDoubleTapZone: Equatable, Sendable {
    case leading
    case center
    case trailing
}

/// Unified UIKit gesture arbitration layer operating strictly in local video-stage
/// coordinates (never UIScreen.main). Protects 24pt screen edges for system gestures
/// and Duo crease boundaries.
@MainActor
struct PlayerGestureOverlay: UIViewRepresentable {
    let isLocked: Bool
    let gesturesEnabled: Bool
    let duration: Double
    let currentPosition: @MainActor () -> Double
    let fallbackVolume: @MainActor () -> Float
    let setFallbackVolume: @MainActor (Float) -> Void
    let onSingleTap: @MainActor () -> Void
    let onDoubleTap: @MainActor (PlayerDoubleTapZone) -> Void
    let onLongPressChanged: @MainActor (Bool) -> Void
    let onScrubChanged: @MainActor (Double, Double) -> Void
    let onScrubEnded: @MainActor (Double) -> Void
    let onScrubCancelled: @MainActor () -> Void
    let onBrightnessChanged: @MainActor (Double) -> Void
    let onVolumeChanged: @MainActor (Double) -> Void
    let onVerticalGestureEnded: @MainActor () -> Void

    func makeUIView(context: Context) -> PlayerGestureHostView {
        let view = PlayerGestureHostView(frame: .zero)
        sync(view)
        return view
    }

    func updateUIView(_ uiView: PlayerGestureHostView, context: Context) {
        sync(uiView)
    }

    private func sync(_ view: PlayerGestureHostView) {
        view.isLocked = isLocked
        view.gesturesEnabled = gesturesEnabled
        view.duration = duration
        view.currentPosition = currentPosition
        view.fallbackVolume = fallbackVolume
        view.setFallbackVolume = setFallbackVolume
        view.onSingleTap = onSingleTap
        view.onDoubleTap = onDoubleTap
        view.onLongPressChanged = onLongPressChanged
        view.onScrubChanged = onScrubChanged
        view.onScrubEnded = onScrubEnded
        view.onScrubCancelled = onScrubCancelled
        view.onBrightnessChanged = onBrightnessChanged
        view.onVolumeChanged = onVolumeChanged
        view.onVerticalGestureEnded = onVerticalGestureEnded
    }
}

@MainActor
final class PlayerGestureHostView: UIView, UIGestureRecognizerDelegate {
    private enum PanAxis {
        case undecided
        case scrub
        case brightness
        case volume
    }

    var isLocked = false
    var gesturesEnabled = true
    var duration: Double = 0
    var currentPosition: @MainActor () -> Double = { 0 }
    var fallbackVolume: @MainActor () -> Float = { 1 }
    var setFallbackVolume: @MainActor (Float) -> Void = { _ in }
    var onSingleTap: @MainActor () -> Void = {}
    var onDoubleTap: @MainActor (PlayerDoubleTapZone) -> Void = { _ in }
    var onLongPressChanged: @MainActor (Bool) -> Void = { _ in }
    var onScrubChanged: @MainActor (Double, Double) -> Void = { _, _ in }
    var onScrubEnded: @MainActor (Double) -> Void = { _ in }
    var onScrubCancelled: @MainActor () -> Void = {}
    var onBrightnessChanged: @MainActor (Double) -> Void = { _ in }
    var onVolumeChanged: @MainActor (Double) -> Void = { _ in }
    var onVerticalGestureEnded: @MainActor () -> Void = {}

    private lazy var singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
    private lazy var doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
    private lazy var longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    private let volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    private var panAxis: PanAxis = .undecided
    private var panStartPoint: CGPoint = .zero
    private var panStartPosition: Double = 0
    private var panStartLevel: Double = 0.5
    private var latestScrubTarget: Double = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isMultipleTouchEnabled = false

        volumeView.alpha = 0.01
        volumeView.isUserInteractionEnabled = false
        addSubview(volumeView)

        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = self

        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        singleTap.require(toFail: doubleTap)

        longPress.minimumPressDuration = 0.35
        longPress.allowableMovement = 25
        longPress.delegate = self

        pan.maximumNumberOfTouches = 1
        pan.delegate = self

        addGestureRecognizer(singleTap)
        addGestureRecognizer(doubleTap)
        addGestureRecognizer(longPress)
        addGestureRecognizer(pan)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === singleTap {
            return true
        }
        guard !isLocked, gesturesEnabled else { return false }
        if gestureRecognizer === pan {
            let point = gestureRecognizer.location(in: self)
            let edgeGuard: CGFloat = 24
            guard bounds.width > edgeGuard * 2, bounds.height > edgeGuard * 2 else { return false }
            return point.x >= edgeGuard && point.x <= bounds.width - edgeGuard &&
                point.y >= edgeGuard && point.y <= bounds.height - edgeGuard
        }
        return true
    }

    @objc private func handleSingleTap() {
        onSingleTap()
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard !isLocked, gesturesEnabled, bounds.width > 0 else { return }
        let ratio = recognizer.location(in: self).x / bounds.width
        if ratio < 0.33 {
            onDoubleTap(.leading)
        } else if ratio > 0.67 {
            onDoubleTap(.trailing)
        } else {
            onDoubleTap(.center)
        }
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard !isLocked, gesturesEnabled else {
            if recognizer.state != .began { onLongPressChanged(false) }
            return
        }
        switch recognizer.state {
        case .began:
            haptic.prepare()
            haptic.impactOccurred()
            onLongPressChanged(true)
        case .ended, .cancelled, .failed:
            onLongPressChanged(false)
        default:
            break
        }
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        let translation = recognizer.translation(in: self)
        switch recognizer.state {
        case .began:
            panAxis = .undecided
            panStartPoint = recognizer.location(in: self)
            panStartPosition = currentPosition()
            latestScrubTarget = panStartPosition
        case .changed:
            if panAxis == .undecided {
                guard hypot(translation.x, translation.y) >= 12 else { return }
                if abs(translation.x) >= abs(translation.y) {
                    guard duration.isFinite, duration > 0 else { return }
                    panAxis = .scrub
                } else if panStartPoint.x < bounds.width * 0.5 {
                    panAxis = .brightness
                    panStartLevel = Double(window?.windowScene?.screen.brightness ?? 0.5)
                } else {
                    panAxis = .volume
                    panStartLevel = currentSystemVolume()
                }
            }
            switch panAxis {
            case .undecided:
                break
            case .scrub:
                let width = max(120, Double(bounds.width))
                let fullSpan = min(180, max(60, duration * 0.25))
                let rawDelta = (Double(translation.x) / width) * fullSpan
                let target = min(duration, max(0, panStartPosition + rawDelta))
                latestScrubTarget = target
                onScrubChanged(target, target - panStartPosition)
            case .brightness:
                let span = max(120, Double(bounds.height) * 0.65)
                let next = min(1, max(0, panStartLevel - Double(translation.y) / span))
                window?.windowScene?.screen.brightness = CGFloat(next)
                onBrightnessChanged(next)
            case .volume:
                let span = max(120, Double(bounds.height) * 0.65)
                let next = min(1, max(0, panStartLevel - Double(translation.y) / span))
                applySystemVolume(next)
                onVolumeChanged(next)
            }
        case .ended:
            switch panAxis {
            case .scrub:
                onScrubEnded(latestScrubTarget)
            case .brightness, .volume:
                onVerticalGestureEnded()
            case .undecided:
                break
            }
            panAxis = .undecided
        case .cancelled, .failed:
            switch panAxis {
            case .scrub:
                onScrubCancelled()
            case .brightness, .volume:
                onVerticalGestureEnded()
            case .undecided:
                break
            }
            panAxis = .undecided
        default:
            break
        }
    }

    private func volumeSlider() -> UISlider? {
        volumeView.subviews.compactMap { $0 as? UISlider }.first
    }

    private func currentSystemVolume() -> Double {
        if let slider = volumeSlider() {
            return Double(slider.value)
        }
        return Double(fallbackVolume())
    }

    private func applySystemVolume(_ value: Double) {
        let clamped = Float(min(1, max(0, value)))
        if let slider = volumeSlider() {
            slider.value = clamped
            slider.sendActions(for: .valueChanged)
        } else {
            setFallbackVolume(clamped)
        }
    }
}
