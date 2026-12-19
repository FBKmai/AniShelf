import CryptoKit
import Foundation
import WebKit

@MainActor
final class WebSessionPool {
    static let shared = WebSessionPool()

    private var sessions: [SessionScope: WebSession] = [:]
    private var clearing: [SessionScope: Task<Void, Never>] = [:]

    // Stable UUIDv8. Length framing keeps field boundaries unambiguous, including
    // for account IDs containing delimiters. Swift String equality uses NFC equivalence.
    nonisolated static func identifier(for scope: SessionScope) -> UUID {
        var data = Data("AniShelf.WebSession.v1".utf8)
        for field in [scope.sourceID, scope.origin, scope.accountID] {
            let bytes = field.precomposedStringWithCanonicalMapping.utf8
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(contentsOf: bytes)
        }
        var bytes = Array(SHA256.hash(data: data).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    func session(for scope: SessionScope) throws -> WebSession {
        guard clearing[scope] == nil else { throw AppError.sessionExpired(sourceID: scope.sourceID) }
        if let session = sessions[scope] { return session }
        let session = WebSession(scope: scope, identifier: Self.identifier(for: scope))
        sessions[scope] = session
        return session
    }

    func dataStore(for scope: SessionScope) throws -> WKWebsiteDataStore {
        try session(for: scope).store
    }

    func bind(_ jar: HTTPCookieStorage, to scope: SessionScope) throws {
        let active = try session(for: scope)
        guard !sessions.values.contains(where: { $0 !== active && $0.nativeJar === jar }),
              active.nativeJar == nil || active.nativeJar === jar else {
            throw AppError.permissionDenied(sourceID: scope.sourceID)
        }
        active.nativeJar = jar
    }

    func logout(scope: SessionScope) async {
        if let pending = clearing[scope] {
            await pending.value
            return
        }
        // Also clear persistent storage when the scope hasn't been opened this launch.
        let session = sessions.removeValue(forKey: scope)
            ?? WebSession(scope: scope, identifier: Self.identifier(for: scope))
        let task = Task { @MainActor in
            await session.clear()
            clearing[scope] = nil
        }
        clearing[scope] = task
        session.invalidate()
        await task.value
    }
}

@MainActor
final class WebSession {
    let scope: SessionScope
    let store: WKWebsiteDataStore
    fileprivate weak var nativeJar: HTTPCookieStorage?
    private(set) var isValid = true
    private var invalidations: [UUID: () -> Void] = [:]
    private var cookieOperation: Task<Void, Never>?

    fileprivate init(scope: SessionScope, identifier: UUID) {
        self.scope = scope
        store = WKWebsiteDataStore(forIdentifier: identifier)
    }

    func observeLogout(_ action: @escaping () -> Void) -> UUID {
        let id = UUID()
        invalidations[id] = action
        return id
    }

    func removeObserver(_ id: UUID) { invalidations[id] = nil }

    fileprivate func invalidate() {
        isValid = false
        nativeJar?.removeCookies(since: .distantPast)
        let callbacks = invalidations.values
        invalidations.removeAll()
        for callback in callbacks { callback() }
    }

    // MainActor alone doesn't serialize transactions across WebKit suspension points.
    func withCookies<T: Sendable>(
        _ operation: @escaping @MainActor (WKHTTPCookieStore) async throws -> T
    ) async throws -> T {
        let previous = cookieOperation
        let task = Task { @MainActor in
            await previous?.value
            try Task.checkCancellation()
            guard isValid else { throw AppError.sessionExpired(sourceID: scope.sourceID) }
            let result = try await operation(store.httpCookieStore)
            guard isValid else { throw AppError.sessionExpired(sourceID: scope.sourceID) }
            return result
        }
        cookieOperation = Task { _ = await task.result }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    fileprivate func clear() async {
        await cookieOperation?.value
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }
}

// Never send a scoped session to a different origin, including via a main-frame redirect.
enum WebOrigin {
    static func permits(_ url: URL, for scope: SessionScope) -> Bool {
        guard let origin = URL(string: scope.origin), let host = origin.host, !host.isEmpty,
              origin.scheme?.lowercased() == "https", url.scheme?.lowercased() == "https",
              origin.query == nil, origin.fragment == nil, origin.path.isEmpty || origin.path == "/",
              origin.user == nil, origin.password == nil, url.user == nil, url.password == nil,
              !host.contains("%"), url.host?.lowercased() == host.lowercased(),
              (1...65535).contains(url.port ?? 443), (url.port ?? 443) == (origin.port ?? 443) else { return false }
        return true
    }
}
