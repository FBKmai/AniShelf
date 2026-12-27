import Foundation

/// One atomic provider snapshot for search, detail, playback and download recovery.
/// The parameterless registry is intentionally manual (used by isolated resolver tests).
actor SourceRegistry: SearchCoordinating {
    private let catalog: RuleCatalog?
    private let client: any SiteHTTPClientProtocol
    private let matcher: AnimeMatcher
    private let access: SiteAccess?
    private var providers: [String: any SourceProvider] = [:]
    private var rules: [DeclarativeRule]?
    private var coordinator: SearchCoordinator?
    private var currentQuery: UUID?
    private var revision = 0

    init(catalog: RuleCatalog? = nil, client: any SiteHTTPClientProtocol = SiteHTTPClient(),
         matcher: AnimeMatcher = AnimeMatcher(), access: SiteAccess? = nil) {
        self.catalog = catalog
        self.client = client
        self.matcher = matcher
        self.access = access
    }

    func register(_ provider: any SourceProvider) {
        guard catalog == nil else { return }
        providers[provider.descriptor.id] = provider
        invalidateSearch()
    }

    private func invalidateSearch() {
        if let coordinator, let id = currentQuery {
            Task { await coordinator.cancel(queryID: id) }
        }
        coordinator = nil
        currentQuery = nil
        revision += 1
    }

    /// RuleCatalog caches the on-disk state. Re-read its merged value at every entry point
    /// so a pending origin reset cannot be bypassed by an old registry entry.
    @discardableResult
    func refresh() async -> Int {
        guard let catalog else { return revision }
        let previous = revision
        do {
            let updated = try await catalog.rules()
            guard previous == revision else { return await refresh() }
            guard rules != updated else { return revision }
            var next: [String: any SourceProvider] = [:]
            for rule in updated where rule.enabled {
                let provider = try makeProvider(rule)
                next[rule.id] = provider
            }
            providers = next
            rules = updated
            invalidateSearch()
        } catch {
            guard previous == revision else { return await refresh() }
            if rules != nil {
                providers.removeAll()
                rules = nil
                invalidateSearch()
            }
        }
        return revision
    }

    private func makeProvider(_ rule: DeclarativeRule) throws -> any SourceProvider {
        let native: SourceDescriptor
        switch rule.id {
        case GiriSource.defaultDescriptor.id: native = GiriSource.defaultDescriptor
        case LziSource.defaultDescriptor.id: native = LziSource.defaultDescriptor
        case CyfzSource.defaultDescriptor.id: native = CyfzSource.defaultDescriptor
        case AGESource.defaultDescriptor.id: native = AGESource.defaultDescriptor
        default:
            return try DeclarativeAPISource(rule: rule, client: client)
        }
        let descriptor = try Self.descriptor(for: rule, native: native)
        let transport: any SiteHTTPClientProtocol
        // The public Lzi API has no account flow. Do not attach a stale guest cookie,
        // refresh credentials or present a WebKit challenge on CDN/region errors.
        if let access, rule.id != LziSource.defaultDescriptor.id {
            transport = SiteRequestClient(descriptor: descriptor, client: client, access: access)
        } else {
            transport = client
        }
        switch rule.id {
        case GiriSource.defaultDescriptor.id: return GiriSource(descriptor: descriptor, client: transport)
        case LziSource.defaultDescriptor.id: return LziSource(descriptor: descriptor, client: transport)
        case CyfzSource.defaultDescriptor.id: return CyfzSource(descriptor: descriptor, client: transport)
        default: return AGESource(descriptor: descriptor, client: transport)
        }
    }

    static func descriptor(for rule: DeclarativeRule, native: SourceDescriptor) throws -> SourceDescriptor {
        guard rule.id == native.id, let base = URL(string: rule.baseURL) else {
            throw AppError.ruleRejected(reason: "来源与内置配置不匹配。")
        }
        var result = native
        result.displayName = rule.displayName
        result.baseURL = base
        result.apiBaseURL = rule.apiBaseURL.flatMap { URL(string: $0) }
        result.imageBaseURL = rule.imageBaseURL.flatMap { URL(string: $0) }
        result.allowedHosts = Set(rule.allowedHosts)
        // RuleValidator admits only site/API/image origins. Native media hosts are
        // independent privileges, never granted to an imported or re-pointed rule.
        if HostValidator.sameOrigin(base, native.baseURL) {
            result.allowedHosts.formUnion(native.allowedHosts)
        }
        result.priority = rule.priority
        result.isEnabled = rule.enabled
        result.ruleVersion = String(rule.revision)
        return result
    }

    func provider(for sourceID: String) async -> (any SourceProvider)? {
        await refresh()
        return providers[sourceID]
    }

    private var ordered: [any SourceProvider] {
        providers.values.filter { $0.descriptor.isEnabled }.sorted {
            ($0.descriptor.priority, $0.descriptor.id) < ($1.descriptor.priority, $1.descriptor.id)
        }
    }

    func enabledSources() async -> [SourceDescriptor] {
        await refresh()
        return ordered.map { $0.descriptor }
    }

    // SearchCoordinator captures an immutable provider array and caches by source ID.
    // Replace both together only when the effective rules change, never on a fold.
    func search(query: String, queryID: UUID) async -> AsyncStream<SearchEvent> {
        await refresh()
        guard !Task.isCancelled else { return AsyncStream { $0.finish() } }
        let search = coordinator ?? SearchCoordinator(providers: ordered, matcher: matcher, timeout: .seconds(18))
        coordinator = search
        currentQuery = queryID
        return await search.search(query: query, queryID: queryID)
    }

    func cancel(queryID: UUID) async {
        guard currentQuery == queryID else { return }
        currentQuery = nil
        await coordinator?.cancel(queryID: queryID)
    }
}

