import SwiftUI

struct DuoLayoutMetrics: Sendable, Equatable {
    let containerSize: CGSize
    let safeAreaInsets: EdgeInsets
    let horizontalSizeClass: Bool // true for regular width
    let division: ActiveDivisionRegion
    let mode: DuoLayoutMode
    let preferredGridColumns: Int
    let preferredGridColumnWidth: CGFloat
    let prefersInspector: Bool

    // Physical coordinates in the GeometryReader. Primary is leading, or top.
    let primaryFrame: CGRect
    let secondaryFrame: CGRect?

    // Hardware occlusions and ambient safe-area insets reported by the hosting GeometryProxy.
    let occlusions: [CGRect]
    let windowSafeAreaInsets: EdgeInsets

    init(
        containerSize: CGSize,
        safeAreaInsets: EdgeInsets,
        horizontalSizeClass: Bool,
        division: ActiveDivisionRegion,
        mode: DuoLayoutMode,
        preferredGridColumns: Int,
        preferredGridColumnWidth: CGFloat,
        prefersInspector: Bool,
        primaryFrame: CGRect,
        secondaryFrame: CGRect?,
        occlusions: [CGRect] = [],
        windowSafeAreaInsets: EdgeInsets = EdgeInsets()
    ) {
        self.containerSize = containerSize
        self.safeAreaInsets = safeAreaInsets
        self.horizontalSizeClass = horizontalSizeClass
        self.division = division
        self.mode = mode
        self.preferredGridColumns = preferredGridColumns
        self.preferredGridColumnWidth = preferredGridColumnWidth
        self.prefersInspector = prefersInspector
        self.primaryFrame = primaryFrame
        self.secondaryFrame = secondaryFrame
        self.occlusions = occlusions
        self.windowSafeAreaInsets = windowSafeAreaInsets
    }

    var occlusionInsets: EdgeInsets {
        DuoDivisionReader.occlusionInsets(for: occlusions, in: containerSize)
    }

    /// Convert a physical pane to padding for a directional SwiftUI container.
    func insets(for rect: CGRect, layoutDirection: LayoutDirection) -> EdgeInsets {
        let left = max(0, rect.minX)
        let right = max(0, containerSize.width - rect.maxX)
        let rtl = layoutDirection == .rightToLeft
        return EdgeInsets(top: max(0, rect.minY), leading: rtl ? right : left,
                          bottom: max(0, containerSize.height - rect.maxY), trailing: rtl ? left : right)
    }

    func withEnvironment(occlusions: [CGRect], windowSafeAreaInsets: EdgeInsets) -> Self {
        Self(
            containerSize: containerSize,
            safeAreaInsets: safeAreaInsets,
            horizontalSizeClass: horizontalSizeClass,
            division: division,
            mode: mode,
            preferredGridColumns: preferredGridColumns,
            preferredGridColumnWidth: preferredGridColumnWidth,
            prefersInspector: prefersInspector,
            primaryFrame: primaryFrame,
            secondaryFrame: secondaryFrame,
            occlusions: occlusions,
            windowSafeAreaInsets: windowSafeAreaInsets
        )
    }
}

extension ActiveDivisionRegion {
    func clipped(to size: CGSize) -> Self {
        guard isActive, axis != .none, size.width > 0, size.height > 0,
              rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite,
              !rect.isEmpty, !rect.isInfinite else { return .inactive }
        let visible = rect.intersection(CGRect(origin: .zero, size: size))
        guard !visible.isEmpty else { return .inactive }
        return Self(isActive: true, axis: axis, rect: visible)
    }
}

enum DuoLayoutPolicy {
    static let gridSpacing: CGFloat = 12
    private static let minimumPosterWidth: CGFloat = 135
    private static let maximumPosterWidth: CGFloat = 200
    private static let paneSpacing: CGFloat = 16

    // Flat panes need room for navigation, page margins and controls, not just posters.
    static let minimumColumnWidth: CGFloat = 336
    private static let maximumSidebarWidth: CGFloat = 420
    private static let minimumSplitHeight: CGFloat = 360
    // Real folds permit tighter layouts, but never put a stack in a sliver.
    private static let minimumFoldPane = CGSize(width: 280, height: 220)

