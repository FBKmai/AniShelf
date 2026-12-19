import Foundation

enum AppTab: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case library, search, downloads, settings
    var id: String { rawValue }
}

enum DuoLayoutMode: String, Sendable, Equatable, Hashable, Codable, Identifiable {
    case compactSingleColumn, regularSplit, halfFoldedHorizontalSplit, halfFoldedVerticalSplit
    var id: String { rawValue }
}

enum DivisionAxis: String, Sendable, Equatable, Hashable, Codable, Identifiable {
    case vertical, horizontal, none
    var id: String { rawValue }
}

struct ActiveDivisionRegion: Sendable, Equatable, Hashable, Codable, Identifiable {
    let isActive: Bool
    let axis: DivisionAxis
    let rect: CGRect
    var id: Self { self }
}
