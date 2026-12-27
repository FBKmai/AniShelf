import Foundation
import OSLog

actor SiteHTTPClient: SiteHTTPClientProtocol {
    private let logger = Logger(subsystem: "org.example.AniShelf", category: "Transport")
    private let retry = RetryPolicy()
    private let protocolClasses: [URLProtocol.Type]
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private struct SessionKey: Hashable {
        let scope: SessionScope?
        let direct: Bool
    }
    private var sessions: [SessionKey: URLSession] = [:]

    init(protocolClasses: [URLProtocol.Type] = [],
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
             try await Task.sleep(for: .seconds(seconds))
         }) {
        self.protocolClasses = protocolClasses
        self.sleep = sleep
    }

    deinit {
        for session in sessions.values { session.invalidateAndCancel() }
    }

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        let validator = HostValidator(allowedHosts: policy.allowedHosts)
        let original = try prepare(request, policy: policy, validator: validator)
        let session = session(for: SessionKey(scope: policy.cookieScope, direct: policy.prefersDirect))
        let source = policy.cookieScope?.sourceID ?? "HTTP"
        var retries = 0
        while true {
            try Task.checkCancellation()
            let delegate = RedirectPolicy(validator: validator, request: original, sameOriginOnly: policy.prefersDirect)
            let outgoing = delegate.preparingCookies(for: original, in: session)
            let delay: TimeInterval
            do {
                let (data, response): (Data, URLResponse)
                let sample = policy.maximumResponseBytes == 32 && outgoing.value(forHTTPHeaderField: "Range") == "bytes=0-31"
                if let limit = policy.maximumResponseBytes, limit > 0 {
                    let bounded = BoundedResponse(delegate: delegate, limit: limit, sample: sample)
                    (data, response) = try await bounded.load(outgoing, in: session)
                } else {
                    (data, response) = try await session.data(for: outgoing, delegate: delegate)
                }
                try Task.checkCancellation()
                guard !delegate.rejected else { throw AppError.ruleRejected(reason: "Unsafe redirect") }
                guard let http = response as? HTTPURLResponse else {
                    throw AppError.invalidSourceResponse(sourceID: source, detail: "Expected HTTP")
                }
                let url = try validator.validate(http.url)
                delegate.storeCookies(from: http, in: session)
                // Never interpolate a URL, header, body, scope or error description into OSLog.
                logger.debug("HTTP status=\(http.statusCode, privacy: .public) retries=\(retries, privacy: .public)")
                guard let wait = retry.delay(for: original, retries: retries, response: http) else {
                    var headers: [String: String] = [:]
                    for (name, value) in http.allHeaderFields {
                        if let key = name as? String { headers[key] = String(describing: value) }
                    }
                    return HTTPResponseDTO(statusCode: http.statusCode, url: url, headers: headers, data: data)
                }
                delay = wait
            } catch let error as URLError {
                if Task.isCancelled { throw CancellationError() }
                if delegate.rejected { throw AppError.ruleRejected(reason: "Unsafe redirect") }
                if error.code == .cancelled { throw CancellationError() }
                logger.error("Transport error code=\(error.code.rawValue, privacy: .public)")
                guard let wait = retry.delay(for: original, retries: retries, error: error) else {
                    switch error.code {
                    case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                        throw AppError.networkUnavailable
                    case .timedOut:
                        throw AppError.sourceTimeout(sourceID: source)
                    default:
                        throw AppError.sourceUnavailable(sourceID: source, reason: "Transport failure")
                    }
                }
                delay = wait
            }
            retries += 1
            try await sleep(delay)
        }
    }

    private func session(for key: SessionKey) -> URLSession {
        if let existing = sessions[key] { return existing }
        // Each new ephemeral configuration has its own in-memory HTTPCookieStorage.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        if key.scope == nil { configuration.httpCookieStorage = nil }
        if key.direct { configuration.preferDirectConnection() }
        if !protocolClasses.isEmpty { configuration.protocolClasses = protocolClasses }
        let session = URLSession(configuration: configuration)
        sessions[key] = session
        return session
    }

    private func prepare(_ request: URLRequest, policy: RequestPolicy,
                         validator: HostValidator) throws -> URLRequest {
        try validator.validate(request.url)
        guard policy.timeoutSeconds.isFinite, policy.timeoutSeconds > 0 else {
            throw AppError.ruleRejected(reason: "Invalid timeout")
        }
        var result = request
        result.timeoutInterval = policy.timeoutSeconds
        result.httpShouldHandleCookies = policy.cookieScope != nil && request.httpShouldHandleCookies
        result.setValue(nil, forHTTPHeaderField: "Host")
        if let agent = policy.userAgent {
            guard agent.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw AppError.ruleRejected(reason: "Invalid user agent")
            }
            result.setValue(agent, forHTTPHeaderField: "User-Agent")
        }
        // Policy owns these headers. Raw request fields must not bypass the allowlist.
        for (name, value) in [("Referer", policy.referer), ("Origin", policy.origin)] {
            result.setValue(nil, forHTTPHeaderField: name)
            guard let value else { continue }
            let url = try validator.validate(value)
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
                throw AppError.ruleRejected(reason: "Invalid policy URL")
            }
            components.fragment = nil
            if name == "Origin" {
                components.path = ""
                components.query = nil
            }
            result.setValue(components.string, forHTTPHeaderField: name)
        }
        return result
    }
}
