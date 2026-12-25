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
/// state). Sign-in prompt when signed out.
struct MenuContentView: View {
    @Bindable var store: AppStore
    /// Opens the Settings scene. Injected by `StatusItemController` because this view is hosted
    /// in an `NSPopover` (outside the SwiftUI scene graph), where `\.openSettings` isn't wired.
    let openSettings: () -> Void
    @Environment(\.openURL) private var openURL
    /// Non-private so the animation helpers in `MenuAnimations.swift` can read it.
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @AppStorage("gbar.menu.selectedTab") private var selectedTabRaw = MenuTab.prs.rawValue
    @State private var searchText = ""
    @State private var searchActive = false
    /// Filter state is `internal` (not `private`) so the chip UI in `MenuFilters.swift` can bind
    /// to it: `prFilter`/`inboxReason` are radio state, `starredOnly` the cross-tab toggle.
    @State var prFilter: PRFilter = .all
    /// Cross-tab toggle: narrow the active tab to rows on repos the viewer has starred.
    @State var starredOnly = false
    @State var inboxReason: InboxReason = .all
    @FocusState private var searchFocused: Bool
    /// Direction the last tab switch travelled, so the content transition slides the incoming
    /// tab in from the correct side. Set in `tabSelection`'s setter (see `animatedTabContent`
    /// in `MenuAnimations.swift`). Non-private so that extension can read it.
    @State var tabForward = true

    var selectedTab: MenuTab {
        MenuTab(rawValue: selectedTabRaw) ?? .prs
    }

    private var tabSelection: Binding<MenuTab> {
        Binding(
            get: { MenuTab(rawValue: selectedTabRaw) ?? .prs },
            // Record travel direction *before* the write so the content transition (driven off
            // `selectedTab` in `animatedTabContent`) reads the right side. The `@AppStorage`
            // re-render lands after this `@State` write settles, so `tabForward` is ready.
            set: { newTab in
                let all = MenuTab.allCases
                if let old = all.firstIndex(of: selectedTab), let new = all.firstIndex(of: newTab) {
                    tabForward = new >= old
                }
                selectedTabRaw = newTab.rawValue
            }
        )
    }

