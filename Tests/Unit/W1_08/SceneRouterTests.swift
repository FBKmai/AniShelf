import SwiftUI
import XCTest
@testable import AniShelf

final class SceneRouterTests: XCTestCase {
    @MainActor
    func testTenFoldAndUnfoldCyclesPreserveSceneState() async throws {
        let router = SceneRouter()
        let workID = UUID()
        let group = AggregatedAnimeGroup(
            canonicalID: "group-1", primaryTitle: "星海", aliases: ["星海第一季"], coverURL: nil,
            year: 2026, seasonNumber: 1, workKind: .tv, confidence: .high, matches: []
        )
        let challenge = ChallengeRequest(
            id: UUID(), sourceID: "source-1", sourceName: "测试来源",
            challengeURL: try XCTUnwrap(URL(string: "https://example.org/verify")), reason: "请手动验证"
        )
        router.openDetail(.work(workID))
        router.selectTab(.search)
        router.searchQuery = "星海"
        router.searchResults = [group]
        router.openDetail(.aggregatedGroup(group.id))
        router.openDetail(.work(workID))
        router.toggleDownloadEpisode("episode-1")
        router.toggleDownloadEpisode("episode-2")
        router.scrollAnchorID = "poster-12"
        router.showInspector = true
        router.openPlayer(episodeID: "episode-2", sourceID: challenge.sourceID, routeID: "route-3")
        router.activeChallenge = challenge

        let unfolded = CGSize(width: 760, height: 800)
        let insets = EdgeInsets(top: 35, leading: 9, bottom: 16, trailing: 28)
        let steps: [(CGSize, CGRect?, DuoLayoutMode)] = [
            (unfolded, CGRect(x: 313, y: 0, width: 18, height: 800), .halfFoldedVerticalSplit),
            (CGSize(width: 360, height: 740), nil, .compactSingleColumn),
            (unfolded, CGRect(x: 0, y: 338, width: 760, height: 22), .halfFoldedHorizontalSplit),
            (unfolded, nil, .regularSplit)
        ]
        router.handleLayoutChange(.regularSplit)
        for cycle in 1...10 {
            for (size, crease, expected) in steps {
                let metrics = DuoLayoutPolicy.resolve(
                    size: size, isRegularWidth: size == unfolded,
                    division: crease.map { DuoDivisionReader.region(for: $0, in: size) } ?? .inactive,
                    safeAreaInsets: insets
                )
                router.handleLayoutChange(metrics.mode)
                let split = ShellPanes(metrics).secondary != nil
                XCTAssertEqual(split, expected != .compactSingleColumn)
                if split {
                    // Simulate the master stack reporting its empty path after expansion.
                    router.setStackPath([], for: .search, split: true)
                }
                let step = "Cycle \(cycle), \(expected)"
                XCTAssertEqual(router.layoutMode, expected, step)
                XCTAssertEqual(router.selectedTab, .search, step)
                XCTAssertEqual(router.navigationPath, [.aggregatedGroup(group.id), .work(workID)], step)
                XCTAssertEqual(router.path(for: .library), [.work(workID)], step)
                XCTAssertEqual(router.selectedWorkID, workID, step)
                XCTAssertEqual(router.selectedAggregatedGroupID, group.id, step)
                XCTAssertEqual(router.selectedEpisodeID, "episode-2", step)
                XCTAssertEqual(router.selectedSourceID, challenge.sourceID, step)
                XCTAssertEqual(router.selectedRouteID, "route-3", step)
                XCTAssertEqual(router.searchQuery, "星海", step)
                XCTAssertEqual(router.searchResults, [group], step)
                XCTAssertEqual(router.selectedDownloadEpisodeIDs, ["episode-1", "episode-2"], step)
                XCTAssertEqual(router.scrollAnchorID, "poster-12", step)
                XCTAssertTrue(router.showInspector, step)
                XCTAssertTrue(router.isPlayerPresented, step)
                XCTAssertEqual(router.activeChallenge, challenge, step)
            }
        }
    }

