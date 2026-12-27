import AVFoundation
import SwiftUI

/// Present over the entire scene, not inside either of the shell's split panes.
/// The caller prepares the queue/source once; presentation never loads an item.
/// Uses a two-layer zero-jump architecture: video renders in Layer 1 while controls,
/// gestures, HUDs, and failure panels always respect system safe areas + Duo occlusions.
@MainActor
struct PlayerScreenView: View {
    private enum SidePanel: Equatable {
        case episodes
        case more
    }

    private enum TabletopTab: String, CaseIterable {
        case controls = "控制"
        case episodes = "剧集"
        case more = "更多"
    }

    let session: PlaybackSession
    let router: SceneRouter
    let workTitle: String?

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @State private var interaction = 0
    @State private var activeSidePanel: SidePanel?
    @State private var compactSheetPanel: SidePanel?
    @State private var tabletopTab: TabletopTab = .controls
    @State private var controlsVisible = true
    @State private var isLocked = false
    @State private var isScrubbingTimeline = false
    @State private var pendingQueue: PlaybackQueue?

    // Gesture HUD state
    @State private var seekRipple: PlayerSeekRippleState?
    @State private var lastDoubleTapAt: TimeInterval = 0
    @State private var scrubPreview: PlayerScrubPreviewState?
    @State private var levelHUD: PlayerLevelHUDState?
    @State private var rippleTask: Task<Void, Never>?
    @State private var levelHideTask: Task<Void, Never>?

