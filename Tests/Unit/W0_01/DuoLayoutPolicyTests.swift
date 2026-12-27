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

    func testFlatSplitRequiresBothColumnBudgetsAndEnoughLocalHeight() throws {
        for regular in [true, false] {
            for (width, height) in [(687, 800), (820, 359), (760, 0)] {
                let metrics = DuoLayoutPolicy.resolve(
                    size: CGSize(width: width, height: height), isRegularWidth: regular, division: .inactive
                )
                XCTAssertEqual(metrics.mode, .compactSingleColumn)
                XCTAssertNil(metrics.secondaryFrame)
                XCTAssertEqual(metrics.primaryFrame.size, metrics.containerSize)
            }
            let split = DuoLayoutPolicy.resolve(
                size: CGSize(width: 688, height: 360), isRegularWidth: regular, division: .inactive
            )
            XCTAssertEqual(split.mode, .regularSplit)
            XCTAssertEqual(split.primaryFrame, CGRect(x: 0, y: 0, width: 336, height: 360))
            XCTAssertEqual(try XCTUnwrap(split.secondaryFrame), CGRect(x: 352, y: 0, width: 336, height: 360))
        }
    }

    func testWideSidebarStopsGrowingAndDetailGetsTheRemainderInRTL() throws {
        let metrics = DuoLayoutPolicy.resolve(
            size: CGSize(width: 1080, height: 680), isRegularWidth: true, division: .inactive,
            safeAreaInsets: EdgeInsets(top: 20, leading: 24, bottom: 10, trailing: 16),
            layoutDirection: .rightToLeft
        )
        XCTAssertEqual(metrics.primaryFrame, CGRect(x: 636, y: 20, width: 420, height: 650))
        XCTAssertEqual(try XCTUnwrap(metrics.secondaryFrame), CGRect(x: 16, y: 20, width: 604, height: 650))
        XCTAssertEqual(ShellPanes(metrics).sheet, CGRect(x: 16, y: 20, width: 1040, height: 650))
        XCTAssertEqual(metrics.insets(for: metrics.primaryFrame, layoutDirection: .rightToLeft),
                       EdgeInsets(top: 20, leading: 24, bottom: 10, trailing: 636))
    }

    func testOverlappingSafeAreaAndHardwareAreCountedOnceBeforeChoosingColumns() {
        let size = CGSize(width: 740, height: 680)
        let occlusions = [CGRect(x: 0, y: 0, width: 40, height: 140),
                          CGRect(x: 260, y: 0, width: 120, height: 32)]
        let cutout = DuoDivisionReader.occlusionInsets(for: occlusions, in: size, layoutDirection: .rightToLeft)
        XCTAssertEqual(cutout, EdgeInsets(top: 32, leading: 0, bottom: 0, trailing: 40))
        let metrics = DuoLayoutPolicy.resolve(
            size: size, isRegularWidth: true, division: .inactive,
            safeAreaInsets: EdgeInsets(top: 42, leading: 20, bottom: 12, trailing: 24),
            layoutDirection: .rightToLeft, occlusionInsets: cutout
        )
        XCTAssertEqual(metrics.mode, .compactSingleColumn)
        XCTAssertEqual(metrics.primaryFrame, CGRect(x: 40, y: 42, width: 680, height: 626))
        XCTAssertEqual(metrics.insets(for: metrics.primaryFrame, layoutDirection: .rightToLeft), metrics.safeAreaInsets)
    }

    func testUnusableFoldSideKeepsStackAndSheetOnLargerPhysicalSide() {
        let size = CGSize(width: 760, height: 800)
        let cases = [
            (CGRect(x: 0, y: 0, width: 18, height: 800), CGRect(x: 18, y: 0, width: 742, height: 800)),
            (CGRect(x: 270, y: 0, width: 20, height: 800), CGRect(x: 290, y: 0, width: 470, height: 800)),
            (CGRect(x: 500, y: 0, width: 16, height: 800), CGRect(x: 0, y: 0, width: 500, height: 800)),
            (CGRect(x: 0, y: 192, width: 760, height: 18), CGRect(x: 0, y: 210, width: 760, height: 590)),
            (CGRect(x: 0, y: 610, width: 760, height: 16), CGRect(x: 0, y: 0, width: 760, height: 610))
        ]
        for (crease, expected) in cases {
            for direction in [LayoutDirection.leftToRight, .rightToLeft] {
                let metrics = DuoLayoutPolicy.resolve(
                    size: size, isRegularWidth: true, division: DuoDivisionReader.region(for: crease, in: size),
                    layoutDirection: direction
                )
                XCTAssertTrue(metrics.division.isActive)
                XCTAssertEqual(metrics.mode, .compactSingleColumn)
                XCTAssertNil(metrics.secondaryFrame)
                XCTAssertEqual(metrics.primaryFrame, expected)
                XCTAssertEqual(ShellPanes(metrics).sheet, expected)
                XCTAssertTrue(metrics.primaryFrame.intersection(crease).isEmpty)
                XCTAssertEqual(metrics.preferredGridColumns, DuoLayoutPolicy.grid(for: expected.width).columns)
            }
        }
    }

    func testCreaseOutsideSafeContentCannotOverrideFlatNavigation() {
        let size = CGSize(width: 760, height: 800)
        let crease = CGRect(x: 0, y: 0, width: 760, height: 22)
        let metrics = DuoLayoutPolicy.resolve(
            size: size, isRegularWidth: true, division: DuoDivisionReader.region(for: crease, in: size),
            safeAreaInsets: EdgeInsets(top: 30, leading: 0, bottom: 0, trailing: 0)
        )
        XCTAssertEqual(metrics.division, .inactive)
        XCTAssertEqual(metrics.mode, .regularSplit)
        XCTAssertEqual(ShellPanes(metrics).sheet, CGRect(x: 0, y: 30, width: 760, height: 770))
    }

    func testGridNeverExceedsActualContentWidthIncludingTinyProposals() {
        for width in stride(from: CGFloat.zero, through: 1200, by: 0.5) {
            let grid = DuoLayoutPolicy.grid(for: width)
            let used = CGFloat(grid.columns) * grid.columnWidth + CGFloat(grid.columns - 1) * DuoLayoutPolicy.gridSpacing
            XCTAssertGreaterThanOrEqual(grid.columns, 1)
            XCTAssertLessThanOrEqual(used, width + 0.0001)
            XCTAssertLessThanOrEqual(grid.columnWidth, 200)
            XCTAssertGreaterThanOrEqual(grid.columnWidth, min(135, width))
        }
        for invalid in [CGFloat.nan, .infinity, -1] {
            XCTAssertEqual(DuoLayoutPolicy.grid(for: invalid).columnWidth, 0)
        }
    }
}
