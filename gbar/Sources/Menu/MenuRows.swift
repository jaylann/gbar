import SwiftUI

/// A PR list row: the tappable open-in-browser row plus, when CI has been hydrated,
/// a leading disclosure that expands the per-check `CheckRow` detail. The disclosure is
/// a sibling of the open-URL button (not nested), so toggling it never opens the PR.
struct PRRowItem: View {
    let store: AppStore
    let item: AccountItem
    let rowID: MenuRowID
    /// The keyboard selection is on this row.
    let isSelected: Bool
    /// Where the row reports its merge picker or approval comment, so Esc can close it.
    let rowControls: OpenRowControls
    let isMenuOpen: @MainActor () -> Bool
    /// Runs an action that may remove this row, and keeps the row listed until it returns (see
    /// `MenuContentView.holdingRows`).
    let holdInList: @MainActor (_ action: @MainActor () async -> Void) async -> Void
    var openURL: (URL) -> Void

    /// The hydrated CI status/detail for this PR. Read here (not passed in from the parent list)
    /// so an incremental `prChecks` write during hydration invalidates only this leaf row, not the
    /// whole `MenuContentView.body`.
    private var checks: PRChecks? {
        store.checks(for: item)
    }

    /// Which inline action the row is currently morphed into. Merge and Approve both replace the
    /// row's middle region rather than popping a modal, matching the app's slide-in motion;
    /// `confirmed` is the row again, with a checkmark and what just happened.
    private enum RowActionMode: Equatable {
        case idle
        case merge
        case approve
        case confirmed(String)
    }

    @State private var expanded = false
    @State private var actionMode: RowActionMode = .idle
    @State private var approveMessage = ""
    /// The method whose merge is in flight, so only that button shows a spinner.
    @State private var submittingMethod: MergeMethod?
    /// Guards against duplicate submits from a rapid double-tap. Owned here (not in the
    /// hover-gated `PRQuickActions`) so it survives the accessory unmounting on hover-out.
    @State private var isSubmitting = false
    @State private var clickGuard = ClickGuard()
    @FocusState private var approveFocused: Bool
    /// False while another tab is shown (see `TabPager`). This one stays alive then, and so does a
    /// half-typed approval.
    @Environment(\.isEnabled) private var isTabVisible
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Leading gutter reserved for the disclosure chevron so PR titles align whether or
    /// not a row has checks to expand.
    private let gutter: CGFloat = Theme.Spacing.lg

    private var issue: SearchIssue {
        item.issue
    }

    private var checkModels: [CheckRow.Model] {
        checks?.checks ?? []
    }

    private var prLabel: String {
        "\(issue.repositorySlug) #\(issue.number)"
    }

    /// Own PRs can't be approved (GitHub 422s) — detectable instantly without hydration.
    private var isOwnPR: Bool {
        issue.user?.login.lowercased() == item.account.login.lowercased()
    }

    /// Show Approve unless it's the viewer's own PR or they've already approved it. Until the
    /// gate hydrates, only the (synchronous) own-PR check applies — stay optimistic otherwise.
    private var showApprove: Bool {
        !isOwnPR && !(store.gate(for: item)?.alreadyApproved ?? false)
    }

    /// Show Merge unless the gate says the PR isn't actually mergeable. Optimistic (shown)
    /// until hydration resolves the gate.
    private var showMerge: Bool {
        store.gate(for: item)?.mergeable ?? true
    }

