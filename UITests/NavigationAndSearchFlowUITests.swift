import XCTest

final class NavigationAndSearchFlowUITests: AniShelfUITestBase {
    @MainActor
    func testColdLaunchShowsMainWindow() {
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testPrimaryNavigation() {
        for tab in Tab.allCases { open(tab) }
        open(.library)
    }

    @MainActor
    func testSearchInputAndStatus() {
        open(.search)
        enterQuery(searchTerm)

        // A fast/offline source can finish before the progress indicator is sampled.
        let status = app.buttons.matching(NSPredicate(format: "label IN %@", ["停止", "重新搜索"])).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 5), "未显示搜索中或可重试状态")
        tapEntry(named: ["清空搜索"])
        let idle = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '跨站搜索'")).firstMatch
        XCTAssertTrue(idle.waitForExistence(timeout: 5), "清空后未恢复初始搜索状态")
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testSettingsOpensAccount() {
        open(.settings)
        let labels = ["账号", "账户", "账号管理", "账户管理", "账号与安全"]
        tapEntry(named: labels)
        let account = app.navigationBars.matching(NSPredicate(format: "identifier IN %@ OR label IN %@", labels, labels)).firstMatch
        XCTAssertTrue(account.waitForExistence(timeout: 5), "未进入账号页")
        XCTAssertEqual(app.state, .runningForeground)
    }
}
