import SwiftUI

@main
@MainActor
struct AniShelfApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        WindowGroup {
            ShelfWindow(delegate: delegate)
        }
    }
}

@MainActor
private struct ShelfWindow: View {
    let delegate: AppDelegate
    @State private var recovered: CompositionRoot?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if let root = recovered ?? delegate.root {
            ShelfContent(root: root)
                .onChange(of: phase) { _, next in
                    if root.router.isPlayerPresented { root.playback.handleScenePhaseChange(next) }
                }
        } else {
            ContentUnavailableView {
                Label("无法打开本地番库", systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                Text("请解锁设备并检查可用空间。原有数据将保留。")
            } actions: {
                Button("重试") { recovered = delegate.retryStartup() }
            }
        }
    }
}

@MainActor
private struct ShelfContent: View {
    let root: CompositionRoot

    var body: some View {
        Group {
            // The shell's built-in overlay already owns a controller. Replace the
            // presentation, not the session, so AVPlayer is attached exactly once.
            if root.router.isPlayerPresented {
                PlayerScreenView(session: root.playback, router: root.router)
            } else {
                AdaptiveShellView(router: root.router, playback: root.playback) { tab in
                    switch tab {
                    case .library: LibraryScreenView(model: root.libraryModel)
                    case .search: SearchScreenView(model: root.searchModel)
                    case .downloads: DownloadsScreenView(model: root.downloadsModel)
                    case .settings: SettingsTab(model: root.settingsModel)
                    }
                } detail: { route in
                    switch route {
                    case .work(let id):
                        LibraryWorkDetailView(workID: id, model: root.libraryModel)
                    case .aggregatedGroup where root.router.selectedTab == .downloads:
                        DownloadsInspectorView(model: root.downloadsModel)
                    case .aggregatedGroup where root.router.selectedTab == .settings:
                        SettingsDetailView(model: root.settingsModel)
                    case .aggregatedGroup(let id):
                        AnimeDetailView(groupID: id, model: root.detailModel)
                    }
                } playerCompanion: {
                    EmptyView()
                } challenge: { request in
                    ScopedChallenge(root: root, request: request).id(request.id)
                }
            }
        }
        .environment(\.posterCache, root.covers)
        .onChange(of: root.router.activeChallenge?.id) { _, id in
            if id == nil { root.presentNextChallenge() }
        }
        .task(id: root.settingsModel.rules) {
            if !root.settingsModel.rules.isEmpty { await root.refreshRules() }
        }
        .task(id: root.settingsModel.accounts.accounts) {
            await root.access.refreshDownloadScopes()
        }
    }
}

@MainActor
private struct SettingsTab: View {
    let model: SettingsViewModel
    @Environment(\.duoLayoutMetrics) private var metrics
    @Environment(SceneRouter.self) private var router
    @State private var showingAccounts = false

    var body: some View {
        Group {
            if ShellPanes(metrics).secondary != nil {
                SettingsSidebarView(model: model)
            } else {
                SettingsScreenView(model: model)
                    .onAppear { router.setPath([], for: .settings) }
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("账户管理", systemImage: "person.crop.circle") { showingAccounts = true }
            }
        }
        .sheet(isPresented: $showingAccounts) {
            NavigationStack {
                List { AccountRows(model: model.accounts, split: false) }
                    .navigationTitle("账户管理")
                    .task { await model.accounts.load() }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showingAccounts = false }
                        }
                    }
            }
        }
    }
}

@MainActor
private struct ScopedChallenge: View {
    let root: CompositionRoot
    let request: ChallengeRequest
    @State private var scope: SessionScope?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let scope {
            WebChallengeView(request: request, scope: scope, bridge: root.bridge, coordinator: root.challenges,
                             updateNative: { scope, cookies in try await root.access.acceptWeb(scope, cookies: cookies) })
        } else {
            ProgressView("正在核对站点与账户…")
                .interactiveDismissDisabled()
                .task {
                    do {
                        let target = try await root.access.challengeScope(for: request)
                        try Task.checkCancellation()
                        scope = target
                    } catch {
                        await root.challenges.complete(id: request.id, result: .failure(.cancelled))
                        if !Task.isCancelled { dismiss() }
                    }
                }
        }
    }
}
