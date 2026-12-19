import Foundation
import Security

extension SessionScope {
    // Separate encoded components, not delimiter-joined user input. Match Swift String equality.
    var key: String {
        [sourceID, origin, accountID].map {
            Data($0.precomposedStringWithCanonicalMapping.utf8).base64EncodedString()
        }.joined(separator: ".")
    }
}

struct StoredSession: Codable, Sendable, Equatable {
    let snapshot: SessionSnapshot
    let refreshToken: String?
}

/// Keep rotating tokens and their snapshot in one atomic update. Password-only vaults
/// can still be used with SessionProviding, without persistence of the session.
protocol SessionVault: CredentialVaultProtocol {
    func saveSession(_ session: StoredSession, for scope: SessionScope) async throws
    func loadSession(for scope: SessionScope) async throws -> StoredSession?
}

private struct VaultEntry: Codable {
    var credentials: CredentialPayload?
    var allowLockedBackgroundRelogin = false
    var session: StoredSession?
}

actor KeychainCredentialVault: SessionVault {
    private let service: String

    init(service: String = "org.example.AniShelf.auth.v1") {
        self.service = service
    }

    // Replacing a password also invalidates any previous refresh grant.
    func save(_ credentials: CredentialPayload, for scope: SessionScope,
              allowLockedBackgroundRelogin: Bool = false) async throws {
        try write(VaultEntry(credentials: credentials,
                             allowLockedBackgroundRelogin: allowLockedBackgroundRelogin), for: scope)
    }

    func load(for scope: SessionScope) async throws -> CredentialPayload? {
        try read(scope)?.credentials
    }

    func saveSession(_ session: StoredSession, for scope: SessionScope) async throws {
        guard session.snapshot.scope == scope else { throw failure }
        var entry = try read(scope) ?? VaultEntry()
        entry.session = session
        try write(entry, for: scope)
    }

    func loadSession(for scope: SessionScope) async throws -> StoredSession? {
        try read(scope)?.session
    }

    func delete(for scope: SessionScope) async throws {
        let status = SecItemDelete(query(scope) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure }
    }

    private var failure: AppError { .persistenceFailed(reason: "Keychain 操作失败") }

    private func query(_ scope: SessionScope) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: scope.key,
         kSecAttrSynchronizable as String: false]
    }

    private func read(_ scope: SessionScope) throws -> VaultEntry? {
        var lookup = query(scope)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let entry = try? JSONDecoder().decode(VaultEntry.self, from: data),
              entry.session == nil || entry.session?.snapshot.scope == scope else { throw failure }
        return entry
    }

    private func write(_ entry: VaultEntry, for scope: SessionScope) throws {
        let identity = query(scope)
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(entry),
            kSecAttrAccessible as String: entry.allowLockedBackgroundRelogin
                ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(identity as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = identity.merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw failure }
    }
}

actor InMemoryCredentialVault: SessionVault {
    private var entries: [SessionScope: VaultEntry] = [:]

    func save(_ credentials: CredentialPayload, for scope: SessionScope,
              allowLockedBackgroundRelogin: Bool = false) async throws {
        entries[scope] = VaultEntry(credentials: credentials,
                                    allowLockedBackgroundRelogin: allowLockedBackgroundRelogin)
    }

    func load(for scope: SessionScope) async throws -> CredentialPayload? {
        entries[scope]?.credentials
    }

    func saveSession(_ session: StoredSession, for scope: SessionScope) async throws {
        guard session.snapshot.scope == scope else { throw AppError.persistenceFailed(reason: "会话不匹配") }
        entries[scope, default: VaultEntry()].session = session
    }

    func loadSession(for scope: SessionScope) async throws -> StoredSession? {
        entries[scope]?.session
    }

    func delete(for scope: SessionScope) async throws {
        entries[scope] = nil
    }
}
