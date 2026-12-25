import SwiftUI

/// The Queries settings pane: an editor for the menu's saved-search sections. Queries render as
/// compact summary rows — title, the search in mono beneath, and a routing tag — that expand
/// one at a time into an inline editor (title, search, tab routing). Reorder/delete controls
/// reveal on hover, so the resting list stays scannable; a right-click has them too. The editor
/// works on a draft (`QueryEditor`) that is saved on Done, on Return, and whenever the editor goes
/// out of sight, so a poll never runs a half-typed search and nothing typed gets lost.
struct QueriesPane: View {
    let store: AppStore

    @State private var editor: QueryEditor
    @FocusState private var focusedTitleID: String?
    @FocusState private var queryFieldFocused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(store: AppStore, editor: QueryEditor? = nil) {
        self.store = store
        _editor = State(initialValue: editor ?? QueryEditor(store: store))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                SectionHeader(
                    title: "Saved queries",
                    count: store.savedQueries.isEmpty ? nil : store.savedQueries.count
                )
                Text("Each query becomes a section in the menu, stacked in this order.")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.md)

                if store.savedQueries.isEmpty {
                    EmptyStateView(
                        intent: .neutral,
                        title: "No saved queries",
                        message: "Add a search to give the menu a section of its own."
                    )
                } else {
                    queryList
                }

