import Foundation
import Synchronization

/// Release diagnostics accept only predefined events and numeric measurements.
/// No query, title, account, URL, raw NSError description or request body is recorded.
final class DeviceLog: Sendable {
    static let shared = DeviceLog()
    enum Event: String, Sendable {
        case launch, streamOpened, localOpened, playbackFailed, background, foreground, displayRebound, videoReady, videoNotReady
        case pipStarted, pipStopped, routeSwitched, audioInterrupted
        case downloadStarted, downloadVerifying, downloadSaved, downloadFailed, downloadRetry
        case hlsLocation, hlsFinished, hlsTransferError, hlsPackageBytes, hlsMediaLoad, hlsOfflineReady
        case imageHTTP, imageDecodeFailed, imageNetworkFailed
    }

    private let lock = Mutex<Void>(())
    private let file: URL
    private let limit = 128 * 1024

    init(directory: URL = .applicationSupportDirectory) {
        file = directory.appending(path: "DeviceDiagnostics.log")
    }

    func record(_ event: Event, job: UUID? = nil, value: Int64? = nil, code: Int? = nil,
                cause: Int? = nil, failure: DownloadFailureRecord? = nil) {
        var line = "\(Date().ISO8601Format()) \(event.rawValue)"
        if let job { line += " job=\(job.uuidString.prefix(8))" }
        if let value { line += " value=\(value)" }
        if let code { line += " code=\(code)" }
        if let cause { line += " cause=\(cause)" }
        if let failure { line += " \(failure.message)" }
        let bytes = Data((line + "\n").utf8)
        lock.withLock { _ in
            do {
                let manager = FileManager.default
                try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !manager.fileExists(atPath: file.path) {
                    try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    try ResumeDataStore.excludeFromBackup(file)
                    return
                }
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                if try handle.seekToEnd() + UInt64(bytes.count) > UInt64(limit) {
                    let tail = try Data(contentsOf: file).suffix(limit / 2)
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    try handle.write(contentsOf: tail.drop { $0 != 10 }.dropFirst())
                }
                try handle.write(contentsOf: bytes)
            } catch { /* Diagnostics must not interrupt playback or a background transfer. */ }
        }
    }

    func report() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "-"
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        let header = "AniShelf \(version) · device-log-v1 · \(system)\nUTC · playback=seconds, download=bytes, HTTP=status\n"
        let data = lock.withLock { _ in try? Data(contentsOf: file) }
        return header + String(decoding: data ?? Data(), as: UTF8.self)
    }

    func clear() throws {
        try lock.withLock { _ in
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }
}
