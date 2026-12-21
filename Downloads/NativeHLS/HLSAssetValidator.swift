import AVFoundation
import Foundation

/// AVFoundation owns the package. Only inspect it in place, including on a background wake.
struct HLSAssetValidator: Sendable {
    let root: URL

    init(root: URL = URL.applicationSupportDirectory.deletingLastPathComponent().deletingLastPathComponent()) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
    }

    // Store a sandbox-relative path, never a container UUID. The early willDownloadTo
    // callback can precede creation of the package, so this step does not require it to exist.
    func relativeLocation(of url: URL) throws -> String {
        guard url.isFileURL, url.query == nil, url.fragment == nil else {
            throw AppError.corruptedAsset(reason: "系统未交付本地 HLS 路径")
        }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let components = resolved.pathComponents
        let base = root.pathComponents
        let path = components.dropFirst(base.count).joined(separator: "/")
        guard resolved.pathExtension.lowercased() == "movpkg",
              components.starts(with: base), path.hasPrefix("Library/"),
              !path.contains(where: { ":\\?#\0".contains($0) }) else {
            throw AppError.corruptedAsset(reason: "无效的 HLS 离线包路径")
        }
        return path
    }

    func validate(_ location: URL, metadata: HLSTaskMetadata) async throws -> OfflineAssetDescriptor {
        let path = try relativeLocation(of: location)
        let package = root.appending(path: path, directoryHint: .isDirectory)
        let size: Int64
        do {
            size = try allocatedBytes(at: package)
        } catch {
            throw AppError.corruptedAsset(reason: "HLS 离线包不存在或无法读取")
        }
        DeviceLog.shared.record(.hlsPackageBytes, job: metadata.jobID, value: size)
        guard size > 0 else { throw AppError.corruptedAsset(reason: "HLS 离线包为空") }

        _ = try await Self.openOfflinePackage(at: package, job: metadata.jobID)

        // The validated sandbox-relative location is sufficient if iOS cannot create a bookmark.
        let bookmark = try? package.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil,
                                                 relativeTo: nil)
        return OfflineAssetDescriptor(
            id: UUID(), jobID: metadata.jobID, canonicalAnimeID: metadata.canonicalAnimeID,
            sourceID: metadata.sourceID, sourceAnimeID: metadata.sourceAnimeID, routeID: metadata.routeID,
            episodeID: metadata.episodeID, episodeTitle: metadata.episodeTitle, episodeNumber: metadata.episodeNumber,
            assetType: .nativeHLS, relativeLocation: path, bookmarkData: bookmark, sizeBytes: size,
            isPlayableOffline: true, verifiedAt: Date(), isMissing: false
        )
    }

    /// HLS renditions need not expose a static AVAsset track list. Load the local
    /// asset before consulting its cache, which can still be finalizing at completion.
    static func openOfflinePackage(at url: URL, job: UUID? = nil) async throws -> AVURLAsset {
        guard url.isFileURL, url.pathExtension.lowercased() == "movpkg" else {
            throw AppError.corruptedAsset(reason: "无效的 HLS 离线包路径")
        }
        var failure = AppError.corruptedAsset(reason: "HLS 缓存不可离线播放")
        for delay in [0, 250, 750, 1500] {
            try Task.checkCancellation()
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let asset = AVURLAsset(url: url)
            do {
                let (playable, duration) = try await asset.load(.isPlayable, .duration)
                DeviceLog.shared.record(.hlsMediaLoad, job: job, value: Int64(exactly: duration.seconds.rounded()),
                                        code: playable ? 1 : 0)
                guard playable, duration.seconds.isFinite, duration.seconds > 0 else {
                    failure = .corruptedAsset(reason: "无法读取 HLS 离线媒体或时长")
                    continue
                }
            } catch {
                try Task.checkCancellation()
                DeviceLog.shared.record(.hlsMediaLoad, job: job, code: (error as NSError).code)
                failure = .corruptedAsset(reason: "无法读取 HLS 离线媒体或时长")
                continue
            }
            let ready = asset.assetCache?.isPlayableOffline == true
            DeviceLog.shared.record(.hlsOfflineReady, job: job, code: ready ? 1 : 0)
            if ready { return asset }
            failure = .corruptedAsset(reason: "HLS 缓存不可离线播放")
        }
        throw failure
    }

    /// Count allocated file blocks once per inode, not the directory entry size or network estimates.
    func allocatedBytes(at package: URL) throws -> Int64 {
        let manager = FileManager.default
        let properties = try package.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard properties.isDirectory == true, properties.isSymbolicLink != true else {
            throw AppError.corruptedAsset(reason: "HLS 离线包不是目录")
        }
        var directories = [package]
        var seen = Set<NSObject>()
        var total: Int64 = 0
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                         .fileResourceIdentifierKey, .fileSizeKey, .totalFileAllocatedSizeKey,
                                         .fileAllocatedSizeKey]
        while let directory = directories.popLast() {
            for child in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) {
                let values = try child.resourceValues(forKeys: keys)
                guard values.isSymbolicLink != true else { continue }
                if values.isDirectory == true {
                    directories.append(child)
                } else if values.isRegularFile == true, let length = values.fileSize, length > 0 {
                    if let id = values.fileResourceIdentifier as? NSObject, !seen.insert(id).inserted { continue }
                    total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? length)
                }
            }
        }
        return total
    }
}
