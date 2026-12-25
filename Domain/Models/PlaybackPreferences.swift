import Foundation

enum VideoAspectMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case fit
    case fill
    case ratio16x9
    case stretch

    var id: String { rawValue }

    var displayTitle: String {
        switch self {
        case .fit: "适应屏幕"
        case .fill: "铺满屏幕"
        case .ratio16x9: "16:9"
        case .stretch: "拉伸"
        }
    }
}

enum SleepTimerMode: Equatable, Sendable {
    case off
    case endOfEpisode
    case countdown(deadline: Date)

    var isActive: Bool {
        self != .off
    }

    var displayTitle: String {
        displayTitle(relativeTo: Date())
    }

    func displayTitle(relativeTo now: Date) -> String {
        switch self {
        case .off:
            return "关闭"
        case .endOfEpisode:
            return "播完本集"
        case .countdown(let deadline):
            let remaining = max(0, Int(ceil(deadline.timeIntervalSince(now) / 60)))
            return remaining <= 1 ? "约 1 分钟后" : "\(remaining) 分钟后"
        }
    }
}

struct PlaybackPreferences: Codable, Equatable, Sendable {
    static let supportedPlaybackRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
    static let supportedDoubleTapSeekSteps: [Int] = [5, 10, 15, 30]
    static let supportedLongPressBoostRates: [Float] = [2.0, 2.5, 3.0]

    var defaultPlaybackRate: Float = 1.0
    var autoPlayNext: Bool = true
    var doubleTapSeekSeconds: Int = 10
    var longPressBoostRate: Float = 2.0
    var gesturesEnabled: Bool = true
    var aspectMode: VideoAspectMode = .fit
    var autoStartPiP: Bool = false
    var allowBackgroundAudio: Bool = false
    var miniPlayerEnabled: Bool = true
    var showStatsOverlay: Bool = false

    init(
        defaultPlaybackRate: Float = 1.0,
        autoPlayNext: Bool = true,
        doubleTapSeekSeconds: Int = 10,
        longPressBoostRate: Float = 2.0,
        gesturesEnabled: Bool = true,
        aspectMode: VideoAspectMode = .fit,
        autoStartPiP: Bool = false,
        allowBackgroundAudio: Bool = false,
        miniPlayerEnabled: Bool = true,
        showStatsOverlay: Bool = false
    ) {
        self.defaultPlaybackRate = Self.clampPlaybackRate(defaultPlaybackRate)
        self.autoPlayNext = autoPlayNext
        self.doubleTapSeekSeconds = Self.clampSeekSeconds(doubleTapSeekSeconds)
        self.longPressBoostRate = Self.clampBoostRate(longPressBoostRate)
        self.gesturesEnabled = gesturesEnabled
        self.aspectMode = aspectMode
        self.autoStartPiP = autoStartPiP
        self.allowBackgroundAudio = allowBackgroundAudio
        self.miniPlayerEnabled = miniPlayerEnabled
        self.showStatsOverlay = showStatsOverlay
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rate = try container.decodeIfPresent(Float.self, forKey: .defaultPlaybackRate) ?? 1.0
        let autoNext = try container.decodeIfPresent(Bool.self, forKey: .autoPlayNext) ?? true
        let seekStep = try container.decodeIfPresent(Int.self, forKey: .doubleTapSeekSeconds) ?? 10
        let boost = try container.decodeIfPresent(Float.self, forKey: .longPressBoostRate) ?? 2.0
        let gestures = try container.decodeIfPresent(Bool.self, forKey: .gesturesEnabled) ?? true
        let aspect = try container.decodeIfPresent(VideoAspectMode.self, forKey: .aspectMode) ?? .fit
        let pip = try container.decodeIfPresent(Bool.self, forKey: .autoStartPiP) ?? false
        let bgAudio = try container.decodeIfPresent(Bool.self, forKey: .allowBackgroundAudio) ?? false
        let miniPlayer = try container.decodeIfPresent(Bool.self, forKey: .miniPlayerEnabled) ?? true
        let stats = try container.decodeIfPresent(Bool.self, forKey: .showStatsOverlay) ?? false
        self.init(
            defaultPlaybackRate: rate,
            autoPlayNext: autoNext,
            doubleTapSeekSeconds: seekStep,
            longPressBoostRate: boost,
            gesturesEnabled: gestures,
            aspectMode: aspect,
            autoStartPiP: pip,
            allowBackgroundAudio: bgAudio,
            miniPlayerEnabled: miniPlayer,
            showStatsOverlay: stats
        )
    }

    func sanitized() -> PlaybackPreferences {
        PlaybackPreferences(
            defaultPlaybackRate: defaultPlaybackRate,
            autoPlayNext: autoPlayNext,
            doubleTapSeekSeconds: doubleTapSeekSeconds,
            longPressBoostRate: longPressBoostRate,
            gesturesEnabled: gesturesEnabled,
            aspectMode: aspectMode,
            autoStartPiP: autoStartPiP,
            allowBackgroundAudio: allowBackgroundAudio,
            miniPlayerEnabled: miniPlayerEnabled,
            showStatsOverlay: showStatsOverlay
        )
    }

    static func clampPlaybackRate(_ rate: Float) -> Float {
        guard rate.isFinite else { return 1.0 }
        return min(3.0, max(0.5, rate))
    }

    static func clampSeekSeconds(_ seconds: Int) -> Int {
        if supportedDoubleTapSeekSteps.contains(seconds) { return seconds }
        return min(30, max(5, seconds))
    }

    static func clampBoostRate(_ rate: Float) -> Float {
        guard rate.isFinite else { return 2.0 }
        return min(3.0, max(2.0, rate))
    }
}