    static func resolve(
        size: CGSize, isRegularWidth: Bool, division: ActiveDivisionRegion,
        safeAreaInsets: EdgeInsets = EdgeInsets(), layoutDirection: LayoutDirection = .leftToRight,
        occlusionInsets: EdgeInsets = EdgeInsets()
    ) -> DuoLayoutMetrics {
        let size = CGSize(width: length(size.width), height: length(size.height))
        // Both describe overlap with this reader, not consecutive margins.
        let leading = min(max(length(safeAreaInsets.leading), length(occlusionInsets.leading)), size.width)
        let trailing = min(max(length(safeAreaInsets.trailing), length(occlusionInsets.trailing)), size.width - leading)
        let top = min(max(length(safeAreaInsets.top), length(occlusionInsets.top)), size.height)
        let bottom = min(max(length(safeAreaInsets.bottom), length(occlusionInsets.bottom)), size.height - top)
        let rtl = layoutDirection == .rightToLeft
        let safe = CGRect(x: rtl ? trailing : leading, y: top,
                          width: size.width - leading - trailing, height: size.height - top - bottom)
        var division = division.clipped(to: size)
        let crease = safe.intersection(division.rect)
        if crease.isEmpty { division = .inactive }
        var mode: DuoLayoutMode = .compactSingleColumn
        var primary = safe
        var secondary: CGRect?

        if division.isActive {
            let horizontal = division.axis == .horizontal
            let first: CGRect
            let second: CGRect
            if horizontal {
                first = CGRect(x: safe.minX, y: safe.minY, width: safe.width, height: crease.minY - safe.minY)
                second = CGRect(x: safe.minX, y: crease.maxY, width: safe.width, height: safe.maxY - crease.maxY)
            } else {
                first = CGRect(x: safe.minX, y: safe.minY, width: crease.minX - safe.minX, height: safe.height)
                second = CGRect(x: crease.maxX, y: safe.minY, width: safe.maxX - crease.maxX, height: safe.height)
            }
            if min(first.width, second.width) >= minimumFoldPane.width,
               min(first.height, second.height) >= minimumFoldPane.height {
                mode = horizontal ? .halfFoldedHorizontalSplit : .halfFoldedVerticalSplit
                primary = rtl && !horizontal ? second : first
                secondary = rtl && !horizontal ? first : second
            } else {
                // Keep the physical reservation, but navigate on the larger side only.
                primary = first.width * first.height >= second.width * second.height ? first : second
            }
        } else if safe.height >= minimumSplitHeight && safe.width >= 2 * minimumColumnWidth + paneSpacing {
            mode = .regularSplit
            let width = min(maximumSidebarWidth, (safe.width - paneSpacing) / 2)
            let edge: CGRectEdge = rtl ? .maxXEdge : .minXEdge
            let split = safe.divided(atDistance: width, from: edge)
            primary = split.slice
            secondary = split.remainder.divided(atDistance: paneSpacing, from: edge).remainder
        }

        let grid = Self.grid(for: primary.width)
        let twoPosters = 2 * minimumPosterWidth + gridSpacing
        let inspectorFits = mode == .regularSplit && safe.width >= 3 * twoPosters + 2 * paneSpacing
            && safe.width / safe.height >= 1.25
        return DuoLayoutMetrics(
            containerSize: size,
            safeAreaInsets: EdgeInsets(top: top, leading: leading, bottom: bottom, trailing: trailing),
            horizontalSizeClass: isRegularWidth, division: division, mode: mode,
            preferredGridColumns: grid.columns, preferredGridColumnWidth: grid.columnWidth,
            prefersInspector: inspectorFits, primaryFrame: primary, secondaryFrame: secondary
        )
    }

    /// Content pages should pass their actual local width after margins and navigation chrome.
    static func grid(for availableWidth: CGFloat) -> (columns: Int, columnWidth: CGFloat) {
        let width = length(availableWidth)
        let capacity = ((width + gridSpacing) / (minimumPosterWidth + gridSpacing)).rounded(.down)
        let columns = max(1, Int(exactly: capacity) ?? 1)
        let columnWidth = (width - CGFloat(columns - 1) * gridSpacing) / CGFloat(columns)
        return (columns, min(maximumPosterWidth, columnWidth))
    }

    private static func length(_ value: CGFloat) -> CGFloat {
        value.isFinite ? max(0, value) : 0
    }
}
