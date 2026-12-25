import SwiftUI

/// Persistent floating mini-player docked inside the primary pane above the tab bar.
/// Renders zero AVPlayerLayer so the single-AVPlayer attachment invariant is preserved.
@MainActor
struct MiniPlayerBarView: View {
    let session: PlaybackSession
    let router: SceneRouter
    var workTitle: String? = nil

    private var progressFraction: Double {
        guard session.duration.isFinite, session.duration > 0, session.currentPosition.isFinite else { return 0 }
        return min(1, max(0, session.currentPosition / session.duration))
    }

    private var primaryTitle: String {
        if let title = session.queue.onlineTitle, !title.isEmpty { return title }
        if let workTitle, !workTitle.isEmpty { return workTitle }
        return "正在播放"
    }

    private var secondaryTitle: String {
        if let title = session.currentEpisode?.playerTitle, !title.isEmpty { return title }
        if let episodeID = router.selectedEpisodeID, !episodeID.isEmpty { return episodeID }
        return session.isOfflineAsset ? "离线剧集" : "在线播放"
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.primary.opacity(0.1))
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: proxy.size.width * progressFraction)
                }
            }
            .frame(height: 2.5)
            .accessibilityHidden(true)

            HStack(spacing: 8) {
                Button {
                    router.expandPlayer()
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(LinearGradient(
                                    colors: [.indigo, .purple],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ))
                            Image(systemName: session.isPlaying ? "waveform" : "play.tv.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 38, height: 38)
                        .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(primaryTitle)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(secondaryTitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("展开播放器：\(primaryTitle) \(secondaryTitle)")

                Button {
                    session.togglePlayPause()
                } label: {
                    Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(session.isPlaying ? "暂停播放" : "继续播放")

                Button {
                    session.stop()
                    router.dismissPlayer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭迷你播放器")
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .padding(.vertical, 6)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("shell.miniPlayer")
    }
}
