import SwiftUI

/// Hover tooltips styled on the design tokens, used instead of the native macOS help tag, which
/// doesn't match the popover's look and can't be themed. Two halves:
///
/// - `gbTooltip` / `gbTruncationTooltip` on a control wait out the dwell and then publish what to
///   say and where the control is.
/// - `gbTooltipHost()` on the window's root view draws it. Drawn at the control itself, a tooltip
///   near an edge was cut off by the popover and one on the first row by the list's scroll view;
///   the host sits above both and keeps it inside its own bounds.
private struct TooltipModifier: ViewModifier {
    let text: String
    let edge: VerticalEdge
    /// Set for text that explains itself unless it is cut off: the font it is drawn in.
    var truncatedFont: Font?

    /// Dwell before showing, so tooltips don't flicker as the pointer sweeps across controls.
    private static let dwell = Duration.milliseconds(500)

    @State private var isHovering = false
    @State private var isVisible = false
    @State private var dwellTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                isHovering = hovering
                dwellTask?.cancel()
                if hovering {
                    dwellTask = Task { @MainActor in
                        try? await Task.sleep(for: Self.dwell)
                        guard !Task.isCancelled, isHovering else { return }
                        isVisible = true
                    }
                } else {
                    isVisible = false
                }
            }
            .overlay { if isVisible { anchor } }
            // Don't let a pending dwell fire after the row scrolls away or the tab switches.
            .onDisappear {
                dwellTask?.cancel()
                isVisible = false
            }
    }

    /// Whether the text is truncated is only worked out here, once the pointer has rested on it,
    /// so a long list pays nothing for it: if the full text fits the width it got, the empty
    /// first choice wins and nothing is published.
    @ViewBuilder
    private var anchor: some View {
        if let truncatedFont {
            ViewThatFits(in: .horizontal) {
                Text(text).font(truncatedFont).lineLimit(1).hidden()
                publisher
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        } else {
            publisher.allowsHitTesting(false)
        }
    }

    private var publisher: some View {
        Color.clear.anchorPreference(key: TooltipKey.self, value: .bounds) { bounds in
            Tooltip(text: text, edge: edge, bounds: bounds)
        }
    }
}

/// The tooltip to show right now. At most one control is hovered, so the first one found wins.
private struct Tooltip {
    let text: String
    let edge: VerticalEdge
    let bounds: Anchor<CGRect>
}

private struct TooltipKey: PreferenceKey {
    static var defaultValue: Tooltip? {
        nil
    }

    static func reduce(value: inout Tooltip?, nextValue: () -> Tooltip?) {
        value = value ?? nextValue()
    }
}

/// Places its one subview above or below `target`, centered on it, but never outside the bounds.
struct TooltipLayout: Layout {
    let target: CGRect
    let edge: VerticalEdge

    static let gap: CGFloat = 4
    static let margin: CGFloat = Theme.Spacing.xs
    static let maxWidth: CGFloat = 340

    func sizeThatFits(proposal: ProposedViewSize, subviews _: Subviews, cache _: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let available = ProposedViewSize(width: min(Self.maxWidth, bounds.width - Self.margin * 2), height: nil)
        for subview in subviews {
            let origin = Self.origin(of: subview.sizeThatFits(available), target: target, edge: edge, in: bounds.size)
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: available
            )
        }
    }

    /// The top-left corner for a tooltip of `size`: on the preferred side of `target` if it fits
    /// there, else on the other one, and pushed in from the leading/trailing edge as needed.
    static func origin(of size: CGSize, target: CGRect, edge: VerticalEdge, in container: CGSize) -> CGPoint {
        let above = target.minY - gap - size.height
        let below = target.maxY + gap
        let fitsAbove = above >= margin
        let fitsBelow = below + size.height <= container.height - margin
        let goesAbove = edge == .top ? (fitsAbove || !fitsBelow) : (!fitsBelow && fitsAbove)
        let rightmost = container.width - margin - size.width
        return CGPoint(
            x: max(margin, min(target.midX - size.width / 2, rightmost)),
            y: goesAbove ? above : below
        )
    }
}

private struct TooltipHost: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(TooltipKey.self) { tooltip in
            GeometryReader { proxy in
                ZStack {
                    if let tooltip {
                        TooltipLayout(target: proxy[tooltip.bounds], edge: tooltip.edge) { label(tooltip.text) }
                            .transition(.opacity)
                    }
                }
                .animation(Motion.respecting(reduceMotion, Motion.fade), value: tooltip?.text)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typography.caption)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Theme.Spacing.sm)
            .padding(.vertical, 3)
            .background(Surface.canvas, in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous).strokeBorder(Surface.hairline))
            .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
    }
}

extension View {
    /// Show a styled tooltip after a ~0.5s hover dwell — the in-popover replacement for
    /// `.help`. `edge` picks which side it floats to (use `.bottom` near the popover top). Needs
    /// a `gbTooltipHost()` further up.
    func gbTooltip(_ text: String, edge: VerticalEdge = .top) -> some View {
        modifier(TooltipModifier(text: text, edge: edge))
    }

    /// The full `text` as a tooltip, only while the one-line `Text` this is applied to (drawn in
    /// `font`) is too narrow to show all of it.
    func gbTruncationTooltip(_ text: String, font: Font) -> some View {
        modifier(TooltipModifier(text: text, edge: .top, truncatedFont: font))
    }

    /// Draws the tooltips of everything inside. Apply once, to the root view of a window.
    func gbTooltipHost() -> some View {
        modifier(TooltipHost())
    }
}

#if DEBUG
#Preview("Tooltip") {
    HStack(spacing: Theme.Spacing.xl) {
        Button {} label: { Image(systemName: "checkmark") }
            .buttonStyle(GBButtonStyle(variant: .secondary))
            .gbTooltip("Approve")
        Button {} label: { Image(systemName: "arrow.clockwise") }
            .buttonStyle(GBButtonStyle(variant: .icon))
            .gbTooltip("Refresh", edge: .bottom)
        Text("A title that is much too long for the width it gets")
            .font(Theme.Typography.rowTitle)
            .lineLimit(1)
            .gbTruncationTooltip(
                "A title that is much too long for the width it gets", font: Theme.Typography.rowTitle
            )
            .frame(width: 120)
    }
    .padding(Theme.Spacing.xl)
    .gbTooltipHost()
}
#endif
