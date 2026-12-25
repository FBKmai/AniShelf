import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct RuleImportSheetView: View {
    let model: SettingsViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var filePicker = false
    @State private var reading = false
    @State private var revision = 0
    @State private var preview: RuleImportPreview?
    @State private var problem: String?
    @State private var submitting = false
    private nonisolated static let limit = 262_144

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("从文件导入", systemImage: "doc") { filePicker = true }
                    PasteButton(payloadType: String.self) { values in
                        if let value = values.first { replace(value) }
                    }
                    TextEditor(text: Binding(get: { text }, set: { replace($0) }))
                        .font(.callout.monospaced()).frame(minHeight: 144)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .accessibilityLabel("粘贴或编辑 JSON 规则")
                } header: { Text("单条 JSON 规则") } footer: {
                    Text("支持 UTF-8 文本，最大 256 KiB。仅转换 KazumiRules API 安全子集，不执行脚本或 XPath。")
                }
                if let problem {
                    Section("无法导入") { Label(problem, systemImage: "exclamationmark.triangle") }
                } else if let preview {
                    result(preview)
                } else if reading || !text.isEmpty {
                    ProgressView(reading ? "正在读取…" : "正在校验规则…")
                }
            }
            .disabled(reading || submitting)
            .navigationTitle("导入 JSON / Kazumi 规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(submitting) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确认导入") { submit() }
                        .disabled(reading || submitting || preview?.isSafe != true || preview?.rejectionReason != nil)
                }
            }
            .interactiveDismissDisabled(submitting)
            .fileImporter(isPresented: $filePicker, allowedContentTypes: [.json, .plainText]) { selection in
                Task { @MainActor in
                    guard case let .success(url) = selection else {
                        replace("", error: "无法访问所选文件。")
                        return
                    }
                    reading = true
                    replace("")
                    defer { reading = false }
                    do { replace(try await Self.read(url)) }
                    catch { replace("", error: "请选择可读取、不超过 256 KiB 的 UTF-8 文本。") }
                }
            }
            .task(id: revision) { await validate(revision) }
        }
    }

    private func replace(_ value: String, error: String? = nil) {
        revision += 1
        preview = nil
        let tooLarge = value.utf8.count > Self.limit
        text = tooLarge ? "" : value
        problem = tooLarge ? "规则不能超过 256 KiB。" : error
    }

    private nonisolated static func read(_ url: URL) async throws -> String {
        let acquired = url.startAccessingSecurityScopedResource()
        defer { if acquired { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while data.count <= limit, let chunk = try file.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
        }
        guard !data.isEmpty, data.count <= limit, let value = String(data: data, encoding: .utf8) else {
            throw AppError.ruleRejected(reason: "文件格式无效。")
        }
        return value
    }

    private func validate(_ ticket: Int) async {
        guard !text.isEmpty else { return }
        do {
            try await Task.sleep(for: .milliseconds(250))
            let result = try await model.preview(Data(text.utf8))
            guard revision == ticket, !Task.isCancelled else { return }
            preview = result
        } catch {
            if revision == ticket && !Task.isCancelled { problem = "无法生成预览，请检查规则和本地目录。" }
        }
    }

    private func submit() {
        guard let preview, preview.isSafe, preview.rejectionReason == nil, !submitting else { return }
        submitting = true
        let data = Data(text.utf8)
        Task {
            defer { submitting = false }
            if await model.confirmImport(preview, data: data) { dismiss() }
            else {
                self.preview = nil
                problem = model.notice ?? "无法导入，请重新预览。"
            }
        }
    }

    @ViewBuilder private func result(_ item: RuleImportPreview) -> some View {
        if item.isSafe {
            Section("规则预览") {
                LabeledContent("源站", value: item.rule.displayName)
                Text(verbatim: item.rule.baseURL)
                    .font(.callout.monospaced())
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.layoutDirection, .leftToRight)
                VStack(alignment: .leading, spacing: 4) {
                    Text("支持的能力")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    let summary = capabilities(item.supportedCapabilities)
                    Text(summary.isEmpty ? "无" : summary)
                        .font(.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        } else {
            Section("已拒绝") {
                Label(item.rejectionReason ?? "未通过安全检查。", systemImage: "xmark.shield")
            }
        }
        if !item.unsupportedNotes.isEmpty {
            Section("不支持项") { ForEach(item.unsupportedNotes, id: \.self) { Text($0) } }
        }
        if !item.warnings.isEmpty {
            Section("安全提醒") {
                ForEach(item.warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle") }
            }
        }
    }

    private func capabilities(_ flags: SourceCapabilities) -> String {
        let names: [(SourceCapabilities, String)] = [(.search, "搜索"), (.detail, "详情"), (.directMedia, "直链"),
            (.webResolve, "网页解析"), (.onlinePlay, "在线播放"), (.offlineHLS, "HLS 下载"),
            (.offlineMP4, "MP4 下载"), (.accountLogin, "账户登录")]
        return names.filter { flags.contains($0.0) }.map { $0.1 }.joined(separator: "、")
    }
}
