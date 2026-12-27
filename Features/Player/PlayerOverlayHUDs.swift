import SwiftUI

enum PlayerLevelHUDKind: Equatable, Sendable {
    case brightness
    case volume
}

struct PlayerSeekRippleState: Equatable, Sendable {
    let deltaSeconds: Int
    let isForward: Bool
    let sequence: Int
}

struct PlayerLevelHUDState: Equatable, Sendable {
    let kind: PlayerLevelHUDKind
    let value: Double
}

@MainActor
struct PlayerSeekRippleHUD: View {
    let state: PlayerSeekRippleState

    var body: some View {
        HStack {
            if state.isForward { Spacer(minLength: 0) }
            VStack(spacing: 6) {
                Image(systemName: state.isForward ? "goforward" : "gobackward")
                    .font(.title2.weight(.semibold))
                Text("\(state.isForward ? "+" : "")\(state.deltaSeconds) 秒")
                    .font(.subheadline.monospacedDigit().weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.black.opacity(0.74), in: RoundedRectangle(cornerRadius: 18))
            .padding(.horizontal, 28)
            if !state.isForward { Spacer(minLength: 0) }
        }
        .allowsHitTesting(false)
        .transition(.opacity.combined(with: .scale(scale: 0.94)))
    }
}

@MainActor
struct PlayerSpeedBoostPill: View {
    let rate: Float

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "forward.fill")
                .font(.caption.weight(.bold))
                .foregroundStyle(.mint)
            Text("\(rate.formatted())× 倍速播放中")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.black.opacity(0.78), in: Capsule())
        .allowsHitTesting(false)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

@MainActor
struct PlayerScrubPreviewHUD: View {
    let state: PlayerScrubPreviewState

    var body: some View {
        let sign = state.deltaSeconds >= 0 ? "+" : "−"
        let accent: Color = state.isCancelling ? .orange : .mint
        VStack(spacing: 6) {
            Text("\(PlayerTimelineBar.formatTime(state.targetSeconds)) / \(PlayerTimelineBar.formatTime(state.durationSeconds))")
                .font(.headline.monospacedDigit())
                .foregroundStyle(.white)
            ProgressView(value: state.targetSeconds / state.durationSeconds)
                .progressViewStyle(.linear)
                .tint(accent)
            HStack(spacing: 8) {
                Text("\(sign)\(PlayerTimelineBar.formatTime(abs(state.deltaSeconds)))")
                Text(state.isCancelling ? "松手取消" : "上下滑动取消")
            }
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(accent)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(maxWidth: 228)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 16))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor
struct PlayerLevelHUD: View {
    let state: PlayerLevelHUDState

    private var symbol: String {
        switch state.kind {
        case .brightness:
            return state.value < 0.35 ? "sun.min.fill" : "sun.max.fill"
        case .volume:
            if state.value <= 0.01 { return "speaker.slash.fill" }
            if state.value < 0.4 { return "speaker.wave.1.fill" }
            if state.value < 0.75 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        }
    }

    private var title: String {
        state.kind == .brightness ? "亮度" : "音量"
    }

    var body: some View {
        let clamped = min(1, max(0, state.value))
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 22)
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(Color.mint).frame(width: proxy.size.width * clamped)
                }
            }
            .frame(width: 96, height: 5)
            Text("\(Int((clamped * 100).rounded()))%")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 36, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.black.opacity(0.78), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) \(Int((clamped * 100).rounded()))%")
        .allowsHitTesting(false)
    }
}

@MainActor
struct PlayerBufferingHUD: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .tint(.white)
            Text("正在缓冲…")
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.black.opacity(0.72), in: Capsule())
        .allowsHitTesting(false)
    }
}

@MainActor
struct PlayerStatusToast: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.caption.weight(.medium))
            .foregroundStyle(.white)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.black.opacity(0.8), in: Capsule())
            .allowsHitTesting(false)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
    }
}

@MainActor
struct PlayerLockButton: View {
    let isLocked: Bool
    let action: @MainActor () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isLocked ? "lock.fill" : "lock.open")
                .font(.body.weight(.semibold))
                .foregroundStyle(isLocked ? Color.mint : Color.white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.72), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("player.lock")
        .accessibilityLabel(isLocked ? "解除锁屏防误触" : "锁屏防误触")
    }
}
