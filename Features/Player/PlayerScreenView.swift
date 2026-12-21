import AVFoundation
import SwiftUI

/// Present over the entire scene, not inside either of the shell's split panes.
/// The caller prepares the queue/source once; presentation never loads an item.
@MainActor
struct PlayerScreenView: View {
    let session: PlaybackSession
    let router: SceneRouter
    let workTitle: String?

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var interaction = 0
    @State private var browsing = false
    @State private var showingSheet = false
    @State private var controlsVisible = true
    @State private var choosingRate = false
    @State private var pendingQueue: PlaybackQueue?
    private static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

    init(session: PlaybackSession, router: SceneRouter, workTitle: String? = nil) {
        self.session = session
        self.router = router
        self.workTitle = workTitle
    }

    var body: some View {
        DuoGeometryReaderView { metrics in
            let layout = PlayerLayout(metrics)
            let panel = browsing ? layout.drawer : nil
            let frames = metrics.playerFrames(video: panel == nil ? layout.immersive : layout.video,
                                              drawer: panel ?? .zero)
            CreaseAvoidingSplitContainer(metrics: frames) {
                stage(canSplit: layout.drawer != nil, split: panel != nil)
            } secondary: {
                drawer
            }
            .onChange(of: layout.drawer != nil, initial: true) { _, canSplit in
                if canSplit { showingSheet = false } else { browsing = false }
            }
        }
        .ignoresSafeArea(.container, edges: controlsVisible || browsing ? [] : .all)
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .task(id: interaction) {
            guard controlsVisible, !voiceOver, !choosingRate, !browsing, !showingSheet else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !choosingRate, !browsing, !showingSheet, session.errorMessage == nil else { return }
            withAnimation(.easeOut(duration: 0.18)) { controlsVisible = false }
        }
        .onChange(of: choosingRate) { _, _ in interaction += 1 }
        .onChange(of: browsing) { _, _ in interaction += 1 }
        .onChange(of: showingSheet) { _, _ in interaction += 1 }
        .sheet(isPresented: $showingSheet) {
            // A presentation has its own safe edges and division origin.
            DuoGeometryReaderView { metrics in
                CreaseAvoidingSplitContainer(metrics: metrics.playerFrames(video: ShellPanes(metrics).sheet)) {
                    drawer
                } secondary: {
                    EmptyView()
                }
            }
            .presentationDragIndicator(.hidden)
        }
        .onChange(of: session.errorMessage, initial: true) { _, message in
            guard message != nil else { return }
            showingSheet = false
            // A rejected switch can leave the previous item playing behind the panel.
            if session.player.timeControlStatus != .paused { session.pause() }
        }
        .onChange(of: session.currentEpisode, initial: true) { _, episode in
            guard let episode else { return }
            router.selectedEpisodeID = episode.episodeID
            router.selectedSourceID = episode.sourceID
            router.selectedRouteID = episode.routeID
        }
        // Only a user selection changes this task's identity, never a geometry change.
        .task(id: pendingQueue?.currentEpisode?.id) {
            guard let selection = pendingQueue else { return }
            defer { pendingQueue = nil }
            do {
                try await session.play(queue: selection)
            } catch {
                // The session publishes the failure and retains the previous queue.
                // Never retry a missing local asset with a streaming ticket.
                return
            }
        }
    }

    private var drawer: some View {
        PlayerEpisodeDrawerView(session: session, onSelect: select, onClose: closeDrawer)
    }

    private func closeDrawer() {
        showingSheet = false
        browsing = false
    }

    private func select(_ episode: LibraryEpisodeDTO) {
        guard pendingQueue == nil else { return }
        showingSheet = false
        if episode.id == session.currentEpisode?.id, session.errorMessage == nil,
           session.player.currentItem != nil { return }
        var selection = session.queue
        selection.select(sourceID: episode.sourceID, sourceAnimeID: episode.sourceAnimeID,
                         routeID: episode.routeID, episodeID: episode.episodeID)
        guard selection.currentEpisode?.id == episode.id else { return }
        pendingQueue = selection
    }

    private func closePlayer() {
        pendingQueue = nil
        session.pause()
        router.isPlayerPresented = false
    }

