import SwiftUI
import XCTest
@testable import AniShelf

final class PlayerScrubTests: XCTestCase {
    private let stage = CGSize(width: 400, height: 300)

    func testDirectionWaitsForIntent() {
        XCTAssertNil(PlayerScrub.direction(for: CGPoint(x: 11, y: 0)))
        XCTAssertNil(PlayerScrub.direction(for: CGPoint(x: 24, y: -23)))
        XCTAssertEqual(PlayerScrub.direction(for: CGPoint(x: -12, y: 5)), .horizontal)
        XCTAssertEqual(PlayerScrub.direction(for: CGPoint(x: 3, y: 20)), .vertical)
    }

    func testReleaseUsesFinalTranslationFromOriginalPositionWithoutRounding() throws {
        let drag = try XCTUnwrap(PlayerScrub(position: 240.25, duration: 600, size: stage))
        let preview = try XCTUnwrap(drag.preview(for: CGPoint(x: 40, y: 0)))
        XCTAssertEqual(preview.targetSeconds, 255.25)
        let release = try XCTUnwrap(drag.preview(for: CGPoint(x: 40.5, y: 3)))
        XCTAssertEqual(release.seekTarget, 255.4375)
        XCTAssertEqual(release.deltaSeconds, 15.1875)
        XCTAssertEqual(drag.preview(for: CGPoint(x: -40, y: 0))?.seekTarget, 225.25)
        XCTAssertNil(drag.preview(for: .zero)?.seekTarget)
    }

    func testVerticalEscapeCancelsInEitherDirectionAndCanBeWithdrawn() throws {
        let drag = try XCTUnwrap(PlayerScrub(position: 80, duration: 240, size: stage))
        for y: CGFloat in [-60, 60] {
            let preview = try XCTUnwrap(drag.preview(for: CGPoint(x: 100, y: y)))
            XCTAssertTrue(preview.isCancelling)
            XCTAssertNil(preview.seekTarget)
        }
        XCTAssertEqual(drag.preview(for: CGPoint(x: 100, y: 10))?.seekTarget, 95)
    }

    func testBoundsUseActualDeltaAndShortClipsKeepFineControl() throws {
        let drag = try XCTUnwrap(PlayerScrub(position: 3, duration: 20, size: stage))
        XCTAssertEqual(drag.preview(for: CGPoint(x: 100, y: 0))?.targetSeconds, 8)
        let start = try XCTUnwrap(drag.preview(for: CGPoint(x: -200, y: 0)))
        XCTAssertEqual(start.seekTarget, 0)
        XCTAssertEqual(start.deltaSeconds, -3)
        let end = try XCTUnwrap(drag.preview(for: CGPoint(x: 500, y: 0)))
        XCTAssertEqual(end.seekTarget, 20)
        XCTAssertEqual(end.deltaSeconds, 17)
        let long = try XCTUnwrap(PlayerScrub(position: 600, duration: 7200, size: stage))
        XCTAssertEqual(long.preview(for: CGPoint(x: 200, y: 0))?.deltaSeconds, 90)
    }

    func testInvalidClockOrGeometryCannotSeek() throws {
        for duration: Double in [0, -1, .nan, .infinity] {
            XCTAssertNil(PlayerScrub(position: 0, duration: duration, size: stage))
        }
        XCTAssertNil(PlayerScrub(position: .nan, duration: 90, size: stage))
        XCTAssertNil(PlayerScrub(position: 0, duration: 90, size: .zero))
        let drag = try XCTUnwrap(PlayerScrub(position: 0, duration: 90, size: stage))
        XCTAssertNil(drag.preview(for: CGPoint(x: CGFloat.nan, y: 0)))
        XCTAssertNil(drag.preview(for: CGPoint(x: 120, y: CGFloat.infinity)))
    }

    func testPortraitDrawerReservesOnlyItsOwnSafeEdges() throws {
        let metrics = DuoLayoutPolicy.resolve(
            size: CGSize(width: 760, height: 800), isRegularWidth: true, division: .inactive
        ).withEnvironment(
            occlusions: [CGRect(x: 300, y: 0, width: 160, height: 32)],
            windowSafeAreaInsets: EdgeInsets(top: 44, leading: 0, bottom: 20, trailing: 0)
        )
        let layout = PlayerLayout(metrics)
        let video = metrics.playerInsets(in: layout.video, layoutDirection: .leftToRight)
        let drawer = metrics.playerInsets(in: try XCTUnwrap(layout.drawer), layoutDirection: .leftToRight)
        XCTAssertEqual(video.top, 44)
        XCTAssertEqual(video.bottom, 0)
        XCTAssertEqual(drawer.top, 0)
        XCTAssertEqual(drawer.bottom, 20)
    }

    func testLandscapeControlsUseWidthAfterDrawerAndCutout() throws {
        let metrics = DuoLayoutPolicy.resolve(
            size: CGSize(width: 860, height: 600), isRegularWidth: true, division: .inactive
        ).withEnvironment(
            occlusions: [CGRect(x: 0, y: 200, width: 40, height: 100)],
            windowSafeAreaInsets: EdgeInsets()
        )
        let layout = PlayerLayout(metrics)
        XCTAssertTrue(layout.isSideDrawer)
        let insets = metrics.playerInsets(in: layout.video, layoutDirection: .leftToRight)
        XCTAssertEqual(insets.leading, 40)
        XCTAssertEqual(layout.activeWidthTier(showingSecondary: false, insets: insets), .expanded)
        XCTAssertEqual(layout.activeWidthTier(showingSecondary: true, insets: insets), .medium)
        let drawer = try XCTUnwrap(layout.drawer)
        XCTAssertEqual(metrics.playerInsets(in: drawer, layoutDirection: .leftToRight).leading, 0)
    }
}
