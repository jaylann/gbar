import SwiftUI

/// The soft content switch under an `InlineTabBar`, shared by the popover and Settings: the old
/// page fades out while the new one fades in, both drifting `Motion.slideDistance` in the
/// direction of travel. Under Reduce Motion it is a plain fade.
///
/// Every page stays alive. Giving the selected page a fresh identity instead (`.id(selection)`)
/// rebuilds its whole eager list on each switch, which hitched on a busy PR tab (#61); here a
/// switch only changes the opacity and offset of bodies that already exist. Pages that are not
/// selected are disabled, take no hits and are hidden from accessibility: nothing on them may react
/// while something else is on screen. A page can tell from `\.isEnabled` whether it is the selected one.
struct TabPager<Tag: Hashable, Page: View>: View {
    /// In tab-bar order, which decides the side a page drifts in from.
    let tabs: [Tag]
    let selection: Tag
    @ViewBuilder let page: (Tag) -> Page

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            ForEach(tabs, id: \.self) { tab in
                let isSelected = tab == selection
                page(tab)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // The leaving page is gone in half the time, so two lists of text are never
                    // readable on top of each other.
                    .animation(Motion.respecting(reduceMotion, isSelected ? Motion.tabSwitch : Motion.tabLeave)) {
                        $0.opacity(isSelected ? 1 : 0)
                    }
                    .offset(x: Self.restingOffset(of: tab, selection: selection, in: tabs, reduceMotion: reduceMotion))
                    // Takes its controls out of the Tab key's reach, which the next two don't.
                    .disabled(!isSelected)
                    .allowsHitTesting(isSelected)
                    .accessibilityHidden(!isSelected)
                    // Hidden pages rest almost exactly under the selected one, so keep it on top.
                    .zIndex(isSelected ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        // Driven by the value because the popover's `@AppStorage`-backed selection can't carry a
        // `withAnimation` transaction.
        .animation(Motion.respecting(reduceMotion, Motion.tabSwitch), value: selection)
    }

    /// Where a page waits: in place when selected (or under Reduce Motion), otherwise a short
    /// drift to the side it is ordered on, however many tabs away it is.
    static func restingOffset(of tab: Tag, selection: Tag, in tabs: [Tag], reduceMotion: Bool) -> CGFloat {
        guard tab != selection,
              let index = tabs.firstIndex(of: tab), let selected = tabs.firstIndex(of: selection)
        else { return 0 }
        return Motion.offset(reduceMotion, index > selected ? Motion.slideDistance : -Motion.slideDistance)
    }
}

#if DEBUG
private struct TabPagerPreview: View {
    @State private var selection = "one"
    private let tabs = ["one", "two", "three"]
    var body: some View {
        VStack(alignment: .leading) {
            InlineTabBar(tabs: tabs.map { .init(tag: $0, title: $0) }, selection: $selection)
            TabPager(tabs: tabs, selection: selection) { Text("Page \($0)") }
        }
        .padding(Theme.Spacing.lg)
        .frame(width: 320, height: 160)
    }
}

#Preview("TabPager") { TabPagerPreview() }
#endif
