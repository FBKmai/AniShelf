import Darwin
import Foundation

/// All persisted locations are relative to the current sandbox, never a previous container UUID.
struct LibraryPaths: Sendable {
    let library: URL

    init(library: URL = URL.applicationSupportDirectory.deletingLastPathComponent()) {
        self.library = library.standardizedFileURL.resolvingSymlinksInPath()
    }

    var support: URL { library.appending(path: "Application Support", directoryHint: .isDirectory) }
    var media: URL { support.appending(path: "OfflineMedia", directoryHint: .isDirectory) }
    var staging: URL { support.appending(path: "DownloadStaging", directoryHint: .isDirectory) }
    var covers: URL { support.appending(path: "Covers", directoryHint: .isDirectory) }
    var remoteImages: URL { library.appending(path: "Caches/RemoteImages", directoryHint: .isDirectory) }
    var ledger: URL { support.appending(path: "LibraryRemovals.json") }

    func cover(_ id: UUID) -> URL { covers.appending(path: "\(id.uuidString).img") }

    /// Reject links in *any* existing component, including a redirected media root.
    /// Unlike fileExists, a protection/permission failure must not acknowledge a deletion.
    func checkedType(at url: URL) throws -> FileAttributeType? {
        let base = library.pathComponents
        let components = url.pathComponents
        guard url.isFileURL, components.starts(with: base), components.count > base.count,
              !components.contains(".."), !components.contains(".") else {
            throw AppError.corruptedAsset(reason: "路径不在本地库内")
        }
        var cursor = library
        var type: FileAttributeType?
        for component in components.dropFirst(base.count) {
            cursor.appendPathComponent(component)
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: cursor.path)
                type = attrs[.type] as? FileAttributeType
                guard type != .typeSymbolicLink else {
                    throw AppError.corruptedAsset(reason: "不允许通过符号链接访问离线文件")
                }
            } catch CocoaError.fileReadNoSuchFile { return nil }
              catch CocoaError.fileNoSuchFile { return nil }
        }
        return type
    }
}

struct OfflineAssetStore: Sendable {
    let paths: LibraryPaths

    init(paths: LibraryPaths = LibraryPaths()) { self.paths = paths }

    func playableURL(for asset: OfflineAssetDescriptor) throws -> URL {
        guard let url = try location(of: asset) else { throw AppError.assetMissing(assetID: asset.id) }
        guard asset.isPlayableOffline else { throw AppError.corruptedAsset(reason: "离线文件未通过验证") }
        return url
    }

    func checked(_ asset: OfflineAssetDescriptor) throws -> OfflineAssetDescriptor {
        var result = asset
        result.isMissing = try location(of: asset) == nil
        return result
    }

    /// A bookmark can outlive a sandbox move. A stale but resolvable local package is still usable.
    func location(of asset: OfflineAssetDescriptor) throws -> URL? {
        let hls = asset.assetType == .nativeHLS
        if hls, let bookmark = asset.bookmarkData {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil,
                                  bookmarkDataIsStale: &stale), url.isFileURL,
               url.pathExtension.lowercased() == "movpkg" {
                let package = url.standardizedFileURL
                if package.pathComponents.starts(with: paths.library.pathComponents),
                   try paths.checkedType(at: package) == .typeDirectory { return package }
            }
            if asset.relativeLocation.isEmpty { return nil }
        }

        let path = asset.relativeLocation
        var parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !path.hasPrefix("/"), !path.contains(where: { ":\\?#\0".contains($0) }),
              !parts.contains(".."), !parts.contains(".") else {
            throw AppError.corruptedAsset(reason: "无效的离线路径")
        }
        // MP4 writers may store a path relative to OfflineMedia or to Application Support.
        let base: URL
        if parts.first == "Library" {
            parts.removeFirst()
            base = paths.library
        } else if parts.first == "Application Support" {
            base = paths.library
        } else if hls || parts.first == "OfflineMedia" {
            base = paths.support
        } else {
            base = paths.media
        }
        let url = base.appending(path: parts.joined(separator: "/"), directoryHint: hls ? .isDirectory : .notDirectory)
        guard url.pathExtension.lowercased() == (hls ? "movpkg" : "mp4"),
              hls || url.pathComponents.starts(with: paths.media.pathComponents) else {
            throw AppError.corruptedAsset(reason: "离线文件类型或目录不匹配")
        }
        if try paths.checkedType(at: url) == (hls ? .typeDirectory : .typeRegular) { return url }
        // AVFoundation may store a Library-relative path; some writers use a media-relative one.
        if hls, base == paths.support {
            for root in [paths.library, paths.media] {
                let package = root.appending(path: path, directoryHint: .isDirectory)
                if try paths.checkedType(at: package) == .typeDirectory { return package }
            }
        }
        return nil
    }

    func remove(_ asset: OfflineAssetDescriptor) throws {
        guard let url = try location(of: asset) else { return } // Idempotent after a crash before DB acknowledgement.
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile { return }
        // rmdir is atomic and fails if another download has added a sibling in the meantime.
        var parent = url.deletingLastPathComponent()
        let boundary = url.pathComponents.starts(with: paths.media.pathComponents) ? paths.media : paths.support
        guard parent.pathComponents.starts(with: boundary.pathComponents) else { return }
        while parent.pathComponents.count > boundary.pathComponents.count {
            guard rmdir(parent.path) == 0 else { break }
            parent.deleteLastPathComponent()
        }
    }
}
