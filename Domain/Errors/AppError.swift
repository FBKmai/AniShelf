import Foundation

enum AppError: Error, Sendable, Equatable, LocalizedError {
    case networkUnavailable
    case sourceTimeout(sourceID: String)
    case sourceUnavailable(sourceID: String, reason: String)
    case invalidSourceResponse(sourceID: String, detail: String)
    case ruleOutdated(sourceID: String)
    case ruleRejected(reason: String)
    case loginRequired(sourceID: String)
    case sessionExpired(sourceID: String)
    case verificationRequired(sourceID: String, url: URL?)
    case invalidCredentials(sourceID: String)
    case circuitBreakerOpen(sourceID: String, retryAfter: Date)
    case permissionDenied(sourceID: String)
    case mediaURLExpired
    case unsupportedMedia(reason: String)
    case offlineNotSupported(reason: String)
    case insufficientStorage(requiredBytes: Int64?, availableBytes: Int64)
    case downloadFailed(reason: String)
    case corruptedAsset(reason: String)
    case assetMissing(assetID: UUID)
    case persistenceFailed(reason: String)
    case cancelled

    // Backend details may include cookies, URLs or response bodies. Do not display them verbatim.
    var errorDescription: String? {
        switch self {
        case .networkUnavailable: "网络不可用，请检查连接。"
        case .sourceTimeout(let id): "来源 \(id) 响应超时。"
        case .sourceUnavailable(let id, _): "来源 \(id) 暂不可用。"
        case .invalidSourceResponse(let id, _): "无法识别来源 \(id) 的响应。"
        case .ruleOutdated(let id): "请更新来源 \(id) 的规则。"
        case .ruleRejected: "规则未通过安全检查。"
        case .loginRequired(let id): "请先登录 \(id)。"
        case .sessionExpired(let id): "\(id) 登录已过期。"
        case .verificationRequired(let id, _): "请完成 \(id) 的验证。"
        case .invalidCredentials(let id): "\(id) 的账号或密码有误。"
        case .circuitBreakerOpen(let id, let retryAfter): "\(id) 已暂停请求，请在 \(retryAfter.formatted()) 后重试。"
        case .permissionDenied(let id): "没有访问 \(id) 的权限。"
        case .mediaURLExpired: "播放链接已过期，请重新获取。"
        case .unsupportedMedia: "不支持此媒体格式。"
        case .offlineNotSupported: "此媒体不支持离线保存。"
        case .insufficientStorage(_, let available): "空间不足，剩余 \(available) 字节。"
        case .downloadFailed: "下载失败，请重试。"
        case .corruptedAsset: "离线文件损坏，请重新下载。"
        case .assetMissing: "找不到离线文件。"
        case .persistenceFailed: "本地数据读写失败。"
        case .cancelled: "操作已取消。"
        }
    }
}