                listFooter
                    .padding(.horizontal, Theme.Spacing.md)
                    .padding(.top, Theme.Spacing.xs)
            }
            .padding(.horizontal, Theme.Spacing.sm)
            .padding(.vertical, Theme.Spacing.md)
        }
        // Every way out of sight saves the draft. The other settings tabs keep this pane alive but
        // disabled, and closing the window or quitting doesn't necessarily take the view down.
        .onDisappear { editor.commit() }
        .onChange(of: isEnabled) { if !isEnabled { editor.commit() } }
        .onWindowClose { editor.commit() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            editor.commit()
        }
    }

    private var queryList: some View {
        VStack(spacing: 2) {
            ForEach(Array(store.savedQueries.enumerated()), id: \.element.id) { index, section in
                if let draft = editor.draft, draft.id == section.id {
                    queryEditor(draft)
                } else {
                    queryRow(index: index, section: section)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.md)
        // Rows are id-keyed, so reorders/deletes glide instead of snapping.
        .animation(Motion.moving(reduceMotion, Motion.spring), value: store.savedQueries.map(\.id))
    }

    private var listFooter: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Button {
                // Open the fresh query for editing right away, title field focused.
                focusedTitleID = withAnimation(Motion.moving(reduceMotion, Motion.spring)) { editor.add() }
            } label: {
                Label("Add saved query", systemImage: "plus.circle")
            }
            if !store.missingDefaultQueries.isEmpty {
                Button {
                    withAnimation(Motion.moving(reduceMotion, Motion.spring)) { store.restoreDefaultQueries() }
                } label: {
                    Label("Restore default queries", systemImage: "arrow.counterclockwise")
                }
                .transition(Motion.reveal(reduceMotion, from: .trailing))
            }
        }
        .buttonStyle(GBButtonStyle(variant: .ghost))
        .animation(Motion.moving(reduceMotion, Motion.spring), value: store.missingDefaultQueries.isEmpty)
    }

    // MARK: Collapsed row

    private func queryRow(index: Int, section: SearchQuery.Section) -> some View {
        let untitled = section.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let actions = rowActions(index: index, id: section.id)
        return Button {
            withAnimation(Motion.moving(reduceMotion, Motion.spring)) { editor.open(section.id) }
        } label: {
            HoverRow(trailingAccessory: {
                ListRowControls(actions: actions)
            }, content: {
                HStack(spacing: Theme.Spacing.sm) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(untitled ? "Untitled" : section.title)
                            .font(untitled ? Theme.Typography.rowTitle.italic() : Theme.Typography.rowTitle)
                            .foregroundStyle(untitled ? .secondary : .primary)
                        Text(section.query.isEmpty ? "No search yet" : section.query)
                            .font(Theme.Typography.mono)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: Theme.Spacing.sm)
                    // Flagged rather than blocked so the user can fill it in at their own pace.
                    if !section.isRunnable {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(Theme.Palette.pending)
                            .gbTooltip("Give this query a title and a search to include it.")
                            .accessibilityLabel("Incomplete")
                    }
                    TagBadge(kindTag(section))
                }
            })
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Edit \(untitled ? "untitled query" : section.title)")
        .listRowActions(actions)
    }

    private func rowActions(index: Int, id: SearchQuery.Section.ID) -> ListRowActions {
        ListRowActions(
            index: index,
            count: store.savedQueries.count,
            removeTitle: "Delete query",
            moveUp: { store.moveSavedQuery(from: IndexSet(integer: index), to: index - 1) },
            moveDown: { store.moveSavedQuery(from: IndexSet(integer: index), to: index + 2) },
            remove: { editor.delete(id) }
        )
    }

    /// The routing tag on a collapsed row: the explicit kind, or where Auto resolves to.
    private func kindTag(_ section: SearchQuery.Section) -> String {
        switch section.kind {
        case .prs: "PRs"
        case .issues: "Issues"
        case .none: "Auto → \(kindLabel(section.resolvedKind))"
        }
    }

    // MARK: Expanded editor

    private func queryEditor(_ draft: SearchQuery.Section) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            TextField("Title", text: editor.binding(\.title, of: draft))
                .modifier(SettingsFieldStyle())
                .font(Theme.Typography.rowTitle)
                .focused($focusedTitleID, equals: draft.id)
            SearchField(
                placeholder: "is:open is:pr review-requested:@me",
                text: editor.binding(\.query, of: draft),
                focus: $queryFieldFocused
            )
            if queryFieldFocused {
                suggestionList(query: editor.binding(\.query, of: draft))
            }
            HStack(spacing: Theme.Spacing.sm) {
                GBSegmentedControl(segments: kindSegments, selection: kindBinding(draft))
                    .frame(width: 210)
                // "Auto" routes by the query text — show where it lands so the choice is legible.
                if draft.kind == nil {
                    Text("→ \(kindLabel(draft.resolvedKind)) tab")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if !draft.isRunnable {
                ValidationHint(message: "Needs a title and a search to appear in the menu.")
                    .transition(Motion.reveal(reduceMotion))
            }
            editorFooter(id: draft.id)
        }
        .onSubmit {
            withAnimation(Motion.moving(reduceMotion, Motion.spring)) { editor.submit() }
        }
        .animation(Motion.moving(reduceMotion, Motion.spring), value: queryFieldFocused)
        .animation(Motion.moving(reduceMotion, Motion.spring), value: draft.isRunnable)
        .padding(Theme.Spacing.sm)
        .background(Surface.controlFill, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
    }

    /// GitHub-style qualifier autocomplete under the query field: tap a row to complete the
    /// token being typed. Complete qualifiers append a space; open-ended ones (`label:` …)
    /// leave the caret ready for a value. Focus returns to the field after each insert.
    @ViewBuilder
    private func suggestionList(query: Binding<String>) -> some View {
        let matches = QuerySuggestions.matches(for: query.wrappedValue)
        if !matches.isEmpty {
            VStack(spacing: 0) {
                ForEach(matches) { suggestion in
                    Button {
                        query.wrappedValue = QuerySuggestions.applying(suggestion, to: query.wrappedValue)
                        queryFieldFocused = true
                    } label: {
                        HStack(spacing: Theme.Spacing.sm) {
                            Text(suggestion.text)
                                .font(Theme.Typography.mono)
                            Spacer(minLength: Theme.Spacing.sm)
                            Text(suggestion.detail)
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, Theme.Spacing.sm)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SuggestionRowStyle())
                }
            }
            .padding(Theme.Spacing.xs)
            .background(Surface.canvas, in: RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.md, style: .continuous)
                    .strokeBorder(Surface.hairline, lineWidth: 1)
            }
            .animation(Motion.moving(reduceMotion, Motion.fade), value: matches)
            .transition(Motion.reveal(reduceMotion))
        }
    }

    private func editorFooter(id: SearchQuery.Section.ID) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            Button("Done") {
                withAnimation(Motion.moving(reduceMotion, Motion.spring)) { editor.close() }
            }
            .buttonStyle(GBButtonStyle(variant: .secondary))
            Spacer(minLength: 0)
            Button(role: .destructive) {
                editor.delete(id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(GBButtonStyle(variant: .icon))
            .gbTooltip("Delete query")
            .accessibilityLabel("Delete query")
        }
    }

    // MARK: Kind plumbing

    private var kindSegments: [GBSegmentedControl<String>.Segment] {
        [
            .init(tag: "auto", title: "Auto"),
            .init(tag: "prs", title: "PRs"),
            .init(tag: "issues", title: "Issues"),
        ]
    }

    /// Bridges the segmented control's `String` tag to the section's optional `Kind`
    /// (`nil` = Auto), so an on-brand segmented control drives the same routing the picker did.
    private func kindBinding(_ draft: SearchQuery.Section) -> Binding<String> {
        let kind = editor.binding(\.kind, of: draft)
        return Binding(
            get: {
                switch kind.wrappedValue {
                case .none: "auto"
                case .prs: "prs"
                case .issues: "issues"
                }
            },
            set: { tag in
                kind.wrappedValue = switch tag {
                case "prs": .prs
                case "issues": .issues
                default: nil
                }
            }
        )
    }

    private func kindLabel(_ kind: SearchQuery.Section.Kind) -> String {
        switch kind {
        case .prs: "PRs"
        case .issues: "Issues"
        }
    }
}

/// Hover-highlighted suggestion row: quiet by default, `rowHover` fill under the pointer.
private struct SuggestionRowStyle: ButtonStyle {
    @State private var isHovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                isHovering || configuration.isPressed ? Surface.rowHover : .clear,
                in: RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
            )
            .onHover { isHovering = $0 }
    }
}

#if DEBUG
#Preview("QueriesPane") {
    QueriesPane(store: AppStore())
        .frame(width: Theme.Layout.settingsWidth, height: Theme.Layout.settingsHeight)
        .background(Surface.canvas)
}
#endif
