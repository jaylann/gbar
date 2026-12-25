import SwiftUI

/// The top-level domains the menu switches between. PRs and Issues are both
/// `/search/issues`-driven (saved-query sections routed by `LoadedSection.kind`);
/// Notifications is its own data source.
enum MenuTab: String, CaseIterable {
    case prs
    case issues
    case notifications
    case actions
    case releases

    var title: String {
        switch self {
        case .prs: "PRs"
        case .issues: "Issues"
        case .notifications: "Inbox"
        case .actions: "CI"
        case .releases: "Releases"
        }
    }
}

/// The status-item popover, built on the design system: a consolidated top bar — inline
/// top-level tabs on the left, a search toggle, refresh, and a Settings gear on
/// the right — with a search field that slides in on demand and PR filter chips on the PRs tab.
/// Below it, the active tab's sections (or its own first-load skeleton / caught-up / error
/// state), and a status strip along the bottom when something is wrong. Sign-in prompt when
/// signed out. The keyboard side is in `MenuKeyboard.swift`.
struct MenuContentView: View {
    @Bindable var store: AppStore
    /// Opens the Settings window. Injected by `StatusItemController` because this view is hosted
    /// in an `NSPopover` (outside the SwiftUI scene graph), where `\.openWindow` isn't wired.
    let openSettings: () -> Void
    /// Closes the popover, which only its owner can do. For Esc.
    var closeMenu: () -> Void = {}
    /// Brings the key presses while the popover is open.
    var keys = MenuKeyMonitor()
    @Environment(\.openURL) var openURL
    /// Non-private so the animation helpers in `MenuAnimations.swift` can read it.
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @AppStorage("gbar.menu.selectedTab") var selectedTabRaw = MenuTab.prs.rawValue
    @State var searchText = ""
    @State private var searchActive = false
    /// Filter state is `internal` (not `private`) so the chip UI in `MenuFilters.swift` can bind
    /// to it: `prFilter`/`inboxReason` are radio state, `starredOnly` the cross-tab toggle.
    @State var prFilter: PRFilter = .all
    /// Cross-tab toggle: narrow the active tab to rows on repos the viewer has starred.
    @State var starredOnly = false
    @State var inboxReason: InboxReason = .all
    @FocusState var searchFocused: Bool
    /// The row ↑/↓ have moved to. Hovering another row doesn't change it.
    @State var selection: MenuRowID?
    @State var rowControls = OpenRowControls()
    /// Rows kept listed while an action on them runs, so they can leave with an animation.
    /// Non-private because `holdingRows` in `MenuAnimations.swift` manages it. Must stay a value
    /// in `@State`: that is what ties a row's removal to the `withAnimation` releasing it.
    @State var heldRows = HeldRows()
    /// How much of the list's end the status strip covers.
    @State private var stripHeight: CGFloat = 0

    var selectedTab: MenuTab {
        MenuTab(rawValue: selectedTabRaw) ?? .prs
    }

    private var tabSelection: Binding<MenuTab> {
        Binding(get: { selectedTab }, set: { selectedTabRaw = $0.rawValue })
    }

    var body: some View {
        withKeyboard(panel)
            .onChange(of: showsFilters) { _, shows in
                // The search field unmounts when the list transiently empties (e.g. after mark-all-read
                // or before feeds finish loading). Reset the query so it doesn't reappear pre-populated
                // and silently filtering once data returns.
                if !shows {
                    searchActive = false
                    searchText = ""
                }
            }
            // Refreshing is single-flight, so opening the menu while the background poll loop is
            // mid-fetch coalesces onto that run instead of overlapping it (see AppStore.refresh, #10).
            // While GitHub is limiting us it doesn't refresh at all; the button still does.
            .task { if store.isSignedIn { await store.refreshUnlessLimited() } }
    }

