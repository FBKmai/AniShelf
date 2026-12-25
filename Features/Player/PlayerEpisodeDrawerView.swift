import SwiftUI

@MainActor
struct PlayerEpisodeDrawerView: View {
    let session: PlaybackSession
    let onSelect: @MainActor (LibraryEpisodeDTO) -> Void
    let onClose: @MainActor () -> Void
    var showHeader: Bool = true

    @State private var gridMode = false

    var body: some View {
        VStack(spacing: 0) {
            if showHeader {
                HStack(spacing: 8) {
                    Text("剧集").font(.headline)
                    Text("\(session.queue.episodes.count)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        gridMode.toggle()
                    } label: {
                        Label(gridMode ? "列表视图" : "网格视图", systemImage: gridMode ? "list.bullet" : "square.grid.2x2")
                            .labelStyle(.iconOnly)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    Button(action: onClose) {
                        Label("收起剧集", systemImage: "xmark")
                            .labelStyle(.iconOnly)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                Divider()
            }

            if session.queue.canSwitchRoute {
                routeBar
                Divider()
            }

            if session.queue.episodes.isEmpty {
                ContentUnavailableView("暂无剧集", systemImage: "film.stack")
            } else if gridMode {
                episodeGrid
            } else {
                episodeList
            }
        }
        .buttonStyle(.plain)
        .background(Color(.secondarySystemBackground))
        .environment(\.colorScheme, .dark)
    }

    private var routeBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(session.queue.availableRoutes) { route in
                    let selected = session.queue.currentRouteID == route.id
                    Button {
                        Task { await session.switchRoute(to: route) }
                    } label: {
                        HStack(spacing: 4) {
                            if selected && session.isSwitchingRoute {
                                ProgressView().controlSize(.mini)
                            }
                            Text(route.name)
                                .lineLimit(1)
                            if let tag = route.subtitleTag, !tag.isEmpty {
                                Text(tag)
                                    .font(.caption2)
                                    .foregroundStyle(selected ? .black.opacity(0.75) : .secondary)
                                    .lineLimit(1)
                            }
                        }
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.black : Color.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(selected ? Color.mint : Color.white.opacity(0.1), in: Capsule())
                    }
                    .disabled(session.isSwitchingRoute || selected)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private var episodeList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(session.queue.episodes) { episode in
                        row(episode, selected: session.currentEpisode?.id == episode.id)
                            .id(episode.id)
                    }
                }
                .padding(10)
            }
            .onChange(of: session.currentEpisode?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private var episodeGrid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 68, maximum: 96), spacing: 8)], spacing: 8) {
                    ForEach(session.queue.episodes) { episode in
                        tile(episode, selected: session.currentEpisode?.id == episode.id)
                            .id(episode.id)
                    }
                }
                .padding(10)
            }
            .onChange(of: session.currentEpisode?.id, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func row(_ episode: LibraryEpisodeDTO, selected: Bool) -> some View {
        let progress = watchedFraction(for: episode)
        return Button { onSelect(episode) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if selected {
                        Image(systemName: "play.fill")
                            .font(.caption)
                            .foregroundStyle(.mint)
                            .accessibilityLabel("当前剧集")
                    }
                    Text(episode.playerTitle)
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.mint : Color.primary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 8) {
                    Text(episode.routeName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    availability(episode)
                        .font(.caption2)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }

                if progress > 0.01 {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.14))
                            Capsule().fill(Color.mint.opacity(0.85))
                                .frame(width: proxy.size.width * min(1, progress))
                        }
                    }
                    .frame(height: 3)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(selected ? Color.mint.opacity(0.14) : Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func tile(_ episode: LibraryEpisodeDTO, selected: Bool) -> some View {
        let progress = watchedFraction(for: episode)
        let label = episode.episodeNumber.map { $0.formatted(.number.grouping(.never)) } ?? episode.title
        return Button { onSelect(episode) } label: {
            VStack(spacing: 4) {
                HStack(spacing: 3) {
                    if selected {
                        Image(systemName: "play.fill")
                            .font(.caption2)
                            .foregroundStyle(.mint)
                    }
                    Text(label)
                        .font(.subheadline.monospacedDigit().weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.mint : Color.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                if progress > 0.01 {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.14))
                            Capsule().fill(Color.mint)
                                .frame(width: proxy.size.width * min(1, progress))
                        }
                    }
                    .frame(height: 3)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(selected ? Color.mint.opacity(0.18) : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .topTrailing) {
                if let asset = episode.asset, !asset.isMissing, asset.isPlayableOffline {
                    Circle()
                        .fill(Color.mint)
                        .frame(width: 6, height: 6)
                        .padding(5)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(episode.playerTitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func watchedFraction(for episode: LibraryEpisodeDTO) -> Double {
        if episode.progress != nil {
            return episode.watchedFraction
        }
        return session.history.progress(
            sourceID: episode.sourceID,
            sourceAnimeID: episode.sourceAnimeID,
            routeID: episode.routeID,
            episodeID: episode.episodeID
        )?.fraction ?? 0
    }

    @ViewBuilder
    private func availability(_ episode: LibraryEpisodeDTO) -> some View {
        if let asset = episode.asset, !asset.isMissing, asset.isPlayableOffline {
            Label("已下载", systemImage: "checkmark.circle.fill").foregroundStyle(.mint)
        } else if episode.asset != nil || episode.progress?.assetID != nil {
            Label("离线不可用", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
        } else {
            Text(session.queue.allowsStreaming ? "在线" : "未下载").foregroundStyle(.secondary)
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
