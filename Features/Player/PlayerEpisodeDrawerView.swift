import SwiftUI

@MainActor
struct PlayerEpisodeDrawerView: View {
    let session: PlaybackSession
    let onSelect: @MainActor (LibraryEpisodeDTO) -> Void
    let onClose: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("剧集").font(.headline)
                Text("\(session.queue.episodes.count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onClose) {
                    Label("收起剧集", systemImage: "xmark")
                        .labelStyle(.iconOnly)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            Divider()
            if session.queue.episodes.isEmpty {
                ContentUnavailableView("暂无剧集", systemImage: "film.stack")
            } else {
                episodeList
            }
        }
        .buttonStyle(.plain)
        .background(Color(.secondarySystemBackground))
        .environment(\.colorScheme, .dark)
    }

    private var episodeList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(session.queue.episodes) { episode in
                        row(episode, selected: session.currentEpisode?.id == episode.id)
                            .id(episode.id)
                    }
                }
                .padding(8)
            }
            .onChange(of: session.currentEpisode?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func row(_ episode: LibraryEpisodeDTO, selected: Bool) -> some View {
        Button { onSelect(episode) } label: {
            HStack(spacing: 10) {
                if selected {
                    Image(systemName: "play.fill")
                        .foregroundStyle(.mint)
                        .accessibilityLabel("当前剧集")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(episode.playerTitle)
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.mint : Color.primary)
                        .lineLimit(2)
                    Text(episode.routeName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                availability(episode)
                    .font(.caption)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .padding(.vertical, 4)
            .background(selected ? Color.mint.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func availability(_ episode: LibraryEpisodeDTO) -> some View {
        if let asset = episode.asset, !asset.isMissing, asset.isPlayableOffline {
            Label("已下载", systemImage: "checkmark.circle.fill").foregroundStyle(.mint)
        } else if episode.asset != nil || episode.progress?.assetID != nil {
            Label("离线不可用", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
        } else {
            Text(session.queue.allowsStreaming ? "未下载 · 在线" : "未下载").foregroundStyle(.secondary)
        }
    }
}

extension LibraryEpisodeDTO {
    var playerTitle: String {
        guard let number = episodeNumber, number.isFinite else { return title }
        let prefix = "第\(number.formatted(.number.grouping(.never)))集"
        if title.isEmpty { return prefix }
        return title.hasPrefix(prefix) ? title : "\(prefix) · \(title)"
    }
}