    /// The repo's enabled merge strategies for the inline picker; all three until the gate
    /// hydrates (optimistic — never offer fewer methods than the repo actually allows).
    private var allowedMergeMethods: [MergeMethod] {
        store.gate(for: item)?.allowedMergeMethods ?? MergeMethod.allCases
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                disclosure
                actionArea
            }
            // The account avatar stays beside this line when the checks are expanded below it.
            .alignmentGuide(.listRowCenter) { $0[VerticalAlignment.center] }
            if expanded {
                ForEach(checkModels) { model in
                    HoverRow { CheckRow(model: model) }
                        .padding(.leading, gutter)
                }
            }
        }
        // A comment field on a hidden tab would still take the keys, and Return would submit it.
        .onChange(of: isTabVisible) { if !isTabVisible { approveFocused = false } }
        // The field is disabled while an approval is sent and loses the caret. Still open afterwards
        // means it failed, so give the caret back.
        .onChange(of: isSubmitting) {
            guard !isSubmitting, isTabVisible, actionMode == .approve else { return }
            resumeComment()
        }
        .onDisappear { rowControls.closed(rowID) }
    }

    /// The morphing middle region: the normal row + hover actions when idle, or an inline
    /// merge-method picker / approve composer that replaces it.
    @ViewBuilder
    private var actionArea: some View {
        switch actionMode {
        case .idle:
            // The open-URL button and the quick-action buttons are siblings inside HoverRow
            // (not nested), so tapping Approve/Merge doesn't also fire the row's open-URL
            // action. The accessory only takes hits while revealed (see HoverRow).
            HoverRow(
                isFocused: isSelected,
                trailingAccessory: {
                    PRQuickActions(
                        issue: issue,
                        isSubmitting: isSubmitting,
                        showApprove: showApprove,
                        showMerge: showMerge,
                        onApprove: { enterApprove() },
                        onMerge: { setMode(.merge) }
                    )
                },
                content: {
                    Button {
                        if let url = WebLink.parse(issue.htmlURL) { openURL(url) }
                    } label: {
                        row()
                    }
                    .buttonStyle(.plain)
                    // Keep the hover-gated Approve/Merge reachable via VoiceOver's actions rotor —
                    // but only the ones actually applicable to this PR.
                    .accessibilityActions {
                        if showApprove {
                            Button("Approve \(prLabel)") { enterApprove() }
                        }
                        if showMerge {
                            Button("Merge \(prLabel)") { setMode(.merge) }
                        }
                    }
                }
            )
        case .merge:
            inlineControls {
                MergeMethodBar(
                    methods: allowedMergeMethods,
                    submittingMethod: submittingMethod,
                    isSubmitting: isSubmitting,
                    onSelect: { method in ifMeant { runMerge(method) } },
                    onCancel: { ifMeant(cancel) }
                )
            }
            .transition(Motion.transition(
                reduceMotion, .scale(scale: 0.7, anchor: .trailing).combined(with: .opacity)
            ))
        case .approve:
            inlineControls {
                ApproveComposer(
                    message: $approveMessage,
                    isSubmitting: isSubmitting,
                    focus: $approveFocused,
                    onReturn: { runApprove() },
                    onApprove: { ifMeant(runApprove) },
                    onCancel: { ifMeant(cancel) }
                )
                // Skip the icon column, so the field's text lines up with the PR titles.
                .padding(.leading, Theme.Layout.rowIconWidth + Theme.Spacing.sm)
            }
            .transition(Motion.reveal(reduceMotion, from: .trailing))
        case let .confirmed(word):
            HoverRow(isFocused: isSelected) { row(confirmation: word) }
        }
    }

    private func row(confirmation: String? = nil) -> PRRow {
        let diff = store.diffStat(for: item)
        return PRRow(
            issue: issue,
            ci: checks?.status,
            additions: diff?.additions,
            deletions: diff?.deletions,
            isStarred: store.isStarred(item),
            confirmation: confirmation
        )
    }

    /// Lays inline controls over the row's own (hidden) content, so morphing never changes the
    /// row's height, which would nudge the whole list up or down.
    private func inlineControls(@ViewBuilder _ controls: () -> some View) -> some View {
        row()
            .hidden()
            .overlay(alignment: .trailing) { controls() }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Layout.rowVerticalPadding)
            .frame(maxWidth: .infinity, minHeight: Theme.Layout.rowMinHeight)
            .background { RowHighlight(isFocused: isSelected) }
    }

    /// Change the inline action mode with the morph animation. Driven here (not via an ambient
    /// `.animation(value:)` modifier) so the animation only fires on an explicit action, never
    /// when a background refresh changes the list.
    private func setMode(_ mode: RowActionMode, animated: Bool = true) {
        withAnimation(animated ? Motion.respecting(reduceMotion, Motion.spring) : nil) { actionMode = mode }
        switch mode {
        case .approve:
            clickGuard.controlsOpened()
            // The comment stays for next time, without the caret (see `MenuKeyMonitor.start`).
            rowControls.opened(rowID, close: cancel) { approveFocused = false }
        case .merge:
            clickGuard.controlsOpened()
            // The picker doesn't say which PR it is for, and nobody remembers that until next time.
            rowControls.opened(rowID, close: cancel) { if !isSubmitting { setMode(.idle, animated: false) } }
        case .confirmed,
             .idle:
            rowControls.closed(rowID)
        }
    }

    /// Run a click on the inline controls, unless it only finishes the double-click that opened them.
    private func ifMeant(_ action: () -> Void) {
        if clickGuard.accepts() { action() }
    }

    /// Close the merge picker or the approval comment without acting (Cancel, Esc). Not while a
    /// request is under way: how it ends still has to show.
    private func cancel() {
        guard !isSubmitting else { return }
        approveMessage = ""
        setMode(.idle)
    }

    /// Enter the approve composer and focus its field. `approveFocused` is also set in the
    /// composer's `onAppear` (the reliable moment the field is mounted); setting it here too
    /// covers the case where the field is already present.
    private func enterApprove() {
        setMode(.approve)
        approveFocused = true
    }

    /// Go on typing where the comment ends. Focusing a field selects all of its text, and the next key
    /// would wipe it; SwiftUI can only move the caret from macOS 15 on, so this asks the field editor.
    private func resumeComment() {
        DispatchQueue.main.async {
            // Not from under someone who went on to search, nor for a menu that has closed meanwhile:
            // the next Return would then submit the approval.
            guard isMenuOpen(), !(NSApp.keyWindow?.firstResponder is NSTextView) else { return }
            approveFocused = true
            DispatchQueue.main.async {
                NSApp.sendAction(#selector(NSResponder.moveToEndOfDocument(_:)), to: nil, from: nil)
            }
        }
    }

    /// Submit the approval with the composed (optional) message, then settle back to idle. If it
    /// fails, the comment stays open as typed for another try; the status strip says why.
    private func runApprove() {
        submit {
            guard await store.approve(item, message: approveMessage) else { return }
            approveMessage = ""
            await confirm("Approved")
            setMode(.idle)
        }
    }

    /// Merge with the chosen method. On success the store drops the PR; the row stays listed just
    /// long enough to say so, and then leaves as it is, without passing through idle.
    private func runMerge(_ method: MergeMethod) {
        submittingMethod = method
        submit {
            await holdInList {
                if await store.merge(item, method: method) {
                    await confirm("Merged")
                } else {
                    setMode(.idle)
                }
            }
            submittingMethod = nil
        }
    }

    /// Show the success checkmark for a moment. Only call it for an action that went through.
    private func confirm(_ word: String) async {
        setMode(.confirmed(word))
        try? await Task.sleep(for: Motion.confirmation)
    }

    /// Run a quick action guarded by `isSubmitting` so a double-tap can't fire it twice.
    /// `@MainActor`-clean: the flag is only ever read/written on the main actor.
    private func submit(_ action: @escaping () async -> Void) {
        guard !isSubmitting else { return }
        isSubmitting = true
        Task {
            await action()
            isSubmitting = false
        }
    }

    @ViewBuilder
    private var disclosure: some View {
        if actionMode == .idle, !checkModels.isEmpty {
            Button {
                withAnimation(Motion.moving(reduceMotion, Motion.spring)) { expanded.toggle() }
            } label: {
                Image(systemName: "chevron.right")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: gutter)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Hide checks" : "Show checks")
        } else {
            Color.clear.frame(width: gutter, height: 1)
        }
    }
}

