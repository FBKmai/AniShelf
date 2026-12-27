import UIKit

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    // A failed store must never be deleted or silently replaced with an empty one.
    private(set) var root = try? CompositionRoot()

    func retryStartup() -> CompositionRoot? {
        if root == nil { root = try? CompositionRoot() }
        return root
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard let root, !root.testing else { completionHandler(); return }
        let engine: any BackgroundTransferEngine
        switch identifier {
        case NativeHLSDownloadEngine.backgroundIdentifier, RoutedHLSDownloads.directIdentifier: engine = root.hls
        case DirectFileDownloadEngine.backgroundIdentifier: engine = root.files
        default: completionHandler(); return
        }
        Task { @MainActor in
            // Install the queue's event consumers before reconnecting the session.
            // Do not acknowledge the wake merely because the handler was registered.
            _ = try? await root.downloads.restore()
            await withCheckedContinuation { (drain: CheckedContinuation<Void, Never>) in
                Task {
                    await engine.handleBackgroundSessionEvents(identifier: identifier) { drain.resume() }
                }
            }
            // restore() also waits for the coordinator's ongoing durable mutation.
            _ = try? await root.downloads.restore()
            completionHandler()
        }
    }
}
