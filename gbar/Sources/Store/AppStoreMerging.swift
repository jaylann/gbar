import Foundation

/// Folding one poll's per-account loads into the store's merged view of the data. Split out of
/// `AppStore` to keep that file within SwiftLint's `file_length`; the results are assigned there,
/// because `sections` and `notifications` have setters scoped to it.
extension AppStore {
    /// Merge each query's per-account results into one section, preserving section order
    /// (savedQueries) and account order (accounts). An account whose query failed keeps the rows it
    /// had: a dropped connection says nothing about its PRs, and blanking them would also zero the
    /// badge and forget what CI looked like. The same goes for the rows an incomplete answer leaves
    /// out. A section appears once any account has answered for it.
    func mergeSections(
        _ loads: [Account.ID: AccountLoad],
        queries: [SearchQuery.Section]
    )
    -> [LoadedSection] {
        queries.filter(\.isRunnable).compactMap { query in
            // Matching the text too: an edited query keeps its id, but not its answers.
            let previous = sections.first { $0.id == query.id && $0.query == query.query }
            let hasAnswer = accounts.contains { loads[$0.id]?.sections[query.id] != nil }
            guard hasAnswer || previous != nil else { return nil }
            return LoadedSection(
                id: query.id,
                title: query.title,
                query: query.query,
                items: accounts.flatMap { account -> [AccountItem] in
                    let answer = loads[account.id]?.sections[query.id]
                    let fresh = answer?.items.map { AccountItem(account: account, issue: $0) }
                    if let fresh, answer?.isIncomplete == false { return fresh }
                    let kept = (previous?.items ?? [])
                        .filter { $0.account.isSameIdentity(as: account) }
                        .map { AccountItem(account: $0.account, issue: $0.issue, isCarriedOver: true) }
                    return fresh.map { Self.filling($0, from: kept) } ?? kept
                },
                kind: query.resolvedKind
            )
        }
    }

    /// Put the rows that an incomplete answer leaves out back in: newest first like the answer
    /// itself, and no more than a complete one could hold, so they can't pile up while a search
    /// keeps timing out.
    private static func filling(_ fresh: [AccountItem], from kept: [AccountItem]) -> [AccountItem] {
        let listed = Set(fresh.map(\.id))
        func activity(_ item: AccountItem) -> Date {
            item.issue.updatedAt ?? item.issue.createdAt
        }
        let rows = fresh + kept.filter { !listed.contains($0.id) }
        return Array(rows.sorted { activity($0) > activity($1) }.prefix(GitHubClient.searchPageSize))
    }

    /// Merge the inboxes in account order. A failed fetch keeps the account's threads, like
    /// `mergeSections`; a refused one drops them, since this token won't get to see them again.
    func mergeNotifications(_ loads: [Account.ID: AccountLoad]) -> [AccountNotification] {
        accounts.flatMap { account -> [AccountNotification] in
            guard let load = loads[account.id], load.notificationsSucceeded || load.inboxForbidden else {
                return notifications.filter { $0.account.isSameIdentity(as: account) }
            }
            return load.notifications.map { AccountNotification(account: account, notification: $0) }
        }
    }

    /// Record what this poll learned about each inbox: when the listed threads were requested, and
    /// whether the token may read them at all. A fetch that merely failed changes neither.
    func mergeInboxAccess(_ loads: [Account.ID: AccountLoad]) {
        for account in accounts {
            guard let load = loads[account.id] else { continue }
            if load.inboxForbidden {
                inboxInaccessibleAccounts.insert(account.id)
            } else if load.notificationsSucceeded {
                inboxInaccessibleAccounts.remove(account.id)
                inboxFetchedAt[account.id] = load.notificationsFetchedAt
            }
        }
    }

    /// Record whose search results leave organizations out. One answer that does is enough to say
    /// so. The all-clear needs every query's answer, because which organizations a search reaches
    /// depends on its text.
    func mergeSSOLimits(_ loads: [Account.ID: AccountLoad], queries: [SearchQuery.Section]) {
        for account in accounts {
            guard let load = loads[account.id] else { continue }
            if load.sections.values.contains(where: \.hidesOrganizations) {
                ssoLimitedAccounts.insert(account.id)
            } else if queries.filter(\.isRunnable).allSatisfy({ load.sections[$0.id] != nil }) {
                ssoLimitedAccounts.remove(account.id)
            }
        }
    }
}
