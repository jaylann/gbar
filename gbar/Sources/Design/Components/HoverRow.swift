import SwiftUI

/// The workhorse list-row container. Every PR/issue/notification/check row and every
/// tappable menu item composes from it, so hover + keyboard-focus feedback is defined
/// once. Fills `Surface.rowHover` under the pointer and `Surface.selection` + a focus
/// ring when keyboard-focused. The highlight only fades (`Motion.hover`); the spring is
/// reserved for the accessory, which moves. Motion respects Reduce Motion.
struct HoverRow<Accessory: View, Content: View>: View {
    /// Driven by keyboard navigation (↑/↓). When true the row reads as "selected".
    var isFocused = false
    /// Optional trailing controls (e.g. quick-action buttons) revealed on hover/focus. They
    /// live in the layout flow, so the row content shrinks to make room rather than being
    /// overlaid — the trailing metadata slides aside as the accessory morphs in.
    private let trailingAccessory: () -> Accessory
    private let content: () -> Content

    init(
        isFocused: Bool = false,
        @ViewBuilder trailingAccessory: @escaping () -> Accessory,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isFocused = isFocused
        self.trailingAccessory = trailingAccessory
        self.content = content
    }

    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Reveal the accessory under the pointer or when keyboard-focused, so it's reachable
    /// without a mouse.
    private var accessoryVisible: Bool {
        isHovering || isFocused
    }

    var body: some View {
        HStack(spacing: 0) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
            if hasAccessory, accessoryVisible {
                trailingAccessory()
                    // Cap the accessory's *layout* height to the row's content area so revealing
                    // 28pt icon buttons never grows a compact row (they overflow the cap by a
                    // couple of invisible points instead of pushing the list down).
                        .frame(maxHeight: Theme.Layout.rowMinHeight - Theme.Layout.rowVerticalPadding * 2)
                        .padding(.leading, Theme.Spacing.sm)
                        // Travels its own width, in step with the content making room. The shorter
                        // `Motion.reveal` drift would put it on top of the trailing details first.
                        .transition(Motion.transition(
                            reduceMotion, .move(edge: .trailing).combined(with: .opacity)
                        ))
            }
        }
        .animation(Motion.moving(reduceMotion, Motion.spring), value: accessoryVisible)
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Layout.rowVerticalPadding)
        .frame(minHeight: Theme.Layout.rowMinHeight, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { RowHighlight(isFocused: isFocused, isHovering: isHovering) }
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
        .onHover { isHovering = $0 }
        // A list closing a gap can slide this row under the pointer. Grouped, the row travels as
        // one piece; otherwise its parts would follow the hover animations above instead.
        .geometryGroup()
    }

    /// Skip the accessory slot entirely for the `EmptyView` convenience init, so plain rows
    /// never reserve space or jitter on hover.
    private var hasAccessory: Bool {
        Accessory.self != EmptyView.self
    }
}

/// The fill and focus ring behind a row. Separate from `HoverRow` for a row that shows its inline
/// controls instead: the keyboard selection has to stay visible on it.
struct RowHighlight: View {
    let isFocused: Bool
    var isHovering = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
            .fill(fill)
            .strokeBorder(isFocused ? Surface.focusRing : .clear, lineWidth: 1)
            .animation(Motion.respecting(reduceMotion, Motion.hover), value: isHovering)
            .animation(Motion.respecting(reduceMotion, Motion.hover), value: isFocused)
    }

    private var fill: Color {
        if isFocused { return Surface.selection }
        return isHovering ? Surface.rowHover : .clear
    }
}

extension HoverRow where Accessory == EmptyView {
    /// Convenience for rows without a trailing accessory, so existing `HoverRow { content }`
    /// call sites keep compiling unchanged.
    init(isFocused: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.init(isFocused: isFocused, trailingAccessory: { EmptyView() }, content: content)
    }
}

#if DEBUG
#Preview("HoverRow") {
    VStack(spacing: 2) {
        HoverRow { Text("Default row — hover me").font(Theme.Typography.rowTitle) }
        HoverRow(isFocused: true) {
            Text("Keyboard-focused row").font(Theme.Typography.rowTitle)
        }
        HoverRow { Text("Another row").font(Theme.Typography.rowTitle) }
    }
    .padding(Theme.Spacing.sm)
    .frame(width: 380)
}
#endif
