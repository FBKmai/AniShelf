import SwiftUI

extension ActiveDivisionRegion {
    static let inactive = ActiveDivisionRegion(isActive: false, axis: .none, rect: .zero)
}

enum DuoDivisionReader {
    @MainActor
    static func read(from proxy: GeometryProxy) -> ActiveDivisionRegion {
        #if DUO_SDK
        if #available(iOS 27.1, *) {
            // Pane frames use physical x coordinates. The policy assigns leading once.
            for reserved in proxy.reservedRegions(kind: .division, layoutDirectionBehavior: .fixed) {
                let division = region(for: reserved.frame, in: proxy.size)
                if division.isActive { return division }
            }
        }
        #endif
        // No reservation says nothing about the size of the current window.
        return .inactive
    }

    static func region(for rect: CGRect, in size: CGSize) -> ActiveDivisionRegion {
        guard !rect.isEmpty, !rect.isInfinite else { return .inactive }
        let axis: DivisionAxis = rect.height > rect.width ? .vertical : .horizontal
        return ActiveDivisionRegion(isActive: true, axis: axis, rect: rect).clipped(to: size)
    }

    @MainActor
    static func readOcclusions(from proxy: GeometryProxy) -> [CGRect] {
        #if DUO_SDK
        if #available(iOS 27.1, *) {
            let bounds = CGRect(origin: .zero, size: proxy.size)
            guard !bounds.isEmpty else { return [] }
            return proxy.reservedRegions(kind: .occlusion, layoutDirectionBehavior: .fixed).compactMap { reserved in
                let rect = reserved.frame
                guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite,
                      !rect.isEmpty, !rect.isInfinite else { return nil }
                let clipped = rect.intersection(bounds)
                return clipped.isEmpty ? nil : clipped
            }
        }
        #endif
        return []
    }

    static func occlusionInsets(for occlusions: [CGRect], in size: CGSize,
                                layoutDirection: LayoutDirection = .leftToRight) -> EdgeInsets {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
            return EdgeInsets()
        }
        let bounds = CGRect(origin: .zero, size: size)
        var top: CGFloat = 0
        var leading: CGFloat = 0
        var bottom: CGFloat = 0
        var trailing: CGFloat = 0
        for raw in occlusions {
            guard raw.minX.isFinite, raw.minY.isFinite, raw.maxX.isFinite, raw.maxY.isFinite,
                  !raw.isEmpty, !raw.isInfinite else { continue }
            let rect = raw.intersection(bounds)
            guard !rect.isEmpty else { continue }
            let distTop = rect.minY
            let distBottom = size.height - rect.maxY
            let distLeading = rect.minX
            let distTrailing = size.width - rect.maxX
            let nearest = min(distTop, distBottom, distLeading, distTrailing)
            // At a corner reserve the shorter depth, not the full length of a side bar.
            let preferSide = rect.width < rect.height && min(distLeading, distTrailing) == nearest
            if !preferSide, nearest == distTop, rect.maxY < size.height * 0.5 {
                top = max(top, rect.maxY)
            } else if !preferSide, nearest == distBottom, rect.minY > size.height * 0.5 {
                bottom = max(bottom, size.height - rect.minY)
            } else if nearest == distLeading, rect.maxX < size.width * 0.5 {
                leading = max(leading, rect.maxX)
            } else if nearest == distTrailing, rect.minX > size.width * 0.5 {
                trailing = max(trailing, size.width - rect.minX)
            }
        }
        let rtl = layoutDirection == .rightToLeft
        return EdgeInsets(top: top, leading: rtl ? trailing : leading,
                          bottom: bottom, trailing: rtl ? leading : trailing)
    }
}
