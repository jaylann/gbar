import SwiftUI

/// The Accounts settings pane: the connected GitHub identities up top (each removable on
/// hover, from its context menu, or through VoiceOver), then an add-account form that toggles
/// between the two supported credential kinds — device flow and a pasted personal access token. The
/// technical knobs (OAuth client ID, Enterprise host) live behind a single "Advanced" disclosure; the
/// client ID defaults to the baked/stored one, so the common path is one primary button. Sign-out-all
/// lives at the bottom. The sign-in itself belongs to the store (`AppStore.signInStatus`); this pane
/// only holds what is typed into the form.
struct AccountsPane: View {
    @Bindable var store: AppStore
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The user's explicit client-ID override; blank means "use the baked/stored default".
    @State private var clientID = ""
    @State private var patToken = ""
    /// Optional per-account host override for the account being added (blank = default host).
    @State private var addHost = ""
    /// The chosen add-account credential kind, so only the relevant fields show.
    @State private var method: Method = .deviceFlow
    /// Client ID + Enterprise host are off the common path — revealed on demand.
    @State private var showsAdvanced = false
    /// Accounts that go as soon as the user confirms it.
    @State private var removal: AccountRemoval?

    private enum Method: Hashable {
        case deviceFlow
        case pat
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            connectedSection
            addAccountSection
            if store.isSignedIn {
                signOutSection
            }
        }
        .padding(.horizontal, Theme.Spacing.sm)
        .padding(.vertical, Theme.Spacing.md)
        // The store moves these along, so nothing here could wrap them in `withAnimation`. On the
        // whole column, so everything below a card moves along instead of jumping.
        .animation(Motion.moving(reduceMotion, Motion.spring), value: store.signInStatus)
        .animation(Motion.moving(reduceMotion, Motion.spring), value: store.reauthStatus)
    }

    var body: some View {
        ScrollView { sections }
            .onAppear {
                // Self-host with no usable client ID anywhere: open Advanced so the required field
                // is visible instead of leaving a mysteriously disabled sign-in button.
                if effectiveClientID.isEmpty { showsAdvanced = true }
            }
            .onChange(of: store.signInStatus) { _, status in
                guard case .succeeded = status else { return }
                patToken = ""
                addHost = ""
            }
            .onWindowClose {
                // Don't retain a pasted token in memory after the window closes without a successful add.
                patToken = ""
                // The outcome has been seen. A sign-in that still runs keeps going and shows up again.
                if !store.signInStatus.isWorking { store.cancelSignIn() }
            }
            .confirmationDialog(
                removal?.title ?? "",
                isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                titleVisibility: .visible,
                presenting: removal
            ) { removal in
                Button(removal.confirmTitle, role: .destructive) { remove(removal) }
            } message: { removal in
                Text(removal.message)
            }
    }

    private func remove(_ removal: AccountRemoval) {
        switch removal {
        case let .one(account): store.removeAccount(id: account.id)
        case .all: store.signOutAll()
        }
    }

    // MARK: Connected accounts

    @ViewBuilder
    private var connectedSection: some View {
        if store.accounts.isEmpty {
            EmptyStateView(
                intent: .neutral,
                title: "No accounts yet",
                message: "Add a GitHub account below to start tracking your PRs, issues, and inbox."
            )
        } else {
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: "Connected", count: store.accounts.count)
                ForEach(store.accounts) { account in
                    accountRow(account)
                    if store.isSessionExpired(account) || store.reauthAccountID == account.id {
                        ExpiredSessionView(store: store, account: account)
                    }
                }
            }
        }
    }

    private func accountRow(_ account: Account) -> some View {
        HoverRow(trailingAccessory: {
            // Not destructive by itself: it only asks, like "Sign out of all accounts…" below.
            Button {
                removal = .one(account)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(GBButtonStyle(variant: .icon))
            .gbTooltip("Remove account")
            .accessibilityLabel("Remove account")
        }, content: {
            HStack(spacing: Theme.Spacing.sm) {
                Avatar(login: account.login, url: account.avatarImageURL, size: .medium)
                VStack(alignment: .leading, spacing: 1) {
                    Text(account.login)
                        .font(Theme.Typography.rowTitle)
                    Text(AuthErrorCopy.hostName(account.apiBaseURL))
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
            }
            // The button only exists under the pointer, so offer the same without one.
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: "Remove account") { removal = .one(account) }
        })
        .contextMenu {
            Button("Remove account", role: .destructive) { removal = .one(account) }
        }
    }

    // MARK: Add account

    private var addAccountSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            SectionHeader(title: "Add account")
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                methodChips
                switch method {
                case .deviceFlow: deviceFlowFields
                case .pat: patFields
                }
                advancedDisclosure
                statusView
            }
            .padding(.horizontal, Theme.Spacing.md)
        }
    }

    private var methodChips: some View {
        HStack(spacing: Theme.Spacing.xs) {
            FilterChip(title: "Sign in with GitHub", symbol: "person.badge.key", isOn: methodBinding(.deviceFlow))
            FilterChip(title: "Access token", symbol: "key", isOn: methodBinding(.pat))
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private var deviceFlowFields: some View {
        if case let .awaitingAuthorization(code, apiBaseURL) = store.signInStatus {
            DeviceCodeCard(code: code, host: AuthErrorCopy.hostName(apiBaseURL))
                .transition(Motion.revealInGap(reduceMotion))
        }
        HStack(spacing: Theme.Spacing.xs) {
            Button("Sign in with \(addHostName == "github.com" ? "GitHub" : addHostName)") { startSignIn() }
                .buttonStyle(GBButtonStyle(variant: .primary, isLoading: store.signInStatus.isWorking))
                .disabled(effectiveClientID.isEmpty || !canSubmit)
            if store.signInStatus.isCancellable {
                Button("Cancel", action: store.cancelSignIn)
                    .buttonStyle(GBButtonStyle(variant: .secondary))
                    .transition(Motion.reveal(reduceMotion, from: .leading))
            }
        }
        // One piece, so a Cancel that appears while the row makes room for the card travels with it.
        .geometryGroup()
        Text("Opens \(addHostName) in your browser to authorize gbar.")
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var patFields: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            SecureField("Personal access token (classic)", text: $patToken)
                .modifier(SettingsFieldStyle())
            Text("Needs the repo and notifications scopes. Fine-grained tokens can't read your inbox.")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
        Button("Add token") { addToken() }
            .buttonStyle(GBButtonStyle(variant: .primary, isLoading: store.signInStatus.isWorking))
            .disabled(patToken.isEmpty || !canSubmit)
    }

    /// The technical knobs — OAuth client ID (device flow only) and Enterprise host — behind one
    /// disclosure, so the common github.com case is just a button.
    @ViewBuilder
    private var advancedDisclosure: some View {
        DisclosureLink(title: "Advanced", isExpanded: $showsAdvanced)
        if showsAdvanced {
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                if method == .deviceFlow {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        TextField(
                            "OAuth App client ID",
                            text: $clientID,
                            prompt: Text(defaultClientID.isEmpty ? "OAuth App client ID" : defaultClientID)
                        )
                        .modifier(SettingsFieldStyle())
                        if defaultClientID.isEmpty {
                            ValidationHint(message: "Self-hosted builds need a GitHub OAuth App client ID to sign in.")
                        } else {
                            Text("Leave blank to use the built-in client ID.")
                                .font(Theme.Typography.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                hostField
            }
            // A running sign-in keeps the values it started with.
            .disabled(store.signInStatus.isWorking)
        }
    }

    private var hostField: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            TextField("API base URL", text: $addHost, prompt: Text(store.apiBaseURL.absoluteString))
                .modifier(SettingsFieldStyle())
            ZStack(alignment: .topLeading) {
                if let hostFieldError {
                    ValidationHint(message: hostFieldError)
                        .transition(Motion.reveal(reduceMotion, from: .top))
                } else {
                    // Verbatim, or SwiftUI would turn the example into a link.
                    Text(
                        verbatim: "Leave blank for github.com. For GitHub Enterprise, e.g. https://ghe.example.com/api/v3"
                    )
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .transition(Motion.transition(reduceMotion, .opacity))
                }
            }
            .animation(Motion.moving(reduceMotion, Motion.fade), value: hostFieldError)
        }
    }

    // MARK: Sign out

    private var signOutSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
                .padding(.vertical, Theme.Spacing.xs)
            Button("Sign out of all accounts…") { removal = .all(store.accounts) }
                .buttonStyle(GBButtonStyle(variant: .ghost))
        }
        .padding(.horizontal, Theme.Spacing.md)
    }

    // MARK: Selection helpers

    /// Drives the two method chips as radio buttons — turning one on selects it; you can't turn
    /// the active one off (a method must always be chosen).
    private func methodBinding(_ value: Method) -> Binding<Bool> {
        Binding(
            get: { method == value },
            set: { isOn in
                guard isOn else { return }
                // Don't leave a typed token sitting in view memory after switching to device flow.
                if value != .pat { patToken = "" }
                // The other way was given up on. Left running, it would block this one, and could add
                // an account long after the user moved on.
                store.cancelSignIn()
                method = value
            }
        )
    }

    // MARK: Auth

    /// The client ID used when the user hasn't typed an override: baked into the build if
    /// present, else the last one persisted on the store (self-host remembers it).
    private var defaultClientID: String {
        AppConfig.bakedClientID ?? store.oauthClientID
    }

    private var typedClientID: String {
        clientID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The client ID a sign-in actually uses: the typed override when non-blank, else the default.
    private var effectiveClientID: String {
        typedClientID.isEmpty ? defaultClientID : typedClientID
    }

    /// The host a newly-added account should use: the override field if filled, else the app
    /// default. nil for an invalid override, so no entry point (first try or retry) can submit one.
    private var resolvedAddURL: URL? {
        HostField.resolve(addHost, fallback: store.apiBaseURL)
    }

    /// The website that `resolvedAddURL` signs in on.
    private var addHostName: String {
        AuthErrorCopy.hostName(resolvedAddURL ?? store.apiBaseURL)
    }

    /// An inline error when the Advanced host field isn't a usable https base URL (see `HostField`).
    private var hostFieldError: String? {
        HostField.error(addHost)
    }

    private var canSubmit: Bool {
        !store.signInStatus.isWorking && hostFieldError == nil
    }

    private func startSignIn() {
        guard let apiBaseURL = resolvedAddURL else { return }
        // Only a typed override is worth remembering — the baked default shouldn't overwrite a
        // stored self-host value.
        store.signIn(
            clientID: effectiveClientID, remembersClientID: !typedClientID.isEmpty, apiBaseURL: apiBaseURL
        ) { [openURL] url in openURL(url) }
    }

    private func addToken() {
        guard let apiBaseURL = resolvedAddURL else { return }
        store.addToken(patToken, apiBaseURL: apiBaseURL)
    }

    /// Run the selected method again. Input fields persist until a success, so a retry still has its
    /// token / client ID.
    private func retry() {
        switch method {
        case .deviceFlow: startSignIn()
        case .pat: addToken()
        }
    }
}

