import Foundation
import SwiftData

@ModelActor actor SiteAccountStore {
    func accounts() throws -> [SiteAccountDTO] {
        let query = FetchDescriptor<SiteAccountEntity>(sortBy: [SortDescriptor(\.sourceID), SortDescriptor(\.displayName)])
        return try modelContext.fetch(query).map { try $0.metadata() }
    }

    func account(id: UUID) throws -> SiteAccountDTO? { try row(id)?.metadata() }

    // This is the reference used by CredentialVaultProtocol, not a credential.
    // The caller can use it for Keychain cleanup before removing the metadata.
    func credentialScope(id: UUID) throws -> SessionScope? {
        guard let account = try row(id) else { return nil }
        return SessionScope(sourceID: account.sourceID, origin: account.origin, accountID: id.uuidString)
    }

    func save(_ account: SiteAccountDTO) throws {
        guard let origin = URLComponents(string: account.origin), origin.scheme?.lowercased() == "https",
              origin.host?.isEmpty == false, origin.user == nil, origin.password == nil,
              origin.query == nil, origin.fragment == nil, origin.path.isEmpty || origin.path == "/" else {
            throw AppError.persistenceFailed(reason: "无效的账号站点")
        }
        let mask = account.username.isEmpty ? "" : "••••"
        let display = account.username.isEmpty ? account.displayName :
            account.displayName.replacingOccurrences(of: account.username, with: mask, options: .caseInsensitive)
        try PersistenceMetadata.validate(account.sourceID, display)
        let metadata = SiteAccountDTO(
            id: account.id, sourceID: account.sourceID, displayName: display, origin: account.origin,
            username: mask, authMethod: account.authMethod, savePasswordEnabled: account.savePasswordEnabled,
            autoReloginEnabled: account.autoReloginEnabled,
            allowLockedBackgroundRelogin: account.allowLockedBackgroundRelogin,
            sessionStatus: account.sessionStatus, lastVerifiedAt: account.lastVerifiedAt, lastErrorMessage: nil)
        try modelContext.persistChanges {
            if let existing = try row(account.id) {
                guard existing.origin == metadata.origin, existing.sourceID == metadata.sourceID else {
                    throw AppError.persistenceFailed(reason: "不能更改账号的凭据作用域")
                }
                existing.displayName = metadata.displayName
                existing.maskedUsername = metadata.username
                existing.methodRaw = metadata.authMethod.rawValue
                existing.savePasswordEnabled = metadata.savePasswordEnabled
                existing.autoReloginEnabled = metadata.autoReloginEnabled
                existing.allowLockedBackgroundRelogin = metadata.allowLockedBackgroundRelogin
                existing.statusRaw = metadata.sessionStatus.rawValue
                existing.lastVerifiedAt = metadata.lastVerifiedAt
            } else {
                modelContext.insert(SiteAccountEntity(metadata: metadata))
            }
        }
    }

    func remove(id: UUID) throws {
        try modelContext.persistChanges {
            if let existing = try row(id) { modelContext.delete(existing) }
        }
    }

    private func row(_ id: UUID) throws -> SiteAccountEntity? {
        try modelContext.fetch(FetchDescriptor<SiteAccountEntity>(predicate: #Predicate { $0.id == id })).first
    }
}

private extension SiteAccountEntity {
    func metadata() throws -> SiteAccountDTO {
        guard let method = AuthMethod(rawValue: methodRaw), let status = SessionStatus(rawValue: statusRaw) else {
            throw AppError.persistenceFailed(reason: "未知的账号状态")
        }
        return SiteAccountDTO(
            id: id, sourceID: sourceID, displayName: displayName, origin: origin, username: maskedUsername,
            authMethod: method, savePasswordEnabled: savePasswordEnabled, autoReloginEnabled: autoReloginEnabled,
            allowLockedBackgroundRelogin: allowLockedBackgroundRelogin, sessionStatus: status,
            lastVerifiedAt: lastVerifiedAt, lastErrorMessage: nil)
    }
}
