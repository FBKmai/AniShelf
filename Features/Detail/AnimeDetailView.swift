import SwiftUI

/// Destination for ShellRoute.aggregatedGroup in either of AdaptiveShellView's panes.
@MainActor
struct AnimeDetailView: View {
    let groupID: String
    @Bindable var model: AnimeDetailViewModel
    @Environment(\.duoLayoutMetrics) private var metrics
    @Environment(\.openURL) private var openURL
    @State private var retryID = UUID()
    @State private var expanded = false

    init(groupID: String, model: AnimeDetailViewModel) {
        self.groupID = groupID
        self.model = model
    }

    private struct ObservationKey: Equatable {
        let selection: AnimeDetailViewModel.Selection
        let retryID: UUID
    }

    var body: some View {
        Group {
            if let group = model.search.selectedGroup, group.id == groupID,
               let target = model.selection {
                content(group, target: target)
                    .id(target)
                    .task(id: ObservationKey(selection: target, retryID: retryID)) {
                        await model.observe(target)
                    }
                    .onChange(of: target) { _, _ in expanded = false }
            } else {
                ContentUnavailableView("未找到这部番剧", systemImage: "film.stack",
                                       description: Text("请返回搜索结果重新选择。"))
            }
        }
        .navigationTitle("番剧详情")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { model.cancelPlaybackRequest() }
        .onChange(of: model.webURL) { _, url in
            guard let url else { return }
            model.webURL = nil
            if url.scheme?.lowercased() == "https" { openURL(url) }
        }
        .alert("操作提示", isPresented: Binding(
            get: { model.message != nil },
            set: { if !$0 { model.message = nil } }
        )) {
            Button("好", role: .cancel) { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
    }

    private func content(_ group: AggregatedAnimeGroup, target: AnimeDetailViewModel.Selection) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(group)
                sourcePicker(group, reference: target.reference)
                if let detail = model.detail {
                    if detail.routes.isEmpty {
                        ContentUnavailableView("暂无可用线路", systemImage: "play.slash")
                    } else {
                        routePicker(detail.routes)
                        if let route = model.route { episodeSection(route) }
                    }
                } else if let error = model.loadError {
                    ContentUnavailableView {
                        Label("无法加载详情", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("重新加载") { retryID = UUID() }.buttonStyle(.bordered)
                    }
                } else {
                    ProgressView("加载线路与剧集…").frame(maxWidth: .infinity).padding()
                }
            }
            .padding()
        }
        // The shell already excludes the asymmetric safe edges and real division rect.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let route = model.route, !route.isWebShareOnly, !route.episodes.isEmpty {
                downloadBar
            }
        }
    }

    private func header(_ group: AggregatedAnimeGroup) -> some View {
        let detail = model.detail
        let match = model.search.selectedMatch
        let split = ShellPanes(metrics).secondary != nil
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                AnimePoster(url: detail?.coverURL ?? match?.coverURL ?? group.coverURL,
                            width: split ? metrics.preferredGridColumnWidth * 0.62 : 88)
                VStack(alignment: .leading, spacing: 8) {
                    Text(detail?.title ?? match?.title ?? group.primaryTitle)
                        .font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
                    if let year = detail?.year ?? group.year {
                        Text(String(year)).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let remarks = match?.remarks {
                        Text(remarks).font(.callout).foregroundStyle(.secondary).lineLimit(3)
                    }
                    if let season = detail?.seasonNumber ?? group.seasonNumber {
                        Text("第 \(season) 季").font(.caption.bold()).foregroundStyle(Color.accentColor)
                    }
                }
            }
            if let synopsis = detail?.synopsis, !synopsis.isEmpty {
                Text(synopsis).font(.callout).foregroundStyle(.secondary)
                    .lineSpacing(4).lineLimit(expanded ? nil : 3)
                Button(expanded ? "收起简介" : "展开简介") { expanded.toggle() }.font(.caption.bold())
            }
        }
    }

    private func sourcePicker(_ group: AggregatedAnimeGroup, reference: SourceAnimeReference) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("来源").font(.headline)
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(group.matches) { item in
                        let id = item.reference.sourceID
                        let repeated = group.matches.filter { $0.reference.sourceID == id }.count > 1
                        let name = model.search.sourceName(id)
                        choice(repeated ? "\(name) · \(item.title)" : name, active: reference.id == item.id) {
                            model.selectSource(item)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    private func routePicker(_ routes: [AnimeRoute]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("播放线路").font(.headline)
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(routes) { route in
                        choice(routeTitle(route), active: model.route?.id == route.id) {
                            model.selectRoute(route)
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    private func routeTitle(_ route: AnimeRoute) -> String {
        var parts = [route.name]
        if let tag = route.subtitleTag, !route.name.contains(tag) { parts.append(tag) }
        if route.isWebShareOnly {
            parts.append("仅网页观看")
        } else if let first = route.episodes.first, first.isDirectMedia,
                  MacCMSRouteClassifier.classify(first.rawURL) == .hls {
            parts.append("HLS 直链")
        }
        return parts.joined(separator: " · ")
    }

    private func choice(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if active { Image(systemName: "checkmark") }
                Text(title)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(active ? Color.accentColor : Color.primary)
            .padding(.horizontal, 12).frame(minHeight: 44)
            .background(active ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.09), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func episodeSection(_ route: AnimeRoute) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("剧集 · \(route.episodes.count)").font(.headline)
            if route.isWebShareOnly {
                Label("仅网页观看，此线路不支持离线下载。", systemImage: "globe")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let error = model.libraryError {
                Button { retryID = UUID() } label: {
                    Label("\(error) 重试", systemImage: "arrow.clockwise").font(.caption)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 126), spacing: DuoLayoutPolicy.gridSpacing)],
                      spacing: DuoLayoutPolicy.gridSpacing) {
                ForEach(route.episodes) { episode in
                    episodeTile(episode)
                }
            }
        }
    }

    private func episodeTile(_ episode: SourceEpisodeReference) -> some View {
        let downloadable = model.canDownload(episode)
        let selected = downloadable && model.selectedIDs.contains(episode.episodeID)
        let offline = model.hasLocalCopy(episode)
        let web = model.isWebOnly(episode)
        return VStack(alignment: .leading, spacing: 0) {
            Button { model.toggle(episode) } label: {
                HStack {
                    Text(episode.title).font(.subheadline.bold()).lineLimit(2)
                    Spacer(minLength: 0)
                    if downloadable {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    }
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(!downloadable || model.submitting)
            Text(model.status(episode)).font(.caption)
                .foregroundStyle(offline ? Color.green : Color.secondary)
            HStack(spacing: 0) {
                Button { model.play(episode, offline: offline) } label: {
                    if model.playingID == episode.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(offline ? "本地" : (web ? "网页" : "试播"),
                              systemImage: web && !offline ? "globe" : "play.fill")
                    }
                }
                .frame(minHeight: 44)
                .disabled(model.playingID != nil || (!offline && !model.canPreview(episode)))
                Spacer(minLength: 0)
                if downloadable {
                    Button { model.download(episode) } label: {
                        Image(systemName: "arrow.down.circle").font(.title3).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("下载\(episode.title)")
                    .disabled(model.submitting)
                }
            }
            .font(.caption.bold())
        }
        .padding(.horizontal, 10)
        .background(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).stroke(selected ? Color.accentColor : Color.clear)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
    }

    private var downloadBar: some View {
        let count = model.selected.count
        let total = model.eligible.count
        let selection = Button(count == total && total > 0 ? "取消全选" : "全选") {
            model.selectAll(count != total)
        }
        .disabled(total == 0 || model.submitting)
        .frame(minHeight: 44)
        let submit = Button {
            model.download()
        } label: {
            Text(model.submitting ? "正在提交…" : "批量下载所选（\(count) 集）")
                .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .disabled(count == 0 || model.submitting)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { selection.fixedSize(); submit.fixedSize() }
            VStack(spacing: 4) { selection; submit }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal).padding(.vertical, 8)
        .background(.regularMaterial)
    }
}
