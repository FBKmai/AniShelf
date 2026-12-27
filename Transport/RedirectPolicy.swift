import Foundation
import Synchronization

/// One delegate per attempt, never shared between concurrent tasks on a site's session.
final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
    private enum State: Sendable { case original, crossedOrigin, rejected }
    private let state = Mutex(State.original)
    private let validator: HostValidator
    private let sameOriginOnly: Bool
    private let useCookieJar: Bool
    private let explicitCookie: Bool

    init(validator: HostValidator, request: URLRequest, sameOriginOnly: Bool = false) {
        self.sameOriginOnly = sameOriginOnly
        self.validator = validator
        useCookieJar = request.httpShouldHandleCookies
        explicitCookie = request.value(forHTTPHeaderField: "Cookie") != nil
    }

    var rejected: Bool { state.withLock { $0 == .rejected } }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(redirect(request, from: response, in: session))
    }

    func redirect(_ request: URLRequest, from response: HTTPURLResponse, in session: URLSession) -> URLRequest? {
        guard !rejected, let source = try? validator.validate(response.url),
              let destination = try? validator.validate(request.url) else {
            state.withLock { $0 = .rejected }
            return nil
        }
        let crossing = !HostValidator.sameOrigin(source, destination)
        if crossing && sameOriginOnly {
            state.withLock { $0 = .rejected }
            return nil
        }
        // A 307/308 must not replay a login form or a streamed body at another origin.
        if crossing && (!(request.httpMethod == "GET" || request.httpMethod == "HEAD") ||
                        request.httpBody != nil || request.httpBodyStream != nil) {
            state.withLock { $0 = .rejected }
            return nil
        }
        storeCookies(from: response, in: session)
        if crossing { state.withLock { $0 = .crossedOrigin } }

        var next = request
        next.setValue(nil, forHTTPHeaderField: "Host")
        if state.withLock({ $0 == .crossedOrigin }) {
            // Keep stripping on later hops too, even if the chain returns to the first host.
            for name in ["Authorization", "Proxy-Authorization", "Cookie", "Cookie2", "Referer", "Origin", "X-API-Key"] {
                next.setValue(nil, forHTTPHeaderField: name)
            }
        }
        return preparingCookies(for: next, in: session)
    }

    // Explicitly use the session's ephemeral jar. Foundation must not add cookies back
    // after a redirect has removed them, even for sibling hosts sharing a Domain cookie.
    func preparingCookies(for request: URLRequest, in session: URLSession) -> URLRequest {
        var result = request
        result.httpShouldHandleCookies = false
        guard useCookieJar, !explicitCookie, state.withLock({ $0 == .original }),
              let url = request.url, let jar = session.configuration.httpCookieStorage else { return result }
        let cookies = jar.cookies(for: url) ?? []
        let field = cookies.isEmpty ? nil : HTTPCookie.requestHeaderFields(with: cookies)["Cookie"]
        result.setValue(field, forHTTPHeaderField: "Cookie")
        return result
    }

    func storeCookies(from response: HTTPURLResponse, in session: URLSession) {
        guard useCookieJar, state.withLock({ $0 == .original }),
              let url = response.url, let jar = session.configuration.httpCookieStorage,
              let field = response.value(forHTTPHeaderField: "Set-Cookie") else { return }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": field], for: url)
        jar.setCookies(cookies, for: url, mainDocumentURL: url)
    }
}
