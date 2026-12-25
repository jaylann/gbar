import XCTest
@testable import gbar

/// Records register/unregister calls and lets a test stub the reported state (and force a
/// failure), so the store's login-item logic is exercised without touching `SMAppService`.
@MainActor
final class SpyLaunchAtLogin: LaunchAtLoginManaging {
    var isEnabled = false
    var requiresApproval = false
    var errorToThrow: Error?
    private(set) var setCalls: [Bool] = []
    private(set) var openSettingsCalls = 0

    func setEnabled(_ enabled: Bool) throws {
        setCalls.append(enabled)
        if let errorToThrow { throw errorToThrow }
        isEnabled = enabled
    }

    func openLoginItemsSettings() {
        openSettingsCalls += 1
    }
}

@MainActor
final class AppStoreLaunchAtLoginTests: XCTestCase {
    private struct Boom: Error {}

    private func makeStore() throws -> AppStore {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        return AppStore(apiBaseURL: url, accounts: [], makeAPI: { _, _ in FakeGitHubAPI() })
    }

    func testSetLaunchAtLoginRegistersAndMirrors() throws {
        let store = try makeStore()
        let spy = SpyLaunchAtLogin()
        store.launchAtLogin = spy

        store.setLaunchAtLogin(true)

        XCTAssertEqual(spy.setCalls, [true])
        XCTAssertTrue(spy.isEnabled)
        XCTAssertTrue(store.launchAtLoginEnabled)
    }

    func testSetLaunchAtLoginUnregisters() throws {
        let store = try makeStore()
        let spy = SpyLaunchAtLogin()
        spy.isEnabled = true
        store.launchAtLogin = spy
        store.launchAtLoginEnabled = true

        store.setLaunchAtLogin(false)

        XCTAssertEqual(spy.setCalls, [false])
        XCTAssertFalse(spy.isEnabled)
        XCTAssertFalse(store.launchAtLoginEnabled)
    }

    /// A failed registration must leave the mirror at the OS's actual state, not the requested
    /// one, so the toggle snaps back instead of lying.
    func testSetLaunchAtLoginFailureResyncsToActualState() throws {
        let store = try makeStore()
        let spy = SpyLaunchAtLogin()
        spy.errorToThrow = Boom()
        store.launchAtLogin = spy

        store.setLaunchAtLogin(true)

        XCTAssertEqual(spy.setCalls, [true])
        XCTAssertFalse(spy.isEnabled) // setEnabled threw before flipping it
        XCTAssertFalse(store.launchAtLoginEnabled)
    }

    /// A failed *unregister* must leave the mirror `true` — the case where re-syncing to the OS's
    /// actual state prevents the toggle from lying that gbar was removed.
    func testUnregisterFailureKeepsMirrorEnabled() throws {
        let store = try makeStore()
        let spy = SpyLaunchAtLogin()
        spy.isEnabled = true
        spy.errorToThrow = Boom()
        store.launchAtLogin = spy
        store.launchAtLoginEnabled = true

        store.setLaunchAtLogin(false)

        XCTAssertEqual(spy.setCalls, [false])
        XCTAssertTrue(spy.isEnabled) // unregister threw, so it's still enabled
        XCTAssertTrue(store.launchAtLoginEnabled)
        XCTAssertEqual(spy.openSettingsCalls, 0)
    }

    /// When enabling is blocked because the item needs manual approval, the mirror stays off and
    /// the user is sent to Login Items rather than left with a silently-reverted toggle.
    func testEnableRequiringApprovalOpensLoginItems() throws {
        let store = try makeStore()
        let spy = SpyLaunchAtLogin()
        spy.errorToThrow = Boom() // register can't clear .requiresApproval
        spy.requiresApproval = true
        store.launchAtLogin = spy

        store.setLaunchAtLogin(true)

        XCTAssertFalse(store.launchAtLoginEnabled)
        XCTAssertEqual(spy.openSettingsCalls, 1)
    }

    // MARK: The reason next to the toggle

    func testAFailedChangeSaysWhy() throws {
        struct Refused: LocalizedError {
            var errorDescription: String? {
                "Operation not permitted"
            }
        }
        for (wasOn, word) in [(false, " on"), (true, " off")] {
            let store = try makeStore()
            let spy = SpyLaunchAtLogin()
            spy.isEnabled = wasOn
            spy.errorToThrow = Refused()
            store.launchAtLogin = spy
            store.refreshLaunchAtLoginStatus()

            store.setLaunchAtLogin(!wasOn)

            let message = try XCTUnwrap(store.launchAtLoginError)
            XCTAssertTrue(message.contains(word), message)
            XCTAssertTrue(message.contains("Operation not permitted"), message)
        }
    }

    func testABlockedLoginItemPointsAtSystemSettings() throws {
        let store = try makeStore()
        let spy = SpyLaunchAtLogin()
        spy.errorToThrow = Boom()
        spy.requiresApproval = true
        store.launchAtLogin = spy

        store.setLaunchAtLogin(true)

        XCTAssertEqual(store.launchAtLoginError?.contains("Login Items"), true)
    }

    /// The reason goes once a later try works, or once the user has flipped it in System Settings.
    func testTheReasonGoesOnceItWorked() throws {
        let store = try makeStore()
        let spy = SpyLaunchAtLogin()
        spy.errorToThrow = Boom()
        store.launchAtLogin = spy
        store.setLaunchAtLogin(true)
        XCTAssertNotNil(store.launchAtLoginError)

        store.refreshLaunchAtLoginStatus()
        XCTAssertNotNil(store.launchAtLoginError, "still off, so the reason still holds")

        spy.isEnabled = true
        store.refreshLaunchAtLoginStatus()
        XCTAssertNil(store.launchAtLoginError)

        store.setLaunchAtLogin(false)
        XCTAssertNotNil(store.launchAtLoginError)
        spy.errorToThrow = nil
        store.setLaunchAtLogin(false)
        XCTAssertNil(store.launchAtLoginError)
    }

    func testRefreshMirrorsServiceStatus() throws {
        let store = try makeStore()
        let spy = SpyLaunchAtLogin()
        spy.isEnabled = true
        store.launchAtLogin = spy

        store.refreshLaunchAtLoginStatus()

        XCTAssertTrue(store.launchAtLoginEnabled)
    }

    /// Without an injected service (tests/previews) both entry points are inert.
    func testNoServiceIsNoOp() throws {
        let store = try makeStore()

        store.setLaunchAtLogin(true)
        store.refreshLaunchAtLoginStatus()

        XCTAssertFalse(store.launchAtLoginEnabled)
    }
}
