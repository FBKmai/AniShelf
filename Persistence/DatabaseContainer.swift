import Foundation
import SwiftData

enum DatabaseContainer {
    static func makeContainer(isStoredInMemoryOnly: Bool = false) throws -> ModelContainer {
        let schema = Schema(versionedSchema: AniShelfSchemaV1.self)
        let configuration: ModelConfiguration
        if isStoredInMemoryOnly {
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true,
                                               cloudKitDatabase: .none)
        } else {
            let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                       in: .userDomainMask, appropriateFor: nil, create: true)
            let directory = support.appendingPathComponent("Database", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("AniShelf.store"),
                                               cloudKitDatabase: .none)
        }
        // Never delete a failed store or silently substitute a temporary one.
        return try ModelContainer(for: schema, migrationPlan: AniShelfMigrationPlan.self,
                                  configurations: [configuration])
    }
}

extension ModelContext {
    // Actor-local, synchronous unit of work. Failed writes must not leak into a later save.
    func persistChanges<T: Sendable>(_ change: () throws -> T) throws -> T {
        do {
            let result = try change()
            if hasChanges { try save() }
            return result
        } catch {
            rollback()
            throw error
        }
    }
}

enum PersistenceMetadata {
    static func episodeKey(_ reference: SourceEpisodeReference) -> String {
        reference.id.map { "\($0.utf8.count):\($0)" }.joined()
    }

    static func cover(_ url: URL?) -> URL? {
        guard let url = url?.absoluteURL, url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              (try? validate(url.path)) != nil else { return nil }
        return url
    }

    static func validateLocation(_ asset: OfflineAssetDescriptor) throws {
        let path = asset.relativeLocation
        if let bookmark = asset.bookmarkData {
            var stale = false
            guard let file = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                                      bookmarkDataIsStale: &stale), file.isFileURL,
                  file.user == nil, file.password == nil, file.query == nil, file.fragment == nil else {
                throw AppError.corruptedAsset(reason: "离线书签不是本地文件")
            }
            try validate(file.path)
            if path.isEmpty { return }
        }
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains(where: { ":\\?#".contains($0) }),
              !path.split(separator: "/").contains("..") else {
            throw AppError.corruptedAsset(reason: "无效的离线路径")
        }
        try validate(path)
    }

    // Reject URLs and authentication material masquerading as labels or stable IDs.
    static func validate(_ fields: String...) throws {
        for field in fields {
            let text = field.removingPercentEncoding ?? field
            if text.contains("://") || text.range(
                of: #"(?i)\b(?:bearer|basic)\s+|(?:cookie|authorization|password|token|signature)\s*[:=]"#,
                options: .regularExpression
            ) != nil {
                throw AppError.persistenceFailed(reason: "无效的本地元数据")
            }
        }
    }
}
