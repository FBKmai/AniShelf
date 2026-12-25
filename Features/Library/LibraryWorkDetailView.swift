import SwiftUI

/// Use for .work(id) in the shell's detail builder, in both compact and split layouts.
@MainActor
struct LibraryWorkDetailView: View {
    let workID: UUID
    let model: LibraryViewModel

    var body: some View {
        // A new split selection must not inherit the previous episode list or confirmation.
        LibraryWorkContent(workID: workID, model: model).id(workID)
    }
}

@MainActor
private struct LibraryWorkContent: View {
    let workID: UUID
    let model: LibraryViewModel
    @Environment(SceneRouter.self) private var router
    @Environment(\.duoLayoutMetrics) private var metrics
    @Environment(\.scenePhase) private var phase
    @State private var episodes: [LibraryEpisodeDTO]?
    @State private var episodeError = false
    @State private var removal: LibraryRemoval?
    @State private var actionError: String?
    @State private var sortAscending = true

    private var work: LibraryWorkDTO? { model.works.first { $0.id == workID } }
    private var orderedEpisodes: [LibraryEpisodeDTO] {
        guard let episodes else { return [] }
        return sortAscending ? episodes : episodes.reversed()
    }
    private var primaryPlayEpisode: LibraryEpisodeDTO? {
        if let next = model.watchStatus[workID]?.next { return next }
        return episodes?.first { $0.playableAsset != nil }
    }

