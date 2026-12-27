import Foundation

struct DownloadConfiguration: Sendable, Codable, Equatable {
    // Same persistence key as CompositionRoot's settings writer. Only changes
    // since construction should override an explicitly supplied initial policy.
    static var saved: DownloadConfiguration? {
        guard let data = UserDefaults.standard.data(forKey: "downloadConfiguration.v1") else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static let waitingForWiFi = "正在等待 Wi-Fi。可在设置中关闭“仅在 Wi-Fi 下下载”。"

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
