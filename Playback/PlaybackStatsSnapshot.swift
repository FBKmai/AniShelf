import AVFoundation
import CoreMedia
import Foundation

/// Safe, non-PII diagnostic snapshot for the Stats for Nerds player overlay.
/// Never contains raw stream URLs, query parameters, cookies, or credentials.
struct PlaybackStatsSnapshot: Equatable, Sendable {
    enum Mode: String, Equatable, Sendable {
        case offline = "离线播放"
        case online = "在线流"
    }

    let mode: Mode
    let mediaFormat: String
    let routeName: String
    let resolutionText: String
    let codecText: String
    let fps: Double
    let indicatedBitrateKbps: Int?
    let observedBitrateKbps: Int?
    let droppedFrames: Int
    let stallCount: Int
    let bufferAheadSeconds: Double
    let playbackRate: Float

    @MainActor
    static func capture(
        from player: AVPlayer,
        isOffline: Bool,
        routeName: String,
        playbackRate: Float,
        codecOverride: String? = nil
    ) -> PlaybackStatsSnapshot {
        let item = player.currentItem
        let accessEvent = item?.accessLog()?.events.last

        let size = item?.presentationSize ?? .zero
        let resolutionText: String
        if size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 {
            resolutionText = "\(Int(size.width.rounded())) × \(Int(size.height.rounded()))"
        } else {
            resolutionText = "—"
        }

        let liveFPS = item?.tracks
            .map { Double($0.currentVideoFrameRate) }
            .first { $0.isFinite && $0 > 0 } ?? 0

        let mediaFormat = detectMediaFormat(item: item, accessEvent: accessEvent)
        let bufferAhead = computeBufferAhead(player: player, item: item)

        let indicatedKbps: Int?
        if let bps = accessEvent?.indicatedBitrate, bps.isFinite, bps > 0 {
            indicatedKbps = Int((bps / 1000).rounded())
        } else {
            indicatedKbps = nil
        }

        let observedKbps: Int?
        if let bps = accessEvent?.observedBitrate, bps.isFinite, bps > 0 {
            observedKbps = Int((bps / 1000).rounded())
        } else {
            observedKbps = nil
        }

        let dropped = max(0, accessEvent?.numberOfDroppedVideoFrames ?? 0)
        let stalls = max(0, accessEvent?.numberOfStalls ?? 0)

        return PlaybackStatsSnapshot(
            mode: isOffline ? .offline : .online,
            mediaFormat: mediaFormat,
            routeName: routeName.isEmpty ? "默认线路" : routeName,
            resolutionText: resolutionText,
            codecText: codecOverride ?? "—",
            fps: liveFPS,
            indicatedBitrateKbps: indicatedKbps,
            observedBitrateKbps: observedKbps,
            droppedFrames: dropped,
            stallCount: stalls,
            bufferAheadSeconds: bufferAhead,
            playbackRate: playbackRate
        )
    }

    /// Asynchronously loads the primary video track codec name using modern iOS 16+ AVAsset APIs.
    @MainActor
    static func loadCodec(from asset: AVAsset?) async -> String? {
        guard let asset else { return nil }
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let videoTrack = tracks.first,
              let descriptions = try? await videoTrack.load(.formatDescriptions),
              let first = descriptions.first else {
            return nil
        }
        let subType = CMFormatDescriptionGetMediaSubType(first)
        return codecName(for: subType)
    }

    private static func codecName(for subType: FourCharCode) -> String {
        switch subType {
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha: return "HEVC"
        case kCMVideoCodecType_MPEG4Video: return "MPEG-4"
        case 0x61763031: return "AV1" // 'av01'
        case 0x76703039: return "VP9" // 'vp09'
        default:
            let bytes: [UInt8] = [
                UInt8((subType >> 24) & 0xFF),
                UInt8((subType >> 16) & 0xFF),
                UInt8((subType >> 8) & 0xFF),
                UInt8(subType & 0xFF)
            ]
            if bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }),
               let text = String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces),
               !text.isEmpty {
                return text
            }
            return "未知"
        }
    }

    @MainActor
    private static func detectMediaFormat(item: AVPlayerItem?, accessEvent: AVPlayerItemAccessLogEvent?) -> String {
        if let urlAsset = item?.asset as? AVURLAsset {
            switch urlAsset.url.pathExtension.lowercased() {
            case "m3u8", "movpkg": return "HLS"
            case "mp4", "m4v", "mov": return "MP4"
            default: break
            }
        }
        if let segments = accessEvent?.segmentsDownloadedDuration, segments.isFinite, segments > 0 {
            return "HLS"
        }
        return "未知"
    }

    @MainActor
    private static func computeBufferAhead(player: AVPlayer, item: AVPlayerItem?) -> Double {
        guard let item else { return 0 }
        let current = player.currentTime().seconds
        guard current.isFinite else { return 0 }
        var bestEnd = current
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds
            let duration = range.duration.seconds
            guard start.isFinite, duration.isFinite, duration > 0 else { continue }
            let end = start + duration
            if start <= current + 0.5 && end > bestEnd {
                bestEnd = end
            }
        }
        return max(0, bestEnd - current)
    }
}
