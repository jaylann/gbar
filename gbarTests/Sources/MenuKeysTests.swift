import AppKit
import XCTest
@testable import gbar

/// The menu's keyboard rules: what a key press means, where the selection goes, what Esc closes.
@MainActor
final class MenuKeysTests: XCTestCase {
    private func command(
        _ key: MenuKeyPress.Key,
        _ modifiers: NSEvent.ModifierFlags = [],
        typingIn target: MenuCommand.TypingTarget = .nothing
    )
    -> MenuCommand? {
        MenuCommand(MenuKeyPress(key: key, modifiers: modifiers), typingIn: target)
    }

    // MARK: Commands

    func testListKeysWorkInTheListAndWhileSearching() {
        for target in [MenuCommand.TypingTarget.nothing, .search] {
            XCTAssertEqual(command(.up, typingIn: target), .select(.up))
            XCTAssertEqual(command(.down, typingIn: target), .select(.down))
            XCTAssertEqual(command(.enter, typingIn: target), .openSelection)
        }
    }

    func testTheApprovalCommentKeepsItsKeys() {
        for key in [MenuKeyPress.Key.up, .down, .enter, .character("r"), .digit(1)] {
            XCTAssertNil(command(key, typingIn: .comment), "\(key)")
        }
        XCTAssertEqual(command(.escape, typingIn: .comment), .closeTopmost)
    }

    func testShortcuts() {
        for target in [MenuCommand.TypingTarget.nothing, .search, .comment] {
            for (index, tab) in MenuTab.allCases.enumerated() {
                XCTAssertEqual(command(.digit(index + 1), .command, typingIn: target), .show(tab))
            }
            XCTAssertEqual(command(.character("f"), .command, typingIn: target), .search)
            XCTAssertEqual(command(.character("r"), .command, typingIn: target), .refresh)
            XCTAssertEqual(command(.character(","), .command, typingIn: target), .settings)
        }
    }

    /// Text editing and the system keep every other combination.
    func testOtherCombinationsAreLeftAlone() {
        XCTAssertNil(command(.down, .shift))
        XCTAssertNil(command(.enter, .command))
        XCTAssertNil(command(.character("f")))
        XCTAssertNil(command(.character("f"), [.command, .shift]))
        XCTAssertNil(command(.character("c"), .command))
        XCTAssertNil(command(.digit(1)))
    }

    /// A held Return must not open the page again and again, nor a held Esc close everything.
    func testOnlyWalkingThroughTheRowsRepeats() {
        XCTAssertTrue(MenuCommand.select(.down).repeats)
        for command in [MenuCommand.openSelection, .closeTopmost, .show(.prs), .search, .refresh, .settings] {
            XCTAssertFalse(command.repeats, "\(command)")
        }
    }

    // MARK: Real events

