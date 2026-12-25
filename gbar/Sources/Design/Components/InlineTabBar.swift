import SwiftUI

/// A clean, inline top-level tab bar: the top-level tabs in one row, thin separators
/// between them, the selected label in the accent color with a sliding underline. The
/// underline is one shape shared across tabs via `matchedGeometryEffect`, so it glides
/// (and resizes) to the tapped tab with a spring; under Reduce Motion it fades from one tab to
/// the other instead. Counts ride quietly beside each label and roll when they change.
struct InlineTabBar<Tag: Hashable>: View {
    struct Tab: Identifiable {
        let tag: Tag
        let title: String
        var count: Int?
        var id: Tag {
            tag
        }
    }

    let tabs: [Tab]
    @Binding var selection: Tag

    @Namespace private var underline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: Self.tabSpacing) {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                if index > 0 {
                    Rectangle()
                        .fill(Surface.hairline)
                        .frame(width: 1, height: 10)
                        // Center on the labels, not on label + underline.
                        .padding(.bottom, Self.underlineGap + Self.underlineHeight)
                }
                tabButton(tab)
            }
        }
        // One persistent underline that snaps (isSource: false) to whichever tab's anchor
        // matches `selection`. Because it's a single view whose target frame changes, it
        // slides and resizes between tabs instead of fading out-and-in. Reduce Motion wants
        // exactly that fade, so there each selection gets its own underline.
        .overlay(alignment: .bottomLeading) {
            Capsule()
                .fill(Theme.Palette.accentGlyph)
                .frame(height: Self.underlineHeight)
                .matchedGeometryEffect(id: selection, in: underline, isSource: false)
                .id(reduceMotion ? selection : nil)
                .transition(.opacity)
        }
        // Drive the slide off the value: the @AppStorage-backed binding won't carry a
        // withAnimation transaction reliably, but this animates whenever `selection` changes.
        .animation(Motion.respecting(reduceMotion, Motion.spring), value: selection)
    }

    /// Tight enough that five tabs with three-digit counts fit beside the popover's four
    /// header buttons.
    private static var tabSpacing: CGFloat {
        6
    }

    private static var underlineGap: CGFloat {
        5
    }

    private static var underlineHeight: CGFloat {
        2
    }

    private func tabButton(_ tab: Tab) -> some View {
        let selected = tab.tag == selection
        return Button {
            selection = tab.tag
        } label: {
            VStack(spacing: Self.underlineGap) {
                // Render the visible label at the current weight, but always reserve the
                // *semibold* width via a hidden twin behind it (ZStack sizes to its widest
                // child). Otherwise selecting a tab swaps regular→semibold and the wider text
                // reflows the whole row ("wiggle").
                ZStack {
                    label(tab, weight: .semibold).hidden()
                    label(tab, weight: selected ? .semibold : .regular)
                        .foregroundStyle(selected ? Theme.Palette.accentText : .secondary)
                }
                .lineLimit(1)

                // Invisible per-tab anchor: gives the shared underline a frame (this tab's
                // label width × 2pt) to match. Also reserves the row height so labels hold still.
                Color.clear
                    .frame(height: Self.underlineHeight)
                    .matchedGeometryEffect(id: tab.tag, in: underline, isSource: true)
            }
            // Every tab is exactly as wide as its label: labels never wrap, and the (greedy) anchor
            // can't claim spare width, which would leave gaps around short tabs.
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Mark the active tab for VoiceOver — selection is otherwise only colour + underline.
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// The tab's title + optional count at a given weight. Used twice per tab: a hidden
    /// semibold twin to reserve width, and the visible copy at the selection-driven weight.
    private func label(_ tab: Tab, weight: Font.Weight) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            Text(tab.title)
            if let count = tab.count {
                Text("\(count)")
                    .monospacedDigit()
                    .contentTransition(Motion.counting(reduceMotion))
                    .animation(Motion.respecting(reduceMotion, Motion.fade), value: count)
            }
        }
        .font(Theme.Typography.rowTitle.weight(weight))
    }
}

#if DEBUG
private struct InlineTabBarPreview: View {
    @State private var selection = "prs"
    var body: some View {
        InlineTabBar(
            tabs: [
                .init(tag: "prs", title: "PRs", count: 86),
                .init(tag: "issues", title: "Issues", count: 28),
                .init(tag: "inbox", title: "Inbox", count: 50),
            ],
            selection: $selection
        )
        .padding(Theme.Spacing.lg)
        .frame(width: 420)
    }
}

#Preview("InlineTabBar") { InlineTabBarPreview() }
#endif
