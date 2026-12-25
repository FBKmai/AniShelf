import SwiftUI

/// Smooth 60/120fps timeline scrubber with buffered progress track, tappable
/// total/remaining time toggle, and local drag decoupling from the 0.25s playback clock.
@MainActor
struct PlayerTimelineBar: View {
    let position: Double
    let buffered: Double
    let duration: Double
    var compact: Bool = false
    let onSeek: @MainActor (Double) -> Void
    var onScrubbingChanged: (@MainActor (Bool) -> Void)? = nil

    @State private var scrubbingPosition: Double?
    @State private var showRemaining = false

    private var effectivePosition: Double {
        let raw = scrubbingPosition ?? position
        guard raw.isFinite else { return 0 }
        return duration > 0 ? min(duration, max(0, raw)) : max(0, raw)
    }

    private var playedFraction: Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return min(1, max(0, effectivePosition / duration))
    }

    private var bufferedFraction: Double {
        guard duration.isFinite, duration > 0, buffered.isFinite else { return 0 }
        return min(1, max(playedFraction, buffered / duration))
    }

    var body: some View {
        HStack(spacing: compact ? 8 : 10) {
            Text(Self.formatTime(effectivePosition))
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .fixedSize()

            GeometryReader { proxy in
                let width = max(1, proxy.size.width)
                let trackHeight: CGFloat = scrubbingPosition != nil ? 6 : 4
                let thumbSize: CGFloat = scrubbingPosition != nil ? 16 : 12

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.24))
                        .frame(height: trackHeight)

                    Capsule()
                        .fill(.white.opacity(0.42))
                        .frame(width: width * bufferedFraction, height: trackHeight)

                    Capsule()
                        .fill(Color.mint)
                        .frame(width: width * playedFraction, height: trackHeight)

                    Circle()
                        .fill(.white)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .frame(width: thumbSize, height: thumbSize)
                        .offset(x: max(0, min(width - thumbSize, width * playedFraction - thumbSize / 2)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard duration.isFinite, duration > 0 else { return }
                            let fraction = min(1, max(0, value.location.x / width))
                            let wasScrubbing = scrubbingPosition != nil
                            scrubbingPosition = fraction * duration
                            if !wasScrubbing {
                                onScrubbingChanged?(true)
                            }
                        }
                        .onEnded { value in
                            defer {
                                scrubbingPosition = nil
                                onScrubbingChanged?(false)
                            }
                            guard duration.isFinite, duration > 0 else { return }
                            let fraction = min(1, max(0, value.location.x / width))
                            onSeek(fraction * duration)
                        }
                )
            }
            .frame(height: compact ? 32 : 36)
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier("player.scrubber")
            .accessibilityLabel("播放进度")
            .accessibilityValue("\(Self.formatTime(effectivePosition))，共 \(Self.formatTime(duration))")
            .accessibilityAdjustableAction { direction in
                guard duration > 0 else { return }
                let step: Double = 10
                switch direction {
                case .increment: onSeek(min(duration, effectivePosition + step))
                case .decrement: onSeek(max(0, effectivePosition - step))
                @unknown default: break
                }
            }

            Button {
                showRemaining.toggle()
            } label: {
                Text(trailingTimeText)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
                    .fixedSize()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showRemaining ? "剩余时间" : "总时长")
        }
    }

    private var trailingTimeText: String {
        guard duration.isFinite, duration > 0 else { return "00:00" }
        if showRemaining {
            let remaining = max(0, duration - effectivePosition)
            return "-\(Self.formatTime(remaining))"
        }
        return Self.formatTime(duration)
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}
