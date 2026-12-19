import Foundation
import WebKit

struct WebResolveResult: Sendable, Equatable {
    let pageURL: URL
    let mediaURLs: [URL]
    let html: String?
}

enum WebChallengeDetector {
    // Keep the DOM probe and the offline HTML classifier on the same signatures.
    static let pattern = #"(?:(?:^|[^a-z0-9])(?:captcha|recaptcha|hcaptcha|turnstile)(?![a-z0-9])|cf_chl_|cf-chl-|/cdn-cgi/challenge-platform/|challenges\.cloudflare\.com|verify (?:that )?you are (?:a )?human|人机验证|验证码|请完成验证)"#

    static func containsChallenge(in html: String) -> Bool {
        html.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

@MainActor
final class WebResolver {
    // One queue across all windows, accounts and resolver instances. Only its head owns a view.
    private static var queue: [ResolvePage] = []
    private let pool: WebSessionPool
    private let onChallenge: (@MainActor (ChallengeRequest, SessionScope) -> Void)?

    /// When SessionBroker.withSession owns challenge presentation, let it handle the
    /// thrown verificationRequired instead of registering a second presentation callback.
    init(pool: WebSessionPool = .shared,
         onChallenge: (@MainActor (ChallengeRequest, SessionScope) -> Void)? = nil) {
        self.pool = pool
        self.onChallenge = onChallenge
    }

    func resolve(_ url: URL, for scope: SessionScope, sourceName: String? = nil,
                 allowedMediaHosts: Set<String> = []) async throws -> WebResolveResult {
        guard WebOrigin.permits(url, for: scope) else { throw AppError.permissionDenied(sourceID: scope.sourceID) }
        let session = try pool.session(for: scope)
        let page = ResolvePage(url: url, session: session, allowedMediaHosts: allowedMediaHosts)
        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: AppError.cancelled)
                        return
                    }
                    page.enqueue(continuation)
                    Self.queue.append(page)
                    if Self.queue.count == 1 { page.start() }
                }
            } onCancel: {
                Task { @MainActor in page.finish(.failure(.cancelled)) }
            }
        } catch AppError.verificationRequired(_, let target) {
            guard session.isValid, !Task.isCancelled else { throw AppError.cancelled }
            let request = ChallengeRequest(id: UUID(), sourceID: scope.sourceID,
                                           sourceName: sourceName ?? scope.sourceID,
                                           challengeURL: target ?? url, reason: "站点要求人工安全验证")
            onChallenge?(request, scope)
            throw AppError.verificationRequired(sourceID: scope.sourceID, url: request.challengeURL)
        }
    }

    fileprivate static func dequeue(_ page: ResolvePage) {
        guard let index = queue.firstIndex(where: { $0 === page }) else { return }
        queue.remove(at: index)
        if index == 0 { queue.first?.start() }
    }
}

@MainActor
private final class ResolvePage: NSObject, WKNavigationDelegate {
    private let url: URL
    private let session: WebSession
    private let mediaHosts: Set<String>
    private var scope: SessionScope { session.scope }
    private var continuation: CheckedContinuation<WebResolveResult, any Error>?
    private var logoutObserver: UUID?
    private var webView: WKWebView?
    private var timeout: Task<Void, Never>?
    private var delayedProbe: Task<Void, Never>?
    private var navigationID = UUID()

    init(url: URL, session: WebSession, allowedMediaHosts: Set<String>) {
        self.url = url
        self.session = session
        mediaHosts = Set(allowedMediaHosts.map { $0.lowercased() }).union([url.host?.lowercased() ?? ""])
    }

    func enqueue(_ continuation: CheckedContinuation<WebResolveResult, any Error>) {
        self.continuation = continuation
        logoutObserver = session.observeLogout { [weak self] in self?.finish(.failure(.cancelled)) }
    }

