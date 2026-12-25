import SwiftUI

/// The popover's transition wiring — the tab-body swap and rows leaving a list after an action —
/// split out of `MenuContentView` to keep that file within the file-length limit.
extension MenuContentView {
    /// Every tab's body in the shared soft-switch pager, which keeps them all alive.
    var animatedTabContent: some View {
        TabPager(tabs: MenuTab.allCases, selection: selectedTab) { tab in
            tabContent(for: tab)
        }
    }

    // MARK: Rows leaving after an action

    /// The store's lists plus the rows still held for a running action. The menu lists these
    /// instead of the store's own, so a row leaves when it is released, not when it is dropped.
    var listedPRSections: [LoadedSection] {
        heldRows.restoring(store.prSections, isInScope: isInScope)
    }

    var listedIssueSections: [LoadedSection] {
        heldRows.restoring(store.issueSections, isInScope: isInScope)
    }

    var listedNotifications: [AccountNotification] {
        heldRows.restoring(store.visibleNotifications, isInScope: isInScope)
    }

    private func isInScope(_ account: Account) -> Bool {
        store.accounts.contains { $0.id == account.id } && (store.accountFilter ?? account.id) == account.id
    }

    /// Run an action that makes the store drop these rows, and let them fade out and the gap close
    /// once it returns. Rows the store still has afterwards (the action failed) stay as they are.
    /// The animation belongs to this one release, so a background refresh never triggers it.
    func holdingRows(_ ids: Set<String>, during action: @MainActor () async -> Void) async {
        heldRows.hold(
            ids, sections: listedPRSections + listedIssueSections, notifications: listedNotifications
        )
        await action()
        guard reduceMotion else {
            withAnimation(Motion.fade) { heldRows.release(ids) }
            return
        }
        // Fade in place first, then close the gap without moving anything.
        let loaded = Set(store.sections.flatMap(\.items).map(\.id) + store.notifications.map(\.id))
        withAnimation(Motion.respecting(true, Motion.fade)) { heldRows.fade(ids.subtracting(loaded)) }
        try? await Task.sleep(for: Motion.reducedFade)
        heldRows.release(ids)
    }
}
