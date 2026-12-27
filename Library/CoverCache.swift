import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

actor CoverCache {
    nonisolated let paths: LibraryPaths
    private let client: any SiteHTTPClientProtocol
    private let memory = NSCache<NSString, CGImage>()
    private var loading: [UUID: UUID] = [:]

    init(paths: LibraryPaths = LibraryPaths(), client: any SiteHTTPClientProtocol = SiteHTTPClient()) {
        self.paths = paths
        self.client = client
        memory.totalCostLimit = 32 * 1024 * 1024
    }

    /// Search results use URL keys. Supplying a work ID promotes even an existing disk hit
    /// to Application Support before returning. A cold offline hit never needs a remote URL.
    func image(workID: UUID? = nil, remoteURL: URL? = nil, maxPixelSize: Int = 480) async throws -> CGImage {
        let size = min(max(1, maxPixelSize), 4096)
        let local = workID.map { paths.cover($0) }
        let temporary = remoteURL.map { remoteFile($0) }
        guard let file = local ?? temporary else { throw AppError.networkUnavailable }
        let key = "\(file.lastPathComponent):\(size)" as NSString
        if let hit = memory.object(forKey: key) { return hit }
        if let hit = diskImage(file, size: size) { return remember(hit, key: key) }
        guard let remoteURL, let temporary, remoteURL.scheme?.lowercased() == "https",
              let host = remoteURL.host?.lowercased(), remoteURL.user == nil, remoteURL.password == nil else {
            throw AppError.networkUnavailable
        }
        if local != nil, let hit = diskImage(temporary, size: size) {
            try persist(Data(contentsOf: temporary), to: file)
            return remember(hit, key: key)
        }

        let token = UUID()
        if let workID { loading[workID] = token }
        defer { if let workID, loading[workID] == token { loading[workID] = nil } }
        let policy = RequestPolicy(allowedHosts: [host], referer: nil, origin: nil, userAgent: nil,
                                   cookieScope: nil, timeoutSeconds: 15,
                                   prefersDirect: LziSource.directHosts.contains(host), maximumResponseBytes: 8_388_608)
        let response: HTTPResponseDTO
        do {
            response = try await client.send(URLRequest(url: remoteURL), policy: policy)
        } catch {
            if !Task.isCancelled { DeviceLog.shared.record(.imageNetworkFailed, code: (error as NSError).code) }
            throw error
        }
        DeviceLog.shared.record(.imageHTTP, value: Int64(response.statusCode))
        try Task.checkCancellation()
        // Do not resurrect a cover deleted while the HTTP request was suspended.
        if let workID, loading[workID] != token { throw AppError.cancelled }
        guard (200..<300).contains(response.statusCode),
              let source = CGImageSourceCreateWithData(response.data as CFData, nil),
              let image = thumbnail(source, size: size) else {
            DeviceLog.shared.record(.imageDecodeFailed, value: Int64(response.data.count))
            throw AppError.invalidSourceResponse(sourceID: "cover", detail: "无法解码封面")
        }
        try persist(response.data, to: file)
        return remember(image, key: key)
    }

    /// Library reads only touch local files. Search posters can be promoted without a new request.
    func localPath(for work: LibraryWorkDTO) throws -> String? {
        let file = paths.cover(work.id)
        if try paths.checkedType(at: file) == .typeRegular { return file.path }
        guard let url = work.coverRemoteURL else { return nil }
        let cached = remoteFile(url)
        guard diskImage(cached, size: 1) != nil else { return nil }
        try persist(Data(contentsOf: cached), to: file)
        return file.path
    }

    func store(_ data: Data, for workID: UUID) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), thumbnail(source, size: 1) != nil else {
            throw AppError.corruptedAsset(reason: "无效的离线封面")
        }
        loading[workID] = nil
        try persist(data, to: paths.cover(workID))
        memory.removeAllObjects()
    }

    func remove(workID: UUID) throws {
        loading[workID] = nil
        let file = paths.cover(workID)
        if try paths.checkedType(at: file) == .typeRegular { try FileManager.default.removeItem(at: file) }
        memory.removeAllObjects()
    }

    private func remoteFile(_ url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return paths.remoteImages.appending(path: digest + ".img")
    }

    private func diskImage(_ file: URL, size: Int) -> CGImage? {
        guard (try? paths.checkedType(at: file)) == .typeRegular,
              let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return thumbnail(source, size: size)
    }

    private func thumbnail(_ source: CGImageSource, size: Int) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: size]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private func remember(_ image: CGImage, key: NSString) -> CGImage {
        memory.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    private func persist(_ data: Data, to file: URL) throws {
        _ = try paths.checkedType(at: file)
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if directory.path == paths.covers.path { try ResumeDataStore.excludeFromBackup(directory) }
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        if directory.path == paths.covers.path { try ResumeDataStore.excludeFromBackup(file) }
    }
}
