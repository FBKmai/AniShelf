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

        device.orientation = .portrait
        waitForWindow(landscape: false)
        open(tab)
        if let query { enterQuery(query) }

        for _ in 1...3 {
            for landscape in [true, false] {
                device.orientation = landscape ? .landscapeLeft : .portrait
                waitForWindow(landscape: landscape)
                // Only observe after rotation: tapping again would hide a reset to the library.
                assertShowing(tab)
                if let query { assertQuery(query) }
            }
        }
    }

    @MainActor
    private func waitForWindow(landscape: Bool) {
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        assertEventually(landscape ? "窗口未切换到横屏" : "窗口未切换到竖屏") {
            let window = self.app.windows.firstMatch
            guard window.exists else { return false }
            let frame = window.frame
            return !frame.isEmpty && (landscape ? frame.width > frame.height : frame.height > frame.width)
        }
    }
}