    private func stage(canSplit: Bool, split: Bool) -> some View {
        ZStack {
            Color.black
            PlayerControllerBridge(session: session)
                .id(session.displayGeneration)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .simultaneousGesture(TapGesture().onEnded {
                    interaction += 1
                    withAnimation(.easeInOut(duration: 0.15)) { controlsVisible.toggle() }
                    choosingRate = false
                })
                .allowsHitTesting(session.errorMessage == nil)
                .accessibilityHidden(session.errorMessage != nil)
            if let message = session.errorMessage {
                failurePanel(message)
            } else if session.currentEpisode == nil && session.player.currentItem == nil {
                failurePanel("没有可播放的剧集，请返回后重新选择。")
            } else {
                if session.player.currentItem == nil, let episode = session.currentEpisode, pendingQueue == nil {
                    Button("播放 \(episode.playerTitle)") { select(episode) }
                        .buttonStyle(.borderedProminent)
                }
                controls(canSplit: canSplit, split: split)
            }
            if pendingQueue != nil {
                ProgressView("正在载入剧集…")
                    .padding(16)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .allowsHitTesting(false)
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private func controls(canSplit: Bool, split: Bool) -> some View {
        VStack(spacing: 0) {
            if controlsVisible {
                HStack(spacing: 4) {
                    iconButton("返回", symbol: "chevron.backward", action: closePlayer)
                    VStack(alignment: .leading, spacing: 2) {
                        if let title = workTitle ?? session.queue.onlineTitle, !title.isEmpty {
                            Text(title).font(.headline)
                        }
                        Text(session.currentEpisode?.playerTitle ?? router.selectedEpisodeID ?? "正在播放")
                            .font(.subheadline.weight(.medium))
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if session.player.currentItem != nil {
                        Text(session.isOfflineAsset ? "离线" : "在线")
                            .font(.caption.bold())
                            .foregroundStyle(session.isOfflineAsset ? Color.mint : Color.cyan)
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(.white.opacity(0.12), in: Capsule())
                    }
                    iconButton("隐藏番剧控制栏", symbol: "chevron.up") {
                        choosingRate = false
                        controlsVisible = false
                    }
                }
                .padding(.horizontal, 8)
                .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 16))
                Spacer(minLength: 0)
                if choosingRate {
                    ratePicker
                } else {
                    transport(canSplit: canSplit, split: split)
                }
            }
        }
        .buttonStyle(.plain)
        .padding(8)
    }

    private func transport(canSplit: Bool, split: Bool) -> some View {
        var previous = session.queue
        var next = session.queue
        let before = previous.previous()
        let after = next.next()
        return HStack(spacing: 0) {
            if let before { episodeButton(before, previous: true) }
            if let after { episodeButton(after, previous: false) }
            Button { choosingRate = true } label: {
                Text("\(session.playbackRate.formatted())×")
                    .monospacedDigit().minimumScaleFactor(0.7).lineLimit(1)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("播放速度")
            .accessibilityValue("\(session.playbackRate.formatted()) 倍")
            drawerButton(canSplit: canSplit, split: split)
        }
        .font(.subheadline.weight(.semibold))
        .background(.black.opacity(0.72), in: Capsule())
    }

    private func episodeButton(_ episode: LibraryEpisodeDTO?, previous: Bool) -> some View {
        iconButton(previous ? "上一集" : "下一集", symbol: previous ? "backward.end.fill" : "forward.end.fill") {
            if let episode { select(episode) }
        }
        .disabled(episode == nil || pendingQueue != nil)
    }

    private var ratePicker: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(Self.rates, id: \.self) { rate in
                        Button {
                            session.setRate(rate)
                            choosingRate = false
                        } label: {
                            Text("\(rate.formatted())×")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .foregroundStyle(rate == session.playbackRate ? Color.mint : Color.white)
                                .frame(minWidth: 48, minHeight: 44)
                        }
                        .accessibilityAddTraits(rate == session.playbackRate ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            iconButton("关闭倍速选择", symbol: "xmark") { choosingRate = false }
        }
        .padding(.leading, 12)
        .frame(maxWidth: 424)
        .background(.black.opacity(0.85), in: Capsule())
    }

    private func drawerButton(canSplit: Bool, split: Bool) -> some View {
        iconButton(split ? "收起剧集" : "打开剧集", symbol: split ? "list.bullet.circle.fill" : "list.bullet") {
            if canSplit { browsing.toggle() } else { showingSheet = true }
        }
    }

    private func iconButton(_ title: String, symbol: String, action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
    }

    private func failurePanel(_ message: String) -> some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(spacing: 10) {
                    Label("播放遇到问题", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline).foregroundStyle(.orange)
                    Text(message)
                    Text("若离线文件丢失或损坏，请返回详情页重新下载。不会自动改用在线播放。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            Button("返回", action: closePlayer)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .multilineTextAlignment(.center)
        .padding(16)
        .frame(maxWidth: 400, maxHeight: 260)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .padding(12)
    }
}
