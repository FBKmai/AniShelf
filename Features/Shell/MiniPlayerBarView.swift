import SwiftUI

/// Persistent floating mini-player docked above the tab bar, never across a fold.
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

            ViewThatFits(in: .horizontal) {
                controls(.full)
                controls(.text)
                controls(.icons)
                Menu {
                    Button("展开播放器") { router.expandPlayer() }
                    Button(playLabel) { session.togglePlayPause() }
                    Button("关闭迷你播放器", action: close)
                } label: {
                    Image(systemName: "ellipsis.circle").frame(minHeight: 44)
                }
                .accessibilityLabel("播放器：\(primaryTitle) \(secondaryTitle)")
            }
            .frame(maxWidth: .infinity)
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

    private enum Style { case full, text, icons }

    private var playLabel: String { session.isPlaying ? "暂停播放" : "继续播放" }

    private func close() {
        session.stop()
        router.dismissPlayer()
    }

    private func controls(_ style: Style) -> some View {
        HStack(spacing: style == .icons ? 0 : 8) {
            Button {
                router.expandPlayer()
            } label: {
                HStack(spacing: 10) {
                    if style != .text {
                        Image(systemName: session.isPlaying ? "waveform" : "play.tv.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(LinearGradient(colors: [.indigo, .purple], startPoint: .topLeading,
                                                       endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 8))
                    }
                    if style != .icons {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(primaryTitle).font(.subheadline.weight(.semibold))
                            Text(secondaryTitle).font(.caption).foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        // Fit on a readable text budget, not the intrinsic width of a long title.
                        .frame(minWidth: 100, idealWidth: 100, maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("展开播放器：\(primaryTitle) \(secondaryTitle)")

            Button {
                session.togglePlayPause()
            } label: {
                Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(playLabel)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("关闭迷你播放器")
        }
        .buttonStyle(.plain)
        .padding(.leading, style == .icons ? 0 : 10)
        .padding(.trailing, style == .icons ? 0 : 4)
    }
}
