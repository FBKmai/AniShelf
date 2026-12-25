import SwiftUI

/// Standalone entry. Inside AdaptiveShellView install SettingsSidebarView and
/// SettingsDetailView instead: the shell already owns both navigation stacks.
@MainActor
struct SettingsScreenView: View {
    let model: SettingsViewModel

    var body: some View {
        DuoGeometryReaderView { metrics in
            if ShellPanes(metrics).secondary != nil {
                CreaseAvoidingSplitContainer(metrics: metrics) {
                    NavigationStack { SettingsCategories(model: model, split: true) }
                } secondary: {
                    NavigationStack { SettingsDetailView(model: model) }
                }
            } else {
                NavigationStack { SettingsCategories(model: model, split: false) }
            }
        }
    }
}

@MainActor
struct SettingsSidebarView: View {
    let model: SettingsViewModel
    @Environment(SceneRouter.self) private var router
    @Environment(\.duoLayoutMetrics) private var metrics
    private var split: Bool { ShellPanes(metrics).secondary != nil }

    var body: some View {
        SettingsCategories(model: model, split: split)
            .onChange(of: split, initial: true) { _, _ in syncDetail() }
            .onChange(of: router.selectedTab) { _, _ in syncDetail() }
            .onDisappear {
                if router.selectedTab != .settings { router.setPath([], for: .settings) }
            }
    }

    // The frozen shell only mounts a detail for a nonempty path. Reserve this marker
    // exclusively on .settings, and don't change the search tab's group selection.
    private func syncDetail() {
        let path: [ShellRoute] = split && router.selectedTab == .settings ? [.aggregatedGroup("settings")] : []
        guard router.path(for: .settings) != path else { return }
        let selection = router.selectedAggregatedGroupID
        router.setPath(path, for: .settings)
        router.selectedAggregatedGroupID = selection
    }
}

@MainActor
private struct SettingsCategories: View {
    let model: SettingsViewModel
    let split: Bool

    var body: some View {
        List {
            Section {
                ForEach(SettingsCategory.allCases, id: \.self) { category in
                    if split {
                        Button { model.category = category } label: {
                            HStack {
                                Label(category.rawValue, systemImage: category.symbol)
                                Spacer()
                                if model.category == category { Image(systemName: "checkmark") }
                            }
                        }
                        .foregroundStyle(model.category == category ? Color.accentColor : Color.primary)
                    } else {
                        NavigationLink {
                            if category == .accounts {
                                AccountList(model: model.accounts, split: false)
                            } else {
                                SettingsContent(model: model, category: category)
                            }
                        } label: { Label(category.rawValue, systemImage: category.symbol) }
                    }
                }
            }
            if split && model.category == .accounts {
                AccountRows(model: model.accounts, split: true)
            }
        }
        .navigationTitle("设置")
        .task { await model.load() }
        .refreshable { await model.load() }
    }
}

@MainActor
struct SettingsDetailView: View {
    let model: SettingsViewModel

    var body: some View {
        SettingsContent(model: model, category: model.category)
    }
}

@MainActor
private struct SettingsContent: View {
    let model: SettingsViewModel
    let category: SettingsCategory

