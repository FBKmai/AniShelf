import UIKit
import XCTest

class AniShelfUITestBase: XCTestCase {
    @MainActor private(set) lazy var app = XCUIApplication()

    // Keep typeText independent of the simulator's installed input methods.
    let searchTerm = "Seitokai"

    @MainActor
    override func setUp() async throws {
        continueAfterFailure = false
        app.launchArguments.append("-uitesting")
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
    }

    enum Tab: CaseIterable {
        case library, search, downloads, settings

        var labels: [String] {
            switch self {
            case .library: ["番库", "动漫库"]
            case .search: ["搜索"]
            case .downloads: ["下载", "下载中心"]
            case .settings: ["设置"]
            }
        }
    }
}

@MainActor
extension AniShelfUITestBase {
    // NavigationLink can surface as a button, a link, or a label inside a list cell.
    func entry(named labels: [String]) -> XCUIElement? {
        let names = NSPredicate(format: "label IN %@", labels)
        for query in [app.tabBars.buttons, app.buttons, app.links, app.cells, app.cells.staticTexts] {
            if let item = query.matching(names).allElementsBoundByIndex.first(where: { $0.isHittable }) {
                return item
            }
        }
        return nil
    }

    func tapEntry(named labels: [String], file: StaticString = #filePath, line: UInt = #line) {
        assertEventually("未找到入口：\(labels)", file: file, line: line) {
            self.entry(named: labels) != nil
        }
        guard let item = entry(named: labels) else {
            return XCTFail("入口已消失：\(labels)", file: file, line: line)
        }
        item.tap()
    }

    func open(_ tab: Tab) {
        // A collapsed NavigationSplitView can start on the detail with the list offscreen.
        if entry(named: tab.labels) == nil {
            let reveal = app.navigationBars.buttons.matching(NSPredicate(
                format: "label IN %@", ["番匣", "返回", "Back", "显示边栏", "显示侧边栏", "Show Sidebar"]
            )).firstMatch
            if reveal.waitForExistence(timeout: 2), reveal.isHittable { reveal.tap() }
        }
        tapEntry(named: tab.labels)
        assertShowing(tab)
    }

    func assertShowing(_ tab: Tab, file: StaticString = #filePath, line: UInt = #line) {
        assertEventually("当前页面不是 \(tab.labels)", file: file, line: line) {
            let titles = NSPredicate(format: "identifier IN %@ OR label IN %@", tab.labels, tab.labels)
            if self.app.navigationBars.matching(titles).firstMatch.exists { return true }
            let item = self.entry(named: tab.labels)
            if item?.isSelected == true { return true }

            // ShelfWindow's placeholder can expose its title and source count together or separately.
            // A sidebar row with the same name is not evidence of the current selection.
            let combined = NSCompoundPredicate(orPredicateWithSubpredicates: tab.labels.map {
                NSPredicate(format: "label BEGINSWITH %@ AND label CONTAINS '已启用'", $0)
            })
            if self.app.descendants(matching: .any).matching(combined).firstMatch.exists { return true }
            let count = self.app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '已启用'")).firstMatch
            guard count.exists else { return false }
            return self.app.staticTexts.matching(titles).allElementsBoundByIndex.contains { text in
                text.isHittable && !(item?.frame.intersects(text.frame) ?? false)
            }
        }
        XCTAssertEqual(app.state, .runningForeground, file: file, line: line)
    }

    var queryField: XCUIElement {
        app.textFields["search.query"]
    }

    func enterQuery(_ query: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = queryField
        assertEventually("搜索框未就绪", file: file, line: line) {
            field.exists && field.isHittable
        }
        field.tap()

        // A fresh simulator may host keyboard onboarding in the app or SpringBoard.
        let labels = NSPredicate(format: "label IN %@", ["Continue", "继续", "繼續"])
        for host in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = host.buttons.matching(labels).firstMatch
            if button.waitForExistence(timeout: 1), button.isHittable {
                button.tap()
                assertEventually("键盘引导未关闭", file: file, line: line) {
                    !button.exists && field.exists && field.isHittable
                }
                field.tap()
                break
            }
        }

        // The empty field mounts this action only while focused, including with a
        // hardware keyboard. Its localized label and hit target don't determine focus.
        let dismiss = app.buttons["search.editAction"]
        let keyboard = app.keyboards.firstMatch
        assertEventually(
            "搜索框未获得焦点：\(queryState(field)), keyboard=\(keyboard.exists), editAction=\(dismiss.exists)",
            file: file, line: line
        ) {
            field.exists && field.isHittable && (dismiss.exists || keyboard.exists)
        }
        field.typeText(query)
        assertQuery(query, file: file, line: line)
    }

    private func queryState(_ field: XCUIElement) -> String {
        guard field.exists else { return "搜索框不存在" }
        let keyboard = app.keyboards.firstMatch
        let keyboardFrame = keyboard.exists ? keyboard.frame : .zero
        return "value=\(String(describing: field.value)), isHittable=\(field.isHittable), "
            + "field=\(field.frame), keyboard=\(keyboardFrame), window=\(app.frame)"
    }

    func assertQuery(_ query: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = queryField
        assertEventually("搜索词未保留：期望 \(query)，实际 \(queryState(field))", file: file, line: line) {
            field.exists && field.isHittable && field.value as? String == query
        }
    }

    // Poll compound UI conditions synchronously on XCTest's main run loop.
    func assertEventually(
        _ message: @autoclosure () -> String, file: StaticString = #filePath, line: UInt = #line,
        _ condition: @escaping @MainActor @Sendable () -> Bool
    ) {
        let predicate = NSPredicate { _, _ in MainActor.assumeIsolated { condition() } }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 15), .completed, message(), file: file, line: line)
    }
}
