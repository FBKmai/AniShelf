import SwiftUI

@MainActor
struct PlaybackPreferencesView: View {
    let model: SettingsViewModel
    @State private var confirmClearHistory = false
    @State private var confirmClearSearches = false
    @State private var confirmResetDefaults = false
    @State private var statusNotice: String?

    var body: some View {
        @Bindable var preferencesStore = model.playbackPreferences
        Form {
            Section("播放行为") {
                Picker("默认倍速", selection: $preferencesStore.preferences.defaultPlaybackRate) {
                    ForEach(PlaybackPreferences.supportedPlaybackRates, id: \.self) { rate in
                        Text(formattedRate(rate)).tag(rate)
                    }
                }
                Toggle("播完自动播放下一集", isOn: $preferencesStore.preferences.autoPlayNext)
                Picker("默认画面比例", selection: $preferencesStore.preferences.aspectMode) {
                    ForEach(VideoAspectMode.allCases) { mode in
                        Text(mode.displayTitle).tag(mode)
                    }
                }
                Toggle("启用视频统计信息面板", isOn: $preferencesStore.preferences.showStatsOverlay)
            }

            Section("手势与浮窗") {
                Toggle("启用播放器手势", isOn: $preferencesStore.preferences.gesturesEnabled)
                Picker("双击快进/快退", selection: $preferencesStore.preferences.doubleTapSeekSeconds) {
                    ForEach(PlaybackPreferences.supportedDoubleTapSeekSteps, id: \.self) { seconds in
                        Text("\(seconds) 秒").tag(seconds)
                    }
                }
                .disabled(!preferencesStore.preferences.gesturesEnabled)
                Picker("长按倍速", selection: $preferencesStore.preferences.longPressBoostRate) {
                    ForEach(PlaybackPreferences.supportedLongPressBoostRates, id: \.self) { rate in
                        Text(formattedRate(rate)).tag(rate)
                    }
                }
                .disabled(!preferencesStore.preferences.gesturesEnabled)
                Toggle("允许最小化为迷你浮条", isOn: $preferencesStore.preferences.miniPlayerEnabled)
            }

            Section {
                Toggle("切回桌面自动开启画中画", isOn: $preferencesStore.preferences.autoStartPiP)
                Toggle("退到后台继续播放音频", isOn: $preferencesStore.preferences.allowBackgroundAudio)
            } header: {
                Text("画中画与后台")
            } footer: {
                Text("画中画和后台音频行为受系统电源与媒体策略约束，更改将对后续播放生效。")
            }

            Section("记录与重置") {
                Button("清空观看历史", role: .destructive) {
                    confirmClearHistory = true
                }
                Button("清空搜索历史", role: .destructive) {
                    confirmClearSearches = true
                }
                Button("恢复默认播放设置", role: .destructive) {
                    confirmResetDefaults = true
                }
                if let statusNotice {
                    Text(statusNotice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .confirmationDialog("清空观看历史？", isPresented: $confirmClearHistory, titleVisibility: .visible) {
            Button("清空观看历史", role: .destructive) {
                model.history.clearAllStreams()
                statusNotice = "已清空观看历史与剧集进度。"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清除本机的最近播放记录和剧集播放进度，不会删除离线视频文件。")
        }
        .confirmationDialog("清空搜索历史？", isPresented: $confirmClearSearches, titleVisibility: .visible) {
            Button("清空搜索历史", role: .destructive) {
                model.history.removeSearch()
                statusNotice = "已清空搜索历史。"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清除所有本机保存的搜索关键词记录。")
        }
        .confirmationDialog("恢复默认播放设置？", isPresented: $confirmResetDefaults, titleVisibility: .visible) {
            Button("恢复默认设置", role: .destructive) {
                model.playbackPreferences.resetToDefaults()
                statusNotice = "已恢复默认播放设置。"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将把播放倍速、手势、画面比例和画中画选项重置为默认值。")
        }
    }

    private func formattedRate(_ rate: Float) -> String {
        let hundredths = Int((rate * 100).rounded())
        if hundredths % 10 == 0 {
            return String(format: "%.1f×", rate)
        }
        return String(format: "%.2f×", rate)
    }
}