    var body: some View {
        Group {
            if let work {
                List {
                    Section {
                        header(work)
                    }
                    Section {
                        if episodeError {
                            Button("剧集读取失败，点按重试") { Task { await loadEpisodes() } }
                        } else if let episodes {
                            if episodes.isEmpty {
                                Text("暂无离线剧集").foregroundStyle(.secondary)
                            }
                            ForEach(orderedEpisodes) { episode in
                                episodeRow(episode, work: work)
                            }
                        } else {
                            ProgressView("正在读取剧集…")
                        }
                    } header: {
                        HStack {
                            Text("离线剧集")
                            Spacer()
                            if let episodes, episodes.count > 1 {
                                Button {
                                    sortAscending.toggle()
                                } label: {
                                    Label(sortAscending ? "正序" : "倒序", systemImage: "arrow.up.arrow.down")
                                        .font(.caption.weight(.medium))
                                }
                                .textCase(nil)
                            }
                        }
                    }
                }
                .refreshable { await model.refresh() }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("删除整部作品", systemImage: "trash", role: .destructive) {
                                removal = LibraryRemoval(work: work, bytes: model.size(of: work))
                            }
                        } label: {
                            Label("作品操作", systemImage: "ellipsis.circle")
                        }
                        .disabled(model.isBusy)
                    }
                }
            } else if model.revision == 0 && model.loadError == nil {
                ProgressView("正在读取作品…")
            } else {
                ContentUnavailableView {
                    Label("无法显示作品", systemImage: "film.stack")
                } description: {
                    Text(model.loadError ?? "这部作品已不在本地番库中。")
                } actions: {
                    Button("重新加载") { Task { await model.refresh() } }
                }
            }
        }
        .navigationTitle(work?.title ?? "作品详情")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: router.selectedTab == .library && !router.isPlayerPresented && phase == .active) {
            // In compact mode the tab root may be off screen when the player closes.
            if router.selectedTab == .library, !router.isPlayerPresented, phase == .active,
               model.revision == 0 || router.layoutMode == .compactSingleColumn {
                await model.refresh()
            }
        }
        .task(id: model.revision) {
            if work != nil { await loadEpisodes() }
        }
        .sheet(item: $removal) { target in
            LibraryRemovalSheet(target: target) { keepProgress in
                removal = nil
                Task { await delete(target, keepProgress: keepProgress) }
            }
        }
        .alert("操作失败", isPresented: Binding(
            get: { actionError != nil }, set: { if !$0 { actionError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private func header(_ work: LibraryWorkDTO) -> some View {
        let split = ShellPanes(metrics).secondary != nil
        let isFollowed = model.isInWatchlist(work: work)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                LibraryCover(work: work, covers: model.covers)
                    .frame(width: split ? 100 : 88)
                VStack(alignment: .leading, spacing: 6) {
                    Text(work.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                    Text("已下载 \(work.downloadedEpisodeCount) 集")
                    Text(StorageManager.formattedBytes(model.size(of: work))).monospacedDigit()
                    if !work.sourceIDs.isEmpty {
                        Text(work.sourceIDs.joined(separator: " · "))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 10) {
                if let target = primaryPlayEpisode {
                    let hasProgress = target.progress != nil && target.progress?.isCompleted != true
                    Button {
                        Task {
                            do { try await model.play(target, router: router) }
                            catch { actionError = "无法离线播放，请检查文件或重新下载。" }
                        }
                    } label: {
                        Label(
                            hasProgress ? "继续观看 · \(target.playerTitle)" : "立即播放 · \(target.playerTitle)",
                            systemImage: "play.fill"
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)
                }
                Button {
                    Task { await model.toggleFavorite(for: work, firstEpisode: episodes?.first) }
                } label: {
                    Label(isFollowed ? "已追番" : "追番", systemImage: isFollowed ? "heart.fill" : "heart")
                        .lineLimit(1)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.bordered)
                .tint(isFollowed ? .pink : nil)
                .disabled(model.isBusy)
            }
            if let synopsis = work.synopsis, !synopsis.isEmpty {
                Text(synopsis).font(.callout).foregroundStyle(.secondary)
            }
            if work.hasMissingAssets {
                Label("部分文件缺失，请重新下载对应剧集。", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
            }
        }
        .padding(.vertical, 6)
    }

    private func episodeRow(_ episode: LibraryEpisodeDTO, work: LibraryWorkDTO) -> some View {
        HStack {
            playbackButton(episode)
                .disabled(episode.playableAsset == nil || model.isBusy)
            // Missing files are not playable, but their records must still be removable.
            if episode.asset != nil {
                Menu {
                    deleteButton(episode, work: work)
                } label: {
                    Label("剧集操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(model.isBusy)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            deleteButton(episode, work: work)
        }
    }

    private func playbackButton(_ episode: LibraryEpisodeDTO) -> some View {
        Button {
            Task {
                do { try await model.play(episode, router: router) }
                catch { actionError = "无法离线播放，请检查文件或重新下载。" }
            }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(episode.title).font(.headline)
                    Text("\(episode.sourceID) · \(episode.routeName)")
                        .font(.caption).foregroundStyle(.secondary)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            downloadStatus(episode).lineLimit(1)
                            if let asset = episode.asset, !asset.isMissing {
                                Text(StorageManager.formattedBytes(asset.sizeBytes))
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            downloadStatus(episode).lineLimit(1)
                            if let asset = episode.asset, !asset.isMissing {
                                Text(StorageManager.formattedBytes(asset.sizeBytes))
                                    .monospacedDigit()
                                    .lineLimit(1)
                            }
                        }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if let progress = episode.progress {
                        ProgressView(value: episode.watchedFraction) {
                            if progress.isCompleted {
                                Text("已看完")
                            } else {
                                Text("已观看 \(episode.watchedFraction, format: .percent.precision(.fractionLength(0)))")
                            }
                        }
                        .font(.caption)
                    }
                }
                Spacer(minLength: 0)
                if model.startingEpisodeID == episode.id {
                    ProgressView()
                } else if episode.playableAsset != nil {
                    Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(Color.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func downloadStatus(_ episode: LibraryEpisodeDTO) -> some View {
        if let asset = episode.asset {
            if asset.isMissing {
                Label("文件缺失", systemImage: "exclamationmark.triangle")
            } else if !asset.isPlayableOffline {
                Label("不可播放", systemImage: "exclamationmark.circle")
            } else {
                Label("已下载", systemImage: "checkmark.circle")
            }
        } else {
            Label("未下载", systemImage: "arrow.down.circle")
        }
    }

    @ViewBuilder
    private func deleteButton(_ episode: LibraryEpisodeDTO, work: LibraryWorkDTO) -> some View {
        if let asset = episode.asset {
            Button("删除本集", systemImage: "trash", role: .destructive) {
                removal = LibraryRemoval(work: work, bytes: asset.isMissing ? 0 : asset.sizeBytes,
                                         episodeTitle: episode.title, assetID: asset.id)
            }
            .disabled(model.isBusy)
        }
    }

    private func loadEpisodes() async {
        episodeError = false
        do {
            let rows = try await model.episodes(for: workID)
            guard !Task.isCancelled else { return }
            episodes = rows
        } catch {
            if !Task.isCancelled { episodeError = true }
        }
    }

    private func delete(_ target: LibraryRemoval, keepProgress: Bool) async {
        do {
            try await model.remove(workID: target.work.id, assetID: target.assetID, keepProgress: keepProgress)
            // The user may have selected another work while deletion was in flight.
            if (target.assetID == nil || work == nil), router.path(for: .library).last == .work(workID) {
                router.setPath(Array(router.path(for: .library).dropLast()), for: .library)
                if router.selectedWorkID == workID { router.selectedWorkID = nil }
            }
        } catch {
            actionError = "删除未完成，请刷新番库后重试。"
        }
    }
}

private struct LibraryRemoval: Identifiable {
    let work: LibraryWorkDTO
    let bytes: Int64
    var episodeTitle: String? = nil
    var assetID: UUID? = nil
    var id: UUID { assetID ?? work.id }
}

@MainActor
private struct LibraryRemovalSheet: View {
    let target: LibraryRemoval
    let confirm: @MainActor (Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var keepProgress = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(target.work.title).font(.headline)
                    if let title = target.episodeTitle { Text(title) }
                    LabeledContent("预计释放空间", value: StorageManager.formattedBytes(target.bytes))
                } footer: {
                    Text(target.assetID == nil ? "将删除这部作品的全部离线文件和封面。" : "将删除本集的离线文件。")
                }
                Section {
                    Toggle("保留观看进度", isOn: $keepProgress)
                } footer: {
                    Text(keepProgress ? "从相同来源和线路重新下载后可恢复进度。" : "对应观看记录也会删除，无法撤销。")
                }
                Button("确认删除", role: .destructive) { confirm(keepProgress) }
            }
            .navigationTitle(target.assetID == nil ? "删除整部作品？" : "删除本集？")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
