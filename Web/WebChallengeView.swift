import SwiftUI
import WebKit

@MainActor
struct WebChallengeView: View {
    let request: ChallengeRequest
    let scope: SessionScope
    let bridge: CookieBridge
    let coordinator: any ChallengeCoordinating
    let updateNative: @MainActor (SessionScope, [StoredCookieDTO]) async throws -> Void

    var body: some View {
        ChallengeContent(request: request, scope: scope, bridge: bridge, coordinator: coordinator,
                         updateNative: updateNative)
            .id(request.id)
            .id(scope)
    }
}

@MainActor
private struct ChallengeContent: View {
    let request: ChallengeRequest
    let scope: SessionScope
    let bridge: CookieBridge
    let coordinator: any ChallengeCoordinating
    let updateNative: @MainActor (SessionScope, [StoredCookieDTO]) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var session: WebSession?
    @State private var logoutObserver: UUID?
    @State private var loaded = false
    @State private var syncing = false
    @State private var completed = false
    @State private var message: String?

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(request.sourceName).font(.headline)
                    Text(request.reason).font(.subheadline)
                    if let session, let origin = URL(string: session.scope.origin), let host = origin.host {
                        let port = origin.port.map { ":\($0)" } ?? ""
                        Label("https://\(host)\(port)", systemImage: "lock.fill")
                            .font(.callout.monospaced()).foregroundStyle(.secondary)
                            .environment(\.layoutDirection, .leftToRight)
                    }
                }
                .padding()
                Divider()
                if let session {
                    ChallengeBrowser(session: session, url: request.challengeURL, loaded: $loaded, message: $message)
                        .disabled(syncing)
                } else {
                    Spacer()
                }
                Divider()
                VStack(spacing: 10) {
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                    Button { confirm() } label: {
                        Text("我已完成验证").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!loaded || session == nil)
                    Button("稍后处理") { finish(.failure(.cancelled)) }
                }
                .padding()
                .disabled(syncing || completed)
            }
            .padding(geometry.safeAreaInsets)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .interactiveDismissDisabled(syncing)
        .onAppear { open() }
        .onDisappear { finish(.failure(.cancelled), close: false) }
    }

    private func open() {
        guard session == nil, !completed else { return }
        guard request.sourceID == scope.sourceID, WebOrigin.permits(request.challengeURL, for: scope),
              let active = try? bridge.pool.session(for: scope) else {
            message = "无法安全打开此站点，请稍后重试。"
            return
        }
        session = active
        logoutObserver = active.observeLogout { finish(.failure(.cancelled)) }
    }

    private func confirm() {
        guard let session, session.isValid, loaded, !syncing, !completed else { return }
        syncing = true
        message = nil
        Task { @MainActor in
            defer { syncing = false }
            do {
                try await bridge.syncToNative(for: scope, using: updateNative)
                guard session.isValid, !completed else { return }
                finish(.success(()))
            } catch {
                message = "会话同步失败，请重试或稍后处理。"
            }
        }
    }

    private func finish(_ result: Result<Void, AppError>, close: Bool = true) {
        guard !completed else { return }
        completed = true
        if let logoutObserver { session?.removeObserver(logoutObserver) }
        session = nil
        Task { await coordinator.complete(id: request.id, result: result) }
        if close { dismiss() }
    }
}

@MainActor
private struct ChallengeBrowser: UIViewRepresentable {
    let session: WebSession
    let url: URL
    @Binding var loaded: Bool
    @Binding var message: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = session.store
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        context.coordinator.logoutObserver = session.observeLogout { [weak view] in
            view?.stopLoading()
            view?.isUserInteractionEnabled = false
            view?.isHidden = true
        }
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        if let id = coordinator.logoutObserver { coordinator.browser.session.removeObserver(id) }
        view.navigationDelegate = nil
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let browser: ChallengeBrowser
        var logoutObserver: UUID?

        init(_ browser: ChallengeBrowser) { self.browser = browser }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard browser.session.isValid, let frame = action.targetFrame, let target = action.request.url else {
                return .cancel
            }
            // Embedded challenge widgets are allowed, but the address shown to the
            // user is authoritative for the top-level page throughout the flow.
            if frame.isMainFrame && !WebOrigin.permits(target, for: browser.session.scope) {
                browser.message = "已阻止离开当前安全域名。"
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard browser.session.isValid else { return .cancel }
            if response.isForMainFrame {
                guard let url = response.response.url, WebOrigin.permits(url, for: browser.session.scope) else {
                    browser.message = "已阻止跨站跳转。"
                    return .cancel
                }
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            browser.loaded = false
            browser.message = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard browser.session.isValid, let url = webView.url else { return }
            browser.loaded = WebOrigin.permits(url, for: browser.session.scope)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            browser.loaded = false
            browser.message = "页面加载失败，请稍后重试。"
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            browser.loaded = false
            browser.message = "无法打开验证页面，请检查网络。"
        }
    }
}
