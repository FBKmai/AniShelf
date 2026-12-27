import Foundation
import XCTest
@testable import AniShelf

final class SearchTests: XCTestCase {
    func testNormalization() {
        for marker in ["第2季", "第二季", "Season 2", "Ｓ２", "II", "Ⅱ"] {
            let info = TitleNormalizer.normalize("《腦洞 學生會！》 \(marker) （２０２４）")
            XCTAssertEqual(info.baseTitle, "脑洞学生会", marker)
            XCTAssertEqual(info.seasonNumber, 2, marker)
            XCTAssertEqual(info.year, 2024)
            XCTAssertFalse(info.hasConflictingMetadata)
        }
        XCTAssertEqual(TitleNormalizer.normalize("迷宮飯 第十二季").seasonNumber, 12)
        XCTAssertEqual(TitleNormalizer.normalize(" ＳＰＹ×ＦＡＭＩＬＹ ").baseTitle, "spyfamily")
        XCTAssertEqual(TitleNormalizer.normalize("SPY×FAMILY").workKind, .unknown)
        let kinds: [WorkKind: [String]] = [
            .tv: ["TV"], .movie: ["劇場版", "Movie"], .ova: ["OVA", "OAD"],
            .special: ["SP", "特別篇", "总集篇"]
        ]
        for (kind, markers) in kinds {
            for marker in markers {
                let info = TitleNormalizer.normalize("葬送的芙莉蓮 \(marker)")
                XCTAssertEqual(info.workKind, kind, marker)
                XCTAssertEqual(info.baseTitle, "葬送的芙莉莲", marker)
            }
        }
    }

