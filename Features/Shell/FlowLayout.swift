import SwiftUI

/// Lightweight wrapping flow layout for badges, tags, and chips.
/// Clamps each subview to the container width so narrow panes never clip horizontally.
struct FlowLayout: Layout, Sendable {
    var horizontalSpacing: CGFloat
    var verticalSpacing: CGFloat

    init(spacing: CGFloat) {
        self.horizontalSpacing = spacing
        self.verticalSpacing = spacing
    }

    init(horizontalSpacing: CGFloat = 6, verticalSpacing: CGFloat = 6) {
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let itemProposal = maxWidth.isFinite ? ProposedViewSize(width: maxWidth, height: nil) : .unspecified
            let rawSize = subview.sizeThatFits(itemProposal)
            let size = CGSize(width: min(rawSize.width, maxWidth), height: rawSize.height)
            if currentX > 0 && currentX + horizontalSpacing + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if currentX > 0 { currentX += horizontalSpacing }
            currentX += size.width
            usedWidth = max(usedWidth, currentX)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : usedWidth, height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let itemProposal = ProposedViewSize(width: maxWidth, height: nil)
            let rawSize = subview.sizeThatFits(itemProposal)
            let size = CGSize(width: min(rawSize.width, maxWidth), height: rawSize.height)
            if currentX > 0 && currentX + horizontalSpacing + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if currentX > 0 { currentX += horizontalSpacing }
            subview.place(
                at: CGPoint(x: bounds.minX + currentX, y: bounds.minY + currentY),
                proposal: ProposedViewSize(width: size.width, height: size.height)
            )
            currentX += size.width
            rowHeight = max(rowHeight, size.height)
        }
    }
}
