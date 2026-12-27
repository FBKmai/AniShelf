import SwiftUI
import XCTest
@testable import AniShelf

final class FlowLayoutTests: XCTestCase {
    func testExactFitDoesNotWrapAndTallestItemSetsRowHeight() {
        let layout = FlowLayout(horizontalSpacing: 6, verticalSpacing: 8)
        let sizes = [CGSize(width: 54, height: 18), CGSize(width: 40, height: 28), CGSize(width: 30, height: 15)]
        let plan = layout.plan(width: 100, count: sizes.count) { index, _ in sizes[index] }
        XCTAssertEqual(plan.frames, [
            CGRect(x: 0, y: 0, width: 54, height: 18),
            CGRect(x: 60, y: 0, width: 40, height: 28),
            CGRect(x: 0, y: 36, width: 30, height: 15)
        ])
        XCTAssertEqual(plan.size, CGSize(width: 100, height: 51))
    }

    func testNarrowChipIsRemeasuredAtPlacementWidthWithUnboundedHeight() {
        let plan = FlowLayout(spacing: 5).plan(width: 90, count: 2) { index, proposal in
            XCTAssertNil(proposal.height)
            let ideal: CGFloat = index == 0 ? 180 : 52
            guard let width = proposal.width else { return CGSize(width: ideal, height: 18) }
            XCTAssertEqual(width, min(ideal, 90))
            return CGSize(width: width, height: width < ideal ? 36 : 18)
        }
        XCTAssertEqual(plan.frames.first, CGRect(x: 0, y: 0, width: 90, height: 36))
        XCTAssertEqual(plan.frames.last, CGRect(x: 0, y: 41, width: 52, height: 18))
        XCTAssertEqual(plan.size, CGSize(width: 90, height: 59))
    }

    func testUnspecifiedAndDegenerateProposalsAreFinite() {
        let layout = FlowLayout(spacing: 6)
        let widths: [CGFloat?] = [nil, .infinity, .nan]
        for width in widths {
            let plan = layout.plan(width: width, count: 2) { _, _ in CGSize(width: 50, height: 24) }
            XCTAssertEqual(plan.size, CGSize(width: 106, height: 24))
        }
        let empty = layout.plan(width: nil, count: 0) { _, _ in XCTFail("Unexpected measurement"); return .zero }
        XCTAssertEqual(empty.size, .zero)
        let zero = layout.plan(width: -10, count: 1) { _, _ in CGSize(width: CGFloat.infinity, height: CGFloat.nan) }
        XCTAssertEqual(zero.frames, [.zero])
        XCTAssertEqual(zero.size, .zero)
    }
}
