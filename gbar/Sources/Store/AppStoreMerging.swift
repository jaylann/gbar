import Foundation

/// Folding one poll's per-account loads into the store's merged view of the data. Split out of
/// `AppStore` to keep that file within SwiftLint's `file_length`; the results are assigned there,
/// because `sections` and `notifications` have setters scoped to it.
extension AppStore {
    /// Merge each query's per-account results into one section, preserving section order
    /// (savedQueries) and account order (accounts). A section is included only if at least one
    /// account returned it, mirroring the single-account behaviour of skipping a failed query.
    func mergeSections(
        _ loads: [Account.ID: AccountLoad],
        queries: [SearchQuery.Section]
    )
    -> [LoadedSection] {
        var merged: [LoadedSection] = []
        for query in queries where query.isRunnable {
            let anyReturned = accounts.contains { loads[$0.id]?.sections[query.id] != nil }
            guard anyReturned else { continue }
            var items: [AccountItem] = []
            for account in accounts {
                let issues = loads[account.id]?.sections[query.id] ?? []
                items.append(contentsOf: issues.map { AccountItem(account: account, issue: $0) })
            }
            merged.append(LoadedSection(id: query.id, title: query.title, items: items, kind: query.resolvedKind))
        }
        return merged
    }

    func mergeNotifications(_ loads: [Account.ID: AccountLoad]) -> [AccountNotification] {
        accounts.flatMap { account in
            (loads[account.id]?.notifications ?? [])
                .map { AccountNotification(account: account, notification: $0) }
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
