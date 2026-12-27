import SwiftUI

@MainActor
struct WatchHistoryView: View {
    let model: LibraryViewModel
    @Environment(SceneRouter.self) private var router
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var query = ""
    @State private var confirmClear = false
    @State private var playbackError = false
    @State private var playbackMessage = ""

    private enum Bucket: String, CaseIterable, Identifiable {
        case today = "今天"
        case yesterday = "昨天"
        case thisWeek = "本周"
        case earlier = "更早"
        var id: String { rawValue }
    }

    private enum Entry: Identifiable {
        case online(RecentStream, coverURL: URL?, watchlistItem: WatchlistItem?)
        case offline(LibraryWorkDTO, LibraryEpisodeDTO)

        var id: [String] {
            switch self {
            case .online(let stream, _, _): stream.id
            case .offline(_, let episode): [episode.sourceID, episode.sourceAnimeID]
            }
        }

        var title: String {
            switch self {
            case .online(let stream, _, _): stream.title
            case .offline(let work, _): work.title
            }
        }

        var episodeTitle: String {
            switch self {
            case .online(let stream, _, _): stream.episodeTitle
            case .offline(_, let episode): episode.playerTitle
            }
        }

        var watchedAt: Date {
            switch self {
            case .online(let stream, _, _): stream.watchedAt
            case .offline(let work, let episode): episode.progress?.lastPlayedAt ?? work.lastWatchedAt ?? .distantPast
            }
        }

        var fraction: Double {
            switch self {
            case .online(let stream, _, _):
                guard stream.duration.isFinite, stream.duration > 0, stream.position.isFinite else { return 0 }
                return min(1, max(0, stream.position / stream.duration))
            case .offline(_, let episode):
                return episode.watchedFraction
            }
        }

        var isCompleted: Bool {
            switch self {
            case .online(let stream, _, _): stream.completed
            case .offline(_, let episode): episode.progress?.isCompleted == true
            }
        }

        var positionSeconds: Double {
            switch self {
            case .online(let stream, _, _): stream.position
            case .offline(_, let episode): episode.progress?.positionSeconds ?? 0
            }
        }

        var durationSeconds: Double {
            switch self {
            case .online(let stream, _, _): stream.duration
            case .offline(_, let episode): episode.progress?.durationSeconds ?? 0
            }
        }

        var sourceLabel: String {
            switch self {
            case .online(let stream, _, _): "在线 · \(stream.sourceID)"
            case .offline(_, let episode): "离线 · \(episode.sourceID)"
            }
        }
    }

