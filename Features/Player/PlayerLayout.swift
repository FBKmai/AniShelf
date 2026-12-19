import SwiftUI

/// All frames are physical coordinates from the same reader as the reservation.
/// Only the virtual regular split can be rearranged or joined back together.
struct PlayerLayout {
    let immersive: CGRect
    let video: CGRect
    let drawer: CGRect?

    init(_ metrics: DuoLayoutMetrics) {
        let panes = ShellPanes(metrics)
        let safe = panes.sheet
        immersive = safe
        if metrics.mode == .halfFoldedHorizontalSplit || metrics.mode == .halfFoldedVerticalSplit {
            // Don't strand the transport or a list in a sliver at the edge of a fold.
            let first = panes.primary
            if let second = panes.secondary,
               min(first.width, second.width) >= 240, min(first.height, second.height) >= 180 {
                video = first
                drawer = second
            } else {
                video = safe
                drawer = nil
            }
        } else if min(safe.width, safe.height) < 480 {
            // The outer display can pass the two-column width threshold in landscape.
            // Conversely, a tall inner display can stack even without two full columns.
            video = safe
            drawer = nil
        } else if let second = panes.secondary, safe.width >= 1.25 * safe.height {
            let width = min(360, max(264, safe.width / 3))
            let trailing: CGRectEdge = second.minX > panes.primary.minX ? .maxXEdge : .minXEdge
            let split = safe.divided(atDistance: width, from: trailing)
            video = split.remainder
            drawer = split.slice
        } else {
            let height = min(safe.height * 0.64, safe.width * 9 / 16 + 112)
            let split = safe.divided(atDistance: height, from: .minYEdge)
            video = split.slice
            drawer = split.remainder
        }
    }
}

extension DuoLayoutMetrics {
    /// A zero-size secondary frame keeps the split container on its two-pane path,
    /// even in immersive mode. The primary bridge stays mounted when the drawer moves.
    func playerFrames(video: CGRect, drawer: CGRect = .zero) -> Self {
        Self(containerSize: containerSize, safeAreaInsets: safeAreaInsets,
             horizontalSizeClass: horizontalSizeClass, division: division, mode: mode,
             preferredGridColumns: preferredGridColumns, preferredGridColumnWidth: preferredGridColumnWidth,
             prefersInspector: prefersInspector, primaryFrame: video, secondaryFrame: drawer)
    }
}
