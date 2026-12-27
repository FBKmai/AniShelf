import AVFoundation
import SwiftUI

/// Responsive player settings panel usable in a compact modal sheet, split side panel,
/// or Duo tabletop bottom deck. Strictly excludes OP/ED skip and Up-Next countdown.
@MainActor
struct PlayerMoreSheetView: View {
    let session: PlaybackSession
    var showHeader: Bool = true
    let onClose: @MainActor () -> Void

    @ScaledMetric(relativeTo: .subheadline) private var rateCellWidth: CGFloat = 76
    @ScaledMetric(relativeTo: .caption) private var optionCellWidth: CGFloat = 96

    private static let sleepPresets: [(label: String, minutes: Int?)] = [
        ("关闭", nil),
        ("播完本集", 0),
        ("15 分钟", 15),
        ("30 分钟", 30),
        ("45 分钟", 45),
        ("60 分钟", 60),
        ("90 分钟", 90)
    ]

    var body: some View {
        VStack(spacing: 0) {
            if showHeader {
                HStack {
                    Text("播放设置")
                        .font(.headline)
                    Spacer()
                    Button(action: onClose) {
                        Label("关闭播放设置", systemImage: "xmark")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                Divider()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    speedSection
                    aspectSection
                    if session.queue.canSwitchRoute {
                        routeSection
                    }
                    sleepTimerSection
                    togglesAndToolsSection
                }
                .padding(16)
            }
        }
        .background(Color(.secondarySystemBackground))
        .environment(\.colorScheme, .dark)
    }

    private var speedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("播放倍速")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(session.playbackRate.formatted())×")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.mint)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: rateCellWidth), spacing: 8)], spacing: 8) {
                ForEach(PlaybackPreferences.supportedPlaybackRates, id: \.self) { rate in
                    let selected = abs(session.playbackRate - rate) < 0.01
                    Button {
                        session.setRate(rate)
                    } label: {
                        Text("\(rate.formatted())×")
                            .font(.subheadline.monospacedDigit().weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(selected ? Color.mint : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var aspectSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("画面比例")
                .font(.subheadline.weight(.semibold))
            LazyVGrid(columns: [GridItem(.adaptive(minimum: optionCellWidth), spacing: 8)], spacing: 8) {
                ForEach(VideoAspectMode.allCases) { mode in
                    let selected = session.aspectMode == mode
                    Button {
                        session.setAspectMode(mode)
                    } label: {
                        Text(mode.displayTitle)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundStyle(selected ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .padding(.horizontal, 8)
                            .background(selected ? Color.mint : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var routeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("切换线路")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if session.isSwitchingRoute {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], spacing: 8) {
                ForEach(session.queue.availableRoutes) { route in
                    let selected = session.queue.currentRouteID == route.id
                    Button {
                        Task { await session.switchRoute(to: route) }
                    } label: {
                        HStack(spacing: 4) {
                            if selected {
                                Image(systemName: "checkmark")
                                    .font(.caption2.weight(.bold))
                            }
                            Text(route.name)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .font(.caption.weight(selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.black : Color.white)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .padding(.horizontal, 10)
                        .background(selected ? Color.mint : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .disabled(session.isSwitchingRoute || selected)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var sleepTimerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("定时关闭")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if session.sleepTimer.isActive {
                    Text(session.sleepTimer.displayTitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.mint)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: optionCellWidth), spacing: 8)], spacing: 8) {
                ForEach(Self.sleepPresets, id: \.label) { preset in
                    let selected = isSleepPresetSelected(preset.minutes)
                    Button {
                        applySleepPreset(preset.minutes)
                    } label: {
                        Text(preset.label)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundStyle(selected ? Color.black : Color.white)
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .padding(.horizontal, 8)
                            .background(selected ? Color.mint : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var togglesAndToolsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("更多功能")
                .font(.subheadline.weight(.semibold))

            Toggle(isOn: Binding(
                get: { session.autoPlayNext },
                set: { session.autoPlayNext = $0 }
            )) {
                Label("播完自动播放下一集", systemImage: "forward.end")
                    .font(.subheadline)
            }
            .tint(.mint)

            Toggle(isOn: Binding(
                get: { session.preferences.showStatsOverlay },
                set: { session.preferencesStore?.preferences.showStatsOverlay = $0 }
            )) {
                Label("视频统计信息面板", systemImage: "chart.bar.doc.horizontal")
                    .font(.subheadline)
            }
            .tint(.mint)
            .disabled(session.preferencesStore == nil)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { outputControls }
                VStack(spacing: 10) { outputControls }
            }
        }
    }

    @ViewBuilder
    private var outputControls: some View {
        if PictureInPictureController.isSupported {
            Button {
                session.pipController.toggle()
                onClose()
            } label: {
                Label(session.pipController.isActive ? "退出画中画" : "画中画", systemImage: "pip.enter")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .disabled(!session.pipController.isPossible && !session.pipController.isActive)
            .accessibilityIdentifier("player.pip")
        }

        HStack(spacing: 6) {
            AirPlayRoutePickerView()
                .frame(width: 28, height: 28)
            Text(session.player.allowsExternalPlayback ? "投屏 / 音频" : "直连 · 仅音频输出")
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, minHeight: 40)
        .padding(.horizontal, 10)
        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    private func isSleepPresetSelected(_ minutes: Int?) -> Bool {
        switch (minutes, session.sleepTimer) {
        case (nil, .off): return true
        case (0, .endOfEpisode): return true
        case (let mins?, .countdown(let deadline)) where mins > 0:
            let remaining = deadline.timeIntervalSinceNow / 60
            return remaining > Double(mins - 15) && remaining <= Double(mins) + 0.5
        default:
            return false
        }
    }

    private func applySleepPreset(_ minutes: Int?) {
        guard let minutes else {
            session.setSleepTimer(.off)
            return
        }
        if minutes == 0 {
            session.setSleepTimer(.endOfEpisode)
        } else {
            session.setSleepTimer(.countdown(deadline: Date().addingTimeInterval(TimeInterval(minutes * 60))))
        }
    }
}
