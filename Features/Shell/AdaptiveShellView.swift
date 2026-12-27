import SwiftUI

/// TabView owns the window. Each tab measures its own space after tab/sidebar chrome;
/// the scene's router and playback survive replacement of the navigation container.
@MainActor
struct AdaptiveShellView<Root: View, Detail: View, Companion: View, Challenge: View, MiniPlayer: View>: View {
    @Bindable var router: SceneRouter
    let playback: PlaybackSession
    @ViewBuilder let root: @MainActor (AppTab) -> Root
    @ViewBuilder let detail: @MainActor (ShellRoute) -> Detail
    @ViewBuilder let playerCompanion: @MainActor () -> Companion
    @ViewBuilder let challenge: @MainActor (ChallengeRequest) -> Challenge
    @ViewBuilder let miniPlayer: @MainActor () -> MiniPlayer

    // Hiding the sidebar in one tab must not strand a different tab on an empty detail.
    @State private var columnVisibility: [AppTab: NavigationSplitViewVisibility] = [:]

    init(
        router: SceneRouter,
        playback: PlaybackSession,
        @ViewBuilder root: @escaping @MainActor (AppTab) -> Root,
        @ViewBuilder detail: @escaping @MainActor (ShellRoute) -> Detail,
        @ViewBuilder playerCompanion: @escaping @MainActor () -> Companion,
        @ViewBuilder challenge: @escaping @MainActor (ChallengeRequest) -> Challenge,
        @ViewBuilder miniPlayer: @escaping @MainActor () -> MiniPlayer
    ) {
        self.router = router
        self.playback = playback
        self.root = root
        self.detail = detail
        self.playerCompanion = playerCompanion
        self.challenge = challenge
        self.miniPlayer = miniPlayer
    }

    var body: some View {
        TabView(selection: $router.selectedTab) {
            Tab("番库", systemImage: "books.vertical", value: AppTab.library) {
                tabContent(for: .library)
            }
            Tab("搜索", systemImage: "magnifyingglass", value: AppTab.search) {
                tabContent(for: .search)
            }
            Tab("下载", systemImage: "arrow.down.circle", value: AppTab.downloads) {
                tabContent(for: .downloads)
            }
            Tab("设置", systemImage: "gearshape", value: AppTab.settings) {
                tabContent(for: .settings)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .environment(router)
        .sheet(item: $router.activeChallenge) { request in
            DuoGeometryReaderView(avoidsObstructions: true) { metrics in
                challenge(request)
                    .environment(\.duoLayoutMetrics, metrics)
                    .inDuoPane(ShellPanes(metrics).sheet, metrics: metrics)
            }
        }
    }

    private func tabContent(for tab: AppTab) -> some View {
        DuoGeometryReaderView(avoidsObstructions: true) { metrics in
            navigation(for: tab, metrics: metrics)
                .environment(\.duoLayoutMetrics, metrics)
                // TabView can retain inactive tabs with stale (even zero) proposals.
                .onChange(of: router.selectedTab == tab ? metrics.mode : nil, initial: true) { _, mode in
                    if let mode { router.handleLayoutChange(mode) }
                }
        }
    }

    @ViewBuilder
    private func navigation(for tab: AppTab, metrics: DuoLayoutMetrics) -> some View {
        let panes = ShellPanes(metrics)
        if panes.secondary == nil {
            NavigationStack(path: stackPath(for: tab)) {
                root(tab)
                    .navigationDestination(for: ShellRoute.self) { route in
                        detail(route)
                    }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { playbackBar }
            .inDuoPane(panes.primary, metrics: metrics)
        } else if metrics.mode == .regularSplit && metrics.horizontalSizeClass {
            NavigationSplitView(columnVisibility: Binding(
                get: { columnVisibility[tab] ?? .all },
                set: { columnVisibility[tab] = $0 }
            )) {
                root(tab)
                    .navigationSplitViewColumnWidth(
                        min: DuoLayoutPolicy.minimumColumnWidth,
                        ideal: panes.primary.width,
                        max: panes.primary.width
                    )
            } detail: {
                detailStack(for: tab)
            }
            .navigationSplitViewStyle(.balanced)
            .safeAreaInset(edge: .bottom, spacing: 0) { playbackBar }
            .inDuoPane(panes.sheet, metrics: metrics)
        } else {
            DuoAdaptiveSplitContainer(metrics: metrics) {
                NavigationStack { root(tab) }
                    .safeAreaInset(edge: .bottom, spacing: 0) { playbackBar }
            } secondary: {
                detailStack(for: tab)
            }
        }
    }

    @ViewBuilder
    private var playbackBar: some View {
        if router.isMiniPlayerVisible && !router.isPlayerPresented {
            miniPlayer().frame(maxWidth: 520)
        }
    }

    private func detailStack(for tab: AppTab) -> some View {
        NavigationStack {
            if let route = router.path(for: tab).last {
                detail(route)
            } else {
                emptyDetail(for: tab)
            }
        }
    }

    private func emptyDetail(for tab: AppTab) -> some View {
        let prompt: (title: String, icon: String) = switch tab {
        case .library: ("选择番剧查看详情", "books.vertical")
        case .search: ("选择搜索结果查看详情", "magnifyingglass")
        case .downloads: ("选择任务查看下载进度", "arrow.down.circle")
        case .settings: ("选择设置项目", "gearshape")
        }
        return ViewThatFits(in: .vertical) {
            VStack(spacing: 12) {
                Image(systemName: prompt.icon)
                    .font(.largeTitle)
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                Text(prompt.title).font(.headline)
            }
            Text(prompt.title).font(.subheadline)
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.secondary)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemGroupedBackground))
    }

    private func stackPath(for tab: AppTab) -> Binding<[ShellRoute]> {
        Binding(
            get: { router.path(for: tab) },
            // Read the live mode, not the compact view's captured geometry on teardown.
            set: { router.setStackPath($0, for: tab, split: router.layoutMode != .compactSingleColumn) }
        )
    }
}

extension AdaptiveShellView where MiniPlayer == EmptyView {
    init(
        router: SceneRouter,
        playback: PlaybackSession,
        @ViewBuilder root: @escaping @MainActor (AppTab) -> Root,
        @ViewBuilder detail: @escaping @MainActor (ShellRoute) -> Detail,
        @ViewBuilder playerCompanion: @escaping @MainActor () -> Companion,
        @ViewBuilder challenge: @escaping @MainActor (ChallengeRequest) -> Challenge
    ) {
        self.init(
            router: router,
            playback: playback,
            root: root,
            detail: detail,
            playerCompanion: playerCompanion,
            challenge: challenge,
            miniPlayer: { EmptyView() }
        )
    }
}

/// Frames already exclude all four safe edges. A reservation touching an edge can
/// leave only one usable pane; never strand the player or its close button there.
struct ShellPanes {
    let primary: CGRect
    let secondary: CGRect?
    let sheet: CGRect

    init(_ metrics: DuoLayoutMetrics) {
        let first = metrics.primaryFrame
        guard let second = metrics.secondaryFrame, !first.isEmpty, !second.isEmpty else {
            primary = first.isEmpty ? metrics.secondaryFrame ?? first : first
            secondary = nil
            sheet = primary
            return
        }
        primary = first
        secondary = second
        // The regular split gutter is virtual. A real crease must not bisect a web form.
        if metrics.mode == .regularSplit {
            sheet = first.union(second)
        } else {
            sheet = first.width * first.height >= second.width * second.height ? first : second
        }
    }
}
