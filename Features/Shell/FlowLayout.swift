import SwiftUI

/// Wrapping badges and chips. Children must accept a finite width proposal
/// (avoid horizontal fixedSize); a Layout cannot shrink a fixed-size child.
struct FlowLayout: Layout, Sendable {
    var horizontalSpacing: CGFloat
    var verticalSpacing: CGFloat

    init(spacing: CGFloat) {
        self.init(horizontalSpacing: spacing, verticalSpacing: spacing)
    }

    init(horizontalSpacing: CGFloat = 6, verticalSpacing: CGFloat = 6) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        plan(width: proposal.width, count: subviews.count) { index, proposal in
            subviews[index].sizeThatFits(proposal)
        }.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = plan(width: bounds.width, count: subviews.count) { index, proposal in
            subviews[index].sizeThatFits(proposal)
        }
        for (subview, frame) in zip(subviews, layout.frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: frame.width, height: nil)
            )
        }
    }

    /// Measure at the same width used for placement, including multiline chips.
    /// An unspecified proposal asks for intrinsic width, not an infinite frame.
    func plan(width: CGFloat?, count: Int, measure: (Int, ProposedViewSize) -> CGSize)
        -> (size: CGSize, frames: [CGRect]) {
        let limit = width.flatMap { $0.isFinite ? max(0, $0) : nil }
        let gap = horizontalSpacing.isFinite ? max(0, horizontalSpacing) : 0
        let rowGap = verticalSpacing.isFinite ? max(0, verticalSpacing) : 0
        var frames: [CGRect] = []
        frames.reserveCapacity(count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for index in 0..<count {
            let ideal = measure(index, .unspecified)
            let naturalWidth = ideal.width.isFinite ? max(0, ideal.width) : (limit ?? 0)
            let itemWidth = min(naturalWidth, limit ?? naturalWidth)
            let fitted = measure(index, ProposedViewSize(width: itemWidth, height: nil))
            let height = fitted.height.isFinite ? max(0, fitted.height) : 0
            if let limit, x > 0, x + gap + itemWidth > limit {
                x = 0
                y += rowHeight + rowGap
                rowHeight = 0
            }
            if x > 0 { x += gap }
            frames.append(CGRect(x: x, y: y, width: itemWidth, height: height))
            x += itemWidth
            usedWidth = max(usedWidth, x)
            rowHeight = max(rowHeight, height)
        }
        return (CGSize(width: limit ?? usedWidth, height: y + rowHeight), frames)
    }
}