    func testBundledAliasesPreserveScopedIdentities() throws {
        let first = item("giriGiriLove", "脑洞学生会")
        let second = item("lzizy", "学生会也有洞！")
        let matcher = AnimeMatcher()
        let groups = matcher.group([first, second])
        XCTAssertEqual(groups.count, 1)
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group.confidence, .high)
        XCTAssertEqual(group.matches, [first, second])
        XCTAssertEqual(Set(group.matches.map(\.id)).count, 2)
        XCTAssertEqual(group.aliases, [second.title])
        let third = item("jp", "生徒会にも穴はある！")
        let expanded = matcher.group([first, second, third])
        XCTAssertEqual(expanded.first?.canonicalID, group.canonicalID)
        XCTAssertEqual(expanded.first?.matches.count, 3)
        XCTAssertEqual(expanded.first?.confidence, .high)
    }

    func testConflictsAreNotBridgedByAnUnknownOrAnAlias() {
        let matcher = AnimeMatcher(aliases: ["星空": ["Starry Sky"]])
        let first = item("a", "星空 第一季")
        let second = item("b", "Starry Sky Season 2")
        let unknown = item("c", "星空")
        for items in [[first, second], [unknown, first, second], [second, unknown, first]] {
            let groups = matcher.group(items)
            XCTAssertEqual(groups.count, 2)
            XCTAssertEqual(Set(groups.compactMap(\.seasonNumber)), [1, 2])
            XCTAssertEqual(groups.flatMap(\.matches).count, items.count)
        }
        let kinds = matcher.group([
            unknown, item("tv", "星空", kind: .tv), item("film", "劇場版 星空"),
            item("ova", "Starry Sky OVA"), item("sp", "星空 特别篇")
        ])
        XCTAssertEqual(kinds.count, 4)
        XCTAssertEqual(Set(kinds.map(\.workKind)), [.tv, .movie, .ova, .special])
        XCTAssertEqual(Set(kinds.map(\.canonicalID)).count, 4)
        XCTAssertEqual(matcher.group([first, item("d", "星空", season: 2)]).count, 2)
        XCTAssertEqual(matcher.group([first, item("d", "星空 第一季", season: 2)]).count, 2)
        XCTAssertEqual(matcher.group([unknown, item("d", "星空 剧场版", kind: .tv)]).count, 2)
        XCTAssertEqual(matcher.group([item("a", "星空 2023"), item("b", "星空 2024")]).count, 2)
    }

    func testRelevantResultsPromotedWithoutDroppingLooseMatches() {
        let groups = AnimeMatcher(aliases: [:]).group([
            item("a", "寿司之神[电影解说]"), item("b", "我的极道寿司店"),
            item("c", "极道寿司次郎！"), item("d", "極道壽司！"), item("e", "其他")
        ])
        let result = SearchCoordinator.ranked(groups, for: "极道寿司")
        XCTAssertEqual(result.map(\.primaryTitle), ["極道壽司！", "极道寿司次郎！", "我的极道寿司店", "寿司之神[电影解说]", "其他"])
    }

    func testConfidenceAndManualOverrides() {
        let a = item("a", "夜空", alternates: ["星空"])
        let b = item("b", "星空")
        let c = item("c", "星空 第二季")
        let matcher = AnimeMatcher(aliases: [:])
        XCTAssertEqual(matcher.group([a]).first?.confidence, .low)
        XCTAssertEqual(matcher.group([a, b]).first?.confidence, .medium)
        let manual = AnimeMatcher(aliases: [:], manualOverrides: [a.id: "chosen", c.id: "chosen"])
        let groups = manual.group([a, b, c])
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(groups.first?.confidence, .manual)
        XCTAssertEqual(groups.first?.canonicalID, "chosen")
        XCTAssertEqual(groups.first?.matches, [a, c])
    }

    func testCacheExpiryLRUAndCursorIsolation() async {
        let cache = SearchCache(capacity: 2)
        let now = ContinuousClock().now
        let first = SearchCache.Key(sourceID: "a", normalizedQuery: "q", cursor: nil)
        let next = SearchCache.Key(sourceID: "a", normalizedQuery: "q",
                                   cursor: SearchCursor(offset: 10, page: 2, token: nil))
        let other = SearchCache.Key(sourceID: "b", normalizedQuery: "q", cursor: nil)
        let page = SearchPage(sourceID: "a", items: [item("a", "星空")], nextCursor: next.cursor, totalCount: 2)
        await cache.insert(page, for: first, now: now)
        await cache.insert(SearchPage(sourceID: "a", items: [], nextCursor: nil, totalCount: 2), for: next, now: now)
        let hit = await cache.page(for: first, now: now.advanced(by: .seconds(599)))
        XCTAssertEqual(hit, page)
        await cache.insert(SearchPage(sourceID: "b", items: [], nextCursor: nil, totalCount: 0),
                           for: other, now: now.advanced(by: .seconds(599)))
        let evicted = await cache.page(for: next, now: now.advanced(by: .seconds(599)))
        let retained = await cache.page(for: first, now: now.advanced(by: .seconds(599)))
        let expired = await cache.page(for: first, now: now.advanced(by: .seconds(600)))
        XCTAssertNil(evicted)
        XCTAssertEqual(retained, page)
        XCTAssertNil(expired, "Cache reads must not extend the original TTL")
    }

    func testFailureIsolationAndStatusMapping() async {
        let good = item("ok", "星空")
        let coordinator = SearchCoordinator(providers: [
            Stub("slow") { _ in try await Task.sleep(for: .seconds(30)); return [] },
            Stub("ok") { _ in [good] }, Stub("empty") { _ in [] },
            Stub("net") { _ in throw URLError(.notConnectedToInternet) },
            Stub("login") { _ in throw AppError.loginRequired(sourceID: "login") },
            Stub("expired") { _ in throw AppError.sessionExpired(sourceID: "expired") },
            Stub("verify") { _ in throw AppError.verificationRequired(sourceID: "verify", url: nil) },
            Stub("off", enabled: false) { _ in XCTFail("Disabled source queried"); return [] },
            Stub("unsupported", capabilities: .detail) { _ in XCTFail("Unsupported source queried"); return [] }
        ], debounce: .zero, timeout: .milliseconds(150))
        let id = UUID()
        let result = await collect(coordinator.search(query: "星空", queryID: id))
        XCTAssertEqual(result.completed, [id])
        XCTAssertEqual(result.states, ["ok": .found, "empty": .notFound, "net": .failed, "slow": .failed,
                                       "login": .loginRequired, "expired": .loginRequired,
                                       "verify": .verificationRequired, "unsupported": .unsupported])
        XCTAssertEqual(result.statuses.first { $0.sourceID == "slow" }?.errorMessage,
                       AppError.sourceTimeout(sourceID: "slow").errorDescription)
        XCTAssertEqual(result.statuses.first { $0.sourceID == "ok" }?.resultCount, 1)
        XCTAssertEqual(result.snapshots.count, 8)
        XCTAssertEqual(result.snapshots.last?.first?.matches, [good])
    }

    func testTimeoutFinishesStreamEvenWhenProviderIgnoresCancellation() async {
        let gate = Gate()
        let coordinator = SearchCoordinator(providers: [Stub("slow") { _ in
            await gate.enter()
            return [item("slow", "迟到")]
        }], debounce: .zero, timeout: .milliseconds(100))
        let id = UUID()
        let stream = await coordinator.search(query: "迟到", queryID: id)
        // Bound the test even if a regression waits for the provider before publishing.
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            XCTFail("Timeout event was blocked by the provider")
            await gate.open()
        }
        let result = await collect(stream)
        watchdog.cancel()
        await gate.open()
        XCTAssertEqual(result.statuses.map(\.state), [.failed])
        XCTAssertEqual(result.snapshots, [[]])
        XCTAssertEqual(result.completed, [id])
    }

    func testIncrementalUpdatesBeforeSecondSourceReturns() async {
        let gate = Gate()
        let a = item("giriGiriLove", "脑洞学生会")
        let b = item("lzizy", "学生会也有洞！")
        let coordinator = SearchCoordinator(providers: [
            Stub("lzizy") { _ in await gate.enter(); return [b] },
            Stub("giriGiriLove") { _ in [a] }
        ], debounce: .zero)
        let id = UUID()
        let stream = await coordinator.search(query: "学生会", queryID: id)
        var order: [String] = []
        for await event in stream {
            switch event {
            case .sourceStatusUpdated(let status):
                if status.state != .querying { order.append(status.sourceID) }
            case .groupsUpdated(let groups):
                let matches = groups.flatMap(\.matches)
                order.append("groups:\(matches.count)")
                if matches.count == 1 {
                    XCTAssertEqual(matches, [a])
                    await gate.open()
                } else {
                    XCTAssertEqual(groups.first?.matches, [a, b])
                    XCTAssertEqual(groups.first?.confidence, .high)
                }
            case .completed(let queryID):
                XCTAssertEqual(queryID, id)
                order.append("done")
            }
        }
        XCTAssertEqual(order, ["giriGiriLove", "groups:1", "lzizy", "groups:2", "done"])
    }

    func testSupersededQueryCannotEmitLateResultsOrFillCache() async {
        let gate = Gate()
        let coordinator = SearchCoordinator(providers: [Stub("a") { query in
            await gate.enter()
            return [item("a", query)]
        }], debounce: .zero)
        let oldID = UUID(), newID = UUID()
        let old = await coordinator.search(query: "旧", queryID: oldID)
        await gate.waitForStarts(1)
        let new = await coordinator.search(query: "新", queryID: newID)
        await coordinator.cancel(queryID: oldID)
        await gate.waitForStarts(2)
        await gate.open() // The old provider deliberately ignores cancellation.
        let latest = await collect(new)
        let stale = await collect(old)
        XCTAssertEqual(latest.completed, [newID])
        XCTAssertEqual(latest.snapshots.last?.first?.primaryTitle, "新")
        XCTAssertTrue(stale.snapshots.isEmpty)
        XCTAssertTrue(stale.statuses.isEmpty)
        XCTAssertTrue(stale.completed.isEmpty)
        _ = await collect(coordinator.search(query: "旧", queryID: UUID()))
        let calls = await gate.starts
        XCTAssertEqual(calls, 3)
    }

    func testDebounceCancellationAndNormalizedCacheHits() async {
        let gate = Gate()
        await gate.open()
        let coordinator = SearchCoordinator(providers: [Stub("a") { query in
            await gate.enter()
            return [item("a", query)]
        }], debounce: .milliseconds(50))
        let old = await coordinator.search(query: "abandoned", queryID: UUID())
        _ = await collect(coordinator.search(query: "ＡＢＣ！ S2", queryID: UUID()))
        let stale = await collect(old)
        XCTAssertTrue(stale.completed.isEmpty)
        let cached = await collect(coordinator.search(query: "abc s2", queryID: UUID()))
        XCTAssertEqual(cached.snapshots.first?.first?.primaryTitle, "ＡＢＣ！ S2")
        _ = await collect(coordinator.search(query: "abc s1", queryID: UUID()))
        let id = UUID()
        let cancelled = await coordinator.search(query: "cancel", queryID: id)
        await coordinator.cancel(queryID: id)
        let result = await collect(cancelled)
        XCTAssertTrue(result.snapshots.isEmpty)
        XCTAssertTrue(result.completed.isEmpty)
        let calls = await gate.starts
        XCTAssertEqual(calls, 2)
    }

    func testAtMostFourSimultaneousSources() async {
        let gate = Gate()
        let providers = (0..<9).map { index in
            Stub(String(index)) { _ in await gate.enter(); return [] }
        }
        let coordinator = SearchCoordinator(providers: providers, debounce: .zero)
        let stream = await coordinator.search(query: "星空", queryID: UUID())
        await gate.waitForStarts(4)
        await gate.open()
        let result = await collect(stream)
        let peak = await gate.peak
        XCTAssertEqual(peak, 4)
        XCTAssertEqual(result.statuses.count, 9)
        XCTAssertTrue(result.statuses.allSatisfy { $0.state == .notFound })
    }
}

