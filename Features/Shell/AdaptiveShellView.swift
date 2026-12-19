import SwiftUI

/// The window owns the router and playback session. Feature builders inherit both the
/// router and the current Duo metrics; the challenge builder supplies the scoped WebChallengeView.
@MainActor
struct AdaptiveShellView<Root: View, Detail: View, Companion: View, Challenge: View>: View {
    @Bindable var router: SceneRouter
    let playback: PlaybackSession
    @ViewBuilder let root: @MainActor (AppTab) -> Root
    @ViewBuilder let detail: @MainActor (ShellRoute) -> Detail
    @ViewBuilder let playerCompanion: @MainActor () -> Companion
    @ViewBuilder let challenge: @MainActor (ChallengeRequest) -> Challenge

    var body: some View {
        DuoGeometryReaderView { metrics in
            let panes = ShellPanes(metrics)
            ZStack {
                if panes.secondary == nil && !metrics.division.isActive {
                    // Let the system tab and navigation controllers lay out the full safe proposal.
                    tabs(split: false)
                } else {
                    // An edge crease can leave just one usable, off-center pane.
                    tabs(split: panes.secondary != nil)
                        .modifier(ShellPane(rect: panes.primary))
                }
                if let secondary = panes.secondary {
                    NavigationStack {
                        if let route = router.navigationPath.last {
                            detail(route)
                        } else {
                            ContentUnavailableView("请选择项目", systemImage: "sidebar.leading")
                        }
                    }
                    .modifier(ShellPane(rect: secondary))
                }
            }
            .allowsHitTesting(!router.isPlayerPresented)
            .accessibilityHidden(router.isPlayerPresented)
            .overlay {
                if router.isPlayerPresented {
                    playerOverlay(panes)
                }
            }
            .environment(\.duoLayoutMetrics, metrics)
            .onChange(of: metrics.mode, initial: true) { _, mode in
                router.handleLayoutChange(mode)
            }
        }
        // Keep the search pane's frame and center independent of keyboard animation.
        // Other tabs and the challenge sheet retain their own keyboard avoidance.
        .ignoresSafeArea(.keyboard, edges: router.selectedTab == .search ? .bottom : [])
        .sheet(item: $router.activeChallenge) { request in
            // A sheet has its own origin, safe area and potentially a different reservation.
            DuoGeometryReaderView { metrics in
                challenge(request)
                    .modifier(ShellPane(rect: ShellPanes(metrics).sheet))
                    .environment(\.duoLayoutMetrics, metrics)
            }
        }
        .environment(router)
    }

    private func tabs(split: Bool) -> some View {
        TabView(selection: $router.selectedTab) {
            Tab("番库", systemImage: "books.vertical", value: AppTab.library) {
                stack(for: .library, split: split)
            }
            Tab("搜索", systemImage: "magnifyingglass", value: AppTab.search) {
                stack(for: .search, split: split)
            }
            Tab("下载", systemImage: "arrow.down.circle", value: AppTab.downloads) {
                stack(for: .downloads, split: split)
            }
            Tab("设置", systemImage: "gearshape", value: AppTab.settings) {
                stack(for: .settings, split: split)
            }
        }
        .tabViewStyle(.sidebarAdaptable)
    }

    private func stack(for tab: AppTab, split: Bool) -> some View {
        // Keep the master mounted. In split mode its detail is rendered alongside it.
        NavigationStack(path: Binding<[ShellRoute]>(
            get: { split ? [] : router.path(for: tab) },
            set: { router.setStackPath($0, for: tab, split: split) }
        )) {
            root(tab)
                .navigationDestination(for: ShellRoute.self) { route in detail(route) }
        }
    }

    private func playerOverlay(_ panes: ShellPanes) -> some View {
        ZStack {
            Color.black
            VStack(spacing: 0) {
                HStack {
                    Button {
                        playback.pause()
                        router.isPlayerPresented = false
                    } label: {
                        Label("关闭播放器", systemImage: "xmark")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                    }
                    .foregroundStyle(.white)
                    Spacer()
                }
                PlayerControllerBridge(session: playback)
            }
            .modifier(ShellPane(rect: panes.primary))
            if let secondary = panes.secondary {
                playerCompanion()
                    .background(.background)
                    .modifier(ShellPane(rect: secondary))
            }
        }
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

/// Position content that must stay inside a specific physical pane.
@MainActor
private struct ShellPane: ViewModifier {
    @Environment(\.layoutDirection) private var direction
    let rect: CGRect

    func body(content: Content) -> some View {
        content.environment(\.layoutDirection, direction)
            .frame(width: rect.width, height: rect.height)
            .clipped()
            .contentShape(Rectangle())
            .position(x: rect.midX, y: rect.midY)
            // DuoLayoutPolicy has already mapped leading/trailing to physical coordinates.
            .environment(\.layoutDirection, .leftToRight)
    }
}