/// Hover-revealed quick actions for a PR row: Approve (checkmark) and Merge, each of which
/// asks the owning row to morph into its inline flow (an approve composer / a merge-method
/// picker) rather than acting immediately. Stateless: the submit guard and mode state live on
/// `PRRowItem` so they survive this view unmounting when hover ends.
private struct PRQuickActions: View {
    let issue: SearchIssue
    let isSubmitting: Bool
    /// Whether each action applies to this PR — a button is omitted entirely when false, so
    /// the viewer only ever sees actions that would actually succeed.
    let showApprove: Bool
    let showMerge: Bool
    var onApprove: () -> Void
    var onMerge: () -> Void

    private var prLabel: String {
        "\(issue.repositorySlug) #\(issue.number)"
    }

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            if showApprove {
                Button { onApprove() } label: {
                    Image(systemName: "checkmark")
                }
                .buttonStyle(GBButtonStyle(variant: .secondary))
                .gbTooltip("Approve")
                .accessibilityLabel("Approve \(prLabel)")
            }

            if showMerge {
                Button { onMerge() } label: {
                    Image(systemName: "arrow.triangle.merge")
                }
                .buttonStyle(GBButtonStyle(variant: .primary))
                .gbTooltip("Merge")
                .accessibilityLabel("Merge \(prLabel)")
            }
        }
        .disabled(isSubmitting)
    }
}

/// The expanded merge-method picker: one button per strategy the repo enables. The whole group
/// scales out from the trailing edge (where the Merge button sat), so it reads as that button
/// expanding into the methods — buttons stay full-size, so labels never truncate mid-morph.
/// One tap merges immediately (confirmed — no second step). The first method carries the accent.
private struct MergeMethodBar: View {
    let methods: [MergeMethod]
    /// The method whose merge is in flight (drives that button's spinner), or nil.
    let submittingMethod: MergeMethod?
    let isSubmitting: Bool
    var onSelect: (MergeMethod) -> Void
    var onCancel: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            ForEach(Array(methods.enumerated()), id: \.element) { index, method in
                Button(method.label) { onSelect(method) }
                    .buttonStyle(GBButtonStyle(
                        variant: index == 0 ? .primary : .secondary,
                        isLoading: submittingMethod == method
                    ))
                    .fixedSize()
                    .accessibilityLabel("\(method.label) and merge")
            }
            Button { onCancel() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(GBButtonStyle(variant: .icon))
            .gbTooltip("Cancel")
            .accessibilityLabel("Cancel merge")
        }
        .disabled(isSubmitting)
    }
}

