import AppKit
import SwiftUI
import XCTest
@testable import gbar

/// Editing a saved query: what is typed stays a draft until the user is done with it, and reaches
/// the store by every way out of the editor.
@MainActor
final class QueryEditorTests: XCTestCase {
    private func makeStore() throws -> AppStore {
        let url = try XCTUnwrap(URL(string: "https://api.github.com"))
        let store = AppStore(apiBaseURL: url, accounts: [], makeAPI: { _, _ in FakeGitHubAPI() })
        store.savedQueries = ["one", "two"].map {
            SearchQuery.Section(id: $0, title: $0, query: "is:open", kind: nil)
        }
        return store
    }

    /// Type into a field of the open draft, the way a text field does.
    private func type(_ text: String, into editor: QueryEditor) throws {
        try editor.binding(\.query, of: XCTUnwrap(editor.draft)).wrappedValue = text
    }

    // MARK: - Draft and commit

    func testTypingDoesNotTouchTheStoredQuery() throws {
        let store = try makeStore()
        let editor = QueryEditor(store: store)
        editor.open("one")

        try type("is:op", into: editor)

        XCTAssertEqual(store.savedQueries[0].query, "is:open")
        XCTAssertEqual(editor.draft?.query, "is:op")
    }

    func testDoneSavesAndCollapses() throws {
        let store = try makeStore()
        let editor = QueryEditor(store: store)
        editor.open("one")
        try type("is:pr", into: editor)

        editor.close()

        XCTAssertEqual(store.savedQueries.map(\.query), ["is:pr", "is:open"])
        XCTAssertNil(editor.draft)
    }

    func testOpeningAnotherQuerySavesTheFirst() throws {
        let store = try makeStore()
        let editor = QueryEditor(store: store)
        editor.open("one")
        try type("is:pr", into: editor)

        editor.open("two")

        XCTAssertEqual(store.savedQueries[0].query, "is:pr")
        XCTAssertEqual(editor.draft?.id, "two")
    }

    /// Return closes a finished query. One that still needs something is saved and stays open.
    func testReturnClosesOnlyACompleteQuery() throws {
        let store = try makeStore()
        let editor = QueryEditor(store: store)
        let id = editor.add()
        editor.submit()
        XCTAssertEqual(editor.draft?.id, id)

        try editor.binding(\.title, of: XCTUnwrap(editor.draft)).wrappedValue = "Mine"
        editor.submit()
        XCTAssertEqual(editor.draft?.id, id)
        XCTAssertEqual(store.savedQueries.last?.title, "Mine")

        try type("is:pr", into: editor)
        editor.submit()
        XCTAssertNil(editor.draft)
        XCTAssertEqual(store.savedQueries.last?.query, "is:pr")
    }

    // MARK: - Rows that go away under the editor

    func testDeletingTheOpenQueryDropsItsDraft() throws {
        let store = try makeStore()
        let editor = QueryEditor(store: store)
        editor.open("two")
        try type("is:pr", into: editor)

        editor.delete("two")
        editor.commit()

        XCTAssertNil(editor.draft)
        XCTAssertEqual(store.savedQueries.map(\.id), ["one"])
    }

    func testDeletingAnotherQueryKeepsTheDraft() throws {
        let store = try makeStore()
        let editor = QueryEditor(store: store)
        editor.open("two")
        try type("is:pr", into: editor)

        editor.delete("one")
        editor.close()

        XCTAssertEqual(store.savedQueries.map(\.query), ["is:pr"])
    }

    /// A text field that loses its row reads and writes once more on its way out. Bound to a position
    /// in the list, that could reach past the end of it.
    func testFieldOfADeletedOrClosedQueryIsHarmless() throws {
        let store = try makeStore()
        let editor = QueryEditor(store: store)
        editor.open("two")
        let field = try editor.binding(\.title, of: XCTUnwrap(editor.draft))
        editor.delete("two")

        XCTAssertEqual(field.wrappedValue, "two")
        field.wrappedValue = "late"
        XCTAssertNil(editor.draft)

        editor.open("one")
        field.wrappedValue = "late"
        XCTAssertEqual(editor.draft?.title, "one", "not into the query that is open now")
        XCTAssertEqual(store.savedQueries.map(\.title), ["one"])
    }

    /// The same with a real text field. The app crashed when the last query was deleted while one of
    /// its fields had the focus.
    func testDeletingTheLastQueryWhileAFieldHasFocus() async throws {
        for index in 0...1 {
            let store = try makeStore()
            let editor = QueryEditor(store: store)
            editor.open("two")
            let window = host(QueriesPane(store: store, editor: editor))
            let field = try await textField(index, in: window)
            XCTAssertTrue(window.makeFirstResponder(field))
            let typing = try XCTUnwrap(field.currentEditor() as? NSTextView)
            typing.insertText("typed ", replacementRange: NSRange(location: 0, length: 0))
            XCTAssertTrue([editor.draft?.title, editor.draft?.query].contains { $0?.hasPrefix("typed ") == true })

            editor.delete("two")
            try await Task.sleep(for: .milliseconds(300)) // the field goes away in the next updates

            XCTAssertEqual(store.savedQueries.map(\.id), ["one"])
            XCTAssertNil(editor.draft)
            window.close()
        }
    }

    /// The pane's `index`-th editable text field, once SwiftUI has built it.
    private func textField(_ index: Int, in window: NSWindow) async throws -> NSTextField {
        func fields(in view: NSView) -> [NSTextField] {
            [view as? NSTextField].compactMap(\.self).filter(\.isEditable) + view.subviews.flatMap(fields)
        }
        let content = try XCTUnwrap(window.contentView)
        let deadline = ContinuousClock.now + .seconds(5)
        while fields(in: content).count <= index, ContinuousClock.now < deadline {
            content.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let found = fields(in: content)
        return try XCTUnwrap(found.indices.contains(index) ? found[index] : nil, "no text field \(index)")
    }

    // MARK: - Ways out of the pane

    /// Put the pane into a window that is never shown.
    private func host(_ view: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 500, height: 560),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    func testClosingTheWindowSavesTheDraft() throws {
        let store = try makeStore()
        let editor = QueryEditor(store: store)
        let window = host(QueriesPane(store: store, editor: editor))
        let other = host(Text("another window"))
        editor.open("one")
        try type("is:pr", into: editor)

        other.close()
        XCTAssertEqual(store.savedQueries[0].query, "is:open", "somebody else's window")

        window.close()
        XCTAssertEqual(store.savedQueries[0].query, "is:pr")
    }

    /// The settings window keeps the panes of the other tabs alive and disables them.
    func testHidingThePaneSavesTheDraft() async throws {
        let store = try makeStore()
        let editor = QueryEditor(store: store)
        let tabs = TabSwitch()
        let window = host(HidingPane(tabs: tabs, store: store, editor: editor))
        editor.open("one")
        try type("is:pr", into: editor)
        XCTAssertEqual(store.savedQueries[0].query, "is:open")

        tabs.showsQueries = false

        let deadline = ContinuousClock.now + .seconds(5)
        while store.savedQueries[0].query != "is:pr", ContinuousClock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.savedQueries[0].query, "is:pr")
        window.close()
    }
}

@MainActor
@Observable
private final class TabSwitch {
    var showsQueries = true
}

private struct HidingPane: View {
    let tabs: TabSwitch
    let store: AppStore
    let editor: QueryEditor

    var body: some View {
        QueriesPane(store: store, editor: editor).disabled(!tabs.showsQueries)
    }
}