/// Revalidate the current login origin, not the original packaged site or an API host.
struct ConfiguredGiriProfile: AuthProfileProtocol {
    let catalog: RuleCatalog
    let client: any SiteHTTPClientProtocol
    let sourceID = GiriSource.defaultDescriptor.id
    let method = AuthMethod.macCMSForm

    func classify(_ response: AuthResponseContext) -> AuthDecision {
        AuthResponseInspector().classify(response)
    }

    func login(scope: SessionScope, credentials: CredentialPayload) async throws -> SessionSnapshot {
        guard let rule = try await catalog.rules().first(where: { $0.id == sourceID }),
              try rule.accountOrigin() == scope.origin,
              try await catalog.requiresCredentialReset(sourceID: sourceID) == false else {
            throw AppError.permissionDenied(sourceID: sourceID)
        }
        let descriptor = try SourceRegistry.descriptor(for: rule, native: GiriSource.defaultDescriptor)
        return try await GiriAuthProfile(descriptor: descriptor, client: client)
            .login(scope: scope, credentials: credentials)
    }
}

/// Only native same-origin reads may consume a web session. Imported rules, cross-origin
/// API hosts, media probes and login forms never inherit a site's cookies.
private struct SiteRequestClient: SiteHTTPClientProtocol {
    let descriptor: SourceDescriptor
    let client: any SiteHTTPClientProtocol
    let access: SiteAccess

    func send(_ request: URLRequest, policy: RequestPolicy) async throws -> HTTPResponseDTO {
        guard let url = request.url, HostValidator.sameOrigin(url, descriptor.baseURL),
              request.httpMethod == "GET", policy.cookieScope == nil else {
            return try await client.send(request, policy: policy)
        }
        let scope = try await access.scope(for: descriptor)
        var snapshot = try await access.snapshot(for: scope)
        for attempt in 0...1 {
            var outgoing = request
            if let snapshot {
                guard WebOrigin.permits(url, for: snapshot.scope) else { throw AppError.cancelled }
                let cookies = CookieFilter.filter(snapshot.cookies, for: url).compactMap(CookieBridge.httpCookie)
                if !cookies.isEmpty {
                    outgoing.setValue(HTTPCookie.requestHeaderFields(with: cookies)["Cookie"], forHTTPHeaderField: "Cookie")
                }
            }
            let response = try await client.send(outgoing, policy: policy)
            if response.statusCode == 401, attempt == 0, let previous = snapshot {
                snapshot = try await access.refresh(for: previous.scope, failedGeneration: previous.generation)
                continue
            }
            if response.statusCode == 403 || response.headers.contains(where: {
                $0.key.lowercased() == "cf-mitigated" && $0.value.lowercased() == "challenge"
            }) || response.mediaContentType.contains("html") {
                if case .challengeRequired = AuthResponseInspector().classify(AuthResponseContext(response)) {
                    await access.requestChallenge(descriptor, url: response.url, scope: scope)
                    throw AppError.verificationRequired(sourceID: descriptor.id, url: response.url)
                }
            }
            return response
        }
        throw AppError.sessionExpired(sourceID: descriptor.id)
    }
}
