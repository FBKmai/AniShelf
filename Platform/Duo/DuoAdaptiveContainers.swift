import SwiftUI

@MainActor
struct DuoGeometryReaderView<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.layoutDirection) private var layoutDirection
    private let avoidsObstructions: Bool
    private let content: @MainActor (DuoLayoutMetrics) -> Content

    init(avoidsObstructions: Bool = false,
         @ViewBuilder content: @escaping @MainActor (DuoLayoutMetrics) -> Content) {
        self.avoidsObstructions = avoidsObstructions
        self.content = content
    }

    var body: some View {
        GeometryReader { proxy in
            // SwiftUI already applies the tab, navigation and keyboard safe areas.
            // Pane padding reserves only local hardware obstructions; adding the
            // keyboard inset again can push the search field behind the navigation bar.
            let occlusions = DuoDivisionReader.readOcclusions(from: proxy)
            let resolved = DuoLayoutPolicy.resolve(
                size: proxy.size,
                isRegularWidth: horizontalSizeClass == .regular,
                division: DuoDivisionReader.read(from: proxy),
                layoutDirection: layoutDirection,
                occlusionInsets: avoidsObstructions
                    ? DuoDivisionReader.occlusionInsets(for: occlusions, in: proxy.size, layoutDirection: layoutDirection)
                    : EdgeInsets()
            )
            content(resolved.withEnvironment(
                occlusions: occlusions,
                windowSafeAreaInsets: proxy.safeAreaInsets
            ))
        }
    }
}

/// Native arrangement for physical folds; exact local frames for Compat and flat compact-width tabs.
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
        if #available(iOS 27.1, *), metrics.division.isActive, metrics.secondaryFrame != nil {
            ArrangementView {
                primary
            } secondary: {
                secondary
            }
            .arrangementViewStyle(.split)
            .padding(metrics.safeAreaInsets)
        } else {
            fallbackSplit
        }
        #else
        fallbackSplit
        #endif
    }

    @ViewBuilder
    private var fallbackSplit: some View {
        if metrics.secondaryFrame != nil {
            CreaseAvoidingSplitContainer(metrics: metrics) { primary } secondary: { secondary }
        } else {
            primary.inDuoPane(metrics.primaryFrame, metrics: metrics)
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

private struct DuoPaneModifier: ViewModifier {
    @Environment(\.layoutDirection) private var layoutDirection
    let frame: CGRect
    let metrics: DuoLayoutMetrics

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(metrics.insets(for: frame, layoutDirection: layoutDirection))
    }
}

extension View {
    func inDuoPane(_ frame: CGRect, metrics: DuoLayoutMetrics) -> some View {
        modifier(DuoPaneModifier(frame: frame, metrics: metrics))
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
