import UIKit
import XCTest

final class DuoContinuityUITests: AniShelfUITestBase {
    @MainActor
    func testDownloadsSurvivesRepeatedRotations() {
        checkRotations(on: .downloads)
    }

    @MainActor
    func testSearchPreservesQueryAcrossRotations() {
        checkRotations(on: .search, query: searchTerm)
    }

    @MainActor
    private func checkRotations(on tab: Tab, query: String? = nil) {
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original }

        rotateAndWait(for: .portrait)
        open(tab)
        if let query { enterQuery(query) }

        for _ in 1...3 {
            for target in [UIDeviceOrientation.landscapeLeft, .portrait] {
                rotateAndWait(for: target)
                // Only observe after rotation: tapping again would hide a reset to the library.
                assertShowing(tab)
                if let query { assertQuery(query) }
            }
        }
    }

    @MainActor
    private func rotateAndWait(for target: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = target
        // A Duo window can stay nearly square in either device orientation.
        assertEventually("设备未转到 \(target) 或前台窗口尚未就绪") {
            guard XCUIDevice.shared.orientation == target, self.app.state == .runningForeground else { return false }
            let window = self.app.windows.firstMatch
            return window.exists && !window.frame.isEmpty
        }
    }
}