    func start() {
        guard session.isValid else { finish(.failure(.cancelled)); return }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = session.store
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: configuration)
        webView = view
        view.navigationDelegate = self
        timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self else { return }
            finish(.failure(.sourceTimeout(sourceID: scope.sourceID)))
        }
        view.load(URLRequest(url: url, timeoutInterval: 15))
    }

    func finish(_ result: Result<WebResolveResult, AppError>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        delayedProbe?.cancel()
        if let logoutObserver { session.removeObserver(logoutObserver) }
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
        WebResolver.dequeue(self)
        switch result {
        case .success(let value): continuation.resume(returning: value)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }

    private func challenge(at target: URL?) {
        let safeURL = target.flatMap { WebOrigin.permits($0, for: scope) ? $0 : nil } ?? url
        finish(.failure(.verificationRequired(sourceID: scope.sourceID, url: safeURL)))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let target = action.request.url, let frame = action.targetFrame else { return .cancel }
        if target.host?.lowercased() == "challenges.cloudflare.com" ||
            WebChallengeDetector.containsChallenge(in: target.path) {
            challenge(at: frame.isMainFrame ? target : webView.url)
            return .cancel
        }
        if frame.isMainFrame && !WebOrigin.permits(target, for: scope) {
            finish(.failure(.permissionDenied(sourceID: scope.sourceID)))
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        if let http = response.response as? HTTPURLResponse,
           http.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge" {
            challenge(at: response.isForMainFrame ? http.url : webView.url)
            return .cancel
        }
        if response.isForMainFrame {
            guard let target = response.response.url, WebOrigin.permits(target, for: scope) else {
                finish(.failure(.permissionDenied(sourceID: scope.sourceID)))
                return .cancel
            }
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationID = UUID()
        delayedProbe?.cancel()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        probe(attempt: 0, navigationID: navigationID)
    }

    private func probe(attempt: Int, navigationID: UUID) {
        guard self.navigationID == navigationID, let webView else { return }
        webView.evaluateJavaScript(Self.probeScript, in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.navigationID == navigationID, let view = self.webView else { return }
            guard case .success(let value) = result, let data = value as? [String: Any],
                  let pageURL = view.url, WebOrigin.permits(pageURL, for: scope) else {
                finish(.failure(.invalidSourceResponse(sourceID: scope.sourceID, detail: "页面读取失败")))
                return
            }
            if data["challenge"] as? Bool == true { challenge(at: pageURL); return }
            var seen = Set<URL>()
            let urls = (data["sources"] as? [String] ?? []).compactMap { value -> URL? in
                guard let url = URL(string: value), url.scheme?.lowercased() == "https",
                      let host = url.host?.lowercased(), mediaHosts.contains(host),
                      url.user == nil, url.password == nil, seen.insert(url).inserted else { return nil }
                return url
            }
            // Allow late player initialization; never repeat a probe after a challenge.
            if urls.isEmpty && attempt < 4 {
                delayedProbe = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    self?.probe(attempt: attempt + 1, navigationID: navigationID)
                }
                return
            }
            finish(.success(WebResolveResult(pageURL: pageURL, mediaURLs: urls,
                                             html: urls.isEmpty ? data["html"] as? String : nil)))
        }
    }

    // Run in an isolated content world. Only standard elements and declarative JSON
    // are read. No page globals, script evaluation from a rule, or interaction with forms.
    private static let probeScript = #"""
    (() => {
        const html = document.documentElement.outerHTML;
        if (new RegExp(String.raw`\#(WebChallengeDetector.pattern)`, 'i').test(html)) {
            return {challenge: true};
        }
        const sources = [];
        function add(value) {
            if (typeof value !== 'string' || !value.trim()) return;
            try { sources.push(new URL(value, document.baseURI).href); } catch {}
        }
        for (const element of document.querySelectorAll('video, source[src]')) {
            add(element.currentSrc);
            add(element.getAttribute('src'));
        }
        for (const element of document.querySelectorAll('script#player-config[type="application/json"]')) {
            try {
                const config = JSON.parse(element.textContent);
                add(config.src);
                add(config.url);
                if (Array.isArray(config.sources)) {
                    for (const item of config.sources) add(typeof item === 'string' ? item : item?.src);
                }
            } catch {}
        }
        return {sources, html};
    })()
    """#

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        fail(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        fail(error)
    }

    private func fail(_ error: any Error) {
        if (error as? URLError)?.code == .timedOut {
            finish(.failure(.sourceTimeout(sourceID: scope.sourceID)))
        } else {
            finish(.failure(.sourceUnavailable(sourceID: scope.sourceID, reason: "页面加载失败")))
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(.sourceUnavailable(sourceID: scope.sourceID, reason: "网页进程已终止")))
    }
}
