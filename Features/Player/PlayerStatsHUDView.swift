import SwiftUI

/// Compact, translucent 1Hz Stats for Nerds panel. Displays strictly non-PII
/// technical playback metrics (never raw stream URLs, tokens, or cookies).
@MainActor
struct PlayerStatsHUDView: View {
    let session: PlaybackSession
    let onClose: @MainActor () -> Void

    @State private var snapshot: PlaybackStatsSnapshot?
    @State private var codecName: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label("视频信息", systemImage: "waveform.path.ecg")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.mint)
                Spacer(minLength: 4)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭视频信息面板")
            }

            if let s = snapshot {
                VStack(alignment: .leading, spacing: 3) {
                    statRow("模式", "\(s.mode.rawValue) · \(s.mediaFormat)")
                    statRow("线路", s.routeName)
                    statRow("画面", "\(s.resolutionText) · \(s.codecText)")
                    statRow("帧率 / 倍速", "\(s.fps > 0 ? String(format: "%.1f fps", s.fps) : "—") · \(s.playbackRate.formatted())×")
                    if let obs = s.observedBitrateKbps ?? s.indicatedBitrateKbps {
                        statRow("码率", "\(obs) kbps")
                    }
                    statRow("缓冲 / 丢帧", String(format: "+%.1fs · 丢帧 %d · 卡顿 %d", s.bufferAheadSeconds, s.droppedFrames, s.stallCount))
                }
                .font(.caption2.monospacedDigit())
            }
        }
        .padding(10)
        .frame(maxWidth: 256, alignment: .leading)
        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("player.stats")
        .task(id: session.currentEpisode?.id) {
            codecName = await PlaybackStatsSnapshot.loadCodec(from: session.player.currentItem?.asset)
            while !Task.isCancelled {
                snapshot = PlaybackStatsSnapshot.capture(
                    from: session.player,
                    isOffline: session.isOfflineAsset,
                    routeName: session.currentEpisode?.routeName ?? "",
                    playbackRate: session.playbackRate,
                    codecOverride: codecName
                )
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func statRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(value)
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}
