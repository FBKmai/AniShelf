import SwiftUI

private struct DuoLayoutMetricsKey: EnvironmentKey {
    static let defaultValue = DuoLayoutPolicy.resolve(
        size: .zero, isRegularWidth: false, division: .inactive
    )
}

extension EnvironmentValues {
    var duoLayoutMetrics: DuoLayoutMetrics {
        get { self[DuoLayoutMetricsKey.self] }
        set { self[DuoLayoutMetricsKey.self] = newValue }
    }
}
