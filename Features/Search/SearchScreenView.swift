import SwiftUI

/// Install as AdaptiveShellView's .search root. The shell owns the stack and both safe panes.
@MainActor
struct SearchScreenView: View {
    @Bindable var model: SearchViewModel
    @Environment(\.duoLayoutMetrics) private var metrics
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var editing: Bool

    init(model: SearchViewModel) {
        self.model = model
    }

    var body: some View {
        GeometryReader { pane in
            let compact = pane.size.width < 340 || typeSize.isAccessibilitySize
            let inset: CGFloat = compact ? 12 : 16
            VStack(spacing: 0) {
                queryBar(compact: compact).padding(.horizontal, inset).padding(.vertical, 8)
                Divider()
                // In a shallow fold or above the keyboard, only the query stays pinned.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if !model.sourceStatuses.isEmpty {
                            FlowLayout(spacing: 6) {
                                ForEach(model.sourceStatuses) { SourceStatusChip(status: $0) }
                            }
                            ForEach(model.sourceStatuses.filter { $0.state == .failed }) { status in
                                if let reason = status.errorMessage {
                                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Picker("结果视图", selection: $model.viewMode) {
                            Text(compact ? "按番剧" : "按番剧聚合").tag(SearchViewModel.ViewMode.aggregated)
                            Text(compact ? "按源站" : "按源站平铺").tag(SearchViewModel.ViewMode.bySource)
                        }
                        .pickerStyle(.segmented)
                        if model.groups.isEmpty {
                            emptyState.frame(maxWidth: .infinity).padding(.top, 12)
                        } else {
                            switch model.viewMode {
                            case .aggregated:
                                ForEach(model.groups) { group in
                                    result(group, match: nil, compact: compact)
                                }
                            case .bySource:
                                ForEach(sections) { section in
                                    Text(model.sourceName(section.id)).font(.headline).padding(.top, 6)
                                    ForEach(section.hits) { hit in
                                        result(hit.group, match: hit.match, compact: compact)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, inset)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .navigationTitle("搜索")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: model.router.searchQuery, initial: true) { _, _ in model.synchronizeQuery() }
    }

    private func queryBar(compact: Bool) -> some View {
        // Edit the scene's stored text directly; only onChange schedules live searches.
        @Bindable var router = model.router
        let hasText = !router.searchQuery.isEmpty
        return HStack(spacing: 10) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(compact ? "番名或别名" : "搜索番名或别名", text: $router.searchQuery)
                    .focused($editing)
                    .accessibilityIdentifier("search.query")
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit {
                        editing = false
                        model.history.remember(router.searchQuery)
                        if !model.isSearching { model.synchronizeQuery(force: true) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .padding(.leading, 12)
            .padding(.trailing, 44)
            .frame(minHeight: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { editing = true })
            // Keep the action outside the focus gesture and the field's layout.
            .overlay(alignment: .trailing) {
                if hasText || editing {
                    Button {
                        if hasText { router.searchQuery = "" } else { editing = false }
                    } label: {
                        Image(systemName: hasText ? "xmark.circle.fill" : "keyboard.chevron.compact.down")
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier(hasText ? "search.clear" : "search.editAction")
                    .accessibilityLabel(hasText ? "清空搜索" : "收起键盘")
                }
            }
            if hasText {
                Button {
                    if model.isSearching { model.cancel() } else { model.synchronizeQuery(force: true) }
                } label: {
                    Image(systemName: model.isSearching ? "stop.circle" : "arrow.clockwise")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(model.isSearching ? "停止" : "重新搜索")
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        if model.isSearching {
            ProgressView("正在查询各源站…")
        } else if model.router.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if model.history.searches.isEmpty {
                ContentUnavailableView("跨站搜索", systemImage: "text.magnifyingglass",
                                       description: Text("输入番名，比较不同来源的线路和集数。"))
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("最近搜索").font(.headline)
                        Spacer(minLength: 4)
                        Button("清空记录") { model.history.removeSearch() }
                    }
                    ForEach(model.history.searches, id: \.self) { query in
                        HStack {
                            Button {
                                editing = false
                                model.router.searchQuery = query
                                model.history.remember(query)
                            } label: {
                                Label(query, systemImage: "clock.arrow.circlepath")
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            Button { model.history.removeSearch(query) } label: {
                                Image(systemName: "xmark").foregroundStyle(.secondary).frame(width: 44, height: 44)
                            }.accessibilityLabel("移除搜索记录 \(query)")
                        }.buttonStyle(.plain)
                    }
                }
            }
        } else if model.wasCancelled {
            ContentUnavailableView("搜索已停止", systemImage: "stop.circle",
                                   description: Text("点按刷新按钮重新查询所有源站。"))
        } else if model.sourceStatuses.contains(where: { $0.state != .notFound }) {
            ContentUnavailableView("暂无可用结果", systemImage: "exclamationmark.bubble",
                                   description: Text("请查看上方源站状态，稍后刷新或切换来源。"))
        } else if !model.sourceStatuses.isEmpty {
            ContentUnavailableView("没有匹配的番剧", systemImage: "magnifyingglass",
                                   description: Text("试试其他译名或更短的关键词。"))
        } else {
            ContentUnavailableView("暂无搜索结果", systemImage: "magnifyingglass",
                                   description: Text("请重新搜索或检查已启用的源站。"))
        }
    }

    private struct Hit: Identifiable {
        let group: AggregatedAnimeGroup
        let match: SourceSearchItem
        var id: [String] { match.id }
    }

    private struct SourceSection: Identifiable {
        let id: String
        let hits: [Hit]
    }

    private var sections: [SourceSection] {
        let hits = model.groups.flatMap { group in group.matches.map { Hit(group: group, match: $0) } }
        let grouped = Dictionary(grouping: hits) { $0.match.reference.sourceID }
        return grouped.keys.sorted().map { SourceSection(id: $0, hits: grouped[$0] ?? []) }
    }

    private func result(_ group: AggregatedAnimeGroup, match: SourceSearchItem?, compact: Bool) -> some View {
        let ids = Set((match.map { [$0] } ?? group.matches).map(\.reference.sourceID)).sorted()
        let highlighted = model.router.path(for: .search).last == .aggregatedGroup(group.id)
            && (match == nil || match?.id == model.selectedMatch?.id)
        let title = match?.title ?? group.primaryTitle
        let open = {
            editing = false
            model.select(group, match: match)
        }
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: compact ? 8 : 12))
        return layout {
            AnimePoster(url: match?.coverURL ?? group.coverURL, title: title, open: open)
                .frame(width: compact ? 52 : 68)
            Button(action: open) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(title).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                        if !compact && ShellPanes(metrics).secondary == nil {
                            Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if let info = metadata(year: match?.year ?? group.year, season: match?.seasonNumber ?? group.seasonNumber,
                                           remarks: match?.remarks) {
                        Text(info).font(.caption).foregroundStyle(.secondary)
                    }
                    FlowLayout(spacing: 6) { badges(ids) }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: compact ? 78 : 102, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(highlighted ? .isSelected : [])
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(highlighted ? Color.accentColor.opacity(0.13) : Color.secondary.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: 16))
    }

    private func metadata(year: Int?, season: Int?, remarks: String?) -> String? {
        let parts = [year.map { String($0) }, season.map { "第 \($0) 季" }, remarks].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func badges(_ ids: [String]) -> some View {
        ForEach(ids, id: \.self) { id in
            Text(model.sourceName(id)).font(.caption.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        }
    }
}

private struct SourceStatusChip: View {
    let status: SourceSearchStatus

    private var appearance: (text: String, icon: String, color: Color) {
        switch status.state {
        case .querying: ("查询中", "clock", .accentColor)
        case .found: ("已找到 \(status.resultCount) 条", "checkmark.circle.fill", .green)
        case .notFound: ("未收录", "minus.circle", .secondary)
        case .loginRequired: ("需登录", "person.crop.circle.badge.exclamationmark", .orange)
        case .verificationRequired: ("需验证", "shield.lefthalf.filled", .orange)
        case .failed: ("站点异常", "exclamationmark.triangle.fill", .red)
        case .unsupported: ("不支持搜索", "nosign", .secondary)
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: appearance.icon).foregroundStyle(appearance.color)
            VStack(alignment: .leading, spacing: 2) {
                Text(status.displayName).fontWeight(.semibold)
                Text(appearance.text).foregroundStyle(.secondary)
            }
        }
        .font(.caption).fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(appearance.color.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}