private func item(_ source: String, _ title: String, kind: WorkKind = .unknown,
                  season: Int? = nil, alternates: [String] = []) -> SourceSearchItem {
    SourceSearchItem(reference: SourceAnimeReference(sourceID: source, sourceAnimeID: "1", detailURL: nil),
                     title: title, alternateTitles: alternates, coverURL: nil, year: nil,
                     seasonNumber: season, workKind: kind, remarks: nil, episodeCountHint: nil)
}

private struct Stub: SourceProvider {
    let descriptor: SourceDescriptor
    let respond: @Sendable (String) async throws -> [SourceSearchItem]

    init(_ id: String, enabled: Bool = true, capabilities: SourceCapabilities = .search,
         respond: @escaping @Sendable (String) async throws -> [SourceSearchItem]) {
        descriptor = SourceDescriptor(id: id, displayName: id, baseURL: URL(string: "https://example.org")!,
                                      imageBaseURL: nil, apiBaseURL: nil, allowedHosts: ["example.org"],
                                      capabilities: capabilities, isEnabled: enabled, priority: 0,
                                      isBuiltIn: false, ruleVersion: "1", supportsConfigurableDomain: false)
        self.respond = respond
    }

    func search(query: String, cursor: SearchCursor?) async throws -> SearchPage {
        let items = try await respond(query)
        return SearchPage(sourceID: descriptor.id, items: items, nextCursor: nil, totalCount: items.count)
    }

