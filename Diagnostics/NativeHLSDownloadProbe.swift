#if DEBUG
import AVFoundation
import Foundation

struct ProbeReport: Sendable, Codable, Equatable {
    let probeName: String
    let passed: Bool
    let detail: String
    let measuredDurationMs: Double
    let timestamp: Date
}

extension ProbeReport {
    init(probeName: String, passed: Bool, detail: String, since start: ContinuousClock.Instant) {
        self.init(
            probeName: probeName,
            passed: passed,
            detail: detail,
            measuredDurationMs: start.duration(to: .now) / .milliseconds(1),
            timestamp: Date()
        )
    }
}

actor NativeHLSDownloadProbe {
    struct ManifestMetadata: Sendable {
        let isReachable: Bool
        let hasAssetCache: Bool
        let isPlayableOffline: Bool
    }

    enum Source: Sendable {
        case manifest(URL, downloadedAssetURL: URL? = nil)
        case simulated(ManifestMetadata, requiresCache: Bool = false)
    }

    private final class DownloadDelegate: NSObject, AVAssetDownloadDelegate {}

    func run(source: Source) async -> ProbeReport {
        let start = ContinuousClock.now
        func report(_ passed: Bool, _ detail: String) -> ProbeReport {
            ProbeReport(probeName: "NativeHLSDownloadProbe", passed: passed, detail: detail, since: start)
        }

        let metadata: ManifestMetadata
        let requiresCache: Bool
        let mode: String
        switch source {
        case .simulated(let fixture, let expectsDownload):
            metadata = fixture
            requiresCache = expectsDownload
            mode = "simulated"
        case .manifest(let url, let downloadedAssetURL):
            guard url.scheme?.lowercased() == "https", url.host != nil,
                  downloadedAssetURL?.isFileURL != false else {
                return report(false, "Expected an HTTPS manifest and an optional local asset.")
            }
            guard Self.validateSession() else {
                return report(false, "Invalid AVAssetDownloadURLSession configuration.")
            }
            do {
                metadata = try await Self.inspect(url, downloadedAssetURL: downloadedAssetURL)
            } catch {
                // Network errors can contain signed playlist URLs.
                return report(false, Task.isCancelled ? "Cancelled." : "HLS manifest inspection failed.")
            }
            requiresCache = downloadedAssetURL != nil
            mode = "AVAssetDownloadURLSession"
        }

        // An uncached remote playlist is normal. A supplied download must be playable offline.
        let offlineReady = metadata.hasAssetCache && metadata.isPlayableOffline
        let uncachedRemote = !requiresCache && !metadata.hasAssetCache && !metadata.isPlayableOffline
        let detail = "\(mode): reachable=\(metadata.isReachable), AVAssetCache=\(metadata.hasAssetCache), "
            + "isPlayableOffline=\(metadata.isPlayableOffline)"
        return report(metadata.isReachable && (offlineReady || uncachedRemote), detail)
    }

    private static func validateSession() -> Bool {
        let identifier = "diagnostics.hls.\(UUID().uuidString)"
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = false
        let session = AVAssetDownloadURLSession(
            configuration: configuration, assetDownloadDelegate: DownloadDelegate(), delegateQueue: .main
        )
        defer { session.invalidateAndCancel() }
        return session.configuration.identifier == identifier && !session.configuration.sessionSendsLaunchEvents
    }

    private static func inspect(_ url: URL, downloadedAssetURL: URL?) async throws -> ManifestMetadata {
        let asset = AVURLAsset(url: url)
        let reachable: Bool
        if try await hasPlaylistHeader(url) {
            reachable = try await asset.load(.isPlayable)
        } else {
            reachable = false
        }
        let cacheAsset = downloadedAssetURL.map { AVURLAsset(url: $0) } ?? asset
        let cache: AVAssetCache? = cacheAsset.assetCache
        return ManifestMetadata(
            isReachable: reachable, hasAssetCache: cache != nil, isPlayableOffline: cache?.isPlayableOffline ?? false
        )
    }

    private static func hasPlaylistHeader(_ url: URL) async throws -> Bool {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: URLRequest(url: url, timeoutInterval: 10))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return false }

        // Read only the signature, even if the server returns a large media file instead.
        var header: [UInt8] = []
        for try await byte in bytes.prefix(8) { header.append(byte) }
        return header == Array("#EXTM3U\n".utf8) || header == Array("#EXTM3U\r".utf8)
    }
}
#endif
