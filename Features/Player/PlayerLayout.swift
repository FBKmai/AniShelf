import SwiftUI

enum PlayerWidthTier: Equatable, Sendable {
    case compact   // < 380pt (5.4" outer portrait, narrow book-pose half)
    case medium    // 380..<560pt
    case expanded  // >= 560pt (unfolded Duo, landscape, iPad)

    init(width: CGFloat) {
        if width < 380 {
            self = .compact
        } else if width < 560 {
            self = .medium
        } else {
            self = .expanded
        }
    }
}

/// All frames are physical coordinates from the same reader as the reservation.
/// Keeps video in the upright top pane during tabletop half-fold and drops legacy
/// native-bar padding so unfolded portrait splits maximize drawer height.
struct PlayerLayout {
    let immersive: CGRect
    let video: CGRect
    let drawer: CGRect?
    let isTabletop: Bool
    let isBookFold: Bool
    let isSideDrawer: Bool
    let isCreased: Bool
    let creaseGap: CGFloat
    let widthTier: PlayerWidthTier

    init(_ metrics: DuoLayoutMetrics) {
        let panes = ShellPanes(metrics)
        let safe = panes.sheet
        isCreased = metrics.division.isActive

        if metrics.mode == .halfFoldedHorizontalSplit {
            let first = panes.primary
            isTabletop = true
            isBookFold = false
            isSideDrawer = false
            // Tabletop pose: video ALWAYS stays on the upright top half above the hinge.
            immersive = first
            video = first
            if let second = panes.secondary, second.height >= 120, second.width >= 200 {
                drawer = second
                creaseGap = max(0, second.minY - first.maxY)
            } else {
                drawer = nil
                creaseGap = 0
            }
            widthTier = PlayerWidthTier(width: first.width)
        } else if metrics.mode == .halfFoldedVerticalSplit {
            let first = panes.primary
            isTabletop = false
            isBookFold = true
            isSideDrawer = true
            immersive = first
            video = first
            if let second = panes.secondary, second.width >= 220, second.height >= 180 {
                drawer = second
                creaseGap = max(0, max(second.minX - first.maxX, first.minX - second.maxX))
            } else {
                drawer = nil
                creaseGap = 0
            }
            widthTier = PlayerWidthTier(width: first.width)
        } else if min(safe.width, safe.height) < 480 {
            // Closed 5.4" outer display or compact split: use native sheet for drawer/more.
            isTabletop = false
            isBookFold = false
            isSideDrawer = false
            creaseGap = 0
            immersive = safe
            video = safe
            drawer = nil
            widthTier = PlayerWidthTier(width: safe.width)
        } else if panes.secondary != nil, safe.width >= 1.25 * safe.height {
            // Unfolded flat landscape: trailing side panel 280...340pt.
            let width = min(340, max(280, safe.width * 0.32))
            let trailing: CGRectEdge = (panes.secondary?.minX ?? 0) > panes.primary.minX ? .maxXEdge : .minXEdge
            let split = safe.divided(atDistance: width, from: trailing)
            isTabletop = false
            isBookFold = false
            isSideDrawer = true
            creaseGap = 0
            immersive = safe
            video = split.remainder
            drawer = split.slice
            widthTier = PlayerWidthTier(width: safe.width)
        } else {
            // Unfolded flat portrait: crisp 16:9 top video without legacy +112pt bar padding.
            let height = min(safe.height * 0.56, safe.width * 9 / 16)
            let split = safe.divided(atDistance: height, from: .minYEdge)
            isTabletop = false
            isBookFold = false
            isSideDrawer = false
            creaseGap = 0
            immersive = safe
            video = split.slice
            drawer = split.remainder
            widthTier = PlayerWidthTier(width: safe.width)
        }
    }

    func activeWidthTier(showingSecondary: Bool, insets: EdgeInsets = EdgeInsets()) -> PlayerWidthTier {
        let stage = showingSecondary ? video : immersive
        return PlayerWidthTier(width: stage.width - insets.leading - insets.trailing)
    }
}

extension DuoLayoutMetrics {
    /// Only reserve the overlap inside this pane. Safe areas and hardware cutouts
    /// can describe the same obstruction; take the larger inset, never their sum.
    func playerInsets(in pane: CGRect, layoutDirection: LayoutDirection) -> EdgeInsets {
        let local = occlusions.map { $0.offsetBy(dx: -pane.minX, dy: -pane.minY) }
        let cutout = DuoDivisionReader.occlusionInsets(for: local, in: pane.size)
        let rtl = layoutDirection == .rightToLeft
        let left = pane.minX, right = containerSize.width - pane.maxX
        let safe = windowSafeAreaInsets
        return EdgeInsets(
            top: max(cutout.top, safe.top - pane.minY),
            leading: max(rtl ? cutout.trailing : cutout.leading, safe.leading - (rtl ? right : left)),
            bottom: max(cutout.bottom, safe.bottom - (containerSize.height - pane.maxY)),
            trailing: max(rtl ? cutout.leading : cutout.trailing, safe.trailing - (rtl ? left : right))
        )
    }

    /// A zero-size secondary frame keeps the split container on its two-pane path,
    /// even in immersive mode. The primary bridge stays mounted when the drawer moves.
    func playerFrames(video: CGRect, drawer: CGRect = .zero) -> Self {
        Self(
            containerSize: containerSize,
            safeAreaInsets: safeAreaInsets,
            horizontalSizeClass: horizontalSizeClass,
            division: division,
            mode: mode,
            preferredGridColumns: preferredGridColumns,
            preferredGridColumnWidth: preferredGridColumnWidth,
            prefersInspector: prefersInspector,
            primaryFrame: video,
            secondaryFrame: drawer,
            occlusions: occlusions,
            windowSafeAreaInsets: windowSafeAreaInsets
        )
    }
}