    func detail(reference: SourceAnimeReference) async throws -> SourceAnimeDetail { throw AppError.cancelled }
    func resolve(episode: SourceEpisodeReference, intent: MediaIntent) async throws -> MediaTicket { throw AppError.cancelled }
}

private struct Results {
    var statuses: [SourceSearchStatus] = []
    var snapshots: [[AggregatedAnimeGroup]] = []
    var completed: [UUID] = []
    var states: [String: SourceQueryState] {
        Dictionary(uniqueKeysWithValues: statuses.map { ($0.sourceID, $0.state) })
    }
}

private func collect(_ stream: AsyncStream<SearchEvent>) async -> Results {
    var result = Results()
    for await event in stream {
        switch event {
        case .sourceStatusUpdated(let status):
            if status.state != .querying { result.statuses.append(status) }
        case .groupsUpdated(let groups): result.snapshots.append(groups)
        case .completed(let id): result.completed.append(id)
        }
    }
    return result
}

// Explicit barriers make the ordering tests independent of simulated network delays.
private actor Gate {
    private(set) var starts = 0
    private(set) var peak = 0
    private var active = 0
    private var isOpen = false
    private var blocked: [CheckedContinuation<Void, Never>] = []
    private var observer: (count: Int, continuation: CheckedContinuation<Void, Never>)?

    func enter() async {
        starts += 1
        active += 1
        peak = max(peak, active)
        if let observer, starts >= observer.count {
            self.observer = nil
            observer.continuation.resume()
        }
        if !isOpen { await withCheckedContinuation { blocked.append($0) } }
        active -= 1
    }

    func waitForStarts(_ count: Int) async {
        guard starts < count else { return }
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let pending = observer else { return }
            observer = nil
            XCTFail("Expected \(count) provider calls, saw \(starts)")
            pending.continuation.resume()
        }
        await withCheckedContinuation { observer = (count, $0) }
        watchdog.cancel()
    }

    func open() {
        isOpen = true
        for continuation in blocked { continuation.resume() }
        blocked.removeAll()
    }
}