    init(session: PlaybackSession, router: SceneRouter, workTitle: String? = nil) {
        self.session = session
        self.router = router
        self.workTitle = workTitle
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            DuoGeometryReaderView { metrics in
                let layout = PlayerLayout(metrics)
                let showSecondary = shouldShowSecondary(layout)
                let stage = showSecondary ? layout.video : layout.immersive
                let drawer = showSecondary ? (layout.drawer ?? .zero) : .zero
                CreaseAvoidingSplitContainer(metrics: metrics.playerFrames(video: stage, drawer: drawer)) {
                    videoStage(layout: layout, metrics: metrics, showSecondary: showSecondary)
                } secondary: {
                    if showSecondary {
                        secondaryPane(layout: layout)
                            .padding(metrics.playerInsets(in: drawer, layoutDirection: layoutDirection))
                    }
                }
                .onChange(of: layout.drawer != nil, initial: true) { _, canSplit in
                    if canSplit {
                        compactSheetPanel = nil
                    } else {
                        activeSidePanel = nil
                    }
                }
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            session.syncPreferences()
            session.pipController.onRestoreUserInterface = { [router] in
                router.expandPlayer()
            }
        }
        .onChange(of: session.preferencesStore?.preferences) { _, _ in
            session.syncPreferences()
        }
        .task(id: interaction) {
            guard controlsVisible, !voiceOver, !isScrubbingTimeline, scrubPreview == nil,
                  activeSidePanel == nil, compactSheetPanel == nil else { return }
            do { try await Task.sleep(for: .seconds(3.2)) } catch { return }
            guard !voiceOver, !isScrubbingTimeline, scrubPreview == nil,
                  activeSidePanel == nil, compactSheetPanel == nil,
                  session.errorMessage == nil else { return }
            withAnimation(.easeOut(duration: 0.18)) { controlsVisible = false }
        }
        .onChange(of: voiceOver) { _, enabled in
            if enabled { controlsVisible = true }
            interaction += 1
        }
        .onChange(of: scrubPreview != nil) { _, _ in interaction += 1 }
        .onChange(of: activeSidePanel) { _, _ in interaction += 1 }
        .onChange(of: compactSheetPanel) { _, _ in interaction += 1 }
        .onChange(of: isScrubbingTimeline) { _, _ in interaction += 1 }
        .sheet(isPresented: Binding(
            get: { compactSheetPanel != nil },
            set: { if !$0 { compactSheetPanel = nil } }
        )) {
            Group {
                switch compactSheetPanel {
                case .episodes:
                    PlayerEpisodeDrawerView(session: session, onSelect: select, onClose: { compactSheetPanel = nil })
                case .more:
                    PlayerMoreSheetView(session: session, onClose: { compactSheetPanel = nil })
                case nil:
                    EmptyView()
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .onChange(of: session.errorMessage, initial: true) { _, message in
            guard message != nil else { return }
            compactSheetPanel = nil
            activeSidePanel = nil
            isLocked = false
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

    private func shouldShowSecondary(_ layout: PlayerLayout) -> Bool {
        guard layout.drawer != nil else { return false }
        if layout.isTabletop { return true }
        return activeSidePanel != nil
    }

    private func scrubContext(for size: CGSize) -> PlayerScrubContext? {
        guard scenePhase == .active, !voiceOver, !isLocked, session.preferences.gesturesEnabled,
              !isScrubbingTimeline, compactSheetPanel == nil, pendingQueue == nil,
              !session.isSwitchingRoute, session.errorMessage == nil,
              session.duration.isFinite, session.duration > 0,
              let item = session.player.currentItem else { return nil }
        return PlayerScrubContext(itemID: ObjectIdentifier(item), stageSize: size)
    }

    private func finishScrub(at target: Double, context: PlayerScrubContext?) {
        scrubPreview = nil
        guard let context else { return }
        Task { @MainActor in
            // A queue or route change may replace the item between lift and this task.
            guard scrubContext(for: context.stageSize) == context else { return }
            await session.seek(to: target)
        }
    }

    // MARK: - Video Stage (Two-Layer Zero-Jump)

    private func videoStage(layout: PlayerLayout, metrics: DuoLayoutMetrics, showSecondary: Bool) -> some View {
        let stage = showSecondary ? layout.video : layout.immersive
        let insets = metrics.playerInsets(in: stage, layoutDirection: layoutDirection)
        let tier = layout.activeWidthTier(showingSecondary: showSecondary, insets: insets)
        let gestureSize = CGSize(width: stage.width - insets.leading - insets.trailing,
                                 height: stage.height - insets.top - insets.bottom)
        let context = scrubContext(for: gestureSize)
        let allowFullBleedVideo = !layout.isCreased && !showSecondary

        return ZStack {
            // Layer 2: Gesture host (strictly inside stage, bypassed for VoiceOver or error)
            if !voiceOver && session.errorMessage == nil {
                PlayerGestureOverlay(
                    isLocked: isLocked,
                    gesturesEnabled: session.preferences.gesturesEnabled,
                    scrubContext: context,
                    duration: session.duration,
                    currentPosition: { session.currentPosition },
                    fallbackVolume: { session.player.volume },
                    setFallbackVolume: { session.player.volume = $0 },
                    onSingleTap: handleSingleTap,
                    onDoubleTap: handleDoubleTap,
                    onLongPressChanged: handleLongPress,
                    onScrubChanged: { scrubPreview = $0 },
                    onScrubEnded: { finishScrub(at: $0, context: context) },
                    onScrubCancelled: { scrubPreview = nil },
                    onBrightnessChanged: { value in
                        showLevelHUD(kind: .brightness, value: value)
                    },
                    onVolumeChanged: { value in
                        showLevelHUD(kind: .volume, value: value)
                    },
                    onVerticalGestureEnded: {
                        scheduleHideLevelHUD()
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(insets)
            }

            // Layer 2: Failure, HUDs & Responsive Chrome (always respects safe area + Duo occlusions)
            ZStack {
                if let message = session.errorMessage {
                    failurePanel(message, compactHeight: gestureSize.height < 240)
                } else if session.currentEpisode == nil && session.player.currentItem == nil {
                    failurePanel("没有可播放的剧集，请返回后重新选择。", compactHeight: gestureSize.height < 240)
                } else {
                    if session.player.currentItem == nil, let episode = session.currentEpisode, pendingQueue == nil {
                        Button("播放 \(episode.playerTitle)") { select(episode) }
                            .buttonStyle(.borderedProminent)
                    }

                    // Transient HUDs
                    if scrubPreview == nil {
                        if let ripple = seekRipple {
                            PlayerSeekRippleHUD(state: ripple)
                        }
                        if let level = levelHUD {
                            PlayerLevelHUD(state: level)
                        } else if session.isBuffering && pendingQueue == nil && session.player.currentItem != nil {
                            PlayerBufferingHUD()
                        }
                    }

                    // Top boost pill & Stats for Nerds
                    VStack(spacing: 8) {
                        if session.isBoostingRate {
                            PlayerSpeedBoostPill(rate: session.playbackRate)
                        }
                        if session.preferences.showStatsOverlay {
                            HStack {
                                PlayerStatsHUDView(session: session) {
                                    session.preferencesStore?.preferences.showStatsOverlay = false
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        Spacer(minLength: 0)
                        if let notice = session.statusNotice {
                            PlayerStatusToast(message: notice)
                                .padding(.bottom, controlsVisible && !layout.isTabletop ? 64 : 12)
                        }
                    }
                    .padding(10)

                    // Interactive controls
                    if isLocked {
                        lockedOverlay
                    } else if layout.isTabletop && showSecondary {
                        tabletopTopOverlay
                    } else if controlsVisible {
                        chromeOverlay(layout: layout, tier: tier)
                    }
                }

                if let scrub = scrubPreview {
                    PlayerScrubPreviewHUD(state: scrub)
                }

                if pendingQueue != nil {
                    ProgressView("正在载入剧集…")
                        .padding(16)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                        .allowsHitTesting(false)
                }
            }
            .padding(insets)
            .frame(width: stage.width, height: stage.height)
        }
        .onChange(of: context) { _, _ in scrubPreview = nil }
        .onDisappear { scrubPreview = nil }
        // Layer 1: Edge-to-edge video surface behind safe-area-respecting Layer 2
        .background {
            videoSurface
                .ignoresSafeArea(.container, edges: allowFullBleedVideo ? .all : [])
        }
        .clipped()
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var videoSurface: some View {
        let surface = PlayerSurfaceView(
            player: session.player,
            videoGravity: videoGravity(for: session.aspectMode),
            isDetachedForBackground: session.isDetachedForBackground,
            isPictureInPictureActive: { session.pipController.isActive || session.pipController.isStarting },
            onLayerAttached: { layer in
                session.pipController.attach(to: layer)
            },
            onDisplayAttached: {
                session.displayAttached()
            }
        )
        .id(session.displayGeneration)

        ZStack {
            Color.black
            if session.aspectMode == .ratio16x9 {
                surface
                    .aspectRatio(16 / 9, contentMode: .fit)
            } else {
                surface
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .clipped()
    }

    private func videoGravity(for mode: VideoAspectMode) -> AVLayerVideoGravity {
        switch mode {
        case .fit: .resizeAspect
        case .fill: .resizeAspectFill
        case .ratio16x9, .stretch: .resize
        }
    }

    // MARK: - Controls Chrome (Responsive Width Tiers)

    private var lockedOverlay: some View {
        HStack {
            if controlsVisible {
                PlayerLockButton(isLocked: true) {
                    isLocked = false
                    controlsVisible = true
                    interaction += 1
                }
                .padding(.leading, 12)
                .transition(.opacity)
            }
            Spacer(minLength: 0)
        }
    }

    private var tabletopTopOverlay: some View {
        VStack {
            if controlsVisible {
                let row = HStack(spacing: 6) {
                    dismissButtons
                    Text(displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .frame(minWidth: 0, idealWidth: 32, maxWidth: .infinity, alignment: .leading)
                        .layoutPriority(-1)
                    if session.sleepTimer.isActive {
                        sleepBadge
                    }
                }
                fittingRow(row)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
                    .padding(8)
            }
            Spacer(minLength: 0)
        }
        .buttonStyle(.plain)
    }

    private func chromeOverlay(layout: PlayerLayout, tier: PlayerWidthTier) -> some View {
        let bars = VStack(spacing: 0) {
            topBar(tier: tier, canSplit: layout.drawer != nil)
            Spacer(minLength: 0)
            bottomBar(layout: layout, tier: tier)
        }
        return ViewThatFits(in: .vertical) {
            bars
            ScrollView { bars }
        }
        .buttonStyle(.plain)
        .padding(8)
        .transition(.opacity)
    }

    private func topBar(tier: PlayerWidthTier, canSplit: Bool) -> some View {
        let row = HStack(spacing: 4) {
            dismissButtons

            VStack(alignment: .leading, spacing: 2) {
                if let title = workTitle ?? session.activeWorkTitle, !title.isEmpty {
                    Text(title)
                        .font(tier == .compact ? .subheadline.weight(.semibold) : .headline)
                }
                Text(session.currentEpisode?.playerTitle ?? router.selectedEpisodeID ?? "正在播放")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .lineLimit(1)
            // A long title may truncate; it must never push the close/lock/menu buttons offstage.
            .frame(minWidth: 0, idealWidth: 32, maxWidth: .infinity, alignment: .leading)
            .layoutPriority(-1)

            if tier == .expanded && session.player.currentItem != nil {
                Text(session.isOfflineAsset ? "离线" : "在线")
                    .font(.caption2.bold())
                    .lineLimit(1)
                    .foregroundStyle(session.isOfflineAsset ? Color.mint : Color.cyan)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.white.opacity(0.14), in: Capsule())
            }

            if session.sleepTimer.isActive && tier != .compact {
                sleepBadge
            }

            if tier != .compact && session.player.allowsExternalPlayback {
                AirPlayRoutePickerView()
                    .frame(width: 36, height: 36)
                    .accessibilityLabel("隔空播放")
            }

            if tier == .expanded && PictureInPictureController.isSupported {
                iconButton(session.pipController.isActive ? "退出画中画" : "画中画", symbol: "pip.enter") {
                    session.pipController.toggle()
                }
                .disabled(!session.pipController.isPossible && !session.pipController.isActive)
                .accessibilityIdentifier("player.pip")
            }

            iconButton("锁屏防误触", symbol: "lock.open") {
                isLocked = true
                controlsVisible = true
                interaction += 1
            }
            .accessibilityIdentifier("player.lock")

            iconButton("更多设置", symbol: "ellipsis.circle") {
                openPanel(.more, canSplit: canSplit)
            }
            .accessibilityIdentifier("player.more")
        }
        return fittingRow(row)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 16))
    }

    // Only scroll when even the tier-specific row cannot fit at its natural size
    // (e.g. large Dynamic Type or an unusually narrow fold). Keep the stage free otherwise.
    private func fittingRow(_ row: some View) -> some View {
        ViewThatFits(in: .horizontal) {
            row
            ScrollView(.horizontal) { row }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var dismissButtons: some View {
        if session.preferences.miniPlayerEnabled {
            iconButton("最小化播放器", symbol: "chevron.down") {
                minimizePlayer()
            }
            .accessibilityIdentifier("player.minimize")

            iconButton("关闭播放器", symbol: "xmark") {
                closePlayer()
            }
            .accessibilityIdentifier("player.close")
        } else {
            iconButton("返回", symbol: "chevron.backward", action: closePlayer)
                .accessibilityIdentifier("player.close")
        }
    }

    private func timeline(compact: Bool = false) -> some View {
        let previewPosition = scrubPreview.flatMap { $0.isCancelling ? nil : $0.targetSeconds }
        return PlayerTimelineBar(
            position: previewPosition ?? session.currentPosition,
            buffered: session.bufferedPosition,
            duration: session.duration,
            compact: compact,
            onSeek: { target in
                interaction += 1
                Task { await session.seek(to: target) }
            },
            onScrubbingChanged: { isScrubbingTimeline = $0 }
        )
        .allowsHitTesting(scrubPreview == nil)
    }

    private func bottomBar(layout: PlayerLayout, tier: PlayerWidthTier) -> some View {
        VStack(spacing: 4) {
            timeline(compact: tier == .compact)

            let row = HStack(spacing: tier == .compact ? 2 : 6) {
                iconButton(session.isPlaying ? "暂停" : "播放", symbol: session.isPlaying ? "pause.fill" : "play.fill") {
                    interaction += 1
                    session.togglePlayPause()
                }
                .accessibilityIdentifier("player.playPause")

                if tier != .compact && session.hasPreviousEpisode {
                    iconButton("上一集", symbol: "backward.end.fill") {
                        interaction += 1
                        Task { try? await session.playPrevious() }
                    }
                    .disabled(pendingQueue != nil)
                }

                if session.hasNextEpisode {
                    iconButton("下一集", symbol: "forward.end.fill") {
                        interaction += 1
                        Task { try? await session.playNext() }
                    }
                    .disabled(pendingQueue != nil)
                }

                Spacer(minLength: 4)

                Button {
                    openPanel(.more, canSplit: layout.drawer != nil)
                } label: {
                    Text("\(session.playbackRate.formatted())×")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, 8)
                        .frame(minWidth: 44, minHeight: 38)
                }
                .accessibilityIdentifier("player.speed")
                .accessibilityLabel("播放速度")
                .accessibilityValue("\(session.playbackRate.formatted()) 倍")

                if tier == .expanded {
                    Button {
                        cycleAspectMode()
                    } label: {
                        Text(session.aspectMode.displayTitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 38)
                    }
                    .accessibilityIdentifier("player.aspect")
                }

                if tier != .compact && session.queue.canSwitchRoute {
                    Button {
                        openPanel(.episodes, canSplit: layout.drawer != nil)
                    } label: {
                        Text("线路")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .frame(minHeight: 38)
                    }
                    .accessibilityIdentifier("player.route")
                }

                iconButton(
                    activeSidePanel == .episodes ? "收起剧集" : "打开剧集",
                    symbol: activeSidePanel == .episodes ? "list.bullet.circle.fill" : "list.bullet"
                ) {
                    openPanel(.episodes, canSplit: layout.drawer != nil)
                }
                .accessibilityIdentifier("player.drawer")
            }
            fittingRow(row)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Secondary Pane (Tabletop Deck / Side Drawer / More Panel)

    @ViewBuilder
    private func secondaryPane(layout: PlayerLayout) -> some View {
        if layout.isTabletop {
            tabletopDeck
        } else {
            switch activeSidePanel {
            case .episodes:
                PlayerEpisodeDrawerView(session: session, onSelect: select, onClose: { activeSidePanel = nil })
            case .more:
                PlayerMoreSheetView(session: session, onClose: { activeSidePanel = nil })
            case nil:
                EmptyView()
            }
        }
    }

    private var tabletopDeck: some View {
        VStack(spacing: 0) {
            Picker("底部面板", selection: $tabletopTab) {
                ForEach(TabletopTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            switch tabletopTab {
            case .controls:
                ScrollView {
                    VStack(spacing: 14) {
                        timeline()

                        let transport = HStack(spacing: 16) {
                            iconButton("上一集", symbol: "backward.end.fill") {
                                Task { try? await session.playPrevious() }
                            }
                            .disabled(!session.hasPreviousEpisode || pendingQueue != nil)

                            Button {
                                session.togglePlayPause()
                            } label: {
                                Image(systemName: session.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 46))
                                    .foregroundStyle(.mint)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("player.playPause")
                            .accessibilityLabel(session.isPlaying ? "暂停" : "播放")

                            iconButton("下一集", symbol: "forward.end.fill") {
                                Task { try? await session.playNext() }
                            }
                            .disabled(!session.hasNextEpisode || pendingQueue != nil)
                        }
                        fittingRow(transport)

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 8) {
                            deckPill("倍速 \(session.playbackRate.formatted())×", symbol: "speedometer") {
                                tabletopTab = .more
                            }
                            deckPill(session.aspectMode.displayTitle, symbol: "aspectratio") {
                                cycleAspectMode()
                            }
                            deckPill(isLocked ? "已锁屏" : "防误触", symbol: isLocked ? "lock.fill" : "lock.open") {
                                isLocked.toggle()
                            }
                            if session.queue.canSwitchRoute {
                                deckPill("切换线路", symbol: "arrow.triangle.branch") {
                                    tabletopTab = .episodes
                                }
                            }
                        }
                    }
                    .padding(14)
                }
            case .episodes:
                PlayerEpisodeDrawerView(session: session, onSelect: select, onClose: { tabletopTab = .controls }, showHeader: false)
            case .more:
                PlayerMoreSheetView(session: session, showHeader: false, onClose: { tabletopTab = .controls })
            }
        }
        .background(Color(.secondarySystemBackground))
        .environment(\.colorScheme, .dark)
    }

    private func deckPill(_ title: String, symbol: String, action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 38)
                .padding(.horizontal, 8)
                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
    }

    private var sleepBadge: some View {
        Label(session.sleepTimer.displayTitle, systemImage: "moon.zzz.fill")
            .font(.caption2.monospacedDigit().weight(.semibold))
            .foregroundStyle(.mint)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.white.opacity(0.12), in: Capsule())
    }

    // MARK: - Actions & Gesture Handlers

    private var displayTitle: String {
        let base = workTitle ?? session.activeWorkTitle ?? ""
        let ep = session.currentEpisode?.playerTitle ?? router.selectedEpisodeID ?? "正在播放"
        return base.isEmpty ? ep : "\(base) · \(ep)"
    }

    private func openPanel(_ panel: SidePanel, canSplit: Bool) {
        interaction += 1
        if canSplit {
            activeSidePanel = (activeSidePanel == panel) ? nil : panel
        } else {
            compactSheetPanel = panel
        }
    }

    private func cycleAspectMode() {
        let modes = VideoAspectMode.allCases
        guard let idx = modes.firstIndex(of: session.aspectMode) else { return }
        session.setAspectMode(modes[(idx + 1) % modes.count])
    }

    private func select(_ episode: LibraryEpisodeDTO) {
        guard pendingQueue == nil else { return }
        compactSheetPanel = nil
        if episode.id == session.currentEpisode?.id, session.errorMessage == nil,
           session.player.currentItem != nil { return }
        var selection = session.queue
        selection.select(sourceID: episode.sourceID, sourceAnimeID: episode.sourceAnimeID,
                         routeID: episode.routeID, episodeID: episode.episodeID)
        guard selection.currentEpisode?.id == episode.id else { return }
        pendingQueue = selection
    }

    private func minimizePlayer() {
        pendingQueue = nil
        router.minimizePlayer()
    }

    private func closePlayer() {
        pendingQueue = nil
        session.stop()
        router.dismissPlayer()
    }

    private func handleSingleTap() {
        interaction += 1
        withAnimation(.easeInOut(duration: 0.16)) {
            controlsVisible.toggle()
        }
    }

    private func handleDoubleTap(_ zone: PlayerDoubleTapZone) {
        switch zone {
        case .center:
            session.togglePlayPause()
            interaction += 1
        case .leading, .trailing:
            let step = session.preferences.doubleTapSeekSeconds
            let isForward = zone == .trailing
            let signedDelta = isForward ? step : -step
            let now = ProcessInfo.processInfo.systemUptime
            let accumulated: Int
            if let existing = seekRipple, existing.isForward == isForward, now - lastDoubleTapAt < 0.85 {
                accumulated = existing.deltaSeconds + signedDelta
            } else {
                accumulated = signedDelta
            }
            lastDoubleTapAt = now
            let seq = (seekRipple?.sequence ?? 0) + 1
            withAnimation(.easeOut(duration: 0.12)) {
                seekRipple = PlayerSeekRippleState(deltaSeconds: accumulated, isForward: isForward, sequence: seq)
            }
            Task { await session.seek(to: session.currentPosition + Double(signedDelta)) }
            rippleTask?.cancel()
            rippleTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled, seekRipple?.sequence == seq else { return }
                withAnimation(.easeOut(duration: 0.18)) { seekRipple = nil }
            }
        }
    }

    private func handleLongPress(_ active: Bool) {
        if active {
            session.beginTemporaryBoost(rate: session.preferences.longPressBoostRate)
        } else {
            session.endTemporaryBoost()
        }
    }

    private func showLevelHUD(kind: PlayerLevelHUDKind, value: Double) {
        levelHideTask?.cancel()
        levelHUD = PlayerLevelHUDState(kind: kind, value: value)
    }

    private func scheduleHideLevelHUD() {
        levelHideTask?.cancel()
        levelHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(550))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) { levelHUD = nil }
        }
    }

    private func iconButton(_ title: String, symbol: String, action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(minWidth: 40, minHeight: 40)
                .contentShape(Rectangle())
        }
    }

    private func failurePanel(_ message: String, compactHeight: Bool) -> some View {
        VStack(spacing: compactHeight ? 8 : 12) {
            ScrollView {
                VStack(spacing: compactHeight ? 6 : 10) {
                    Label("播放遇到问题", systemImage: "exclamationmark.triangle.fill")
                        .font(compactHeight ? .subheadline.weight(.semibold) : .headline)
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(compactHeight ? .caption : .body)
                    Text("若离线文件丢失或损坏，请返回详情页重新下载。不会自动改用在线播放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            Button("返回", action: closePlayer)
                .buttonStyle(.borderedProminent)
                .controlSize(compactHeight ? .small : .regular)
        }
        .multilineTextAlignment(.center)
        .padding(compactHeight ? 12 : 16)
        .frame(maxWidth: 400)
        .frame(maxHeight: compactHeight ? .infinity : 260)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .padding(10)
    }
}
