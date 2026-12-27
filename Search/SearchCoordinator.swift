import Foundation

actor SearchCoordinator: SearchCoordinating {
    private let providers: [any SourceProvider]
    private let matcher: any AnimeMatching
    private let cache: SearchCache
    private let debounce: Duration
    private let timeout: Duration

    private var currentQueryID: UUID?
    private var task: Task<Void, Never>?
    private var continuation: AsyncStream<SearchEvent>.Continuation?
    private var items: [SourceSearchItem] = []
    private var remaining = 0
    private var queryKey = ""

    init(providers: [any SourceProvider], matcher: any AnimeMatching = AnimeMatcher(),
         cache: SearchCache = SearchCache(), debounce: Duration = .milliseconds(300),
         timeout: Duration = .seconds(8)) {
        self.providers = providers
        self.matcher = matcher
        self.cache = cache
        self.debounce = debounce
        self.timeout = timeout
    }

    func search(query: String, queryID: UUID) async -> AsyncStream<SearchEvent> {
        finishCurrent()
        let (stream, output) = AsyncStream<SearchEvent>.makeStream()
        currentQueryID = queryID
        continuation = output
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let worker = Task {
            do { try await Task.sleep(for: debounce) } catch { return }
            await run(query: text, queryID: queryID)
        }
        task = worker
        output.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            Task { await self?.cancelIfCurrent(worker) }
        }
        return stream
    }

    func cancel(queryID: UUID) async {
        if currentQueryID == queryID { finishCurrent() }
    }

    private func cancelIfCurrent(_ worker: Task<Void, Never>) {
        if task == worker { finishCurrent() }
    }

    private func finishCurrent() {
        currentQueryID = nil
        task?.cancel()
        task = nil
        continuation?.finish()
        continuation = nil
        items.removeAll()
        remaining = 0
    }

    private func run(query: String, queryID: UUID) async {
        guard currentQueryID == queryID, !Task.isCancelled else { return }
        let enabled = providers.filter { $0.descriptor.isEnabled }
        guard !query.isEmpty, !enabled.isEmpty else {
            continuation?.yield(.completed(queryID: queryID))
            finishCurrent()
            return
        }
        remaining = enabled.count
        let normalized = TitleNormalizer.normalizedQuery(query)
        queryKey = normalized
        await withTaskGroup(of: Void.self) { group in
            for (index, provider) in enabled.enumerated() {
                if index >= 4 { _ = await group.next() }
                guard currentQueryID == queryID, !Task.isCancelled else { break }
                let source = provider.descriptor
                if source.capabilities.contains(.search) {
                    continuation?.yield(.sourceStatusUpdated(SourceSearchStatus(
                        sourceID: source.id, displayName: source.displayName, state: .querying,
                        resultCount: 0, errorMessage: nil
                    )))
                }
                group.addTask {
                    await self.fetch(provider, query: query, normalized: normalized, queryID: queryID)
                }
            }
        }
    }

    private enum Outcome: Sendable {
        case success(SearchPage)
        case failure(AppError)
        case unsupported
    }

    private nonisolated func fetch(_ provider: any SourceProvider, query: String,
                                   normalized: String, queryID: UUID) async {
        let source = provider.descriptor
        guard source.capabilities.contains(.search) else {
            await receive(.unsupported, source: source, queryID: queryID)
            return
        }
        let key = SearchCache.Key(sourceID: source.id, normalizedQuery: normalized, cursor: nil)
        if let page = await cache.page(for: key) {
            await receive(.success(page), source: source, queryID: queryID)
            return
        }
        guard !Task.isCancelled else { return }
        await withTaskGroup(of: Outcome.self) { race in
            race.addTask {
                do {
                    return .success(try await provider.search(query: query, cursor: nil))
                } catch let error as AppError {
                    return .failure(error)
                } catch let error as URLError where error.code == .timedOut {
                    return .failure(.sourceTimeout(sourceID: source.id))
                } catch {
                    return .failure(.networkUnavailable)
                }
            }
            race.addTask { [timeout] in
                do { try await Task.sleep(for: timeout) } catch { return .failure(.cancelled) }
                return .failure(.sourceTimeout(sourceID: source.id))
            }
            guard let outcome = await race.next(), !Task.isCancelled else { return }
            race.cancelAll()
            if case .success(let page) = outcome { await cache.insert(page, for: key) }
            // Publish before leaving the scope: a provider slow to acknowledge cancellation
            // still occupies its slot, but cannot delay its timeout event or replace it later.
            await receive(outcome, source: source, queryID: queryID)
        }
    }

    /// A public catalog can include a full page of loosely related hits. Rank after
    /// grouping so a match on any edition or alias promotes the whole work. Keep the
    /// original order within each tier (including the provider's commentary demotion).
    static func ranked(_ groups: [AggregatedAnimeGroup], for key: String) -> [AggregatedAnimeGroup] {
        guard !key.isEmpty else { return groups }
        var tiers = Array(repeating: [AggregatedAnimeGroup](), count: 4)
        for group in groups {
            var rank = 3
            for name in [group.primaryTitle] + group.aliases {
                let title = TitleNormalizer.normalizedQuery(name)
                if title == key { rank = 0; break }
                if title.hasPrefix(key) { rank = 1 }
                else if title.contains(key) { rank = min(rank, 2) }
            }
            tiers[rank].append(group)
        }
        return tiers.flatMap { $0 }
    }

    private func receive(_ outcome: Outcome, source: SourceDescriptor, queryID: UUID) {
        guard currentQueryID == queryID, !Task.isCancelled else { return }
        let state: SourceQueryState
        var count = 0
        var message: String?
        switch outcome {
        case .success(let page):
            count = page.items.count
            state = count == 0 ? .notFound : .found
            items.append(contentsOf: page.items)
        case .unsupported:
            state = .unsupported
        case .failure(let error):
            message = error.errorDescription
            switch error {
            case .loginRequired, .sessionExpired: state = .loginRequired
            case .verificationRequired: state = .verificationRequired
            default: state = .failed
            }
        }
        continuation?.yield(.sourceStatusUpdated(SourceSearchStatus(
            sourceID: source.id, displayName: source.displayName, state: state,
            resultCount: count, errorMessage: message
        )))
        continuation?.yield(.groupsUpdated(Self.ranked(matcher.group(items), for: queryKey)))
        remaining -= 1
        if remaining == 0 {
            continuation?.yield(.completed(queryID: queryID))
            finishCurrent()
        }
    }
}
