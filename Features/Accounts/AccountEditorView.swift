import SwiftUI

@MainActor
struct AccountEditorView: View {
    let model: AccountsViewModel
    let account: SiteAccountDTO
    @State private var draft = AccountDraft()
    @State private var ready = false
    @State private var readFailed = false
    @State private var confirmLogout = false
    @State private var challenge: ChallengeRequest?
    @Environment(\.scenePhase) private var phase

    private var publicCatalog: Bool { account.sourceID == LziSource.defaultDescriptor.id }
    private var hasProfile: Bool { account.authMethod == .macCMSForm || account.authMethod == .jsonToken }
    private var canSubmit: Bool {
        !draft.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (!draft.password.isEmpty || account.savePasswordEnabled)
    }

    var body: some View {
        Form {
            Section("信任身份") {
                adaptiveDetailRow("站点名称", value: account.displayName)
                VStack(alignment: .leading, spacing: 6) {
                    Label("绑定 HTTPS 域名", systemImage: "lock.fill").font(.subheadline)
                    Text(verbatim: account.origin)
                        .font(.body.monospaced())
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .environment(\.layoutDirection, .leftToRight)
                }
                adaptiveDetailRow("会话状态", value: publicCatalog ? "公开访问 · 无需登录" : account.sessionStatus.accountTitle)
                if let date = account.lastVerifiedAt {
                    adaptiveDetailRow("上次验证", value: date.formatted())
                }
                if readFailed { Text("无法读取 Keychain，请解锁后重新打开。") }
            }
            if hasProfile { loginFields }
            Section {
                if hasProfile {
                    Button("一键测试登录", systemImage: "checkmark.shield") { run(.test) }
                        .disabled(!canSubmit || !ready)
                    Button("刷新会话", systemImage: "arrow.clockwise") { run(.refresh) }
                        .disabled(!account.savePasswordEnabled)
                }
                if !publicCatalog {
                    Button("使用内置网页登录", systemImage: "safari") {
                        Task { await model.openWeb(account) }
                    }
                }
                if model.busyID == account.id { ProgressView("正在处理…") }
                if let message = model.feedback[account.id] {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            } footer: {
                Text(publicCatalog ? "量子不再使用旧版网页会话。可在下方清理本机保存的数据。" : hasProfile ? "输入新密码时仅测试，不保存。留空时使用已保存的密码重新登录。刷新使用已保存的账户。" :
                    "本站未配置可信的密码登录接口，仅支持用户主动打开网页。")
            }
            Section {
                Button("清除会话") { run(.clear) }
                Button("注销并清除凭据", role: .destructive) { confirmLogout = true }
            } footer: { Text("只清除会话会保留密码。若已开启自动重登，下次访问可能重新登录。") }
        }
        .disabled(model.busyID != nil)
        .navigationTitle(account.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("注销并清除凭据？", isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("注销并清除凭据", role: .destructive) { run(.logout) }
            Button("取消", role: .cancel) {}
        } message: { Text("将删除本站的 Keychain 凭据和会话，并清理内置网页数据。") }
        .task {
            guard !ready else { return }
            do {
                draft = try await model.draft(for: account)
                ready = true
            } catch { readFailed = true }
        }
        .task(id: account.credentialScope) {
            let coordinator = model.sessions.context(for: account.credentialScope).challenges
            for await request in await coordinator.requests() {
                guard !Task.isCancelled else { break }
                guard challenge == nil || challenge?.id == request.id else {
                    await coordinator.complete(id: request.id, result: .failure(.cancelled))
                    continue
                }
                challenge = request
            }
        }
        .sheet(item: $challenge) { request in
            let scope = account.credentialScope
            WebChallengeView(request: request, scope: scope, bridge: model.sessions.bridge,
                             coordinator: model.sessions.context(for: scope).challenges,
                             updateNative: { scope, cookies in try await model.acceptWeb(scope, cookies: cookies) })
        }
        .onChange(of: phase) { _, next in if next == .background { draft.password.removeAll() } }
        .onDisappear { draft.password.removeAll() }
    }

    @ViewBuilder private var loginFields: some View {
        Section("登录信息") {
            TextField("用户名", text: $draft.username).textContentType(.username)
                .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
            SecureField(account.savePasswordEnabled ? "密码（留空沿用）" : "密码", text: $draft.password)
                .textContentType(.password).privacySensitive()
            Toggle("保存密码至 Keychain", isOn: $draft.savePassword)
                .onChange(of: draft.savePassword) { _, enabled in if !enabled { draft.autoRelogin = false } }
            Toggle("掉 Cookie 时自动重新登录", isOn: $draft.autoRelogin)
                .disabled(!draft.savePassword)
                .onChange(of: draft.autoRelogin) { _, enabled in if !enabled { draft.allowLocked = false } }
        }
        .disabled(!ready)
        Section {
            Toggle("允许锁屏续登", isOn: $draft.allowLocked)
                .disabled(!ready || !draft.savePassword || !draft.autoRelogin)
            if account.savePasswordEnabled && !draft.savePassword {
                Button("停止保存并清除凭据", role: .destructive) { confirmLogout = true }
            } else {
                Button("保存账户设置") { run(.save) }
                    .disabled(!ready || !canSubmit || !draft.savePassword)
            }
        } header: { Text("高级选项") } footer: {
            Text("默认仅在设备解锁时可读取凭据。开启后使用 AfterFirstUnlockThisDeviceOnly，重启并首次解锁后，即使再次锁屏，本机也可读取凭据。这会放宽保护，不保证 iOS 在后台唤醒应用。更改需保存后生效。")
        }
    }

    private func adaptiveDetailRow(_ title: String, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            LabeledContent(title) {
                Text(value)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func run(_ action: AccountsViewModel.Action) {
        let input = draft
        Task {
            if await model.perform(action, for: account, draft: input) { draft.password.removeAll() }
        }
    }
}
