import SwiftUI

extension ActiveDivisionRegion {
    static let inactive = ActiveDivisionRegion(isActive: false, axis: .none, rect: .zero)
}

enum DuoDivisionReader {
    @MainActor
    static func read(from proxy: GeometryProxy) -> ActiveDivisionRegion {
        #if DUO_SDK
        if #available(iOS 27.1, *) {
            for reserved in proxy.reservedRegions(kind: .division) where reserved.active {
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
}
