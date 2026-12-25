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

    static func resolve(
        size: CGSize, isRegularWidth: Bool, division: ActiveDivisionRegion,
        safeAreaInsets: EdgeInsets = EdgeInsets(), layoutDirection: LayoutDirection = .leftToRight
    ) -> DuoLayoutMetrics {
        let size = CGSize(width: length(size.width), height: length(size.height))
        let leading = min(length(safeAreaInsets.leading), size.width)
        let trailing = min(length(safeAreaInsets.trailing), size.width - leading)
        let top = min(length(safeAreaInsets.top), size.height)
        let bottom = min(length(safeAreaInsets.bottom), size.height - top)
        let rtl = layoutDirection == .rightToLeft
        let safe = CGRect(x: rtl ? trailing : leading, y: top,
                          width: size.width - leading - trailing, height: size.height - top - bottom)
        let division = division.clipped(to: size)
        let crease = safe.intersection(division.rect)
        let mode: DuoLayoutMode
        var primary = safe
        var secondary: CGRect?

        // Size class is a hint. Even a regular window needs two usable panes;
        // a wide window without a reservation can still support a split.
        let twoPosters = 2 * minimumPosterWidth + gridSpacing
        let minimumPane = twoPosters + (isRegularWidth ? 0 : 2 * paneSpacing)
        if division.isActive && !crease.isEmpty {
            if division.axis == .horizontal {
                mode = .halfFoldedHorizontalSplit
                primary.size.height = crease.minY - safe.minY
                secondary = CGRect(x: safe.minX, y: crease.maxY,
                                   width: safe.width, height: safe.maxY - crease.maxY)
            } else {
                mode = .halfFoldedVerticalSplit
                primary.size.width = crease.minX - safe.minX
                secondary = CGRect(x: crease.maxX, y: safe.minY,
                                   width: safe.maxX - crease.maxX, height: safe.height)
            }
        } else if safe.height > 0 && safe.width >= 2 * minimumPane + paneSpacing {
            mode = .regularSplit
            primary.size.width = (safe.width - paneSpacing) / 2
            secondary = primary.offsetBy(dx: primary.width + paneSpacing, dy: 0)
        } else {
            mode = .compactSingleColumn
        }
        if rtl, mode != .halfFoldedHorizontalSplit, let right = secondary {
            secondary = primary
            primary = right
        }

        // Size the grid for its pane, not for the entire window. Leave surplus
        // space rather than stretching a poster past its maximum width.
        let capacity = ((primary.width + gridSpacing) / (minimumPosterWidth + gridSpacing)).rounded(.down)
        let columns = max(1, Int(exactly: capacity) ?? 1)
        let columnWidth = (primary.width + gridSpacing) / CGFloat(columns) - gridSpacing
        let inspectorFits = mode == .regularSplit && safe.width >= 3 * twoPosters + 2 * paneSpacing
            && safe.width / safe.height >= 1.25
        return DuoLayoutMetrics(
            containerSize: size,
            safeAreaInsets: EdgeInsets(top: top, leading: leading, bottom: bottom, trailing: trailing),
            horizontalSizeClass: isRegularWidth, division: division, mode: mode,
            preferredGridColumns: columns,
            preferredGridColumnWidth: min(maximumPosterWidth, max(minimumPosterWidth, columnWidth)),
            prefersInspector: inspectorFits, primaryFrame: primary, secondaryFrame: secondary
        )
    }

    private static func length(_ value: CGFloat) -> CGFloat {
        value.isFinite ? max(0, value) : 0
    }
}
