import Foundation

/// A reconnect came back with somebody else's token: the browser was signed in to GitHub as
/// `actual` while the account being reconnected is `expected`.
struct LoginMismatch: Error {
    let expected: String
    let actual: String
}

/// Maps low-level auth failures (`DeviceFlowClient.DeviceFlowError`, `GitHubClient.ClientError`,
/// transport errors) to a single friendly, actionable line for the sign-in / reconnect UI.
///
/// Pure and UI-free so it's unit-testable and reusable from both the Settings sign-in flow and
/// the in-place 401 reconnect prompt. Approving and merging have a wording of their own, see
/// `message(for:during:on:apiBaseURL:)`.
enum AuthErrorCopy {
    /// Copy for an account whose token was rejected or is missing, wherever that turned up.
    static let sessionExpired = "Session expired — reconnect in Settings."

    /// The host as people know it: `github.com`, or the Enterprise host.
    static func hostName(_ apiBaseURL: URL) -> String {
        AppConfig.webBaseURL(forAPI: apiBaseURL).host ?? "GitHub"
    }

    /// Copy for a host that didn't answer, named because one of several accounts may be the only
    /// one affected (an Enterprise host without the VPN).
    static func unreachable(_ apiBaseURL: URL) -> String {
        "Couldn't reach \(hostName(apiBaseURL)). Check your connection and try again."
    }

    /// What was going on, because that decides what the user can do about an error.
    enum Flow {
        /// Adding an account in Settings, with the client ID and the API base URL under "Advanced".
        case signIn
        /// Renewing the session of an account, in the menu or in Settings. There is nothing to set.
        case reconnect
    }

    /// `message(for:)` for a sign-in at a known host, naming that host where it matters.
    static func message(for error: Error, during flow: Flow, at apiBaseURL: URL) -> String {
        let host = hostName(apiBaseURL)
        switch (error, flow) {
        case (is URLError, _):
            return unreachable(apiBaseURL)
        // Asking for a device code is the only step that fails like this, and it answers a client ID
        // it doesn't know with a 404.
        case (DeviceFlowClient.DeviceFlowError.http(404), .signIn):
            return "\(host) doesn't know this OAuth App client ID. Check it under Advanced."
        case (DeviceFlowClient.DeviceFlowError.http(404), .reconnect):
            return "\(host) doesn't know the OAuth App this account signed in with. Add the account again in Settings."
        case (GitHubClient.ClientError.badURL, .reconnect),
             (GitHubClient.ClientError.http(404), .reconnect):
            return "\(host) didn't answer as expected. Add the account again in Settings."
        default:
            return message(for: error)
        }
    }

    /// Best-effort friendly message for any error thrown along an auth path.
    static func message(for error: Error) -> String {
        switch error {
        case let flow as DeviceFlowClient.DeviceFlowError:
            message(forDeviceFlow: flow)
        case let client as GitHubClient.ClientError:
            message(forClient: client)
        case let mismatch as LoginMismatch:
            "You signed in as \(mismatch.actual), but this account is \(mismatch.expected). "
                + "Switch accounts on GitHub, then try again."
        case is URLError:
            "Couldn't reach GitHub. Check your connection and try again."
        default:
            "Sign-in failed. Please try again."
        }
    }

    static func message(forDeviceFlow error: DeviceFlowClient.DeviceFlowError) -> String {
        switch error {
        case .authorizationPending:
            "Still waiting for you to authorize gbar in the browser…"
        case .slowDown:
            "GitHub asked us to slow down — still waiting for authorization…"
        case .expiredToken:
            "The code expired before you authorized it. Start again to get a new code."
        case .accessDenied:
            "Authorization was denied. Try again and approve gbar to continue."
        case let .http(code):
            httpMessage(code)
        case let .unexpected(detail):
            "GitHub returned an unexpected response (\(detail)). Try again."
        }
    }

    static func message(forClient error: GitHubClient.ClientError) -> String {
        switch error {
        case let .http(code): httpMessage(code)
        case .badURL: "That API base URL looks invalid — check it under Advanced."
        case let .rateLimited(until): rateLimitMessage(retryBy: until)
        // The batch hydration catches `.graphQL` and falls back to REST, so it never reaches
        // user-facing copy; map it to the generic message defensively.
        case .graphQL: "Something went wrong talking to GitHub. Try again."
        }
    }

    /// Copy for a refresh that ran into the rate limit. The next one comes by itself, at the time
    /// GitHub named if it did.
    static func rateLimitMessage(until: Date?) -> String {
        guard let until, until > Date() else {
            return "Rate limited by GitHub — retrying shortly."
        }
        return "Rate limited by GitHub — retrying at \(clockTime(until))."
    }

    private static func clockTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// Shared copy for an HTTP status, so device-flow and REST failures speak the same language.
    private static func httpMessage(_ code: Int) -> String {
        switch code {
        case 401:
            "That token was rejected. Check it hasn't expired and has the required scopes (repo, notifications)."
        case 403:
            "GitHub refused the request — you may be rate-limited or the token is missing scopes. Try again later."
        case 429:
            "GitHub rate-limited the request. Try again in a little while."
        case 404:
            "GitHub couldn't find that endpoint. Check the API base URL for your host under Advanced."
        case 405:
            "GitHub won't merge this PR — it's likely blocked by required checks or reviews."
        case 409:
            "This PR changed on GitHub (new commits or a merge conflict). Refresh and try again."
        case 422:
            "GitHub rejected the request. The PR may already be merged, closed, or missing required approvals."
        case 500...599:
            "GitHub is having trouble right now. Try again in a moment."
        default:
            "GitHub returned an error (HTTP \(code)). Try again."
        }
    }
}

// MARK: - Actions on a PR

extension AuthErrorCopy {
    enum QuickAction: String {
        case approve
        case merge
    }

    /// Why an approval or a merge didn't happen, starting with the PR it was for. The same status
    /// means something else here than at sign-in, where a 404 points at the API base URL.
    static func message(
        for error: Error,
        during action: QuickAction,
        on ref: String,
        apiBaseURL: URL
    )
    -> String {
        switch error {
        case is URLError:
            "\(ref): \(unreachable(apiBaseURL))"
        case let GitHubClient.ClientError.http(code):
            code == 409 && action == .merge
                ? "\(ref) has new commits. Refresh and check them before you merge."
                : "\(ref): \(httpMessage(code, during: action))"
        case let GitHubClient.ClientError.rateLimited(until):
            "\(ref): \(rateLimitMessage(retryBy: until))"
        default:
            "Failed to \(action.rawValue) \(ref)."
        }
    }

    private static func httpMessage(_ code: Int, during action: QuickAction) -> String {
        switch (code, action) {
        case (403, _):
            "GitHub refused. Check that your token has the repo scope and write access to the repo."
        case (404, _):
            "GitHub couldn't find this PR, or your token can't see it."
        case (409, .approve):
            "This PR changed on GitHub. Refresh and try again."
        case (422, .approve):
            "GitHub rejected the approval. The PR may be closed, or it may be your own."
        case (422, .merge):
            "GitHub rejected the merge. The PR may already be merged or closed."
        default:
            httpMessage(code)
        }
    }

    /// Unlike a refresh, an action or a sign-in is not repeated by itself, so this says when the user
    /// can try again.
    private static func rateLimitMessage(retryBy until: Date?) -> String {
        guard let until, until > Date() else {
            return "Rate limited by GitHub. Try again in a few minutes."
        }
        return "Rate limited by GitHub. Try again at \(clockTime(until))."
    }
}
