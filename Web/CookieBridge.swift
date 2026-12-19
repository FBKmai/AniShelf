import Foundation
import WebKit

/// Foundation represents domain cookies with a leading dot. Without one, the
/// frozen DTO has no evidence of a subdomain grant, so keep it host-only.
enum CookieFilter {
    static func matchesDomain(_ domain: String, host: String) -> Bool {
        let host = host.lowercased()
        let scoped = domain.hasPrefix(".")
        let name = (scoped ? String(domain.dropFirst()) : domain).lowercased()
        guard !name.isEmpty, !name.hasPrefix("."), !name.hasSuffix("."), !name.contains("..") else {
            return false
        }
        if host == name { return true }
        return scoped && name.contains(".") && !host.contains(":") &&
            host.last?.isNumber == false && host.hasSuffix("." + name)
    }

    static func matchesPath(_ path: String, requestPath: String) -> Bool {
        let request = requestPath.isEmpty ? "/" : requestPath
        guard path.hasPrefix("/"), request.hasPrefix(path) else { return false }
        return path == request || path.hasSuffix("/") || request.dropFirst(path.count).first == "/"
    }

    static func filter(_ cookies: [StoredCookieDTO], for url: URL, now: Date = Date()) -> [StoredCookieDTO] {
        guard let host = url.host, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.user == nil, url.password == nil else { return [] }
        let path = url.path(percentEncoded: true)
        return cookies.filter {
            matchesDomain($0.domain, host: host) && matchesPath($0.path, requestPath: path) &&
            (!$0.isSecure || scheme == "https") && ($0.expiresDate.map { $0 > now } ?? true)
        }
    }

    // A snapshot, unlike a request, must also preserve cookies scoped to non-root paths.
    static func snapshot(_ cookies: [StoredCookieDTO], host: String, now: Date = Date()) -> [StoredCookieDTO] {
        cookies.filter {
            matchesDomain($0.domain, host: host) && $0.path.hasPrefix("/") &&
            ($0.expiresDate.map { $0 > now } ?? true)
        }
    }
}

@MainActor
final class CookieBridge: CookieBridging {
    let pool: WebSessionPool
    // Only suppress feedback in the current sync chain, never unrelated callers.
    @TaskLocal private static var exporting: Set<SessionScope> = []

    init(pool: WebSessionPool = .shared) { self.pool = pool }

    func cookies(for scope: SessionScope) async throws -> [StoredCookieDTO] {
        let host = try siteHost(scope)
        let active = try pool.session(for: scope)
        return try await active.withCookies { store in
            let cookies = await store.allCookies()
            return CookieFilter.snapshot(cookies.map(Self.storedCookie), host: host)
        }
    }

    // The caller owns one ephemeral URLSession per scope. Never read or mutate
    // the process-wide jar, even if the supplied session uses default settings.
    private func isolatedJar(_ session: URLSession, scope: SessionScope) throws -> HTTPCookieStorage {
        guard let jar = session.configuration.httpCookieStorage, jar !== HTTPCookieStorage.shared else {
            throw AppError.permissionDenied(sourceID: scope.sourceID)
        }
        try pool.bind(jar, to: scope)
        return jar
    }

    func syncFromNative(_ session: URLSession, for scope: SessionScope, target: URL) async throws {
        guard WebOrigin.permits(target, for: scope) else { throw AppError.permissionDenied(sourceID: scope.sourceID) }
        let jar = try isolatedJar(session, scope: scope)
        let values = (jar.cookies(for: target) ?? []).map(Self.storedCookie)
        try await replaceCookies(values, for: scope, target: target)
    }

    func syncToNative(_ session: URLSession, for scope: SessionScope) async throws {
        let host = try siteHost(scope)
        let jar = try isolatedJar(session, scope: scope)
        try await syncToNative(for: scope) { _, snapshot in
            let incoming = try snapshot.map { dto in
                guard let cookie = Self.httpCookie(dto) else {
                    throw AppError.invalidSourceResponse(sourceID: scope.sourceID, detail: "无效的站点 Cookie")
                }
                return cookie
            }
            let ids = Set(snapshot.map(\.id))
            for cookie in jar.cookies ?? [] where CookieFilter.matchesDomain(cookie.domain, host: host) {
                if !ids.contains(Self.storedCookie(cookie).id) { jar.deleteCookie(cookie) }
            }
            for cookie in incoming { jar.setCookie(cookie) }
        }
    }

