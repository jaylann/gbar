import Foundation

/// When `AppStore` refreshes on its own: the background poll loop, the back-off after a rate limit,
/// and the recovery after a wake or a returning network. Extracted so the main type stays within
/// SwiftLint's `file_length`; it only touches non-`private(set)` state (`pollTask`, `pollInterval`,
/// `rateLimitedUntil`, `recoveryTask`) so it lives cleanly in its own file.
extension AppStore {
    // MARK: Poll loop

    /// Start (or restart) the background poll loop. Cancels any existing loop first; a no-op
    /// when signed out or when polling is `.off`.
    func startPolling() {
        pollTask?.cancel()
        guard isSignedIn, pollInterval > 0 else {
            pollTask = nil
            return
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isSignedIn, self.pollInterval > 0 else { return }
                // `refresh()` is single-flight, so a menu-triggered or manual refresh already in
                // flight coalesces here rather than racing this poll tick. See #10.
                await self.refresh()
                // CI hydration outlives `refresh()` and can run into a limit while we sleep, so
                // look again after waking up instead of polling straight into it.
                repeat {
                    await self.sleep(.seconds(self.nextPollDelay()))
                    if Task.isCancelled { return }
                } while self.isRateLimited
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Delay before the next poll tick: the configured cadence, or a longer wait when GitHub asked
    /// us to back off past it (`rateLimitedUntil`), so we don't re-poll straight into the limit.
    func nextPollDelay(now: Date = Date()) -> TimeInterval {
        Self.pollDelay(pollInterval: pollInterval, rateLimitedUntil: rateLimitedUntil, now: now)
    }

    /// Pure delay computation (injectable inputs) so the backoff logic is unit-testable without
    /// driving the real `Task.sleep` loop.
    static func pollDelay(pollInterval: TimeInterval, rateLimitedUntil: Date?, now: Date) -> TimeInterval {
        let backoff = rateLimitedUntil.map { max(0, $0.timeIntervalSince(now)) } ?? 0
        return max(pollInterval, backoff)
    }

    // MARK: Rate-limit back-off

    /// How long to hold off when GitHub reports a limit without saying when it ends.
    nonisolated static let defaultBackOff: TimeInterval = 60

    /// Whether GitHub has asked us to hold off and that time hasn't come yet.
    var isRateLimited: Bool {
        rateLimitedUntil.map { $0 > Date() } ?? false
    }

    /// Note a limit found outside a refresh's own load, by a CI hydration wave. Recorded like one of
    /// the load's, so polling and automatic refreshes hold off and the menu says why.
    func recordRateLimit(until: Date?) {
        let end = until ?? Date().addingTimeInterval(Self.defaultBackOff)
        rateLimitedUntil = rateLimitedUntil.map { max($0, end) } ?? end
        if lastErrorMessage == nil { lastErrorMessage = AuthErrorCopy.rateLimitMessage(until: end) }
    }

    /// Refresh on the app's own initiative: the menu opened (see `refreshForOpenedMenu`), the Mac
    /// woke up, the network came back. Does nothing while GitHub is limiting us, since another round
    /// only prolongs that. The refresh button calls `refresh()` and always goes through.
    /// refresh button calls `refresh()` and always goes through.
    func refreshUnlessLimited(force: Bool = false) async {
        guard !isRateLimited else { return }
        await refresh(force: force)
    }

    /// How old the lists may be for an opening menu to show them as they are. A refresh costs one
    /// search per saved query, out of 30 a minute, and a menu gets opened and closed a lot.
    static let menuFreshness: TimeInterval = 15

    /// Refresh because the menu opened, unless the lists were loaded only just now. A load that
    /// failed doesn't count, so opening the menu again tries again.
    func refreshForOpenedMenu(now: Date = Date()) async {
        guard isSignedIn else { return }
        if let last = lastSectionPollDate, now.timeIntervalSince(last) < Self.menuFreshness { return }
        await refreshUnlessLimited()
    }

    // MARK: Wake and network recovery

    /// How long to wait for a second recovery signal before acting on the first: a wake and the
    /// network coming back arrive moments apart.
    static let recoveryDebounce: Duration = .seconds(2)

    /// The Mac woke up or the network came back (see `recoveryMonitor`). The next poll can be a
    /// quarter of an hour away and the last one may have failed, so refresh now — once, however many
    /// signals arrive together.
    func recoveryDetected() {
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            await self?.sleep(Self.recoveryDebounce)
            guard let self, !Task.isCancelled, self.isSignedIn, self.pollInterval > 0 else { return }
            // A wake often finds the network still down. Its return sends a signal of its own.
            guard self.recoveryMonitor?.isOnline == true else { return }
            // Force: a poll that started before the network was back is bound to fail, and joining
            // it would waste the signal.
            await self.refreshUnlessLimited(force: true)
        }
    }
}
