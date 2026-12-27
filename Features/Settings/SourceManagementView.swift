import SwiftUI
import UIKit

@MainActor
struct SourceManagementView: View {
    @Bindable var model: SettingsViewModel
    @State private var importing = false
    @State private var editingDomain: DeclarativeRule?
    @State private var restore = false
    @State private var cleanup: DeclarativeRule?

    static let trustWarning = "更换域名将建立全新信任身份并自动清除原域名的会话与保存凭据，绝不将旧站密码/Cookie 发送至新域名。"

    var body: some View {
        List {
            Section {
                Button("导入 JSON / Kazumi 规则", systemImage: "square.and.arrow.down") { importing = true }
                if model.editing { ProgressView("正在更新…") }
                if let message = model.notice {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("重新加载") { model.notice = nil; Task { await model.load() } }
                }
            } footer: { Text("按优先级从高到低排列。请先核实站点及域名，再启用来源。") }
            ForEach(model.rules) { rule in
                Section { source(rule) }
            }
            Section {
                Button("恢复内置默认配置", role: .destructive) { restore = true }
            } footer: { Text("仅还原内置源站，保留用户导入的规则。") }
        }
        .navigationTitle("源站与规则管理")
        .disabled(model.editing)
        .refreshable { await model.load() }
        .task { if model.rules.isEmpty { await model.load() } }
        .sheet(isPresented: $importing) { RuleImportSheetView(model: model) }
        .sheet(item: $editingDomain) { DomainEditor(model: model, rule: $0) }
        .alert("恢复内置默认配置？", isPresented: $restore) {
            Button("取消", role: .cancel) {}
            Button("恢复并清理变更站点", role: .destructive) { Task { await model.restoreBuiltIns() } }
        } message: { Text("将重置内置站点的开关、优先级和域名。" + Self.trustWarning) }
        .alert("重试清除旧站凭据？", isPresented: Binding(get: { cleanup != nil }, set: { if !$0 { cleanup = nil } }),
               presenting: cleanup) { rule in
            Button("取消", role: .cancel) {}
            Button("清除旧站数据", role: .destructive) { Task { await model.retryCleanup(rule) } }
        } message: { _ in Text(Self.trustWarning) }
    }

    @ViewBuilder
    private func source(_ rule: DeclarativeRule) -> some View {
        let pending = model.pendingResets.contains(rule.id)
        Toggle(isOn: Binding(get: { rule.enabled }, set: { value in
            Task { await model.setEnabled(value, rule: rule) }
        })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(rule.displayName)
                    .font(.headline)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(rule.adapterType == .kazumiAPISubset ? "用户导入" : "内置") · 优先级 \(rule.priority)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(pending || rule.searchEndpoint == nil)
        Text(verbatim: rule.baseURL)
            .font(.callout.monospaced())
            .lineLimit(2)
            .truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .environment(\.layoutDirection, .leftToRight)
        if rule.id == LziSource.defaultDescriptor.id {
            Label("公开访问 · 优先直连", systemImage: "network")
                .font(.subheadline.weight(.medium))
            Text("搜索、封面、播放和下载无需登录。若 VPN 接管了全部流量，请在 VPN 中把量子域名设为直连。外部网页由浏览器处理。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if rule.baseURL == LziSource.defaultDescriptor.baseURL.absoluteString {
                let domains = LziSource.directHosts.sorted().joined(separator: "\n")
                DisclosureGroup("直连域名（\(LziSource.directHosts.count)）") {
                    Text(verbatim: domains).font(.caption.monospaced()).textSelection(.enabled)
                    Button("复制域名列表", systemImage: "doc.on.doc") { UIPasteboard.general.string = domains }
                }
            }
        }
        if pending {
            Button("未完成安全清理，点此重试", systemImage: "lock.trianglebadge.exclamationmark") { cleanup = rule }
        } else {
            if rule.searchEndpoint == nil {
                Text("此模板缺少搜索端点，暂不能启用。")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("编辑 HTTPS 域名", systemImage: "pencil") { editingDomain = rule }
        }
        HStack {
            Button("上移", systemImage: "arrow.up") { Task { await model.move(rule, by: -1) } }
                .disabled(rule.id == model.rules.first?.id)
            Spacer()
            Button("下移", systemImage: "arrow.down") { Task { await model.move(rule, by: 1) } }
                .disabled(rule.id == model.rules.last?.id)
        }
        .buttonStyle(.borderless)
    }
}

@MainActor
private struct DomainEditor: View {
    let model: SettingsViewModel
    let rule: DeclarativeRule
    @State private var address = ""
    @State private var confirm = false
    @Environment(\.dismiss) private var dismiss

    private var proposed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        guard (try? RuleOrigin(proposed)) != nil, let url = URLComponents(string: proposed) else { return false }
        return url.path.isEmpty || url.path == "/"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("原地址") {
                    Text(verbatim: rule.baseURL)
                        .font(.callout.monospaced())
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .environment(\.layoutDirection, .leftToRight)
                }
                Section {
                    TextField("https://example.org", text: $address).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                    if !valid { Text("请输入完整的公网 HTTPS 域名，可带端口，不能带路径、参数或用户信息。") }
                } header: { Text("新域名") } footer: { Text("更换域名后需重新启用源站并登记账号。") }
            }
            .navigationTitle(rule.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("下一步") { confirm = true }.disabled(!valid || rule.baseURL == proposed)
                }
            }
            .onAppear { address = rule.baseURL }
            .alert("确认更换信任域名？", isPresented: $confirm) {
                Button("取消", role: .cancel) {}
                Button("更换域名并清除旧凭据", role: .destructive) {
                    let value = proposed
                    dismiss()
                    Task { await model.changeDomain(rule, to: value) }
                }
            } message: {
                Text("\(rule.baseURL)\n→ \(proposed)\n\n\(SourceManagementView.trustWarning)")
            }
        }
    }
}