    /// An injected native sink can also commit the DTOs directly to an account broker.
    func syncToNative(for scope: SessionScope,
                      using sink: @MainActor (SessionScope, [StoredCookieDTO]) async throws -> Void) async throws {
        guard !Self.exporting.contains(scope) else { return }
        let active = try pool.session(for: scope)
        try await Self.$exporting.withValue(Self.exporting.union([scope])) {
            let snapshot = try await cookies(for: scope)
            try Task.checkCancellation()
            guard active.isValid else { throw AppError.sessionExpired(sourceID: scope.sourceID) }
            try await sink(scope, snapshot)
        }
    }

    func replaceCookies(_ cookies: [StoredCookieDTO], for scope: SessionScope) async throws {
        try await replace(cookies, for: scope, target: nil)
    }

    /// A request-specific update must not delete the cookies for unrelated paths.
    func replaceCookies(_ cookies: [StoredCookieDTO], for scope: SessionScope, target: URL) async throws {
        guard WebOrigin.permits(target, for: scope) else { throw AppError.permissionDenied(sourceID: scope.sourceID) }
        try await replace(cookies, for: scope, target: target)
    }

    private func replace(_ cookies: [StoredCookieDTO], for scope: SessionScope, target: URL?) async throws {
        guard !Self.exporting.contains(scope) else { return }
        let host = try siteHost(scope)
        try await pool.session(for: scope).withCookies { store in
            let current = await store.allCookies()
            let now = Date()
            func select(_ values: [StoredCookieDTO]) -> [StoredCookieDTO] {
                if let target { return CookieFilter.filter(values, for: target, now: now) }
                return CookieFilter.snapshot(values, host: host, now: now)
            }
            var desired: [[String]: HTTPCookie] = [:]
            for dto in select(cookies) {
                guard let cookie = Self.httpCookie(dto) else {
                    throw AppError.invalidSourceResponse(sourceID: scope.sourceID, detail: "无效的站点 Cookie")
                }
                desired[Self.storedCookie(cookie).id] = cookie
            }
            for cookie in current {
                let dto = Self.storedCookie(cookie)
                guard !select([dto]).isEmpty else { continue }
                if let replacement = desired[dto.id] {
                    if Self.storedCookie(replacement) == dto { desired[dto.id] = nil }
                } else {
                    await store.delete(cookie)
                }
            }
            for cookie in desired.values { await store.setCookie(cookie) }
        }
    }

    func clearCookies(for scope: SessionScope) async throws {
        await pool.logout(scope: scope)
    }

    private func siteHost(_ scope: SessionScope) throws -> String {
        guard let url = URL(string: scope.origin), WebOrigin.permits(url, for: scope), let host = url.host else {
            throw AppError.permissionDenied(sourceID: scope.sourceID)
        }
        return host
    }

    nonisolated static func storedCookie(_ cookie: HTTPCookie) -> StoredCookieDTO {
        StoredCookieDTO(name: cookie.name, value: cookie.value, domain: cookie.domain.lowercased(),
                        path: cookie.path, expiresDate: cookie.expiresDate,
                        isSecure: cookie.isSecure, isHTTPOnly: cookie.isHTTPOnly)
    }

    nonisolated static func httpCookie(_ dto: StoredCookieDTO) -> HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: dto.name, .value: dto.value, .domain: dto.domain.lowercased(), .path: dto.path
        ]
        if let expiry = dto.expiresDate { properties[.expires] = expiry }
        if dto.isSecure { properties[.secure] = "TRUE" }
        if dto.isHTTPOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        guard let cookie = HTTPCookie(properties: properties), cookie.isHTTPOnly == dto.isHTTPOnly,
              cookie.isSecure == dto.isSecure else { return nil }
        return cookie
    }
}
