import SwiftUI

/// Destination for ShellRoute.aggregatedGroup and ShellRoute.sourceDetail in AdaptiveShellView.
@MainActor
struct AnimeDetailView: View {
    private enum Mode {
        case group(String)
        case standalone(AnimeDetailViewModel.StandaloneTarget)
    }

    private let mode: Mode
    @Bindable var model: AnimeDetailViewModel
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .subheadline) private var tileWidth: CGFloat = 126
    @State private var shallowPane = false
    @Environment(\.openURL) private var openURL
    @State private var retryID = UUID()
    @State private var expanded = false

    init(groupID: String, model: AnimeDetailViewModel) {
        self.mode = .group(groupID)
        self.model = model
    }

    init(reference: SourceAnimeReference, canonicalID: String, title: String, model: AnimeDetailViewModel) {
        self.mode = .standalone(AnimeDetailViewModel.StandaloneTarget(
            reference: reference,
            canonicalID: canonicalID,
            title: title
        ))
        self.model = model
    }

    private struct ObservationKey: Equatable {
        let selection: AnimeDetailViewModel.Selection
        let retryID: UUID
    }

    private struct StandaloneKey: Equatable {
        let target: AnimeDetailViewModel.StandaloneTarget
        let retryID: UUID
    }

    var body: some View {
        Group {
            switch mode {
            case .group(let groupID):
                if let group = model.search.selectedGroup, group.id == groupID,
                   let target = model.selection {
                    content(group: group, fallbackTitle: group.primaryTitle, fallbackCover: group.coverURL, reference: target.reference)
                        .id(target)
                        .task(id: ObservationKey(selection: target, retryID: retryID)) {
                            await model.observe(target)
                        }
                        .onChange(of: target) { _, _ in expanded = false }
                } else {
                    ContentUnavailableView("未找到这部番剧", systemImage: "film.stack",
                                           description: Text("请返回搜索结果重新选择。"))
                }
            case .standalone(let target):
                let watchlistItem = model.watchlist.item(sourceID: target.reference.sourceID,
                                                         sourceAnimeID: target.reference.sourceAnimeID)
                content(group: nil, fallbackTitle: target.title, fallbackCover: watchlistItem?.coverURL, reference: target.reference)
                    .id(target)
                    .task(id: StandaloneKey(target: target, retryID: retryID)) {
                        await model.observeStandalone(target)
                    }
                    .onChange(of: target) { _, _ in expanded = false }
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

    private func content(
        group: AggregatedAnimeGroup?,
        fallbackTitle: String,
        fallbackCover: URL?,
        reference: SourceAnimeReference
    ) -> some View {
        let inlineDownload = shallowPane || typeSize.isAccessibilitySize
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header(group: group, fallbackTitle: fallbackTitle, fallbackCover: fallbackCover)
                if let group {
                    sourcePicker(group, reference: reference)
                }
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 16)
            if inlineDownload { downloadActions }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !inlineDownload { downloadActions }
        }
        // Measure outside the inset so moving the toolbar cannot change the decision.
        .onGeometryChange(for: Bool.self) { $0.size.height < 360 } action: { shallowPane = $0 }
    }

    @ViewBuilder private var downloadActions: some View {
        if let route = model.route, !route.isWebShareOnly, !route.episodes.isEmpty {
            downloadBar
        }
    }

    private func header(group: AggregatedAnimeGroup?, fallbackTitle: String, fallbackCover: URL?) -> some View {
        let detail = model.detail
        let match = group != nil ? model.search.selectedMatch : nil
        let title = detail?.title ?? match?.title ?? fallbackTitle
        let isFollowed = model.isInWatchlist
        return VStack(alignment: .leading, spacing: 12) {
            DetailPosterHeader(poster: AnimePoster(url: detail?.coverURL ?? match?.coverURL ?? fallbackCover, title: title)) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(.title3.bold())
                        .fixedSize(horizontal: false, vertical: true)
                    if let year = detail?.year ?? group?.year {
                        Text(String(year)).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let remarks = match?.remarks {
                        Text(remarks).font(.callout).foregroundStyle(.secondary)
                    }
                    if let season = detail?.seasonNumber ?? group?.seasonNumber {
                        Text("第 \(season) 季").font(.caption.bold()).foregroundStyle(Color.accentColor)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            DetailActions {
                if let primary = model.primaryPlayAction {
                    let offline = model.hasLocalCopy(primary.episode)
                    let web = model.isWebOnly(primary.episode)
                    Button {
                        model.play(primary.episode, offline: offline)
                    } label: {
                        HStack(spacing: 6) {
                            if model.playingID == primary.episode.id {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: web && !offline ? "globe" : "play.fill")
                            }
                            Text(web && !offline ? "网页观看 · \(primary.episode.title)" : primary.title)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.playingID != nil || (!offline && !model.canPreview(primary.episode)))
                }
                Button {
                    model.toggleWatchlist()
                } label: {
                    Label(isFollowed ? "已追番" : "追番", systemImage: isFollowed ? "heart.fill" : "heart")
                        .font(.subheadline.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.bordered)
                .tint(isFollowed ? .pink : nil)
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
            FlowLayout(spacing: 8) {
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
    }

    private func routePicker(_ routes: [AnimeRoute]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("播放线路").font(.headline)
            FlowLayout(spacing: 8) {
                ForEach(routes) { route in
                    let label = RouteDisplay.quantum(sourceID: model.detail?.reference.sourceID,
                                                     name: route.name, webOnly: route.isWebShareOnly)
                    let original = [route.name, route.subtitleTag].compactMap { $0 }.joined(separator: " · ")
                    choice(label ?? routeTitle(route), subtitle: label == nil ? nil : original,
                           active: model.route?.id == route.id) {
                        model.selectRoute(route)
                    }
                }
            }
        }
    }

    private func routeTitle(_ route: AnimeRoute) -> String {
        var parts = [route.name]
        if let tag = route.subtitleTag, !route.name.contains(tag) { parts.append(tag) }
        if route.isWebShareOnly {
            parts.append("仅网页观看")
        } else if let first = route.episodes.first, first.isDirectMedia,
                  MacCMSRouteClassifier.classify(first.rawURL) == .hls, !parts.contains("HLS 直链") {
            parts.append("HLS 直链")
        }
        return parts.joined(separator: " · ")
    }

    private func choice(_ title: String, subtitle: String? = nil, active: Bool,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if subtitle != nil || active {
                    Image(systemName: "checkmark").opacity(active ? 1 : 0).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                    if let subtitle { Text(subtitle).font(.caption.monospaced()).foregroundStyle(.secondary) }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(active ? Color.accentColor : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(active ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.09),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func episodeSection(_ route: AnimeRoute) -> some View {
        let chunks = model.episodeChunks
        let lastWatchedID = model.lastWatchedEpisode?.id
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("剧集 · \(route.episodes.count)").font(.headline)
                Spacer()
                if route.episodes.count > 1 {
                    Button {
                        model.episodeSortAscending.toggle()
                    } label: {
                        Label(model.episodeSortAscending ? "正序" : "倒序", systemImage: "arrow.up.arrow.down")
                            .font(.subheadline.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            if chunks.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(chunks) { chunk in
                            let active = min(max(0, model.selectedChunkIndex), chunks.count - 1) == chunk.id
                            Button {
                                model.selectedChunkIndex = chunk.id
                            } label: {
                                Text(chunk.label)
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .lineLimit(1)
                                    .foregroundStyle(active ? Color.accentColor : Color.primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .frame(minHeight: 34)
                                    .background(
                                        active ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.09),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(active ? .isSelected : [])
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
            if route.isWebShareOnly {
                Label("仅网页观看，此线路不支持离线下载。", systemImage: "globe")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let error = model.libraryError {
                Button { retryID = UUID() } label: {
                    Label("\(error) 重试", systemImage: "arrow.clockwise").font(.caption)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: min(210, max(120, tileWidth))),
                                        spacing: DuoLayoutPolicy.gridSpacing, alignment: .top)],
                      spacing: DuoLayoutPolicy.gridSpacing) {
                ForEach(model.visibleEpisodes) { episode in
                    episodeTile(episode, isLastWatched: episode.id == lastWatchedID)
                }
            }
        }
    }

    private func episodeTile(_ episode: SourceEpisodeReference, isLastWatched: Bool) -> some View {
        let downloadable = model.canDownload(episode)
        let selected = downloadable && model.selectedIDs.contains(episode.episodeID)
        let offline = model.hasLocalCopy(episode)
        let web = model.isWebOnly(episode)
        let progress = model.episodeProgress(for: episode)
        let borderColor: Color = selected ? .accentColor : (isLastWatched ? .accentColor.opacity(0.55) : .clear)

        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Button { model.toggle(episode) } label: {
                    HStack(spacing: 4) {
                        Text(episode.title)
                            .font(.subheadline.bold())
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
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

                FlowLayout(spacing: 4) {
                    Text(model.status(episode))
                        .foregroundStyle(offline ? Color.green : Color.secondary)
                    if isLastWatched {
                        Text("上次看到")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    } else if progress?.isCompleted == true {
                        Text("已看")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)

                HStack(spacing: 0) {
                    Button { model.play(episode, offline: offline) } label: {
                        if model.playingID == episode.id {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(offline ? "本地" : (web ? "网页" : "播放"),
                                  systemImage: web && !offline ? "globe" : "play.fill")
                                .fixedSize(horizontal: false, vertical: true)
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
            .padding(.top, 4)

            if let progress, progress.fraction > 0 {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.primary.opacity(0.08))
                        Rectangle()
                            .fill(progress.isCompleted ? Color.secondary.opacity(0.55) : Color.accentColor)
                            .frame(width: proxy.size.width * progress.fraction)
                    }
                }
                .frame(height: 3)
                .accessibilityHidden(true)
            }
        }
        .background(selected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(borderColor, lineWidth: selected ? 1.5 : 1)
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
        .fixedSize(horizontal: false, vertical: true)
        .disabled(total == 0 || model.submitting)
        .frame(minHeight: 44)
        let submit = Button {
            model.download()
        } label: {
            Text(model.submitting ? "正在提交…" : "批量下载所选（\(count) 集）")
                .font(.subheadline.bold())
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 32)
        }
        .buttonStyle(.borderedProminent)
        .disabled(count == 0 || model.submitting)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                selection.fixedSize(horizontal: true, vertical: false)
                submit
            }
            VStack(spacing: 6) {
                selection
                submit
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal).padding(.vertical, 8)
        .background(.regularMaterial)
    }
}

/// UI labels only; route names, IDs and playback decisions remain in the source/model.
enum RouteDisplay {
    static func quantum(sourceID: String?, name: String, webOnly: Bool = false) -> String? {
        guard sourceID == "lzizy" else { return nil }
        switch name.lowercased() {
        case "liangzi": return "量子 · 仅网页观看"
        case "lzm3u8": return webOnly ? "量子 · 仅网页观看" : "量子 · 直接播放"
        default: return nil
        }
    }
}

@MainActor
struct DetailPosterHeader<Info: View>: View {
    let poster: AnimePoster
    @ViewBuilder let info: @MainActor () -> Info
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            poster.containerRelativeFrame(.horizontal) { width, _ in min(104, max(60, width * 0.24)) }
            info().fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor
struct DetailActions<Content: View>: View {
    @ViewBuilder let content: @MainActor () -> Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { content() }
            VStack(alignment: .leading, spacing: 8) { content() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
