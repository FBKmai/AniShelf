import Foundation

/// Only fixed categories and numeric codes may survive a restart, never error text or URLs.
struct DownloadFailureRecord: Codable, Sendable {
    enum Stage: String, Codable {
        case preparation = "准备下载"
        case resolution = "解析媒体"
        case transfer = "媒体传输"
        case validation = "离线包校验"
        case commit = "番库入库"
    }

    private enum Issue: String, Codable {
        case network, timeout, storage, persistence, unsupported, system, other
        case lziDenied, lziMissing
        case noLocation, invalidLocation, unreadable, empty, incomplete, invalidMedia, invalidAsset
    }

    let stage: Stage
    private let issue: Issue
    private let updatedAt: Date
    private var code: Int?
    private var underlying: Int?

    func liveMessage(for error: AppError) -> String {
        // Keep safe context (such as available storage) in the live UI only.
        if case let .insufficientStorage(required?, available) = error {
            let quota = ByteCountFormatter.string(fromByteCount: required, countStyle: .binary)
            let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .binary)
            return "可用空间 \(free)，低于预留的 \(quota)。请释放空间或调整下载设置后重试。"
        }
        if issue == .other || issue == .storage || issue == .timeout {
            return "\(stage.rawValue)失败：\(error.errorDescription ?? "操作未完成。")"
        }
        return message
    }

    init(stage: Stage, error: AppError, updatedAt: Date) {
        self.stage = stage
        self.updatedAt = updatedAt
        switch error {
        case .permissionDenied(sourceID: "lzizy"): issue = .lziDenied
        case .sourceUnavailable(sourceID: "lzizy", reason: "notFound"): issue = .lziMissing
        case .networkUnavailable: issue = .network
        case .sourceTimeout: issue = .timeout
        case .insufficientStorage: issue = .storage
        case .persistenceFailed: issue = .persistence
        case .unsupportedMedia, .offlineNotSupported: issue = .unsupported
        case let .hlsTransferFailed(value, cause):
            issue = .system
            code = value
            underlying = cause
        case .corruptedAsset(reason: "系统未交付 HLS 离线包"): issue = .noLocation
        case .corruptedAsset(reason: "无效的 HLS 离线包路径"), .corruptedAsset(reason: "系统未交付本地 HLS 路径"):
            issue = .invalidLocation
        case .corruptedAsset(reason: "HLS 离线包不存在或无法读取"): issue = .unreadable
        case .corruptedAsset(reason: "HLS 离线包为空"): issue = .empty
        case .corruptedAsset(reason: "HLS 缓存不可离线播放"): issue = .incomplete
        case .corruptedAsset(reason: "无法读取 HLS 离线媒体或时长"): issue = .invalidMedia
        case .corruptedAsset: issue = .invalidAsset
        default: issue = .other
        }
    }

    var message: String {
        let detail: String = switch issue {
        case .lziDenied: AppError.permissionDenied(sourceID: "lzizy").errorDescription ?? "来源拒绝访问。"
        case .lziMissing: AppError.sourceUnavailable(sourceID: "lzizy", reason: "notFound").errorDescription ?? "地址已失效。"
        case .network: "网络连接中断。"
        case .timeout: "请求超时。"
        case .storage: "可用空间不足。"
        case .persistence: "本地数据读写失败。"
        case .unsupported: "不支持此离线格式。"
        case .system: "系统错误 \(code.map { String($0) } ?? "未知")\(underlying.map { " / \($0)" } ?? "")。"
        case .noLocation: "系统未返回 HLS 离线包的位置。"
        case .invalidLocation: "系统返回的 HLS 离线包路径无效。"
        case .unreadable: "HLS 离线包不存在或无法读取。"
        case .empty: "HLS 离线包为空。"
        case .incomplete: "系统未确认 HLS 缓存可离线播放。"
        case .invalidMedia: "无法加载本地 HLS 媒体或读取时长。"
        case .invalidAsset: "离线文件未通过检查。"
        case .other: "操作未完成。"
        }
        return "\(stage.rawValue)失败：\(detail)"
    }

    /// A diagnostic must never prevent a durable job transition or require a database migration.
    struct Store: Sendable {
        let directory: URL

        private func file(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".json") }

        func save(_ record: DownloadFailureRecord, for id: UUID) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try ResumeDataStore.excludeFromBackup(directory)
            try JSONEncoder().encode(record).write(to: file(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }

        func restore(_ job: DownloadJobSnapshot) -> String? {
            guard job.state == .failed, let data = try? Data(contentsOf: file(job.id)),
                  let record = try? JSONDecoder().decode(DownloadFailureRecord.self, from: data),
                  abs(record.updatedAt.timeIntervalSince(job.updatedAt)) < 0.001 else { return nil }
            return record.message
        }

        func remove(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }
    }
}