/// The inline approval composer the row morphs into when Approve is tapped: a bare, underlined
/// comment field (no fill, so it reads as part of the row) plus Approve / cancel buttons.
/// Submitting with an empty body is allowed — it posts a plain approval.
private struct ApproveComposer: View {
    @Binding var message: String
    let isSubmitting: Bool
    var focus: FocusState<Bool>.Binding
    /// Return in the field. A key press of its own, so never an accident like a double-click.
    var onReturn: () -> Void
    var onApprove: () -> Void
    var onCancel: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            TextField("Approval comment (optional)", text: $message)
                .textFieldStyle(.plain)
                .font(Theme.Typography.caption)
                .focused(focus)
                .onSubmit { onReturn() }
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                // Just an underline — accented while focused — so the field feels inline rather
                // than a boxed control.
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(focus.wrappedValue ? Theme.Palette.accentGlyph : Surface.hairline)
                        .frame(height: 1)
                }

            Button { onApprove() } label: {
                Image(systemName: "checkmark")
            }
            .buttonStyle(GBButtonStyle(variant: .primary, isLoading: isSubmitting))
            .gbTooltip("Approve")
            .accessibilityLabel("Submit approval")

            Button { onCancel() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(GBButtonStyle(variant: .icon))
            .gbTooltip("Cancel")
            .accessibilityLabel("Cancel approval")
        }
        .disabled(isSubmitting)
        // The field is only mounted once the row morphs to `.approve`; focus it on the next
        // runloop tick (after the morph settles) so the caret reliably lands without a click.
        // The popover's window is key, so it receives keystrokes (see `SearchField`).
        .onAppear { DispatchQueue.main.async { focus.wrappedValue = true } }
    }
}

extension VerticalAlignment {
    private enum ListRowCenter: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat {
            context[VerticalAlignment.center]
        }
    }

    /// The middle of a list row's main line. The same as `center`, except for a row that has more
    /// content expanded below that line.
    static let listRowCenter = VerticalAlignment(ListRowCenter.self)
}

/// A list row with its account's avatar in front. The avatar only shows in the merged
/// multi-account view, so a row's provenance is clear there and not redundant elsewhere.
struct AccountRow<Content: View>: View {
    let account: Account
    let showsBadge: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(alignment: .listRowCenter, spacing: Theme.Spacing.xs) {
            if showsBadge {
                Avatar(login: account.login, url: account.avatarImageURL, size: .small)
                    .gbTooltip(account.login)
            }
            content()
        }
    }
}

/// A CI workflow-run list row: tap to open the run on GitHub. Read-only — runs have no
/// per-row quick action in this pass, so it composes the plain `HoverRow`.
struct ActionRunRowItem: View {
    let item: AccountActionRun
    let showAccountBadge: Bool
    var isStarred = false
    var isSelected = false
    var openURL: (URL) -> Void

    var body: some View {
        AccountRow(account: item.account, showsBadge: showAccountBadge) {
            Button {
                if let url = WebLink.parse(item.run.htmlURL) { openURL(url) }
            } label: {
                HoverRow(isFocused: isSelected) {
                    ActionRunRow(model: ActionRunRow.Model(item, isStarred: isStarred))
                }
            }
            .buttonStyle(.plain)
        }
    }
}

/// A release list row: tap to open the release page on GitHub.
struct ReleaseRowItem: View {
    let item: AccountRelease
    let showAccountBadge: Bool
    var isStarred = false
    var isSelected = false
    var openURL: (URL) -> Void

    var body: some View {
        AccountRow(account: item.account, showsBadge: showAccountBadge) {
            Button {
                if let url = WebLink.parse(item.release.htmlURL) { openURL(url) }
            } label: {
                HoverRow(isFocused: isSelected) {
                    ReleaseRow(model: ReleaseRow.Model(item, isStarred: isStarred))
                }
            }
            .buttonStyle(.plain)
        }
    }
}

/// Shown when no account is connected yet — reuses the empty-state look with an action
/// that opens Settings.
struct SignInPromptView: View {
    var openSettings: () -> Void

    var body: some View {
        EmptyStateView(
            intent: .neutral,
            title: "Connect a GitHub account",
            message: "Sign in with GitHub (device flow) or paste a token to get started.",
            actionTitle: "Open Settings…",
            action: openSettings
        )
    }
}
