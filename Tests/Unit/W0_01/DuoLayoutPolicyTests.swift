import SwiftUI
import XCTest
@testable import AniShelf

final class DuoLayoutPolicyTests: XCTestCase {
    func testNarrowWindowUsesOnePaneEvenWithRegularSizeClass() {
        for regular in [false, true] {
            let metrics = DuoLayoutPolicy.resolve(
                size: CGSize(width: 360, height: 740), isRegularWidth: regular, division: .inactive
            )
            XCTAssertEqual(metrics.mode, .compactSingleColumn)
            XCTAssertNil(metrics.secondaryFrame)
            XCTAssertFalse(metrics.prefersInspector)
            XCTAssertEqual(metrics.preferredGridColumns, 2)
            XCTAssertEqual(metrics.preferredGridColumnWidth, 174)
        }
    }

    func testUnfoldedNearSquareWindowHasTwoPanesWithoutInspector() throws {
        let metrics = DuoLayoutPolicy.resolve(
            size: CGSize(width: 760, height: 800), isRegularWidth: true, division: .inactive
        )
        XCTAssertEqual(metrics.mode, .regularSplit)
        let secondary = try XCTUnwrap(metrics.secondaryFrame)
        XCTAssertLessThan(metrics.primaryFrame.maxX, secondary.minX)
        XCTAssertEqual(metrics.primaryFrame.width, secondary.width)
        XCTAssertEqual(metrics.preferredGridColumns, 2)
        XCTAssertFalse(metrics.prefersInspector)
    }

    func testInspectorNeedsBothWidthAndLandscapeSpace() {
        let square = DuoLayoutPolicy.resolve(
            size: CGSize(width: 960, height: 950), isRegularWidth: true, division: .inactive
        )
        let wide = DuoLayoutPolicy.resolve(
            size: CGSize(width: 960, height: 640), isRegularWidth: true, division: .inactive
        )
        XCTAssertFalse(square.prefersInspector)
        XCTAssertTrue(wide.prefersInspector)
    }

    func testNoActiveDivisionDoesNotImplyFoldedWindow() {
        let stale = ActiveDivisionRegion(isActive: false, axis: .vertical,
                                         rect: CGRect(x: 400, y: 0, width: 18, height: 700))
        let metrics = DuoLayoutPolicy.resolve(
            size: CGSize(width: 820, height: 700), isRegularWidth: false, division: stale
        )
        XCTAssertEqual(metrics.division, .inactive)
        XCTAssertEqual(metrics.mode, .regularSplit)
    }

    func testHorizontalCreaseUsesBothEdgesInsteadOfMidpoint() throws {
        let size = CGSize(width: 520, height: 760)
        let crease = CGRect(x: 0, y: 290, width: 520, height: 24)
        let metrics = DuoLayoutPolicy.resolve(
            size: size, isRegularWidth: false, division: DuoDivisionReader.region(for: crease, in: size),
            safeAreaInsets: EdgeInsets(top: 35, leading: 8, bottom: 15, trailing: 22)
        )
        XCTAssertEqual(metrics.mode, .halfFoldedHorizontalSplit)
        XCTAssertEqual(metrics.primaryFrame, CGRect(x: 8, y: 35, width: 490, height: 255))
        let lower = try XCTUnwrap(metrics.secondaryFrame)
        XCTAssertEqual(lower, CGRect(x: 8, y: 314, width: 490, height: 431))
        XCTAssertEqual(metrics.primaryFrame.maxY, crease.minY)
        XCTAssertEqual(lower.minY, crease.maxY)
    }

    func testVerticalCreaseUsesLocalCoordinatesAndAsymmetricInsets() throws {
        let size = CGSize(width: 800, height: 720)
        let crease = CGRect(x: 315, y: -20, width: 18, height: 800)
        let insets = EdgeInsets(top: 20, leading: 15, bottom: 5, trailing: 32)
        let metrics = DuoLayoutPolicy.resolve(
            size: size, isRegularWidth: true, division: DuoDivisionReader.region(for: crease, in: size),
            safeAreaInsets: insets
        )
        XCTAssertEqual(metrics.mode, .halfFoldedVerticalSplit)
        XCTAssertEqual(metrics.safeAreaInsets, insets)
        XCTAssertEqual(metrics.primaryFrame, CGRect(x: 15, y: 20, width: 300, height: 695))
        let right = try XCTUnwrap(metrics.secondaryFrame)
        XCTAssertEqual(right, CGRect(x: 333, y: 20, width: 435, height: 695))
        XCTAssertEqual(metrics.primaryFrame.maxX, crease.minX)
        XCTAssertEqual(right.minX, crease.maxX)
        XCTAssertEqual(metrics.preferredGridColumns, 2)
    }

    func testRightToLeftKeepsCreaseInPhysicalPosition() throws {
        let size = CGSize(width: 800, height: 720)
        let crease = CGRect(x: 300, y: 0, width: 20, height: 720)
        let metrics = DuoLayoutPolicy.resolve(
            size: size, isRegularWidth: true, division: DuoDivisionReader.region(for: crease, in: size),
            safeAreaInsets: EdgeInsets(top: 0, leading: 30, bottom: 0, trailing: 10),
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(metrics.primaryFrame, CGRect(x: 320, y: 0, width: 450, height: 720))
        let left = try XCTUnwrap(metrics.secondaryFrame)
        XCTAssertEqual(left, CGRect(x: 10, y: 0, width: 290, height: 720))
    }

    func testInsetsCanReduceEffectiveWidthBelowSplitThreshold() {
        let metrics = DuoLayoutPolicy.resolve(
            size: CGSize(width: 620, height: 720), isRegularWidth: true, division: .inactive,
            safeAreaInsets: EdgeInsets(top: 0, leading: 45, bottom: 0, trailing: 15)
        )
        XCTAssertEqual(metrics.mode, .compactSingleColumn)
        XCTAssertEqual(metrics.primaryFrame.width, 560)
    }

    func testGridRespectsPosterLimitsAndSpacingAtColumnBoundary() {
        for (width, columns, posterWidth) in [(281, 1, 200), (282, 2, 135), (429, 3, 135)] {
            let metrics = DuoLayoutPolicy.resolve(
                size: CGSize(width: width, height: 700), isRegularWidth: false, division: .inactive
            )
            XCTAssertEqual(metrics.preferredGridColumns, columns)
            XCTAssertEqual(metrics.preferredGridColumnWidth, CGFloat(posterWidth))
        }
    }

    func testDegenerateSizesAndInvalidCreasesAreSafe() {
        for size in [CGSize.zero, CGSize(width: -1, height: 1),
                     CGSize(width: CGFloat.infinity, height: CGFloat.nan), CGSize(width: 1, height: 1)] {
            let metrics = DuoLayoutPolicy.resolve(
                size: size, isRegularWidth: true,
                division: ActiveDivisionRegion(isActive: true, axis: .vertical, rect: .null)
            )
            XCTAssertEqual(metrics.mode, .compactSingleColumn)
            XCTAssertEqual(metrics.division, .inactive)
            XCTAssertEqual(metrics.preferredGridColumns, 1)
            XCTAssertTrue(metrics.primaryFrame.width.isFinite)
            XCTAssertGreaterThanOrEqual(metrics.primaryFrame.width, 0)
        }
        let outside = CGRect(x: 900, y: 0, width: 10, height: 700)
        XCTAssertEqual(DuoDivisionReader.region(for: outside, in: CGSize(width: 700, height: 700)), .inactive)
    }
}
