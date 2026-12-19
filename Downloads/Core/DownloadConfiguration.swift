import Foundation

struct DownloadConfiguration: Sendable, Codable {
    var maxConcurrentJobs = 2
    var maxConcurrentPerSource = 1
    var maxAutoRetries = 3
    var wifiOnly = true
    var minimumFreeDiskBytes: Int64 = 2 * 1024 * 1024 * 1024

    static func availableBytes() throws -> Int64 {
        let library = URL.applicationSupportDirectory.deletingLastPathComponent()
        let volume = try library.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                         .volumeAvailableCapacityKey])
        return volume.volumeAvailableCapacityForImportantUsage ?? Int64(volume.volumeAvailableCapacity ?? 0)
    }
}