    var body: some View {
        PopoverContainer(width: Theme.Layout.popoverWidth, maxHeight: Theme.Layout.popoverMaxHeight) {
            VStack(alignment: .leading, spacing: 0) {
                if store.isSignedIn {
                    header
                    // Search/filters only make sense over a loaded, filterable list — keep them
                    // off the loading skeleton, the auth-expired prompt, and the empty store.
                    if showsFilters, searchActive {
                        searchRow
                    }
                    if showsFilters {
                        // Cross-fade the tab-specific chips when the tab changes (the chips
                        // themselves carry `.transition(.opacity)`), so they don't pop in.
                        chipsRow
                            .animation(Motion.respecting(reduceMotion, Motion.spring), value: selectedTab)
                    }
                    Divider()
                    animatedTabContent
                } else {
                    SignInPromptView { openSettingsWindow() }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            // Give the signed-in popover a comfortable minimum body so a short list still opens
            // tall; the sign-in prompt sizes to its content (`maxHeight` on the container caps both).
            .frame(minHeight: store.isSignedIn ? Theme.Layout.popoverMinHeight : nil)
        }
        // `refresh()` is single-flight, so opening the menu while the background poll loop is
        // mid-fetch coalesces onto that run instead of overlapping it (see AppStore.refresh, #10).
        .task { if store.isSignedIn { await store.refresh() } }
        // The search field unmounts when the list transiently empties (e.g. after mark-all-read or
        // before feeds finish loading). Reset the query so it doesn't reappear pre-populated and
        // silently filtering once data returns.
        .onChange(of: showsFilters) { _, shows in
            if !shows {
                searchActive = false
                searchText = ""
            }
        }
    }

    // MARK: Top bar

    private var header: some View {
        HStack(spacing: Theme.Spacing.sm) {
            InlineTabBar(tabs: tabItems, selection: tabSelection)
            Spacer(minLength: Theme.Spacing.sm)
            // Nudge the action icons up so their centers meet the tab labels: the tab bar
            // reserves a 2pt underline anchor below its labels, sitting lower than these
            // fixed-height icon buttons would otherwise center to.
            HStack(spacing: 0) {
                if store.accounts.count > 1 {
                    accountFilterMenu
                }
                Button { toggleSearch() } label: {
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
                Button { openSettingsWindow() } label: {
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
        .menuStyle(.borderlessButton)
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
            // Slide down from under the top bar so the field reads as "moving in".
            .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var tabItems: [InlineTabBar<MenuTab>.Tab] {
        MenuTab.allCases.map { .init(tag: $0, title: $0.title, count: badge(for: $0)) }
    }

    /// Reveal or dismiss the search field; focus it on open, clear the query on close.
    private func toggleSearch() {
        withAnimation(Motion.respecting(reduceMotion, Motion.spring)) { searchActive.toggle() }
        if searchActive {
            // The SearchField only mounts once `searchActive` flips and its slide-in transition
            // settles, so setting @FocusState synchronously here targets a field that doesn't yet
            // exist and no-ops. Defer to the next runloop tick (mirrors ApproveComposer.onAppear).
            DispatchQueue.main.async { searchFocused = true }
        } else {
            searchText = ""
        }
    }

    /// Just open the Settings scene. The activation dance an `LSUIElement` agent app
    /// needs to make that window take keyboard focus — and the demotion back to a
    /// no-Dock-icon agent on close — is owned entirely by `WindowActivator` inside
    /// `SettingsView`, so it applies however Settings is opened (this button, the
    /// sign-in prompt, or the system ⌘, shortcut).
    private func openSettingsWindow() {
        openSettings()
    }

    /// Unfiltered tab inventory: PR/issue item sums and the unread-notification count. `nil`
    /// (hidden) at zero so the tab stays quiet when it's empty.
    private func badge(for tab: MenuTab) -> Int? {
        let count: Int = switch tab {
        case .prs: store.prCount
        case .issues: store.issueCount
        case .notifications: store.unreadNotificationCount
        // Actions surfaces the actionable count (failing / running); Releases is informational.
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
    @ViewBuilder
    func tabContent(for tab: MenuTab) -> some View {
        // The Actions/Releases tabs load on their own (repo-feeds) wave — keep their skeleton up
        // until that wave finishes, independent of the section/inbox first load.
        let repoFeedTab = tab == .actions || tab == .releases
        if !store.hasLoaded || (repoFeedTab && !store.hasLoadedRepoFeeds) {
            // Fill the taller body from the top so the skeleton reads like the list it stands
            // in for, rather than a short block floating mid-popover.
            LoadingView(fillsHeight: true, reservesDisclosureGutter: tab == .prs)
                .padding(.horizontal, Theme.Spacing.sm)
                .padding(.vertical, Theme.Spacing.xs)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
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
    }

    /// The whole (account-filtered) store has no loaded results — used to decide whether an
    /// error/auth-expired state should take over the tab (only when there's nothing to keep on
    /// screen). Uses the filtered projections so scoping to an empty account still reads as
    /// caught-up rather than an error.
    private var storeIsEmpty: Bool {
        (store.prSections + store.issueSections).allSatisfy(\.items.isEmpty)
            && store.visibleNotifications.isEmpty
            && store.visibleActionRuns.isEmpty
            && store.visibleReleases.isEmpty
    }

    /// Show the search field and PR filter chips only when there's a loaded, filterable list —
    /// not during first load, an expired session, or an empty store.
    private var showsFilters: Bool {
        store.hasLoaded && !store.sessionExpired && !storeIsEmpty
    }

    private func prList(query: String) -> some View {
        let groups = filteredSections(store.prSections) {
            matchesSearch($0.item.issue, query: query) && prPredicate($0) && starredPredicate($0.item)
        }
        return tabScaffold(isEmpty: groups.isEmpty) {
            emptyState(caughtUpTitle: "No pull requests", caughtUpMessage: "Nothing needs you right now.")
        } content: {
            // Flat (not `Section`) so `LazyVStack` estimates cleanly — see the container comment
            // in `tabScaffold`. The header and its rows are plain lazy children of one `ForEach`.
            ForEach(groups, id: \.section.id) { group in
                SectionHeader(title: group.section.title, count: group.items.count)
                ForEach(group.items) { item in
                    row(item)
                }
            }
        }
    }

    private func issueList(query: String) -> some View {
        let groups = filteredSections(store.issueSections) {
            matchesSearch($0.item.issue, query: query) && starredPredicate($0.item)
        }
        return tabScaffold(isEmpty: groups.isEmpty) {
            emptyState(caughtUpTitle: "No issues", caughtUpMessage: "No issues assigned to you.")
        } content: {
            // Flat (not `Section`) so `LazyVStack` estimates cleanly — see the container comment
            // in `tabScaffold`. The header and its rows are plain lazy children of one `ForEach`.
            ForEach(groups, id: \.section.id) { group in
                SectionHeader(title: group.section.title, count: group.items.count)
                ForEach(group.items) { item in
                    row(item)
                }
            }
        }
    }

    private func notificationList(query: String) -> some View {
        let items = store.visibleNotifications.filter {
            matchesSearch($0.notification, query: query)
                && inboxReason.matches($0.notification.reason)
                && (!starredOnly || store.isStarred($0))
        }
        return VStack(spacing: 0) {
            if let message = store.inboxAccessMessage, !store.isInboxInaccessible {
                MenuBanner(message: message)
            }
            tabScaffold(isEmpty: items.isEmpty) {
                if let message = store.inboxAccessMessage, store.isInboxInaccessible {
                    EmptyStateView(title: "No inbox access", message: message, actionTitle: "Open Settings…") {
                        openSettingsWindow()
                    }
                } else {
                    emptyState(caughtUpTitle: "Inbox zero", caughtUpMessage: "Nothing unread right now.")
                }
            } content: {
                ForEach(items) { notification in
                    notificationRow(notification)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The shared per-tab frame. When the tab has rows, show them under a quiet error banner
    /// (a partial failure — or an expired session while data is still on screen — must never
    /// blank a populated tab). A full-screen auth/error state takes over only when the whole
    /// store is empty, so an unrelated tab's failure can't mask this tab's caught-up state.
    @ViewBuilder
    private func tabScaffold(
        isEmpty: Bool,
        @ViewBuilder empty: () -> some View,
        @ViewBuilder content: () -> some View
    )
    -> some View {
        if !isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if let message = store.lastErrorMessage {
                    MenuBanner(message: message)
                }
                ScrollView {
                    // Eager (not `LazyVStack`): the rows are variable-height, and `LazyVStack`
                    // estimates offscreen row heights too tall on macOS — over-reserving space, so
                    // empty gaps appear and disappear as scrolling forces re-measurement. Laying the
                    // list out eagerly measures every row exactly (no estimation), so the geometry is
                    // always right, and scrolling stays allocation-free (no row recycling). Kept
                    // deliberately free of any ambient `.animation`/row `.transition`: a filter toggle
                    // animates the diff via `withAnimation` at the chip (see MenuFilters).
                    VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                        content()
                    }
                    // A small inset so rows (and the PR disclosure chevron, which sits left of
                    // its row) don't hug the popover edge — HoverRow adds its own inner padding.
                    .padding(.horizontal, Theme.Spacing.sm)
                    .padding(.vertical, Theme.Spacing.xs)
                }
            }
        } else if storeIsEmpty, store.sessionExpired {
            reconnectState
        } else if storeIsEmpty, let message = store.lastErrorMessage {
            ErrorStateView(kind: .generic) { Task { await store.refresh() } }
                .help(message)
        } else {
            empty()
        }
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

/// Filtering predicates and row builders, split into an extension to keep the primary view
/// body within the type-length limit.
extension MenuContentView {
    // MARK: Reconnect (per-account 401 recovery)

    /// The session-expired takeover. When the expired account can reconnect in place (OAuth + a
    /// known client ID), offer a one-click device-flow "Reconnect <login>" that re-auths without
    /// leaving the popover; otherwise (a PAT, or no stored client ID) fall back to opening
    /// Settings. `reauthStatus` drives the intermediate states (user code, failure retry).
    @ViewBuilder
    private var reconnectState: some View {
        switch store.reauthStatus {
        case .idle:
            if store.canReconnect, let login = store.expiredAccount?.login {
                ErrorStateView(kind: .authExpired, retryTitle: "Reconnect \(login)") { reconnect() }
            } else {
                ErrorStateView(kind: .authExpired, retryTitle: "Open Settings") { openSettingsWindow() }
            }
        case .starting:
            ErrorStateView(kind: .authExpired, messageOverride: "Starting reconnect…")
        case let .awaitingAuthorization(code):
            ErrorStateView(
                kind: .authExpired,
                messageOverride: "Enter code \(code) in the browser, then approve gbar to reconnect."
            )
        case let .failed(message):
            ErrorStateView(kind: .authExpired, messageOverride: message, retryTitle: "Try again") { reconnect() }
        }
    }

    /// Kick off an in-place device-flow reconnect for the expired account, opening the
    /// verification URL via the environment's `openURL` (the store stays UI-framework-light and
    /// just hands back the URL).
    private func reconnect() {
        Task { await store.reconnect { url in openURL(url) } }
    }

    // MARK: Filtering

    /// Apply a per-item predicate to each section and drop the sections left empty, keeping the
    /// remaining sections intact (routing decision: sections are never split across tabs).
    private func filteredSections(
        _ sections: [LoadedSection],
        matching predicate: ((section: LoadedSection, item: AccountItem)) -> Bool
    )
    -> [(section: LoadedSection, items: [AccountItem])] {
        sections
            .map { section in (section, section.items.filter { predicate((section, $0)) }) }
            .filter { !$0.1.isEmpty }
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isFiltering: Bool {
        !trimmedSearch.isEmpty
            || starredOnly
            || (selectedTab == .prs && prFilter != .all)
            || (selectedTab == .notifications && inboxReason != .all)
    }

    /// The cross-tab Starred predicate for a PR/issue item — pass-through unless the toggle is on.
    private func starredPredicate(_ item: AccountItem) -> Bool {
        !starredOnly || store.isStarred(item)
    }

    private func matchesSearch(_ item: SearchIssue, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return item.title.localizedCaseInsensitiveContains(query)
            || item.repositorySlug.localizedCaseInsensitiveContains(query)
    }

    private func matchesSearch(_ notification: GitHubNotification, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return notification.subject.title.localizedCaseInsensitiveContains(query)
            || notification.repository.fullName.localizedCaseInsensitiveContains(query)
    }

    private func matchesSearch(_ item: AccountActionRun, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let run = item.run
        return item.repo.localizedCaseInsensitiveContains(query)
            || run.name.localizedCaseInsensitiveContains(query)
            || (run.displayTitle?.localizedCaseInsensitiveContains(query) ?? false)
            || (run.headBranch?.localizedCaseInsensitiveContains(query) ?? false)
    }

    private func matchesSearch(_ item: AccountRelease, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let release = item.release
        return item.repo.localizedCaseInsensitiveContains(query)
            || release.tagName.localizedCaseInsensitiveContains(query)
            || (release.name?.localizedCaseInsensitiveContains(query) ?? false)
    }

    private func prPredicate(_ entry: (section: LoadedSection, item: AccountItem)) -> Bool {
        switch prFilter {
        case .all: true
        case .failingCI: store.checks(for: entry.item)?.status == .failure
        case .needsReview: entry.section.id == "review-requested"
        }
    }

    // MARK: Rows

    /// A small leading account avatar shown only in the merged multi-account view, so a row's
    /// provenance is clear. Collapses to nothing when scoped to a single account.
    @ViewBuilder
    private func accountBadge(_ item: AccountItem) -> some View {
        if showsAccountBadges {
            Avatar(login: item.account.login, url: item.account.avatarImageURL, size: .small)
                .gbTooltip(item.account.login)
        }
    }

    /// Route by the item itself, not just its section: a section can contain both PRs and
    /// issues (e.g. a query without `is:pr`/`is:issue`), so PRs always get the CI disclosure +
    /// Approve/Merge and issues stay read-only — whichever tab the section is routed to.
    private func row(_ item: AccountItem) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            accountBadge(item)
            if item.issue.isPullRequest {
                PRRowItem(store: store, item: item) { url in openURL(url) }
            } else {
                issueRow(item)
            }
        }
    }

    private func issueRow(_ item: AccountItem) -> some View {
        Button {
            if let url = WebLink.parse(item.issue.htmlURL) { openURL(url) }
        } label: {
            HoverRow { IssueRow(issue: item.issue, isStarred: store.isStarred(item)) }
        }
        .buttonStyle(.plain)
    }

    /// A notification row: tap the body to open it in the browser (best-effort URL from the
    /// API subject), with a hover-revealed mark-as-read action in HoverRow's trailing slot
    /// while it's unread — the same accessory pattern the PR rows use.
    private func notificationRow(_ item: AccountNotification) -> some View {
        let notification = item.notification
        return HStack(spacing: Theme.Spacing.xs) {
            if showsAccountBadges {
                Avatar(login: item.account.login, url: item.account.avatarImageURL, size: .small)
                    .gbTooltip(item.account.login)
            }
            HoverRow(trailingAccessory: {
                if notification.unread {
                    Button {
                        Task { await store.markRead(item) }
                    } label: {
                        Image(systemName: "checkmark")
                    }
                    .buttonStyle(GBButtonStyle(variant: .icon))
                    .gbTooltip("Mark as read")
                    .accessibilityLabel("Mark as read")
                }
            }, content: {
                Button {
                    if let url = WebLink.sanitize(notification.htmlURL(apiBaseURL: item.account.apiBaseURL)) {
                        openURL(url)
                    }
                } label: {
                    NotificationRow(model: NotificationRow.Model(notification, isStarred: store.isStarred(item)))
                }
                .buttonStyle(.plain)
                // The visible mark-read button is hover-gated; keep the action reachable via
                // VoiceOver's actions rotor on the always-present row body.
                .accessibilityAction(named: "Mark as read") {
                    if notification.unread { Task { await store.markRead(item) } }
                }
            })
        }
    }
}

/// The Actions and Releases tabs — the per-repo feeds over the watchlist. Split into their own
/// extension so the primary view body stays within the type-length limit.
extension MenuContentView {
    func actionList(query: String) -> some View {
        let items = store.visibleActionRuns.filter {
            matchesSearch($0, query: query) && (!starredOnly || store.isStarred($0))
        }
        return tabScaffold(isEmpty: items.isEmpty) {
            repoFeedEmptyState(
                caughtUpTitle: "No recent runs",
                caughtUpMessage: "No workflow runs in your watched repos."
            )
        } content: {
            ForEach(items) { item in
                ActionRunRowItem(item: item, showAccountBadge: showsAccountBadges, isStarred: store.isStarred(item)) {
                    openURL($0)
                }
            }
        }
    }

    func releaseList(query: String) -> some View {
        let items = store.visibleReleases.filter {
            matchesSearch($0, query: query) && (!starredOnly || store.isStarred($0))
        }
        return tabScaffold(isEmpty: items.isEmpty) {
            repoFeedEmptyState(caughtUpTitle: "No releases yet", caughtUpMessage: "No releases in your watched repos.")
        } content: {
            ForEach(items) { item in
                ReleaseRowItem(item: item, showAccountBadge: showsAccountBadges, isStarred: store.isStarred(item)) {
                    openURL($0)
                }
            }
        }
    }

    /// Empty state for the Actions/Releases tabs. When no repos are watched, nudge the user to
    /// Settings (there's nothing to fetch) rather than showing a misleading "caught up" reward.
    private func repoFeedEmptyState(caughtUpTitle: String, caughtUpMessage: String) -> some View {
        if isFiltering {
            EmptyStateView(intent: .neutral, title: "No matches", message: "Try a different search or filter.")
        } else if store.watchlist.isEmpty {
            EmptyStateView(
                intent: .neutral,
                title: "No repos watched",
                message: "Add repos in Settings ▸ Watchlist to follow their Actions and releases.",
                actionTitle: "Open Settings…"
            ) { openSettingsWindow() }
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
