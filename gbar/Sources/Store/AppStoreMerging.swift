import Foundation

/// Folding one poll's per-account loads into the store's merged view of the data. Split out of
/// `AppStore` to keep that file within SwiftLint's `file_length`; the results are assigned there,
/// because `sections` and `notifications` have setters scoped to it.
extension AppStore {
    /// Merge each query's per-account results into one section, preserving section order
    /// (savedQueries) and account order (accounts). An account whose query failed keeps the rows it
    /// had: a dropped connection says nothing about its PRs, and blanking them would also zero the
    /// badge and forget what CI looked like. A section appears once any account has answered for it.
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
                    if let issues = loads[account.id]?.sections[query.id] {
                        return issues.map { AccountItem(account: account, issue: $0) }
                    }
                    return previous?.items.filter { $0.account.isSameIdentity(as: account) } ?? []
                },
                kind: query.resolvedKind
            )
        }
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
}
