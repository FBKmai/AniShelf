import SwiftUI

func downloadSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .binary)
}

@MainActor
struct DownloadStorageBar: View {
    let model: DownloadsViewModel
    @State private var expanded = false
    @State private var titles: [UUID: String] = [:]
    @State private var failedTitles = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let summary = model.storage {
                Button {
                    expanded.toggle()
                } label: {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("存储空间", systemImage: "internaldrive")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Spacer(minLength: 4)
                            Text(expanded ? "收起" : "按作品查看")
                                .font(.caption)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 12) {
                                metric("离线文件", summary.totalOfflineBytes)
                                Divider()
                                metric("封面缓存", summary.coverCacheBytes)
                                Divider()
                                metric("设备可用", summary.availableDiskBytes)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            VStack(spacing: 6) {
                                LabeledContent("离线文件", value: downloadSize(summary.totalOfflineBytes))
                                LabeledContent("封面缓存", value: downloadSize(summary.coverCacheBytes))
                                LabeledContent("设备可用", value: downloadSize(summary.availableDiskBytes))
                            }
                            .font(.subheadline.monospacedDigit())
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Match the coordinator's 2 GiB reservation, even on decimal-display devices.
                if summary.availableDiskBytes < 2 * 1024 * 1024 * 1024 {
                    Label("可用空间不足 2 GB，请先释放空间。", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.red)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                }
                if expanded { breakdown(summary) }
            } else if !model.storageFailed {
                ProgressView("正在统计存储空间")
            }
            if model.storageFailed {
                Button {
                    Task { await model.refreshStorage() }
                } label: {
                    Label(model.storage == nil ? "无法读取存储空间，点此重试" : "刷新失败，点此更新上次统计",
                          systemImage: "arrow.clockwise")
                }
                .font(.footnote)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private func metric(_ name: String, _ bytes: Int64) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(downloadSize(bytes))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func breakdown(_ summary: StorageSummaryDTO) -> some View {
        let sizes = summary.workSizes.filter { $0.value > 0 }.sorted {
            $0.value == $1.value ? $0.key.uuidString < $1.key.uuidString : $0.value > $1.value
        }
        return VStack(alignment: .leading, spacing: 10) {
            Divider()
            if sizes.isEmpty {
                Text("暂无可统计的离线作品").foregroundStyle(.secondary)
            } else {
                ForEach(sizes, id: \.key) { item in
                    LabeledContent(titles[item.key] ?? "作品 \(item.key.uuidString.prefix(6))",
                                   value: downloadSize(item.value))
                }
                if failedTitles { Text("作品名暂不可用，已显示编号。").foregroundStyle(.secondary) }
                Text("同一文件可能由多部作品共用，明细之和不一定等于离线总量。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.footnote.monospacedDigit())
        .task(id: Set(summary.workSizes.keys)) {
            guard !sizes.isEmpty else { return }
            do {
                let names = try await model.workTitles()
                guard !Task.isCancelled else { return }
                titles = names
                failedTitles = false
            } catch {
                if !Task.isCancelled { failedTitles = true }
            }
        }
    }
}
