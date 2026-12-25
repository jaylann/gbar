import Foundation

/// What each tab lists right now: the store's rows after the search and the filters. The lists and
/// the keyboard both go through here, so ↑/↓ walk exactly the rows on screen.
extension MenuContentView {
    typealias ItemGroup = (section: LoadedSection, items: [AccountItem])

    func prGroups(query: String) -> [ItemGroup] {
        filteredSections(listedPRSections) {
            matchesSearch($0.item.issue, query: query) && prPredicate($0) && starredPredicate($0.item)
        }
    }

    func issueGroups(query: String) -> [ItemGroup] {
        filteredSections(listedIssueSections) {
            matchesSearch($0.item.issue, query: query) && starredPredicate($0.item)
        }
    }

    func inboxItems(query: String) -> [AccountNotification] {
        listedNotifications.filter {
            matchesSearch($0.notification, query: query)
                && inboxReason.matches($0.notification.reason)
                && (!starredOnly || store.isStarred($0))
        }
    }

    func runItems(query: String) -> [AccountActionRun] {
        store.visibleActionRuns.filter {
            matchesSearch($0, query: query) && (!starredOnly || store.isStarred($0))
        }
    }

    func releaseItems(query: String) -> [AccountRelease] {
        store.visibleReleases.filter {
            matchesSearch($0, query: query) && (!starredOnly || store.isStarred($0))
        }
    }

    // MARK: Rows by id

    /// The visible tab's rows, from top to bottom.
    var visibleRows: [MenuRowID] {
        switch selectedTab {
        case .prs: Self.rowIDs(of: prGroups(query: trimmedSearch))
        case .issues: Self.rowIDs(of: issueGroups(query: trimmedSearch))
        case .notifications: inboxItems(query: trimmedSearch).map { MenuRowID(.notifications, $0.id) }
        case .actions: runItems(query: trimmedSearch).map { MenuRowID(.actions, $0.id) }
        case .releases: releaseItems(query: trimmedSearch).map { MenuRowID(.releases, $0.id) }
        }
    }

    private static func rowIDs(of groups: [ItemGroup]) -> [MenuRowID] {
        groups.flatMap { group in group.items.map { MenuRowID(list: group.section.id, item: $0.id) } }
    }

    /// The page a row of the visible tab opens on Return.
    func pageURL(of row: MenuRowID) -> URL? {
        switch selectedTab {
        case .issues,
             .prs:
            let section = (listedPRSections + listedIssueSections).first { $0.id == row.list }
            return WebLink.parse(section?.items.first { $0.id == row.item }?.issue.htmlURL)
        case .notifications:
            return listedNotifications.first { $0.id == row.item }.flatMap { pageURL(of: $0) }
        case .actions:
            return WebLink.parse(store.visibleActionRuns.first { $0.id == row.item }?.run.htmlURL)
        case .releases:
            return WebLink.parse(store.visibleReleases.first { $0.id == row.item }?.release.htmlURL)
        }
    }

    func pageURL(of item: AccountNotification) -> URL? {
        WebLink.sanitize(item.notification.htmlURL(apiBaseURL: item.account.apiBaseURL))
    }

    // MARK: Predicates

    /// Apply a per-item predicate to each section and drop the sections left empty, keeping the
    /// remaining sections intact (routing decision: sections are never split across tabs).
    private func filteredSections(
        _ sections: [LoadedSection],
        matching predicate: ((section: LoadedSection, item: AccountItem)) -> Bool
    )
    -> [ItemGroup] {
        sections
            .map { section in (section, section.items.filter { predicate((section, $0)) }) }
            .filter { !$0.1.isEmpty }
    }

    var trimmedSearch: String {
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
}

extension MenuRowID {
    /// A row of a tab that is one flat list.
    init(_ tab: MenuTab, _ item: String) {
        self.init(list: tab.rawValue, item: item)
    }
}
