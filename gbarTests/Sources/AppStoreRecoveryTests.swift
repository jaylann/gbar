import XCTest
@testable import gbar

/// Reports wakes and network changes on demand.
@MainActor
final class SpyRecoveryMonitor: RecoveryMonitoring {
    var isOnline = true
    var onRecovery: (() -> Void)?
}

/// Refreshing after a wake or a returning network.
@MainActor
final class AppStoreRecoveryTests: XCTestCase {
    /// A signed-in store with a wired spy and polling set to a minute. The loop itself is stopped,
    /// so every counted search comes from a recovery.
    private func makeStore(api: FakeGitHubAPI, signedIn: Bool = true) throws -> (AppStore, SpyRecoveryMonitor) {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let account = Account(login: "octocat", avatarURL: nil, kind: .oauth, apiBaseURL: url)
        let store = AppStore(apiBaseURL: url, accounts: signedIn ? [account] : [], makeAPI: { [api] _, _ in api })
        store.pollInterval = PollInterval.m1.rawValue
        store.stopPolling()
        store.sleep = { _ in }
        let spy = SpyRecoveryMonitor()
        store.recoveryMonitor = spy
        return (store, spy)
    }

    private let oneWave = SearchQuery.defaults.count

    func testWakeRefreshes() async throws {
        let fake = FakeGitHubAPI()
        let (store, spy) = try makeStore(api: fake)

        spy.onRecovery?()
        await store.recoveryTask?.value

        XCTAssertEqual(fake.recorder.searchCount, oneWave)
    }

    func testWakeAndNetworkTogetherRefreshOnce() async throws {
        let fake = FakeGitHubAPI()
        let (store, spy) = try makeStore(api: fake)

        spy.onRecovery?()
        let first = store.recoveryTask
        spy.onRecovery?()
        await first?.value
        await store.recoveryTask?.value

        XCTAssertEqual(fake.recorder.searchCount, oneWave)
    }

    /// Right after a wake Wi-Fi is usually still down. The network's own signal follows.
    func testNothingHappensWhileStillOffline() async throws {
        let fake = FakeGitHubAPI()
        let (store, spy) = try makeStore(api: fake)
        spy.isOnline = false

        spy.onRecovery?()
        await store.recoveryTask?.value

        XCTAssertEqual(fake.recorder.searchCount, 0)
    }

    func testNothingHappensWithPollingOff() async throws {
        let fake = FakeGitHubAPI()
        let (store, spy) = try makeStore(api: fake)
        store.pollInterval = PollInterval.off.rawValue

        spy.onRecovery?()
        await store.recoveryTask?.value

        XCTAssertEqual(fake.recorder.searchCount, 0)
    }

    func testNothingHappensSignedOut() async throws {
        let fake = FakeGitHubAPI()
        let (store, spy) = try makeStore(api: fake, signedIn: false)

        spy.onRecovery?()
        await store.recoveryTask?.value

        XCTAssertEqual(fake.recorder.searchCount, 0)
        XCTAssertFalse(store.hasLoaded)
    }

    func testNothingHappensWhileRateLimited() async throws {
        let fake = FakeGitHubAPI()
        let (store, spy) = try makeStore(api: fake)
        store.rateLimitedUntil = Date().addingTimeInterval(300)

        spy.onRecovery?()
        await store.recoveryTask?.value

        XCTAssertEqual(fake.recorder.searchCount, 0)
    }

    /// A poll that started while the network was down is going to fail. Waiting for it would throw
    /// the signal away.
    func testRecoveryReplacesARunningRefresh() async throws {
        let fake = FakeGitHubAPI()
        let (store, spy) = try makeStore(api: fake)
        store.refreshTask = Task { try? await Task.sleep(for: .seconds(3600)) } // ends only when cancelled

        spy.onRecovery?()
        await store.recoveryTask?.value

        XCTAssertEqual(fake.recorder.searchCount, oneWave)
    }

    // MARK: - Live monitor

    /// `NWPathMonitor` reports the current state once at start. That is not a recovery.
    func testFirstPathReportIsNotARecovery() {
        let monitor = RecoveryMonitor()
        var signals = 0
        monitor.onRecovery = { signals += 1 }

        monitor.pathChanged(isOnline: true)

        XCTAssertEqual(signals, 0)
        XCTAssertTrue(monitor.isOnline)
    }

    func testOnlyComingBackOnlineIsARecovery() {
        let monitor = RecoveryMonitor()
        var signals = 0
        monitor.onRecovery = { signals += 1 }

        monitor.pathChanged(isOnline: false)
        XCTAssertFalse(monitor.isOnline)
        XCTAssertEqual(signals, 0)

        monitor.pathChanged(isOnline: true)
        monitor.pathChanged(isOnline: true) // e.g. switching from Wi-Fi to Ethernet
        XCTAssertEqual(signals, 1)
    }
}
