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
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120, maximum: 190), spacing: 12)], spacing: 18) {
                    ForEach(filteredItems) { item in
                        watchlistCard(item)
                    }
                }
            }
        }
    }

    private var statusFilterBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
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
        .scrollIndicators(.hidden)
    }

    private func filterPill(_ title: String, count: Int, active: Bool, action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title).lineLimit(1)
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
        return Button {
            model.openOnlineDetail(
                reference: item.reference,
                canonicalID: item.canonicalID,
                title: item.title,
                router: router
            )
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                WatchlistCover(title: item.title, url: item.coverURL)
                    .overlay(alignment: .topLeading) {
                        Label(item.status.displayTitle, systemImage: item.status.systemImage)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .foregroundStyle(.white)
                            .background(.black.opacity(0.72), in: Capsule())
                            .padding(6)
                    }
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.accentColor, lineWidth: 3)
                        }
                    }
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2, reservesSpace: true)
                Text(subtitle(for: item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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

@MainActor
private struct WatchlistCover: View {
    let title: String
    let url: URL?
    @Environment(\.posterCache) private var cache
    @State private var image: CGImage?

    var body: some View {
        Rectangle()
            .fill(LinearGradient(colors: [.indigo, .purple, .pink], startPoint: .topLeading, endPoint: .bottomTrailing))
            .aspectRatio(2.0 / 3.0, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                } else {
                    ZStack {
                        Image(systemName: "sparkles.rectangle.stack.fill")
                            .resizable().scaledToFit()
                            .foregroundStyle(.white.opacity(0.16))
                            .rotationEffect(.degrees(-15))
                        Text(String(title.prefix(1)))
                            .font(.largeTitle.bold().width(.expanded))
                            .foregroundStyle(.white)
                            .shadow(radius: 5)
                    }
                    .padding()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityHidden(true)
            .task(id: url) {
                image = nil
                guard let url, let cache else { return }
                let fetched = try? await cache.image(remoteURL: url)
                guard !Task.isCancelled else { return }
                image = fetched
            }
    }
}
