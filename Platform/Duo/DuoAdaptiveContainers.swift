import SwiftUI

@MainActor
struct DuoGeometryReaderView<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.layoutDirection) private var layoutDirection
    private let content: @MainActor (DuoLayoutMetrics) -> Content

    init(@ViewBuilder content: @escaping @MainActor (DuoLayoutMetrics) -> Content) {
        self.content = content
    }

    var body: some View {
        GeometryReader { proxy in
            // This reader respects the container safe area. Both the proposed size and
            // the division are local to it; don't inset the resulting panes a second time.
            content(DuoLayoutPolicy.resolve(
                size: proxy.size,
                isRegularWidth: horizontalSizeClass == .regular,
                division: DuoDivisionReader.read(from: proxy),
                layoutDirection: layoutDirection
            ))
        }
    }
}

@MainActor
struct CreaseAvoidingSplitContainer<Primary: View, Secondary: View>: View {
    @Environment(\.layoutDirection) private var layoutDirection
    let metrics: DuoLayoutMetrics
    private let primary: Primary
    private let secondary: Secondary

    init(metrics: DuoLayoutMetrics, @ViewBuilder primary: () -> Primary,
         @ViewBuilder secondary: () -> Secondary) {
        self.metrics = metrics
        self.primary = primary()
        self.secondary = secondary()
    }

    var body: some View {
        ZStack {
            if let secondaryFrame = metrics.secondaryFrame {
                pane(primary, in: metrics.primaryFrame)
                pane(secondary, in: secondaryFrame)
            } else {
                pane(VStack(spacing: 0) {
                    primary
                    secondary
                }, in: metrics.primaryFrame)
            }
        }
        .frame(width: metrics.containerSize.width, height: metrics.containerSize.height)
        // Frame coordinates are physical; only the contents should mirror.
        .environment(\.layoutDirection, .leftToRight)
    }

    @ViewBuilder
    private func pane<Pane: View>(_ view: Pane, in rect: CGRect) -> some View {
        if !rect.isEmpty {
            view.environment(\.layoutDirection, layoutDirection)
                .frame(width: rect.width, height: rect.height)
                .clipped()
                .contentShape(Rectangle())
                .position(x: rect.midX, y: rect.midY)
        }
    }
}

/// For standalone content. Split frames already account for all four edges.
@MainActor
struct AsymmetricSafePaddingModifier: ViewModifier {
    let insets: EdgeInsets

    func body(content: Content) -> some View {
        content.padding(insets)
    }
}