    var body: some View {
        Group {
            switch category {
            case .accounts: AccountDetail(model: model.accounts)
            case .playback: PlaybackPreferencesView(model: model)
            case .sources: SourceManagementView(model: model)
            case .downloads: DownloadPreferences(model: model)
            case .about: about
            }
        }
        .navigationTitle(category.rawValue)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var about: some View {
        Form {
            Section("关于") {
                LabeledContent("版本", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                LabeledContent("构建", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—")
            }
            DiagnosticLogSection()
            Section("本机诊断") {
                LabeledContent("启用的源站", value: "\(model.rules.filter(\.enabled).count) / \(model.rules.count)")
                LabeledContent("等待清理的源站", value: "\(model.pendingResets.count)")
                Button("重新检查规则和存储") {
                    Task { await model.load(); await model.refreshStorage() }
                }
                .disabled(model.editing || model.storageBusy)
                if let message = model.notice ?? model.storageError { Text(message) }
                if let storage = model.storage {
                    LabeledContent("可用空间", value: StorageManager.formattedBytes(storage.availableDiskBytes))
                }
            }
        }
    }
}

private struct DiagnosticLogSection: View {
    @State private var report: URL?
    @State private var notice: String?
    @State private var confirmClear = false

    var body: some View {
        Section {
            Button("生成诊断日志", systemImage: "doc.text") {
                do {
                    let url = URL.temporaryDirectory.appending(path: "AniShelf-\(UUID().uuidString.prefix(8)).txt")
                    try DeviceLog.shared.report().write(to: url, atomically: true, encoding: .utf8)
                    if let report { try? FileManager.default.removeItem(at: report) }
                    report = url
                    notice = nil
                } catch { notice = "日志生成失败，请检查可用空间。" }
            }
            if let report {
                ShareLink(item: report) { Label("分享或存储日志文件", systemImage: "square.and.arrow.up") }
            }
            Button("清除日志", role: .destructive) { confirmClear = true }
            if let notice { Text(notice).foregroundStyle(.secondary) }
        } header: {
            Text("诊断日志")
        } footer: {
            Text("仅在本机记录最近的播放、下载和封面事件，不含搜索词、片名、播放链接或账号。复现问题后生成文件，再手动分享。")
        }
        .confirmationDialog("清除本机诊断日志？", isPresented: $confirmClear) {
            Button("清除", role: .destructive) {
                do {
                    try DeviceLog.shared.clear()
                    if let report { try? FileManager.default.removeItem(at: report) }
                    report = nil
                    notice = "日志已清除。"
                } catch { notice = "暂时无法清除日志。" }
            }
        }
    }
}

@MainActor
private struct DownloadPreferences: View {
    @Bindable var model: SettingsViewModel

    var body: some View {
        Form {
            Section {
                Toggle("仅在 Wi-Fi 下下载", isOn: $model.downloads.wifiOnly)
                Stepper(value: $model.downloads.maxConcurrentJobs, in: 1...6) {
                    Text("同时下载：\(model.downloads.maxConcurrentJobs)")
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .onChange(of: model.downloads.maxConcurrentJobs) { _, count in
                    if model.downloads.maxConcurrentPerSource > count { model.downloads.maxConcurrentPerSource = count }
                }
                Stepper(value: $model.downloads.maxConcurrentPerSource,
                        in: 1...max(1, model.downloads.maxConcurrentJobs)) {
                    Text("每站并发：\(model.downloads.maxConcurrentPerSource)")
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Stepper(value: $model.downloads.maxAutoRetries, in: 0...5) {
                    Text("自动重试：\(model.downloads.maxAutoRetries) 次")
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Stepper(value: $model.downloads.minimumFreeDiskBytes,
                        in: 536_870_912...10_737_418_240, step: 536_870_912) {
                    Text("预留空间：\(StorageManager.formattedBytes(model.downloads.minimumFreeDiskBytes))")
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: { Text("下载策略") } footer: { Text("已在传输的任务不会因更改配置而中断。") }
            Section("本机存储") {
                if let summary = model.storage {
                    LabeledContent("离线视频", value: StorageManager.formattedBytes(summary.totalOfflineBytes))
                    LabeledContent("封面缓存", value: StorageManager.formattedBytes(summary.coverCacheBytes))
                    LabeledContent("可用空间", value: StorageManager.formattedBytes(summary.availableDiskBytes))
                }
                if model.storageBusy { ProgressView("正在检查…") }
                if let error = model.storageError { Text(error) }
                Button("核对离线文件并刷新") { Task { await model.refreshStorage(reconcile: true) } }
                    .disabled(model.storageBusy)
            }
        }
        .task { await model.refreshStorage() }
    }
}
