import SwiftUI

/// AdaptiveShellView supplies the stack, the split pane and the scene's router.
@MainActor
struct LibraryScreenView: View {
    @Bindable var model: LibraryViewModel
    @Environment(SceneRouter.self) private var router
    @Environment(\.duoLayoutMetrics) private var metrics
    @Environment(\.scenePhase) private var phase
    @State private var playbackError = false
    @State private var playbackMessage = ""

    init(model: LibraryViewModel) {
        self.model = model
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if let error = model.loadError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout).padding(.horizontal)
                }
                continueWatching
                Picker("番库视图", selection: $model.section) {
                    Text("离线番库").tag(LibrarySection.offline)
                    Text(model.watchlist.items.isEmpty ? "追番收藏" : "追番收藏 (\(model.watchlist.items.count))")
                        .tag(LibrarySection.watchlist)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if model.section == .watchlist {
                    WatchlistGridView(model: model)
                        .padding(.horizontal)
                } else if model.revision == 0 {
                    if model.loadError == nil {
                        ProgressView("正在读取番库…").frame(maxWidth: .infinity)
                    } else {
                        Button("重新加载") { Task { await model.refresh() } }.padding(.horizontal)
                    }
                } else {
                    if let storage = model.storage {
                        Label("离线视频占用 \(StorageManager.formattedBytes(storage.totalOfflineBytes))",
                              systemImage: "internaldrive")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .padding(.horizontal)
                    } else if model.storageUnavailable {
                        Label("暂时无法统计离线空间，请下拉刷新。", systemImage: "internaldrive")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    if model.works.isEmpty {
                        emptyLibrary
                    } else {
                        controls.padding(.horizontal)
                        posterWall.padding(.horizontal)
                    }
                }
            }
            .padding(.vertical)
        }
        .navigationTitle("番库")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    WatchHistoryView(model: model)
                } label: {
                    Label("观看历史", systemImage: "clock.arrow.circlepath")
                }
            }
        }
        .searchable(text: $model.keyword, prompt: "搜索本地番剧、别名或来源")
        .scrollDismissesKeyboard(.immediately)
        .refreshable { await model.refresh() }
        .task(id: router.selectedTab == .library && !router.isPlayerPresented && phase == .active) {
            if router.selectedTab == .library, !router.isPlayerPresented, phase == .active {
                await model.refresh()
            }
        }
        .task(id: model.listing) { await model.loadListing() }
        .alert("无法继续播放", isPresented: $playbackError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(playbackMessage)
        }
    }

    private enum Recent: Identifiable {
        case online(RecentStream)
        case offline(LibraryWorkDTO, LibraryEpisodeDTO)
        var id: [String] {
            switch self {
            case .online(let entry): entry.id
            case .offline(_, let episode): [episode.sourceID, episode.sourceAnimeID]
            }
        }
        var date: Date {
            switch self {
            case .online(let entry): entry.watchedAt
            case .offline(let work, _): work.lastWatchedAt ?? .distantPast
            }
        }
    }

    private var recentItems: [Recent] {
        var items = model.history.streams.map(Recent.online)
        for work in model.works {
            if let episode = model.watchStatus[work.id]?.next { items.append(.offline(work, episode)) }
        }
        var seen = Set<[String]>()
        return items.sorted { $0.date > $1.date }.filter { seen.insert($0.id).inserted }
    }

    private var recentCardWidth: CGFloat {
        let paneWidth = metrics.primaryFrame.width
        if paneWidth > 0 {
            return min(288, max(216, paneWidth - 48))
        }
        return 252
    }

    @ViewBuilder
    private var continueWatching: some View {
        let recent = recentItems
        if !recent.isEmpty && model.keyword.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("最近观看").font(.title3.bold())
                    Spacer()
                    NavigationLink {
                        WatchHistoryView(model: model)
                    } label: {
                        HStack(spacing: 2) {
                            Text("查看全部")
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        }
                        .font(.subheadline)
                    }
                }
                .padding(.horizontal)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 12) {
                        ForEach(recent) { item in
                            switch item {
                            case .offline(let work, let episode): resumeButton(work: work, episode: episode)
                            case .online(let entry): streamButton(entry)
                            }
                        }
                    }
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollIndicators(.hidden)
            }
        }
    }

    private func timestamp(_ position: Double) -> String {
        let total = Int(max(0, min(86_400_000, position)))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private func streamButton(_ entry: RecentStream) -> some View {
        Button {
            Task {
                do { try await model.resumeStream(entry, router: router) }
                catch {
                    playbackMessage = (error as? AppError)?.errorDescription ?? "暂时无法获取播放地址，请稍后再试。"
                    playbackError = true
                }
            }
        } label: {
            HStack(spacing: 12) {
                if model.resumingStream == entry.id { ProgressView() }
                else { Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(Color.accentColor) }
                VStack(alignment: .leading, spacing: 6) {
                    Text(entry.title).font(.headline).lineLimit(1)
                    Text("\(entry.episodeTitle) · \(entry.completed ? "已看完" : timestamp(entry.position))")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    ProgressView(value: entry.duration > 0 ? min(1, entry.position / entry.duration) : 0)
                        .accessibilityLabel("本集观看进度")
                }
            }
            .padding(12)
            .frame(width: recentCardWidth, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isBusy)
        .contextMenu {
            Button("移除观看记录", systemImage: "trash", role: .destructive) { model.history.removeStream(entry) }
        }
    }

    private func resumeButton(work: LibraryWorkDTO, episode: LibraryEpisodeDTO) -> some View {
        Button {
            Task {
                do { try await model.play(episode, router: router) }
                catch {
                    playbackMessage = "请确认本地文件可用，缺失的剧集需要重新下载。"
                    playbackError = true
                }
            }
        } label: {
            HStack(spacing: 12) {
                if model.startingEpisodeID == episode.id {
                    ProgressView()
                } else {
                    Image(systemName: "play.circle.fill")
                        .font(.largeTitle).foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(work.title).font(.headline).lineLimit(1)
                    Text(episode.progress?.isCompleted == true ? "重看 · \(episode.playerTitle)" : "\(episode.playerTitle) · \(timestamp(episode.progress?.positionSeconds ?? 0))")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    ProgressView(value: episode.watchedFraction).accessibilityLabel("本集观看进度")
                }
            }
            .padding(12)
            .frame(width: recentCardWidth, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.isBusy)
    }

    private var controls: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 12) {
                Menu {
                    Picker("筛选", selection: $model.filter) {
                        Text("全部").tag(LibraryFilter.all)
                        Text("可离线观看").tag(LibraryFilter.offline)
                        Text("下载中").tag(LibraryFilter.downloading)
                        Text("未看完").tag(LibraryFilter.unfinished)
                        Text("已看完").tag(LibraryFilter.completed)
                        Text("缺失需修复").tag(LibraryFilter.missing)
                    }
                } label: {
                    Label(filterTitle, systemImage: "line.3.horizontal.decrease.circle")
                }
                Menu {
                    Picker("排序", selection: $model.sort) {
                        Text("最近观看").tag(LibrarySort.recentlyWatched)
                        Text("最近下载").tag(LibrarySort.recentlyDownloaded)
                        Text("名称").tag(LibrarySort.name)
                        Text("存储占用").tag(LibrarySort.storage)
                        Text("未看完优先").tag(LibrarySort.unfinishedFirst)
                    }
                } label: {
                    Label(sortTitle, systemImage: "arrow.up.arrow.down")
                }
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.bordered)
        }
        .scrollIndicators(.hidden)
    }

    private var filterTitle: String {
        switch model.filter {
        case .all: "全部"
        case .offline: "可离线观看"
        case .downloading: "下载中"
        case .unfinished: "未看完"
        case .completed: "已看完"
        case .missing: "缺失需修复"
        }
    }

    private var sortTitle: String {
        switch model.sort {
        case .recentlyWatched: "最近观看"
        case .recentlyDownloaded: "最近下载"
        case .name: "名称"
        case .storage: "存储占用"
        case .unfinishedFirst: "未看完优先"
        }
    }

    @ViewBuilder
    private var posterWall: some View {
        if let error = model.listingError {
            Button(error) { Task { await model.loadListing() } }
        } else if model.isFiltering {
            ProgressView("正在筛选…").frame(maxWidth: .infinity)
        } else {
            let items = model.visibleWorks
            if items.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的番剧", systemImage: "magnifyingglass")
                } actions: {
                    Button("清除搜索和筛选") {
                        model.keyword = ""
                        model.filter = .all
                    }
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 190), spacing: 12)], spacing: 18) {
                    ForEach(items) { work in
                        Button {
                            router.openDetail(.work(work.id))
                        } label: {
                            AnimePosterCardView(work: work, covers: model.covers, sizeBytes: model.size(of: work),
                                                status: model.watchStatus[work.id],
                                                isSelected: router.path(for: .library).last == .work(work.id))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label(model.history.streams.isEmpty ? "番库还是空的" : "暂无离线番剧", systemImage: "books.vertical")
        } description: {
            Text("下载后，即使没有网络也能在这里观看。")
        } actions: {
            Button("前往搜索并下载番剧") {
                router.setPath([], for: .search)
                router.selectTab(.search)
            }
            .buttonStyle(.borderedProminent)
        }
    }
}
