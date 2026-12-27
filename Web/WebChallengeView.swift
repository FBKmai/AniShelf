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
    @State private var zoom: CGFloat = 1
    @State private var reloadID = UUID()
    @State private var loaded = false
    @State private var syncing = false
    @State private var completed = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(request.sourceName).font(.headline).lineLimit(2)
                    Spacer(minLength: 4)
                    Menu {
                        Button("放大", systemImage: "plus.magnifyingglass") { zoom = min(1.5, zoom + 0.15) }
                            .disabled(zoom >= 1.5)
                        Button("缩小", systemImage: "minus.magnifyingglass") { zoom = max(0.55, zoom - 0.15) }
                            .disabled(zoom <= 0.55)
                        Button("恢复原始大小", systemImage: "1.magnifyingglass") { zoom = 1 }
                        Button("重新打开", systemImage: "arrow.clockwise") {
                            loaded = false
                            message = nil
                            reloadID = UUID()
                        }
                    } label: {
                        Label("网页 \(Int((zoom * 100).rounded()))%", systemImage: "textformat.size")
                            .font(.subheadline)
                    }
                    .disabled(syncing)
                }
                Text(request.reason).font(.footnote).foregroundStyle(.secondary)
                if let session, let origin = URL(string: session.scope.origin), let host = origin.host {
                    let port = origin.port.map { ":\($0)" } ?? ""
                    Label("https://\(host)\(port)", systemImage: "lock.fill")
                        .font(.callout.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .environment(\.layoutDirection, .leftToRight)
                }
            }
            .padding(.horizontal).padding(.vertical, 8)
            Divider()
            if let session {
                ChallengeBrowser(session: session, url: request.challengeURL, zoom: zoom, loaded: $loaded, message: $message)
                    .id(reloadID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .disabled(syncing)
            } else {
                Spacer()
            }
            Divider()
            VStack(spacing: 10) {
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                HStack(spacing: 16) {
                    Button("取消") { finish(.failure(.cancelled)) }
                    Button { confirm() } label: {
                        Text(syncing ? "同步中…" : "完成并同步").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!loaded || session == nil)
                }
            }
            .padding(.horizontal).padding(.vertical, 8)
            .disabled(syncing || completed)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
    let zoom: CGFloat
    @Binding var loaded: Bool
    @Binding var message: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = session.store
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        configuration.ignoresViewportScaleLimits = true
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.logoutObserver = session.observeLogout { [weak view] in
            view?.stopLoading()
            view?.isUserInteractionEnabled = false
            view?.isHidden = true
        }
        view.load(URLRequest(url: url))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        if view.pageZoom != zoom { view.pageZoom = zoom }
    }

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
                if let http = response.response as? HTTPURLResponse,
                   [404, 410].contains(http.statusCode) || http.statusCode >= 500 {
                    browser.loaded = false
                    browser.message = "网页返回 HTTP \(http.statusCode)，请检查网络或源站地址。"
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
            if (error as? URLError)?.code == .cancelled { return }
            browser.loaded = false
            browser.message = "页面加载失败，请稍后重试。"
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            if (error as? URLError)?.code == .cancelled { return }
            browser.loaded = false
            browser.message = "无法打开验证页面，请检查网络。"
        }
    }
}