    private var panel: some View {
        PopoverContainer(width: Theme.Layout.popoverWidth, maxHeight: Theme.Layout.popoverMaxHeight) {
            VStack(alignment: .leading, spacing: 0) {
                if store.isSignedIn {
                    header
                    // Search/filters only make sense over a loaded, filterable list — keep them
                    // off the loading skeleton, the auth-expired prompt, and the empty store.
                    if isSearching {
                        searchRow
                    }
                    if showsFilters {
                        // Cross-fade the tab-specific chips when the tab changes (the chips
                        // themselves carry `.transition(.opacity)`), so they don't pop in.
                        chipsRow
                            .animation(Motion.moving(reduceMotion, Motion.spring), value: selectedTab)
                    }
                    Divider()
                    animatedTabContent
                        .overlay(alignment: .bottom) { statusStrip }
                } else {
                    SignInPromptView(openSettings: openSettings)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            // Give the signed-in popover a comfortable minimum body so a short list still opens
            // tall; the sign-in prompt sizes to its content (`maxHeight` on the container caps both).
            .frame(minHeight: store.isSignedIn ? Theme.Layout.popoverMinHeight : nil)
        }
    }

    // MARK: Top bar

    private var header: some View {
        HStack(spacing: 0) {
            InlineTabBar(tabs: tabItems, selection: tabSelection)
            Spacer(minLength: Theme.Spacing.sm)
            // Nudge the action icons up so their centers meet the tab labels: the tab bar
            // reserves a 2pt underline anchor below its labels, sitting lower than these
            // fixed-height icon buttons would otherwise center to.
            HStack(spacing: 0) {
                if store.accounts.count > 1 {
                    accountFilterMenu
                }
                Button { searchActive ? closeSearch() : openSearch() } label: {
                    Image(systemName: searchActive ? "xmark" : "magnifyingglass")
                }
                .buttonStyle(GBButtonStyle(variant: .icon))
                .disabled(!showsFilters)
                .gbTooltip(searchActive ? "Close search" : "Search", edge: .bottom)
                Button {
                    Task { await store.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(GBButtonStyle(variant: .icon, isLoading: store.isRefreshing))
                .disabled(store.isRefreshing || !store.isSignedIn)
                .gbTooltip("Refresh", edge: .bottom)
                Button(action: openSettings) {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(GBButtonStyle(variant: .icon))
                .gbTooltip("Settings", edge: .bottom)
            }
            .offset(y: -3)
        }
        .padding(.leading, Theme.Spacing.md)
        .padding(.trailing, Theme.Spacing.sm)
        .padding(.vertical, Theme.Spacing.sm)
    }

    /// Header control that scopes every tab to All accounts or one account. Client-side over
    /// already-fetched data, so switching is instant (no refetch). Only shown with >1 account.
    private var accountFilterMenu: some View {
        Menu {
            Button { store.accountFilter = nil } label: {
                Label("All accounts", systemImage: store.accountFilter == nil ? "checkmark" : "person.2")
            }
            Divider()
            ForEach(store.accounts) { account in
                Button { store.accountFilter = account.id } label: {
                    if store.accountFilter == account.id {
                        Label(account.login, systemImage: "checkmark")
                    } else {
                        Text(account.login)
                    }
                }
            }
        } label: {
            if let filter = store.accountFilter,
               let account = store.accounts.first(where: { $0.id == filter })
            {
                Avatar(login: account.login, url: account.avatarImageURL, size: .small)
            } else {
                Image(systemName: "person.2")
            }
        }
        // Not `.borderlessButton`: it reduces the label to its text and image, which left the bare
        // initial of the avatar (white on white in light mode).
        .menuStyle(.button)
        .buttonStyle(GBButtonStyle(variant: .icon))
        .menuIndicator(.hidden)
        .fixedSize()
        .gbTooltip("Filter by account", edge: .bottom)
        .accessibilityLabel("Filter by account")
    }

    /// Show a per-row account avatar only when results span multiple accounts and none is
    /// selected — so provenance is clear in the merged view, but not redundant when scoped.
    private var showsAccountBadges: Bool {
        store.accountFilter == nil && store.accounts.count > 1
    }

    private var searchRow: some View {
        SearchField(placeholder: searchPlaceholder, text: $searchText, focus: $searchFocused)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.bottom, Theme.Spacing.sm)
            // Drift down from under the top bar so the field reads as "moving in".
            .transition(Motion.reveal(reduceMotion, from: .top))
    }

    private var tabItems: [InlineTabBar<MenuTab>.Tab] {
        MenuTab.allCases.map { .init(tag: $0, title: $0.title, count: badge(for: $0)) }
    }

    var isSearching: Bool {
        showsFilters && searchActive
    }

    /// Reveal the search field, or just go back to it when it is already there.
    func openSearch() {
        guard showsFilters else { return }
        withAnimation(Motion.moving(reduceMotion, Motion.spring)) { searchActive = true }
        // The SearchField only mounts once `searchActive` flips and its slide-in transition
        // settles, so setting @FocusState synchronously here targets a field that doesn't yet
        // exist and no-ops. Defer to the next runloop tick (mirrors ApproveComposer.onAppear).
        DispatchQueue.main.async { searchFocused = true }
    }

    func closeSearch() {
        withAnimation(Motion.moving(reduceMotion, Motion.spring)) { searchActive = false }
        searchText = ""
    }

    /// Unfiltered tab inventory: PR/issue item sums and the unread-notification count. `nil`
    /// (hidden) at zero so the tab stays quiet when it's empty.
    private func badge(for tab: MenuTab) -> Int? {
        let count: Int = switch tab {
        case .prs: store.prCount
        case .issues: store.issueCount
        case .notifications: store.unreadNotificationCount
        // CI surfaces the actionable count (failing / running); Releases is informational.
        case .actions: store.actionRunsAttentionCount
        case .releases: 0
        }
        return count > 0 ? count : nil
    }

    private var searchPlaceholder: String {
        switch selectedTab {
        case .prs: "Filter pull requests"
        case .issues: "Filter issues"
        case .notifications: "Filter inbox"
        case .actions: "Filter runs"
        case .releases: "Filter releases"
        }
    }

    // MARK: Per-tab content

    /// The body for a specific tab. Parameterized by `tab` (not `selectedTab`) so
    /// `animatedTabContent` can keep every visited tab's body alive in a pager and slide between
    /// them — rather than rebuilding the whole eager list on each switch (the navigation hitch on a
    /// busy PR tab). Non-private so `animatedTabContent` (MenuAnimations.swift) can reach it.
    func tabContent(for tab: MenuTab) -> some View {
        // The CI/Releases tabs load on their own (repo-feeds) wave — keep their skeleton up
        // until that wave finishes, independent of the section/inbox first load.
        let repoFeedTab = tab == .actions || tab == .releases
        let isLoading = !store.hasLoaded || (repoFeedTab && !store.hasLoadedRepoFeeds)
        return ZStack(alignment: .top) {
            if isLoading {
                // Fill the taller body from the top so the skeleton reads like the list it stands
                // in for, rather than a short block floating mid-popover.
                LoadingView(fillsHeight: true, reservesDisclosureGutter: tab == .prs)
                    .padding(.horizontal, Theme.Spacing.sm)
                    .padding(.vertical, Theme.Spacing.xs)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                loadedContent(for: tab)
            }
        }
        // Cross-fades skeleton and list. Not an ambient list animation: the value flips once per
        // first load, and later refreshes leave it alone.
        .animation(Motion.respecting(reduceMotion, Motion.fade), value: isLoading)
    }

    @ViewBuilder
    private func loadedContent(for tab: MenuTab) -> some View {
        // Only the visible tab filters against the live query; hidden tabs (kept alive by the
        // keep-alive pager, #61) get an empty query so their `matchesSearch` short-circuits and
        // their row identities stay stable across keystrokes — no wasted scans on 4/5 tabs (#62).
        let query = tab == selectedTab ? trimmedSearch : ""
        switch tab {
        case .prs: prList(query: query)
        case .issues: issueList(query: query)
        case .notifications: notificationList(query: query)
        case .actions: actionList(query: query)
        case .releases: releaseList(query: query)
        }
    }

    /// The whole (account-filtered) store has no loaded results — used to decide whether an
    /// error/auth-expired state should take over the tab (only when there's nothing to keep on
    /// screen). Uses the filtered projections so scoping to an empty account still reads as
    /// caught-up rather than an error, and counts a row that is just leaving, so the filters don't
    /// go before it does.
    private var storeIsEmpty: Bool {
        (listedPRSections + listedIssueSections).allSatisfy(\.items.isEmpty)
            && listedNotifications.isEmpty
            && store.visibleActionRuns.isEmpty
            && store.visibleReleases.isEmpty
    }

    /// Show the search field and PR filter chips only when there's a loaded, filterable list —
    /// not during first load or over an empty store. An expired session doesn't matter: its rows,
    /// and those of every other account, are still there to filter.
    private var showsFilters: Bool {
        store.hasLoaded && !storeIsEmpty
    }

    private func prList(query: String) -> some View {
        sectionList(prGroups(query: query), in: .prs) {
            emptyState(caughtUpTitle: "No pull requests", caughtUpMessage: "Nothing needs you right now.")
        }
    }

    private func issueList(query: String) -> some View {
        sectionList(issueGroups(query: query), in: .issues) {
            emptyState(caughtUpTitle: "No issues", caughtUpMessage: "No issues assigned to you.")
        }
    }

    private func sectionList(
        _ groups: [ItemGroup],
        in tab: MenuTab,
        @ViewBuilder empty: () -> some View
    )
    -> some View {
        let first = groups.first.flatMap { group in
            group.items.first.map { MenuRowID(list: group.section.id, item: $0.id) }
        }
        return tabScaffold(firstRow: first, empty: empty) {
            ForEach(groups, id: \.section.id) { group in
                SectionHeader(title: group.section.title, count: group.items.count)
                ForEach(group.items) { item in
                    let id = MenuRowID(list: group.section.id, item: item.id)
                    row(item, id: id, in: tab).id(id)
                }
            }
        }
    }

    private func notificationList(query: String) -> some View {
        let items = inboxItems(query: query)
        return VStack(spacing: 0) {
            if let message = store.inboxAccessMessage, !store.isInboxInaccessible {
                MenuBanner(message: message)
            }
            tabScaffold(firstRow: items.first.map { MenuRowID(.notifications, $0.id) }) {
                if let message = store.inboxAccessMessage, store.isInboxInaccessible {
                    EmptyStateView(
                        title: "No inbox access", message: message, actionTitle: "Open Settings…", action: openSettings
                    )
                } else {
                    emptyState(caughtUpTitle: "Inbox zero", caughtUpMessage: "Nothing unread right now.")
                }
            } content: {
                ForEach(items) { notification in
                    let id = MenuRowID(.notifications, notification.id)
                    notificationRow(notification, isSelected: selection == id).id(id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// What surrounds the rows of a tab: the scrolling list, the states in its place, and the status
/// strip. Split into an extension to keep the primary view body within the type-length limit.
extension MenuContentView {
    /// The shared per-tab frame: the tab's rows, or its empty state when there is no `firstRow`. A
    /// full-screen auth/error state takes over only when the whole store is empty, so an unrelated
    /// tab's failure can't mask this tab's caught-up state. Otherwise the `statusStrip` reports it: a
    /// partial failure must never blank a populated tab, nor pass for "all clear" on an empty one.
    @ViewBuilder
    private func tabScaffold(
        firstRow: MenuRowID?,
        @ViewBuilder empty: () -> some View,
        @ViewBuilder content: () -> some View
    )
    -> some View {
        if storeIsEmpty, store.sessionExpired || store.reauthStatus != .idle {
            ReconnectState(store: store, openSettings: openSettings)
        } else if storeIsEmpty, let message = store.lastErrorMessage {
            ErrorStateView(kind: store.errorKind, messageOverride: message) { Task { await store.refresh() } }
        } else if let firstRow {
            list(firstRow: firstRow, rows: content())
        } else {
            empty()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func list(firstRow: MenuRowID, rows: some View) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Eager (not `LazyVStack`): the rows are variable-height, and `LazyVStack`
                // estimates offscreen row heights too tall on macOS — over-reserving space,
                // so empty gaps appear and disappear as scrolling forces re-measurement.
                // Laying the list out eagerly measures every row exactly (no estimation), so
                // the geometry is always right, and scrolling stays allocation-free (no row
                // recycling). Kept deliberately free of any ambient `.animation`/row
                // `.transition`: a filter toggle animates the diff via `withAnimation` at the
                // chip (see MenuFilters).
                //
                // The small inset keeps rows (and the PR disclosure chevron, which sits left of
                // its row) off the popover edge — HoverRow adds its own inner padding.
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) { rows }
                    .padding(.horizontal, Theme.Spacing.sm)
                    .id(Self.listTop)
            }
            // The same inset above and below, plus room to scroll the last rows out from under the
            // strip. Safe area rather than padding, so scrolling to a row keeps it clear of both.
            .safeAreaPadding(EdgeInsets(
                top: Theme.Spacing.xs, leading: 0, bottom: Theme.Spacing.xs + stripHeight, trailing: 0
            ))
            .onChange(of: selection) { _, selected in
                guard let selected else { return }
                // The first row brings its section header into view too.
                if selected == firstRow {
                    proxy.scrollTo(Self.listTop, anchor: .top)
                } else {
                    proxy.scrollTo(selected)
                }
            }
        }
    }

    private static let listTop = "top"

    /// Errors and an expired session, over the end of the list. Above the list it would push the rows
    /// down whenever a background refresh fails or recovers, right under the pointer.
    private var statusStrip: some View {
        StatusBanner(store: store, isHidden: !store.hasLoaded || showsTakeover, openSettings: openSettings)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { stripHeight = $0 }
    }

    /// With nothing to keep on screen, an error or an expired session fills the tab instead.
    private var showsTakeover: Bool {
        storeIsEmpty && (store.sessionExpired || store.reauthStatus != .idle || store.lastErrorMessage != nil)
    }

    /// The active tab's empty state: a "no matches" nudge while a search/filter is narrowing,
    /// or the reassuring caught-up reward when the tab is genuinely clear.
    private func emptyState(caughtUpTitle: String, caughtUpMessage: String) -> EmptyStateView {
        if isFiltering {
            EmptyStateView(intent: .neutral, title: "No matches", message: "Try a different search or filter.")
        } else {
            EmptyStateView(intent: .caughtUp, title: caughtUpTitle, message: caughtUpMessage)
        }
    }
}

/// Row builders, split into an extension to keep the primary view body within the type-length limit.
extension MenuContentView {
    /// Route by the item itself, not just its section: a section can contain both PRs and
    /// issues (e.g. a query without `is:pr`/`is:issue`), so PRs always get the CI disclosure +
    /// Approve/Merge and issues stay read-only — whichever tab the section is routed to.
    private func row(_ item: AccountItem, id: MenuRowID, in tab: MenuTab) -> some View {
        AccountRow(account: item.account, showsBadge: showsAccountBadges) {
            if item.issue.isPullRequest {
                PRRowItem(
                    store: store,
                    item: item,
                    rowID: id,
                    isSelected: selection == id,
                    isTabVisible: tab == selectedTab,
                    rowControls: rowControls,
                    holdInList: { action in await holdingRows([item.id], during: action) },
                    openURL: { url in openURL(url) }
                )
            } else {
                issueRow(item, isSelected: selection == id)
            }
        }
        .opacity(heldRows.fading.contains(item.id) ? 0 : 1)
    }

    private func issueRow(_ item: AccountItem, isSelected: Bool) -> some View {
        Button {
            if let url = WebLink.parse(item.issue.htmlURL) { openURL(url) }
        } label: {
            HoverRow(isFocused: isSelected) { IssueRow(issue: item.issue, isStarred: store.isStarred(item)) }
        }
        .buttonStyle(.plain)
    }

    /// A notification row: tap the body to open it in the browser (best-effort URL from the
    /// API subject), with a hover-revealed mark-as-read action in HoverRow's trailing slot
    /// while it's unread — the same accessory pattern the PR rows use.
    private func notificationRow(_ item: AccountNotification, isSelected: Bool) -> some View {
        let notification = item.notification
        return AccountRow(account: item.account, showsBadge: showsAccountBadges) {
            HoverRow(
                isFocused: isSelected,
                trailingAccessory: {
                    if notification.unread {
                        Button {
                            markRead(item)
                        } label: {
                            Image(systemName: "checkmark")
                        }
                        .buttonStyle(GBButtonStyle(variant: .icon))
                        .gbTooltip("Mark as read")
                        .accessibilityLabel("Mark as read")
                    }
                },
                content: {
                    Button {
                        if let url = pageURL(of: item) { openURL(url) }
                    } label: {
                        NotificationRow(model: NotificationRow.Model(notification, isStarred: store.isStarred(item)))
                    }
                    .buttonStyle(.plain)
                    // The visible mark-read button is hover-gated; keep the action reachable via
                    // VoiceOver's actions rotor on the always-present row body.
                    .accessibilityAction(named: "Mark as read") {
                        if notification.unread { markRead(item) }
                    }
                }
            )
        }
        .opacity(heldRows.fading.contains(item.id) ? 0 : 1)
    }

    private func markRead(_ item: AccountNotification) {
        Task { await holdingRows([item.id]) { await store.markRead(item) } }
    }
}

/// The CI and Releases tabs — the per-repo feeds over the watchlist. Split into their own
/// extension so the primary view body stays within the type-length limit.
extension MenuContentView {
    func actionList(query: String) -> some View {
        let items = runItems(query: query)
        return tabScaffold(firstRow: items.first.map { MenuRowID(.actions, $0.id) }) {
            repoFeedEmptyState(
                caughtUpTitle: "No recent runs",
                caughtUpMessage: "No workflow runs in your watched repos."
            )
        } content: {
            ForEach(items) { item in
                let id = MenuRowID(.actions, item.id)
                ActionRunRowItem(
                    item: item,
                    showAccountBadge: showsAccountBadges,
                    isStarred: store.isStarred(item),
                    isSelected: selection == id
                ) { openURL($0) }
                    .id(id)
            }
        }
    }

    func releaseList(query: String) -> some View {
        let items = releaseItems(query: query)
        return tabScaffold(firstRow: items.first.map { MenuRowID(.releases, $0.id) }) {
            repoFeedEmptyState(caughtUpTitle: "No releases yet", caughtUpMessage: "No releases in your watched repos.")
        } content: {
            ForEach(items) { item in
                let id = MenuRowID(.releases, item.id)
                ReleaseRowItem(
                    item: item,
                    showAccountBadge: showsAccountBadges,
                    isStarred: store.isStarred(item),
                    isSelected: selection == id
                ) { openURL($0) }
                    .id(id)
            }
        }
    }

    /// Empty state for the CI/Releases tabs. When no repos are watched, nudge the user to
    /// Settings (there's nothing to fetch) rather than showing a misleading "caught up" reward.
    private func repoFeedEmptyState(caughtUpTitle: String, caughtUpMessage: String) -> some View {
        if isFiltering {
            EmptyStateView(intent: .neutral, title: "No matches", message: "Try a different search or filter.")
        } else if store.watchlist.isEmpty {
            EmptyStateView(
                intent: .neutral,
                title: "No repos watched",
                message: "Add repos in Settings ▸ Watchlist to follow their CI runs and releases.",
                actionTitle: "Open Settings…",
                action: openSettings
            )
        } else {
            EmptyStateView(intent: .caughtUp, title: caughtUpTitle, message: caughtUpMessage)
        }
    }
}

#if DEBUG
#Preview("Menu — signed out") {
    MenuContentView(store: AppStore()) {}
}
#endif
