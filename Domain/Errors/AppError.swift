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
    case hlsTransferFailed(code: Int, underlyingCode: Int?)
    case corruptedAsset(reason: String)
    case assetMissing(assetID: UUID)
    case persistenceFailed(reason: String)
    case cancelled

    // Backend details may include cookies, URLs or response bodies. Do not display them verbatim.
    var errorDescription: String? {
        switch self {
        case .networkUnavailable: "网络不可用，请检查连接。"
        case .sourceTimeout(let id): "来源 \(id) 响应超时。"
        case .sourceUnavailable(sourceID: "lzizy", reason: "notFound"):
            "量子资源的地址已失效。请刷新详情或切换来源。"
        case .permissionDenied(sourceID: "lzizy"):
            "量子资源拒绝了当前连接，无需登录。请检查 VPN 分流，尝试国内直连或切换来源。"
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
        case let .hlsTransferFailed(code, underlying):
            "HLS 传输失败（系统错误 \(code)\(underlying.map { " / \($0)" } ?? "")）。"
        case .corruptedAsset(reason: "系统未交付 HLS 离线包"): "系统未返回 HLS 离线包的位置。"
        case .corruptedAsset(reason: "无效的 HLS 离线包路径"), .corruptedAsset(reason: "系统未交付本地 HLS 路径"):
            "系统返回的 HLS 离线包路径无效。"
        case .corruptedAsset(reason: "HLS 离线包不存在或无法读取"): "HLS 离线包不存在或无法读取。"
        case .corruptedAsset(reason: "HLS 离线包为空"): "HLS 离线包为空。"
        case .corruptedAsset(reason: "HLS 缓存不可离线播放"): "分段已接收，但系统未确认 HLS 缓存可离线播放。"
        case .corruptedAsset(reason: "无法读取 HLS 离线媒体或时长"): "无法加载本地 HLS 媒体或读取时长。"
        case .corruptedAsset: "离线文件损坏，请重新下载。"
        case .assetMissing: "找不到离线文件。"
        case .persistenceFailed: "本地数据读写失败。"
        case .cancelled: "操作已取消。"
        }
    }
}
