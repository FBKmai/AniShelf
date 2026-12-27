import SwiftUI

@MainActor
struct WatchlistGridView: View {
    let model: LibraryViewModel
    @Environment(SceneRouter.self) private var router
    @State private var selectedStatus: WatchlistStatus? = nil

    private var filteredItems: [WatchlistItem] {
        let query = model.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.watchlist.items.filter { item in
            if let selectedStatus, item.status != selectedStatus { return false }
            guard !query.isEmpty else { return true }
            return item.title.localizedStandardContains(query)
                || item.sourceID.localizedStandardContains(query)
                || (item.remarks?.localizedStandardContains(query) == true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            statusFilterBar
            if model.watchlist.items.isEmpty {
                ContentUnavailableView {
                    Label("暂无追番作品", systemImage: "heart.text.square")
                } description: {
                    Text("在番剧详情页点按“追番”，即可在此追踪想看与在追的番剧。")
                } actions: {
                    Button("前往搜索番剧") {
                        router.setPath([], for: .search)
                        router.selectTab(.search)
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if filteredItems.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的追番", systemImage: "magnifyingglass")
                } actions: {
                    Button("查看全部追番") {
                        selectedStatus = nil
                        model.keyword = ""
                    }
                }
            } else {
                PosterGrid {
                    ForEach(filteredItems) { item in
                        watchlistCard(item)
                    }
                }
            }
        }
    }

    private var statusFilterBar: some View {
        FlowLayout(spacing: 8) {
            filterPill("全部", count: model.watchlist.items.count, active: selectedStatus == nil) {
                selectedStatus = nil
            }
            ForEach(WatchlistStatus.allCases) { status in
                let count = model.watchlist.items.filter { $0.status == status }.count
                filterPill(status.displayTitle, count: count, active: selectedStatus == status) {
                    selectedStatus = status
                }
            }
        }
    }

    private func filterPill(_ title: String, count: Int, active: Bool, action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(active ? Color.accentColor : Color.secondary)
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(active ? Color.accentColor : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 36)
            .background(active ? Color.accentColor.opacity(0.15) : Color.secondary.opacity(0.09), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func watchlistCard(_ item: WatchlistItem) -> some View {
        let isSelected: Bool = {
            if case .sourceDetail(let ref, _, _)? = router.path(for: .library).last {
                return ref.id == item.id
            }
            return false
        }()
        let open = {
            model.openOnlineDetail(
                reference: item.reference,
                canonicalID: item.canonicalID,
                title: item.title,
                router: router
            )
        }
        return VStack(alignment: .leading, spacing: 7) {
            AnimePoster(url: item.coverURL, title: item.title, covers: model.covers, open: open)
                .posterSelection(isSelected)
            Button(action: open) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).font(.subheadline.weight(.semibold))
                    Label(item.status.displayTitle, systemImage: item.status.systemImage)
                        .font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
                    Text(subtitle(for: item)).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .frame(maxWidth: 200, alignment: .topLeading)
        .contextMenu {
            ForEach(WatchlistStatus.allCases) { status in
                Button {
                    model.watchlist.setStatus(status, sourceID: item.sourceID, sourceAnimeID: item.sourceAnimeID)
                } label: {
                    Label("设为\(status.displayTitle)", systemImage: status.systemImage)
                }
            }
            Divider()
            Button("取消追番", systemImage: "heart.slash", role: .destructive) {
                model.watchlist.remove(sourceID: item.sourceID, sourceAnimeID: item.sourceAnimeID)
            }
        }
    }

    private func subtitle(for item: WatchlistItem) -> String {
        if let latest = model.history.streams.first(where: { $0.id == item.id }) {
            return "看到 \(latest.episodeTitle)"
        }
        var parts: [String] = []
        if let year = item.year { parts.append(String(year)) }
        if let remarks = item.remarks, !remarks.isEmpty { parts.append(remarks) }
        if parts.isEmpty { parts.append(item.sourceID) }
        return parts.joined(separator: " · ")
    }
}