extension AccountsPane {
    /// Inline sign-in feedback: what is going on while working, a red actionable error with a retry
    /// affordance on failure, or a green confirmation on success.
    private var statusView: some View {
        ZStack(alignment: .topLeading) {
            switch store.signInStatus {
            case .idle:
                EmptyView()
            case .requestingCode:
                working("Requesting a device code…")
            case let .awaitingAuthorization(_, apiBaseURL):
                working("Waiting for you to authorize gbar on \(AuthErrorCopy.hostName(apiBaseURL))…")
            case .checkingToken:
                working("Checking the token…")
            case .finishing:
                working("Signed in. Loading…")
            case let .failed(message):
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    ValidationHint(message: message, severity: .error)
                    Button("Try again") { retry() }
                        .buttonStyle(GBButtonStyle(variant: .secondary))
                        .disabled(!canSubmit || (method == .pat && patToken.isEmpty))
                }
                .transition(Motion.reveal(reduceMotion, from: .top))
            case let .succeeded(login):
                Label("Connected @\(login).", systemImage: "checkmark.circle.fill")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.Palette.open)
                    .transition(Motion.reveal(reduceMotion, from: .top))
            }
        }
        .geometryGroup() // see `deviceFlowFields`
    }

    /// Just words: the button above has the spinner.
    private func working(_ message: String) -> some View {
        Text(message)
            .font(Theme.Typography.caption)
            .foregroundStyle(.secondary)
            .transition(Motion.reveal(reduceMotion, from: .top))
    }
}

