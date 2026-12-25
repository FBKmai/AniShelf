import SwiftUI

/// The window owns the router and playback session. TabView stays at the unclipped root
/// per Apple iPhone Duo HIG; flat/unfolded uses NavigationSplitView, and active physical
/// folds use DuoAdaptiveSplitContainer (ArrangementView on iOS 27.1+ Duo SDK).
@MainActor
struct AdaptiveShellView<Root: View, Detail: View, Companion: View, Challenge: View, MiniPlayer: View>: View {
    @Bindable var router: SceneRouter
    let playback: PlaybackSession
    @ViewBuilder let root: @MainActor (AppTab) -> Root
    @ViewBuilder let detail: @MainActor (ShellRoute) -> Detail
    @ViewBuilder let playerCompanion: @MainActor () -> Companion
    @ViewBuilder let challenge: @MainActor (ChallengeRequest) -> Challenge
    @ViewBuilder let miniPlayer: @MainActor () -> MiniPlayer

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var metrics = DuoLayoutPolicy.resolve(
        size: .zero, isRegularWidth: false, division: .inactive
    )
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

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
        .background {
            DuoMetricsObserver(metrics: $metrics)
        }
        .environment(\.duoLayoutMetrics, metrics)
        .environment(router)
        .onChange(of: metrics.mode, initial: true) { _, mode in
            router.handleLayoutChange(mode)
        }
        .sheet(item: $router.activeChallenge) { request in
            // Let the system sheet respect native asymmetric safe areas and Duo hinge avoidance.
            DuoGeometryReaderView { sheetMetrics in
                challenge(request)
                    .environment(\.duoLayoutMetrics, sheetMetrics)
            }
        }
    }

    private var showsMiniPlayer: Bool {
        router.isMiniPlayerVisible && !router.isPlayerPresented
    }

    private var isSplitMode: Bool {
        ShellPanes(metrics).secondary != nil
    }

    @ViewBuilder
    private func tabContent(for tab: AppTab) -> some View {
        if metrics.division.isActive {
            DuoAdaptiveSplitContainer(metrics: metrics) {
                NavigationStack {
                    root(tab)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showsMiniPlayer { miniPlayer() }
                }
            } secondary: {
                NavigationStack {
                    detailContent(for: tab)
                }
            }
        } else if isSplitMode && horizontalSizeClass == .regular {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                root(tab)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if showsMiniPlayer { miniPlayer() }
                    }
            } detail: {
                NavigationStack {
                    detailContent(for: tab)
                }
            }
            .navigationSplitViewStyle(.balanced)
        } else if isSplitMode {
            DuoAdaptiveSplitContainer(metrics: metrics) {
                NavigationStack {
                    root(tab)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showsMiniPlayer { miniPlayer() }
                }
            } secondary: {
                NavigationStack {
                    detailContent(for: tab)
                }
            }
        } else {
            NavigationStack(path: stackPath(for: tab)) {
                root(tab)
                    .navigationDestination(for: ShellRoute.self) { route in
                        detail(route)
                    }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showsMiniPlayer { miniPlayer() }
            }
        }
    }

    @ViewBuilder
    private func detailContent(for tab: AppTab) -> some View {
        if let route = router.path(for: tab).last {
            detail(route)
        } else {
            ContentUnavailableView("请选择项目", systemImage: "sidebar.leading")
        }
    }

    private func stackPath(for tab: AppTab) -> Binding<[ShellRoute]> {
        Binding(
            get: { isSplitMode ? [] : router.path(for: tab) },
            set: { router.setStackPath($0, for: tab, split: isSplitMode) }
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

/// Passively observes window geometry, division, occlusions, and ambient safe-area insets
/// without wrapping or clipping the root TabView.
@MainActor
private struct DuoMetricsObserver: View {
    @Binding var metrics: DuoLayoutMetrics
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        GeometryReader { proxy in
            let next = DuoLayoutPolicy.resolve(
                size: proxy.size,
                isRegularWidth: horizontalSizeClass == .regular,
                division: DuoDivisionReader.read(from: proxy),
                layoutDirection: layoutDirection
            ).withEnvironment(
                occlusions: DuoDivisionReader.readOcclusions(from: proxy),
                windowSafeAreaInsets: proxy.safeAreaInsets
            )
            Color.clear
                .onAppear {
                    if metrics != next { metrics = next }
                }
                .onChange(of: next) { _, updated in
                    if metrics != updated { metrics = updated }
                }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