    private func press(
        _ code: UInt16,
        _ characters: String,
        ignoringModifiers: String? = nil,
        _ flags: NSEvent.ModifierFlags = []
    ) throws
    -> MenuKeyPress {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: ignoringModifiers ?? characters,
            isARepeat: false, keyCode: code
        ))
        return MenuKeyPress(event)
    }

    /// Arrow keys carry two flags of their own, and Caps Lock may be on.
    func testFlagsThatDontMatterAreDropped() throws {
        XCTAssertEqual(try press(125, "\u{F701}", [.function, .numericPad]), MenuKeyPress(key: .down))
        XCTAssertEqual(try press(36, "\r", .capsLock), MenuKeyPress(key: .enter))
        XCTAssertEqual(
            try press(3, "F", [.command, .capsLock]),
            MenuKeyPress(key: .character("f"), modifiers: .command)
        )
    }

    /// On a French layout the 1 key types "&" and on a Russian one the F key types "а".
    func testShortcutsWorkOnOtherLayouts() throws {
        XCTAssertEqual(try press(18, "&", .command), MenuKeyPress(key: .digit(1), modifiers: .command))
        XCTAssertEqual(
            try press(3, "f", ignoringModifiers: "а", .command),
            MenuKeyPress(key: .character("f"), modifiers: .command)
        )
    }

    // MARK: Selection

    private func rows(_ items: String...) -> [MenuRowID] {
        items.map { MenuRowID(list: "list", item: $0) }
    }

    private func row(_ item: String) -> MenuRowID {
        MenuRowID(list: "list", item: item)
    }

    func testSelectionWalksAndStopsAtTheEnds() {
        let list = rows("a", "b", "c")
        XCTAssertEqual(RowSelection.next(from: nil, .down, in: list), row("a"))
        XCTAssertEqual(RowSelection.next(from: nil, .up, in: list), row("c"))
        XCTAssertEqual(RowSelection.next(from: row("a"), .down, in: list), row("b"))
        XCTAssertEqual(RowSelection.next(from: row("c"), .down, in: list), row("c"))
        XCTAssertEqual(RowSelection.next(from: row("a"), .up, in: list), row("a"))
        XCTAssertNil(RowSelection.next(from: row("a"), .down, in: []))
    }

    /// The same PR in two sections is two rows. With the bare item id, ↓ would jump back to the first.
    func testAPRListedTwiceDoesNotTrapTheSelection() {
        let list = [
            MenuRowID(list: "review-requested", item: "1"),
            MenuRowID(list: "assigned", item: "1"),
            MenuRowID(list: "assigned", item: "2"),
        ]
        var selected: MenuRowID?
        for expected in list {
            selected = RowSelection.next(from: selected, .down, in: list)
            XCTAssertEqual(selected, expected)
        }
    }

    func testARefreshKeepsTheSelectedRow() {
        XCTAssertEqual(
            RowSelection.surviving(row("b"), from: rows("a", "b"), to: rows("new", "a", "b")), row("b")
        )
    }

    func testAVanishedRowFallsToItsNeighbour() {
        let old = rows("a", "b", "c", "d")
        XCTAssertEqual(RowSelection.surviving(row("b"), from: old, to: rows("a", "c", "d")), row("c"))
        XCTAssertEqual(RowSelection.surviving(row("b"), from: old, to: rows("a", "d")), row("d"))
        XCTAssertEqual(RowSelection.surviving(row("d"), from: old, to: rows("a", "b")), row("b"))
        XCTAssertNil(RowSelection.surviving(row("b"), from: old, to: []))
        XCTAssertNil(RowSelection.surviving(row("b"), from: old, to: rows("x")))
        XCTAssertNil(RowSelection.surviving(nil, from: old, to: old))
    }

    // MARK: Esc

    func testEscClosesOneThingAtATime() {
        XCTAssertEqual(MenuLayer.topmost(rowControlsOpen: true, searchOpen: true), .rowControls)
        XCTAssertEqual(MenuLayer.topmost(rowControlsOpen: false, searchOpen: true), .search)
        XCTAssertEqual(MenuLayer.topmost(rowControlsOpen: false, searchOpen: false), .menu)
    }

    func testEscClosesTheNewestControlsOnScreen() {
        let controls = OpenRowControls()
        var closed: [String] = []
        for item in ["a", "b", "hidden"] {
            controls.opened(row(item), close: {
                closed.append(item)
                controls.closed(self.row(item))
            }, menuClosed: {})
        }
        let onScreen = Set(rows("a", "b", "c"))
        XCTAssertTrue(controls.isOpen(in: onScreen))
        controls.closeNewest(in: onScreen)
        controls.closeNewest(in: onScreen)
        XCTAssertEqual(closed, ["b", "a"])
        XCTAssertFalse(controls.isOpen(in: onScreen), "a row on another tab doesn't count")
    }

    // MARK: Closing the menu

    /// Rows on the other tabs too, and a row may close its controls while it is being told.
    func testEveryRowHearsThatTheMenuClosed() {
        let controls = OpenRowControls()
        var told: [String] = []
        for item in ["a", "b", "hidden"] {
            controls.opened(row(item), close: {}, menuClosed: {
                told.append(item)
                controls.closed(self.row(item))
            })
        }
        controls.menuClosed()
        controls.menuClosed()
        XCTAssertEqual(told, ["a", "b", "hidden"])
    }

    /// Opening stops whatever ran before, which must not count as another closing: an error that came
    /// in while the menu was closed would go unseen.
    func testTheMonitorReportsEachClosingOnce() {
        let monitor = MenuKeyMonitor()
        var closings = 0
        monitor.onClose = { closings += 1 }
        let window = NSWindow()
        monitor.start(in: window)
        XCTAssertTrue(monitor.isRunning)
        XCTAssertEqual(closings, 0)
        monitor.stop()
        monitor.stop()
        XCTAssertFalse(monitor.isRunning)
        XCTAssertEqual(closings, 1)
    }

    // MARK: Double-clicks

    func testOnlyTheRestOfADoubleClickIsIgnored() {
        var guardian = ClickGuard()
        XCTAssertTrue(guardian.accepts(at: 10, doubleClick: 0.5), "nothing has opened yet")
        guardian.controlsOpened(at: 10)
        XCTAssertFalse(guardian.accepts(at: 10.2, doubleClick: 0.5))
        XCTAssertFalse(guardian.accepts(at: 10.49, doubleClick: 0.5))
        XCTAssertTrue(guardian.accepts(at: 10.5, doubleClick: 0.5))
        guardian.controlsOpened(at: 20)
        XCTAssertFalse(guardian.accepts(at: 20.1, doubleClick: 0.5), "each opening starts anew")
    }
}