/// The question before accounts are removed, naming the ones it is about.
enum AccountRemoval: Equatable {
    case one(Account)
    case all([Account])

    var title: String {
        switch self {
        case let .one(account): "Remove \(account.login)?"
        case .all: "Sign out of all accounts?"
        }
    }

    var message: String {
        switch self {
        case .one:
            "gbar deletes its token from the Keychain. You can add the account again at any time."
        case let .all(accounts):
            "gbar removes \(accounts.map(\.login).formatted(.list(type: .and))) and deletes "
                + (accounts.count == 1 ? "its token" : "their tokens") + " from the Keychain."
        }
    }

    var confirmTitle: String {
        switch self {
        case .one: "Remove account"
        case .all: "Sign out"
        }
    }
}

/// Validation for the optional Enterprise host override. `URL(string:)` is lenient enough that a
/// scheme-less `ghe.corp.com` parses as a relative path (no host), which would make every request
/// malformed and surface only as a vague later failure; and `http://` would leak the bearer token
/// in cleartext. A blank field is valid (use the default host). `internal` (not `private`) so it's
/// unit-testable — this is the same cleartext-guard as `WebLink`.
enum HostField {
    /// The validated override URL, or nil when blank/invalid.
    static func url(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https", url.host != nil
        else { return nil }
        return url
    }

    /// The host to sign in against: `fallback` for a blank field, the typed URL when it's usable,
    /// nil when it isn't. An invalid entry must never fall back — it was meant for another host,
    /// and the token would go to the default one.
    static func resolve(_ raw: String, fallback: URL) -> URL? {
        error(raw) == nil ? url(raw) ?? fallback : nil
    }

    /// An inline error message when the field is non-blank but not a usable https base URL.
    static func error(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return url(trimmed) == nil
            ? "Enter a full https URL including the host, e.g. https://ghe.example.com/api/v3"
            : nil
    }
}

#if DEBUG
#Preview("AccountsPane") {
    AccountsPane(store: AppStore())
        .frame(width: Theme.Layout.settingsWidth, height: Theme.Layout.settingsHeight)
        .background(Surface.canvas)
}
#endif
