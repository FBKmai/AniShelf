import SwiftUI

/// Standalone entry. Settings also uses the two panes directly inside the shell's safe frames.
@MainActor
struct AccountsManagementView: View {
    let model: AccountsViewModel

    var body: some View {
        DuoGeometryReaderView { metrics in
            if ShellPanes(metrics).secondary != nil {
                CreaseAvoidingSplitContainer(metrics: metrics) {
                    NavigationStack { AccountList(model: model, split: true) }
                } secondary: {
                    NavigationStack { AccountDetail(model: model) }
                }
            } else {
                NavigationStack { AccountList(model: model, split: false) }
            }
        }
    }
}

@MainActor
struct AccountList: View {
    let model: AccountsViewModel
    let split: Bool

    var body: some View {
        List { AccountRows(model: model, split: split) }
            .navigationTitle("网站账户与自动登录")
            .refreshable { await model.load() }
            .task { await model.load() }
    }
}

@MainActor
struct AccountRows: View {
    let model: AccountsViewModel
    let split: Bool

    var body: some View {
        Section {
            if let error = model.loadError {
                Text(error).foregroundStyle(.secondary)
                Button("重新加载") { Task { await model.load() } }
            } else if model.accounts.isEmpty {
                Text("暂无可用站点，请检查源站与规则管理。")
            }
            ForEach(model.accounts) { account in
                if split {
                    Button { model.selectedID = account.id } label: {
                        HStack {
                            label(account)
                            Spacer()
                            if model.selectedID == account.id { Image(systemName: "checkmark") }
                        }
                    }
                    .disabled(model.busyID != nil)
                } else {
                    NavigationLink {
                        AccountDetail(model: model, sourceID: account.sourceID)
                    } label: { label(account) }
                }
            }
        } footer: {
            Text("每个账号仅绑定下方显示的 HTTPS 站点。导入规则不能自行指定密码登录接口。")
        }
    }

    private func label(_ account: SiteAccountDTO) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(account.displayName).font(.headline).foregroundStyle(.primary)
            Text(verbatim: account.origin).font(.caption.monospaced()).foregroundStyle(.secondary)
                .environment(\.layoutDirection, .leftToRight)
            Text(account.sourceID == LziSource.defaultDescriptor.id ? "无需登录 · 旧会话可清理" : account.sessionStatus.accountTitle).font(.subheadline)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct AccountDetail: View {
    let model: AccountsViewModel
    var sourceID: String? = nil

    var body: some View {
        if let row = model.accounts.first(where: { item in
            if let sourceID { return item.sourceID == sourceID }
            return item.id == model.selectedID
        }) {
            AccountEditorView(model: model, account: row).id(row.credentialScope)
        } else {
            ContentUnavailableView("请选择站点", systemImage: "person.crop.circle")
        }
    }
}