    @MainActor
    func testInactiveStackWritesDoNotChangeActiveSelection() async {
        let router = SceneRouter()
        let libraryID = UUID()
        let searchID = UUID()
        router.openDetail(.work(libraryID))
        router.selectTab(.search)
        router.openDetail(.work(searchID))
        let replacement = UUID()
        router.setPath([.work(replacement)], for: .library)
        XCTAssertEqual(router.selectedWorkID, searchID)
        XCTAssertEqual(router.navigationPath, [.work(searchID)])
        router.selectTab(.library)
        XCTAssertEqual(router.selectedWorkID, replacement)
        XCTAssertEqual(router.navigationPath, [.work(replacement)])
        router.handleLayoutChange(.regularSplit)
        router.openDetail(.work(libraryID))
        router.handleLayoutChange(.compactSingleColumn)
        router.openDetail(.work(libraryID))
        XCTAssertEqual(router.navigationPath, [.work(libraryID)])
        XCTAssertEqual(router.path(for: .search), [.work(searchID)])
        router.setStackPath([], for: .library, split: false)
        XCTAssertTrue(router.navigationPath.isEmpty)
        router.handleLayoutChange(.regularSplit)
        router.setStackPath([.work(replacement)], for: .library, split: true)
        XCTAssertEqual(router.selectedWorkID, replacement)
        XCTAssertEqual(router.navigationPath, [.work(replacement)])
    }

    func testCompactPlayerAndSheetFillTheSafeArea() {
        let panes = ShellPanes(DuoLayoutPolicy.resolve(
            size: CGSize(width: 360, height: 740), isRegularWidth: false, division: .inactive,
            safeAreaInsets: EdgeInsets(top: 35, leading: 9, bottom: 16, trailing: 28)
        ))
        XCTAssertNil(panes.secondary)
        XCTAssertEqual(panes.primary, CGRect(x: 9, y: 35, width: 323, height: 689))
        XCTAssertEqual(panes.sheet, panes.primary)
    }

    func testOverlayAndSheetUsePhysicalSafeFrames() throws {
        let size = CGSize(width: 760, height: 800)
        let insets = EdgeInsets(top: 35, leading: 9, bottom: 16, trailing: 28)
        let safe = CGRect(x: 28, y: 35, width: 723, height: 749)
        func panes(_ crease: CGRect?) -> ShellPanes {
            ShellPanes(DuoLayoutPolicy.resolve(
                size: size, isRegularWidth: true,
                division: crease.map { DuoDivisionReader.region(for: $0, in: size) } ?? .inactive,
                safeAreaInsets: insets, layoutDirection: .rightToLeft
            ))
        }
        XCTAssertEqual(panes(nil).sheet, safe)
        let vertical = panes(CGRect(x: 313, y: 0, width: 18, height: 800))
        XCTAssertEqual(vertical.primary, CGRect(x: 331, y: 35, width: 420, height: 749))
        XCTAssertEqual(try XCTUnwrap(vertical.secondary), CGRect(x: 28, y: 35, width: 285, height: 749))
        XCTAssertEqual(vertical.sheet, vertical.primary)
        let horizontal = panes(CGRect(x: 0, y: 338, width: 760, height: 22))
        XCTAssertEqual(horizontal.primary, CGRect(x: 28, y: 35, width: 723, height: 303))
        XCTAssertEqual(horizontal.sheet, CGRect(x: 28, y: 360, width: 723, height: 424))
        XCTAssertEqual(horizontal.sheet, try XCTUnwrap(horizontal.secondary))
        let edge = panes(CGRect(x: 740, y: 0, width: 20, height: 800))
        XCTAssertNil(edge.secondary)
        XCTAssertEqual(edge.primary, CGRect(x: 28, y: 35, width: 712, height: 749))
        XCTAssertEqual(edge.sheet, edge.primary)
    }
}