    private var allEntries: [Entry] {
        var combined: [Entry] = model.history.streams.map { stream in
            let item = model.watchlist.item(sourceID: stream.sourceID, sourceAnimeID: stream.sourceAnimeID)
            return .online(stream, coverURL: item?.coverURL, watchlistItem: item)
        }
        for work in model.works {
            if let episode = model.watchStatus[work.id]?.next {
                combined.append(.offline(work, episode))
            }
        }
        var seen = Set<[String]>()
        let deduped = combined.sorted { $0.watchedAt > $1.watchedAt }.filter { seen.insert($0.id).inserted }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return deduped }
        return deduped.filter {
            $0.title.localizedStandardContains(trimmed) || $0.episodeTitle.localizedStandardContains(trimmed)
        }
    }

    private var grouped: [(Bucket, [Entry])] {
        let calendar = Calendar.current
        let weekAgo = calendar.date(byAdding: .day, value: -7, to: Date()) ?? .distantPast
        let map = Dictionary(grouping: allEntries) { entry -> Bucket in
            if calendar.isDateInToday(entry.watchedAt) { return .today }
            if calendar.isDateInYesterday(entry.watchedAt) { return .yesterday }
            if entry.watchedAt >= weekAgo { return .thisWeek }
            return .earlier
        }
        return Bucket.allCases.compactMap { bucket in
            guard let rows = map[bucket], !rows.isEmpty else { return nil }
            return (bucket, rows)
        }
    }

    var body: some View {
        Group {
            if allEntries.isEmpty {
                ContentUnavailableView {
                    Label(query.isEmpty ? "暂无观看历史" : "没有匹配的观看记录", systemImage: "clock.arrow.circlepath")
                } description: {
                    Text(query.isEmpty ? "开始播放任意在线或离线番剧后，观看进度会自动保存在这里。" : "试试更短的番名或集数关键词。")
                }
            } else {
                List {
                    ForEach(grouped, id: \.0) { bucket, entries in
                        Section(bucket.rawValue) {
                            ForEach(entries) { entry in
                                historyRow(entry)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("观看历史")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜索观看历史")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空历史", role: .destructive) {
                    confirmClear = true
                }
                .disabled(model.history.streams.isEmpty)
            }
        }
        .confirmationDialog("清空在线观看历史？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空在线历史", role: .destructive) {
                model.history.clearAllStreams()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空全部在线观看记录和分集进度。已下载离线番剧的进度保留在本地番库中。")
        }
        .alert("无法继续播放", isPresented: $playbackError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(playbackMessage)
        }
    }

    private func historyRow(_ entry: Entry) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        return layout {
            thumbnail(entry).frame(width: 52)
            Button { resume(entry) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(entry.title).font(.headline)
                    Text("\(entry.episodeTitle) · \(progressText(entry))")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                    FlowLayout(spacing: 6) {
                        Text(entry.sourceLabel)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                        Text(entry.watchedAt, format: .dateTime.month().day().hour().minute())
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: entry.fraction)
                        .accessibilityLabel("本集观看进度")
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
        .disabled(model.isBusy)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if case .online(let stream, _, _) = entry {
                Button("删除", systemImage: "trash", role: .destructive) {
                    model.history.removeStream(stream)
                }
            }
        }
        .contextMenu {
            Button("继续播放", systemImage: "play.fill") {
                resume(entry)
            }
            Button("查看详情", systemImage: "info.circle") {
                openDetail(entry)
            }
            if case .online(let stream, _, _) = entry {
                Divider()
                Button("删除记录", systemImage: "trash", role: .destructive) {
                    model.history.removeStream(stream)
                }
            }
        }
    }

    @ViewBuilder
    private func thumbnail(_ entry: Entry) -> some View {
        switch entry {
        case .offline(let work, _):
            AnimePoster(url: work.coverRemoteURL, title: entry.title, work: work, covers: model.covers) {
                resume(entry)
            }
        case .online(_, let coverURL, _):
            AnimePoster(url: coverURL, title: entry.title, covers: model.covers) { resume(entry) }
        }
    }

    private func resume(_ entry: Entry) {
        Task {
            do {
                switch entry {
                case .online(let stream, _, _):
                    try await model.resumeStream(stream, router: router)
                case .offline(_, let episode):
                    try await model.play(episode, router: router)
                }
            } catch {
                playbackMessage = (error as? AppError)?.errorDescription ?? "暂时无法继续播放，请稍后再试。"
                playbackError = true
            }
        }
    }

    private func openDetail(_ entry: Entry) {
        switch entry {
        case .offline(let work, _):
            router.openDetail(.work(work.id))
        case .online(let stream, _, let watchlistItem):
            let reference = watchlistItem?.reference
                ?? SourceAnimeReference(sourceID: stream.sourceID, sourceAnimeID: stream.sourceAnimeID, detailURL: nil)
            let canonicalID = watchlistItem?.canonicalID ?? "\(stream.sourceID):\(stream.sourceAnimeID)"
            model.openOnlineDetail(reference: reference, canonicalID: canonicalID, title: stream.title, router: router)
        }
    }

    private func progressText(_ entry: Entry) -> String {
        if entry.isCompleted { return "已看完" }
        let pos = formatTimestamp(entry.positionSeconds)
        if entry.durationSeconds > 0 {
            return "\(pos) / \(formatTimestamp(entry.durationSeconds))"
        }
        return pos
    }

    private func formatTimestamp(_ seconds: Double) -> String {
        let total = Int(max(0, min(86_400_000, seconds)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }
}
