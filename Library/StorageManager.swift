import Foundation

struct StorageManager: Sendable {
    let store: OfflineAssetStore

    init(store: OfflineAssetStore = OfflineAssetStore()) { self.store = store }

    /// File lengths are comparable to download counts. Allocated bytes include filesystem
    /// rounding and account for sparse files. Both modes deduplicate hard-linked segments.
    enum Measurement: Sendable { case fileBytes, allocatedBytes }

    private struct Inventory {
        let measurement: Measurement
        init(_ measurement: Measurement) { self.measurement = measurement }
        private var counted = Set<FileID>()
        private var workFiles = Set<FileID>()
        private(set) var total: Int64 = 0
        private struct FileID: Hashable {
            let volume: UInt64
            let inode: UInt64
        }

        mutating func beginWork() { workFiles.removeAll(keepingCapacity: true) }

        mutating func bytes(at url: URL) throws -> Int64 {
            let manager = FileManager.default
            let attributes: [FileAttributeKey: Any]
            do { attributes = try manager.attributesOfItem(atPath: url.path) }
            catch CocoaError.fileReadNoSuchFile { return 0 }
            catch CocoaError.fileNoSuchFile { return 0 }
            switch attributes[.type] as? FileAttributeType {
            case .typeDirectory:
                var total: Int64 = 0
                for child in try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                    total += try bytes(at: child)
                }
                return total
            case .typeRegular:
                guard let device = attributes[.systemNumber] as? NSNumber,
                      let inode = attributes[.systemFileNumber] as? NSNumber,
                      let size = attributes[.size] as? NSNumber else {
                    throw AppError.persistenceFailed(reason: "无法读取本地文件大小")
                }
                let key = FileID(volume: device.uint64Value, inode: inode.uint64Value)
                var bytes = size.int64Value
                if measurement == .allocatedBytes {
                    let values = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
                    if let allocated = values.totalFileAllocatedSize ?? values.fileAllocatedSize { bytes = Int64(allocated) }
                }
                if counted.insert(key).inserted { total += bytes }
                return workFiles.insert(key).inserted ? bytes : 0
            default: return 0 // Never follow symlinks or count special files.
            }
        }
    }

    func summary(assetsByWork: [UUID: [OfflineAssetDescriptor]],
                 measurement: Measurement = .fileBytes) throws -> StorageSummaryDTO {
        let paths = store.paths
        var media = Inventory(measurement), covers = Inventory(measurement)
        var sizes: [UUID: Int64] = [:]
        for (workID, assets) in assetsByWork {
            media.beginWork()
            var size: Int64 = 0
            for asset in assets {
                guard let url = try store.location(of: asset) else { continue }
                size += try media.bytes(at: url)
            }
            sizes[workID] = size
        }
        // Include unregistered MP4s and partial cleanup, without counting registered files twice.
        if try paths.checkedType(at: paths.media) == .typeDirectory { _ = try media.bytes(at: paths.media) }
        var coverBytes: Int64 = 0
        for directory in [paths.covers, paths.remoteImages] where try paths.checkedType(at: directory) == .typeDirectory {
            coverBytes += try covers.bytes(at: directory)
        }
        let capacity = try paths.library.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                                  .volumeAvailableCapacityKey])
        let available = capacity.volumeAvailableCapacityForImportantUsage ?? Int64(capacity.volumeAvailableCapacity ?? 0)
        return StorageSummaryDTO(totalOfflineBytes: media.total, coverCacheBytes: coverBytes,
                                 availableDiskBytes: available, workSizes: sizes)
    }

    static func formattedBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
