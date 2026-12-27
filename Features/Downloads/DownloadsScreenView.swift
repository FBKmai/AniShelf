import SwiftUI

/// Install in AdaptiveShellView's .downloads root. In its detail builder use
/// DownloadsInspectorView(model:) for the downloads tab, sharing this scene's model.
@MainActor
struct DownloadsScreenView: View {
    let model: DownloadsViewModel
    @Environment(SceneRouter.self) private var router
    @Environment(\.duoLayoutMetrics) private var metrics
    @State private var confirmClear = false
    @State private var expandedID: UUID?
    @State private var collapsedWorkIDs: Set<String> = []

    private var split: Bool { ShellPanes(metrics).secondary != nil }

    var body: some View {
        @Bindable var bindableModel = model
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                DownloadStorageBar(model: model)
                if !model.resumableIDs.isEmpty || !model.retryableIDs.isEmpty {
                    quickActionBar
                }
                if model.restoreFailed {
                    ContentUnavailableView {
                        Label("无法读取下载队列", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("请解锁设备后重试。已有下载记录不会被清除。")
                    } actions: {
                        Button("重新读取") { Task { await model.refresh() } }
                            .buttonStyle(.bordered)
                    }
                } else if !model.loaded {
                    ProgressView("正在读取下载队列").frame(maxWidth: .infinity)
                } else if model.sections.isEmpty {
                    ContentUnavailableView("暂无下载任务", systemImage: "arrow.down.circle",
                        description: Text("在作品详情中选择剧集即可添加下载。"))
                } else {
                    Picker("分组方式", selection: $bindableModel.groupingMode) {
                        ForEach(DownloadsViewModel.GroupingMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("下载列表分组方式")

                    switch model.groupingMode {
                    case .byStatus:
                        ForEach(DownloadSection.allCases, id: \.self) { section in
                            if let rows = model.sections[section] {
                                Section {
                                    ForEach(rows) { row in
                                        card(row)
                                    }
                                } header: {
                                    HStack {
                                        Text(section.rawValue).font(.headline)
                                        Text(rows.count, format: .number)
                                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                    .padding(.top, 6)
                                    .accessibilityElement(children: .combine)
                                    .accessibilityAddTraits(.isHeader)
                                }
                            }
                        }
                    case .byWork:
                        ForEach(model.workSummaries) { summary in
                            workGroupCard(summary)
                        }
                    }
                }
            }
            .padding()
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("下载中心")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("全部暂停", systemImage: "pause.circle") {
                        Task { await model.pauseAll() }
                    }
                    .disabled(model.pausableIDs.isEmpty || !model.pending.isEmpty)
                    Button("全部继续", systemImage: "play.circle") {
                        Task { await model.resumeAll() }
                    }
                    .disabled(model.resumableIDs.isEmpty || !model.pending.isEmpty)
                    Button("全部重试失败", systemImage: "arrow.clockwise.circle") {
                        Task { await model.retryAllFailed() }
                    }
                    .disabled(model.retryableIDs.isEmpty || !model.pending.isEmpty)
                    Divider()
                    Button("清除已完成记录", systemImage: "list.bullet.rectangle", role: .destructive) {
                        confirmClear = true
                    }
                    .disabled(model.sections[.completed] == nil || !model.pending.isEmpty)
                } label: {
                    Label("批量操作", systemImage: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("清除已完成记录？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清除记录", role: .destructive) { Task { await model.clearCompleted() } }
            Button("取消", role: .cancel) {}
        } message: { Text("只清除下载记录，番库中的离线文件会保留。") }
        .alert("下载中心", isPresented: Binding(get: { model.notice != nil }, set: { visible in
            if !visible { model.notice = nil }
        })) {
            Button("好") { model.notice = nil }
        } message: { Text(model.notice ?? "") }
        .task { await model.observe() }
        .task(id: model.storageRevision) {
            // A burst of completed/cancelled jobs only needs one disk inventory.
            if model.storage != nil {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            }
            await model.refreshStorage()
        }
        .refreshable { await model.refresh() }
        .onChange(of: split, initial: true) { _, _ in syncDetail() }
        .onChange(of: model.selected?.id) { _, _ in syncDetail() }
        .onChange(of: router.selectedTab) { _, _ in syncDetail() }
        .onDisappear {
            if router.selectedTab != .downloads { router.setPath([], for: .downloads) }
        }
    }

    // Shell already places both stacks in asymmetric safe frames, including real
    // horizontal/vertical divisions. Never split the primary frame a second time.
    // ShellRoute has no job case: route to the job's actual work group on this tab
    // only. The inspector follows the selected job, not the group's episode list.
    private func syncDetail() {
        let path: [ShellRoute]
        if router.selectedTab == .downloads, split, let selected = model.selected {
            path = [.aggregatedGroup(selected.job.canonicalAnimeID)]
        } else {
            path = []
        }
        guard router.path(for: .downloads) != path else { return }
        let searchSelection = router.selectedAggregatedGroupID
        router.setPath(path, for: .downloads)
        router.selectedAggregatedGroupID = searchSelection
    }

    private var quickActionBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                quickActionPills
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 8) {
                quickActionPills
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var quickActionPills: some View {
        if !model.resumableIDs.isEmpty {
            Button {
                Task { await model.resumeAll() }
            } label: {
                Label("全部继续 (\(model.resumableIDs.count))", systemImage: "play.fill")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(!model.pending.isEmpty)
        }
        if !model.retryableIDs.isEmpty {
            Button {
                Task { await model.retryAllFailed() }
            } label: {
                Label("重试失败项 (\(model.retryableIDs.count))", systemImage: "arrow.clockwise")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .disabled(!model.pending.isEmpty)
        }
    }

    private func workGroupCard(_ summary: DownloadWorkSummary) -> some View {
        let isExpanded = Binding<Bool>(
            get: { !collapsedWorkIDs.contains(summary.id) },
            set: { expanded in
                if expanded {
                    collapsedWorkIDs.remove(summary.id)
                } else {
                    collapsedWorkIDs.insert(summary.id)
                }
            }
        )
        return DisclosureGroup(isExpanded: isExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(summary.rows) { row in
                    card(row, nested: true)
                }
            }
            .padding(.top, 10)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(summary.animeTitle)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                Text("已完成 \(summary.completedCount) / \(summary.totalCount) 集")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                ProgressView(value: summary.aggregateProgress, total: 1)
                    .progressViewStyle(.linear)
                    .accessibilityLabel("作品总下载进度")
            }
            .padding(.vertical, 2)
        }
        .padding(split ? 10 : 14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func card(_ row: DownloadRowModel, nested: Bool = false) -> some View {
        let highlighted = split && model.selected?.id == row.id
        let expanded = !split && expandedID == row.id
        let radius: CGFloat = nested ? 12 : 16
        let fill = nested ? Color(uiColor: .tertiarySystemGroupedBackground)
                          : Color(uiColor: .secondarySystemGroupedBackground)
        return VStack(alignment: .leading, spacing: 12) {
            Button {
                model.select(row)
                if !split { expandedID = expanded ? nil : row.id }
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        DownloadHeading(job: row.job)
                        Spacer(minLength: 4)
                        Image(systemName: split ? (highlighted ? "checkmark.circle.fill" : "chevron.right")
                                              : (expanded ? "chevron.up" : "chevron.down"))
                            .font(.footnote).foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
                    }
                    TransferProgress(row: row)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(split ? "在检查器中查看任务" : (expanded ? "收起详情" : "展开详情"))
            .accessibilityAddTraits(highlighted ? .isSelected : [])
            if expanded {
                DownloadDiagnostics(job: row.job)
            } else if row.job.state == .failed, let error = row.job.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.secondary)
            }
            DownloadControls(model: model, row: row)
        }
        .padding(split ? 10 : 14)
        .background(fill, in: RoundedRectangle(cornerRadius: radius))
        .overlay {
            if highlighted {
                RoundedRectangle(cornerRadius: radius).strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }
}

@MainActor
struct DownloadsInspectorView: View {
    let model: DownloadsViewModel

    var body: some View {
        Group {
            if let row = model.selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        DownloadHeading(job: row.job)
                        TransferProgress(row: row)
                        DownloadControls(model: model, row: row)
                        Divider()
                        DownloadDiagnostics(job: row.job)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                }
                .id(row.id)
            } else {
                ContentUnavailableView("请选择下载任务", systemImage: "arrow.down.circle")
            }
        }
        .navigationTitle("任务详情")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DownloadHeading: View {
    let job: DownloadJobSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(job.animeTitle)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text(episode)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { source; route }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) { source; route }
            }
            .font(.caption)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var episode: String {
        guard let number = job.episodeNumber, number.isFinite else { return job.episodeTitle }
        let index = "第\(number.formatted())集"
        if job.episodeTitle.isEmpty { return index }
        if job.episodeTitle.contains(index) { return job.episodeTitle }
        return "\(index) · \(job.episodeTitle)"
    }

    private var source: some View {
        Text(job.sourceName)
            .fontWeight(.medium)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
    }
    private var route: some View {
        Label(job.routeName, systemImage: "captions.bubble")
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
private struct TransferProgress: View {
    let row: DownloadRowModel

    var body: some View {
        let job = row.job
        let status = job.state.presentation
        let fraction = job.progress.isFinite ? min(1, max(0, job.progress)) : 0
        let unknown = job.state == .resolving || (job.state == .downloading && fraction == 0 && (job.expectedBytes ?? 0) <= 0)
        let title = Label(status.title, systemImage: status.symbol)
            .foregroundStyle(status.tint)
            .fontWeight(.medium)
        VStack(alignment: .leading, spacing: 7) {
            if unknown || (fraction == 0 && job.state != .downloading) {
                title
            } else {
                let value = fraction.formatted(.percent.precision(.fractionLength(0)))
                let progress = Text(job.assetType == .nativeHLS && job.state != .completed ? "分段进度 \(value)" : value)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { title; Spacer(minLength: 4); progress }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { title; progress }
                }
            }
            ProgressView(value: unknown ? nil : fraction, total: 1)
                .progressViewStyle(.linear)
                .accessibilityLabel("下载进度")
            if job.downloadedBytes > 0 || job.state == .downloading || job.state == .verifying {
                ViewThatFits(in: .horizontal) {
                    HStack { size; Spacer(minLength: 6); speed }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 4) { size; speed }
                }
                .foregroundStyle(.secondary)
            }
            if job.state == .queued, let message = job.errorMessage {
                Text(message).foregroundStyle(.secondary)
            } else if job.state == .verifying {
                Text("正在校验离线文件，入库后即可播放。").foregroundStyle(.secondary)
            } else if job.state == .downloading && fraction == 1 {
                Text("正在等待系统交付文件，尚未完成校验。").foregroundStyle(.secondary)
            } else if job.state == .downloading && fraction == 0 && job.downloadedBytes == 0 {
                Text(job.assetType == .nativeHLS ? "正在等待首个视频分段。" : "已开始请求，正在等待文件数据。")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote.monospacedDigit())
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var size: some View {
        let job = row.job
        let written = downloadSize(job.downloadedBytes)
        let total = job.expectedBytes.flatMap { $0 > 0 ? downloadSize($0) : nil }
        Group {
            if job.assetType == .nativeHLS && job.downloadedBytes == 0 {
                Text("HLS · 按视频时长计进度")
            } else if job.assetType == .nativeHLS && total == nil {
                Text("已接收 \(written)")
            } else {
                Text("\(written) / \(total ?? "总量未知")")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var speed: some View {
        if row.job.state == .downloading && (row.job.assetType != .nativeHLS || row.job.downloadedBytes > 0) {
            Group {
                if let rate = row.bytesPerSecond {
                    Text("约 \(downloadSize(rate))/秒")
                } else {
                    Text("速度待测")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct DownloadDiagnostics: View {
    let job: DownloadJobSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if job.state == .failed && (job.errorMessage ?? "").isEmpty {
                Text("此任务没有保留失败原因。进度仅表示传输进度，不代表已通过校验或入库。")
            } else {
                Text(job.state.presentation.detail)
            }
            if job.state != .queued, let error = job.errorMessage, !error.isEmpty {
                Label("错误诊断", systemImage: "exclamationmark.triangle").fontWeight(.semibold)
                Text(error).textSelection(.enabled)
            }
            LabeledContent("重试次数", value: job.retryCount.formatted())
            if let type = job.assetType {
                LabeledContent("文件类型", value: type == .nativeHLS ? "HLS" : "MP4")
            }
            LabeledContent("最后更新", value: job.updatedAt.formatted(date: .abbreviated, time: .shortened))
        }
        .font(.subheadline)
    }
}

@MainActor
private struct DownloadControls: View {
    let model: DownloadsViewModel
    let row: DownloadRowModel
    @Environment(SceneRouter.self) private var router
    @State private var confirmCancel = false

    var body: some View {
        let job = row.job
        VStack(alignment: .leading, spacing: 8) {
            switch job.state {
            case .queued where job.errorMessage == DownloadConfiguration.waitingForWiFi:
                Button("前往设置", systemImage: "wifi") { router.selectTab(.settings) }
                    .frame(minHeight: 44)
            case .waitingForVerification:
                Text("完成验证后，返回这里点“继续”。").font(.footnote)
                Button {
                    Task { await model.openVerification(for: job, router: router) }
                } label: {
                    Label("打开安全验证", systemImage: "checkmark.shield").frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
            case .waitingForLogin:
                Text("请重新登录\(job.sourceName)，再点“继续”。").font(.footnote)
                Button("前往设置", systemImage: "person.crop.circle") {
                    router.selectedSourceID = job.sourceID
                    router.selectTab(.settings)
                }
                .frame(minHeight: 44)
            case .completed:
                Button {
                    Task { await model.playOffline(job, router: router) }
                } label: {
                    Label("离线播放", systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
            case .paused:
                Text("继续时可能需要重新下载。").font(.caption).foregroundStyle(.secondary)
            default: EmptyView()
            }
            if model.pending.contains(row.id) {
                ProgressView("正在处理…").controlSize(.small)
            } else if job.state != .completed {
                HStack {
                    if DownloadAction.pause.allows(job.state) {
                        command(.pause, "暂停", "pause.fill")
                    } else if DownloadAction.resume.allows(job.state) {
                        command(.resume, "继续", "play.fill")
                    } else if DownloadAction.retry.allows(job.state) {
                        command(.retry, "重试", "arrow.clockwise")
                    } else if DownloadAction.remove.allows(job.state) {
                        command(.remove, job.state == .removing ? "重试移除" : "移除记录", "trash")
                    }
                    Spacer(minLength: 0)
                    if DownloadAction.cancel.allows(job.state) {
                        Button(role: .destructive) { confirmCancel = true } label: {
                            Label("取消下载", systemImage: "xmark.circle")
                                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                        }
                    }
                }
            }
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(model.pending.contains(row.id))
        .confirmationDialog("取消这集的下载？", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("取消下载", role: .destructive) { Task { await model.perform(.cancel, jobID: job.id) } }
            Button("保留任务", role: .cancel) {}
        } message: { Text("\(job.animeTitle) · \(job.episodeTitle)\n已下载的部分可能会丢失。") }
    }

    private func command(_ action: DownloadAction, _ title: String, _ symbol: String) -> some View {
        Button {
            Task { await model.perform(action, jobID: row.id) }
        } label: {
            Label(title, systemImage: symbol).frame(minHeight: 30)
        }
        .buttonStyle(.bordered)
    }
}

private extension DownloadState {
    var presentation: (title: String, symbol: String, tint: Color, detail: String) {
        switch self {
        case .queued: ("排队中", "clock", .secondary, "等待网络、下载名额或同站点的安全验证。")
        case .resolving: ("解析中", "link", .accentColor, "正在获取可离线保存的媒体地址。")
        case .downloading: ("下载中", "arrow.down.circle", .accentColor, "正在传输媒体。速度根据最近收到的字节数估算，完成后还需校验。")
        case .paused: ("已暂停", "pause.circle", .secondary, "点“继续”重新排队。能否保留已有进度取决于站点和文件类型。")
        case .waitingForLogin: ("需登录", "person.crop.circle.badge.exclamationmark", .orange, "站点需要有效的登录会话，任务暂时不会下载。")
        case .waitingForVerification: ("需验证", "shield.lefthalf.filled", .orange, "请在站点页面完成安全验证，返回后点“继续”。")
        case .verifying: ("校验中", "checkmark.shield", .accentColor, "正在检查文件是否可离线播放，尚未完成入库。")
        case .completed: ("已完成", "checkmark.circle.fill", .green, "已通过离线校验并加入番库。清除下载记录不会删除媒体文件。")
        case .failed: ("下载失败", "exclamationmark.circle", .red, "此任务尚未完成离线保存。")
        case .cancelled: ("已取消", "xmark.circle", .secondary, "任务已停止。如需下载，请在作品详情中重新添加。")
        case .missing: ("文件缺失", "doc.badge.ellipsis", .red, "找不到原来的离线文件。重试会重新排队下载。")
        case .removing: ("移除中", "trash", .secondary, "正在清除任务记录。如果长时间未完成，可重试移除。")
        }
    }
}
