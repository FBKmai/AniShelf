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
            let resolved = DuoLayoutPolicy.resolve(
                size: proxy.size,
                isRegularWidth: horizontalSizeClass == .regular,
                division: DuoDivisionReader.read(from: proxy),
                layoutDirection: layoutDirection
            )
            content(resolved.withEnvironment(
                occlusions: DuoDivisionReader.readOcclusions(from: proxy),
                windowSafeAreaInsets: proxy.safeAreaInsets
            ))
        }
    }
}

/// Active-fold split container aligned with Apple iPhone Duo HIG: uses native
/// ArrangementView(.split) on iOS 27.1+ Duo SDK and crease-spaced HStack/VStack on Compat.
@MainActor
struct DuoAdaptiveSplitContainer<Primary: View, Secondary: View>: View {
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
        #if DUO_SDK
        if #available(iOS 27.1, *), metrics.division.isActive {
            ArrangementView {
                primary
            } secondary: {
                secondary
            }
            .arrangementViewStyle(.split)
        } else {
            fallbackSplit
        }
        #else
        fallbackSplit
        #endif
    }

    @ViewBuilder
    private var fallbackSplit: some View {
        if let secondaryFrame = metrics.secondaryFrame, !metrics.primaryFrame.isEmpty, !secondaryFrame.isEmpty {
            if metrics.mode == .halfFoldedHorizontalSplit {
                let gap = max(0, secondaryFrame.minY - metrics.primaryFrame.maxY)
                VStack(spacing: gap) {
                    primary
                        .frame(maxWidth: .infinity)
                        .frame(height: metrics.primaryFrame.height)
                    secondary
                        .frame(maxWidth: .infinity)
                        .frame(height: secondaryFrame.height)
                }
            } else {
                let gap = max(0, max(secondaryFrame.minX - metrics.primaryFrame.maxX,
                                     metrics.primaryFrame.minX - secondaryFrame.maxX))
                HStack(spacing: gap) {
                    primary
                        .frame(width: metrics.primaryFrame.width)
                        .frame(maxHeight: .infinity)
                    secondary
                        .frame(width: secondaryFrame.width)
                        .frame(maxHeight: .infinity)
                }
            }
        } else {
            primary
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
