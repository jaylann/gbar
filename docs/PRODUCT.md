# gbar — product definition

**gbar** is a macOS menu-bar window that aggregates everything you care about on GitHub
into one glanceable place. It's inspired by [PullBar](https://github.com/menubar-apps/PullBar)
but aims broader — a *general* GitHub bar, not a PR-only viewer.

## Principles

1. **Glanceable.** The most important state (PRs needing your review, failing CI, new
   review requests) is visible from the menu bar icon/badge without opening anything.
2. **Source-available, self-hostable, no paid clones.** Anyone can run, self-host and
   modify gbar for free. The [PolyForm Shield](../LICENSE) license forbids using it to
   build a competing product — so the paid tier that funds the project stays viable.
3. **Bring-your-own auth, or pay for convenience.** Free users register their own GitHub
   OAuth App (device flow, no backend). Paid users get a pre-configured build.

## Feature scope

### v1 (MVP)
- **Pull requests:** created / assigned / review-requested / mentioned. Per PR: title,
  number, repo, author, approval count, +/- line counts, age.
- **Issues:** created / assigned / mentioned.
- **Checks / CI:** per-check-run status (success / failure / pending) on each PR.
- **Quick actions:** open in browser, approve, merge, mark notification read.
- **Desktop notifications:** new PRs, review requests assigned to you, status changes.
- **Multiple accounts / orgs** and **GitHub Enterprise** (custom API base URL).
- **Custom saved queries:** arbitrary GitHub search strings become menu sections.
- **Starred signal:** a star marker on any PR/issue/inbox row whose repo you've starred,
  plus a cross-tab "Starred" filter (read-only; sourced from `/user/starred`).
- **Watchlist → Actions & Releases:** a curated set of `owner/name` repos (Settings ▸
  Watchlist) feeds two tabs — GitHub Actions workflow runs (incl. non-PR / scheduled /
  manual runs) and a "what shipped" releases digest. The watchlist is the *only* scope for
  these per-repo surfaces, keeping the request fan-out bounded.
- **Keyboard:** the menu works without a mouse — rows, tabs, search, refresh, Settings.
  Approving and merging stay deliberate: no single key does either.
- Configurable poll interval; menu-bar badge with counts.

### Backlog (post-v1)
Keeps the "general GitHub bar" promise:
- **Discussions**, **gists**.
- **Real-time** updates via a hosted webhook backend (the paid convenience tier), instead
  of polling.

## Authentication

- **Device flow** is primary: needs only a **public client ID** — no client secret, no
  callback server. Ideal for a desktop app.
- **Free / self-host:** user supplies their own OAuth App client ID (see
  [`SELF-HOST.md`](SELF-HOST.md)).
- **Paid / hosted:** build ships with the licensor's client ID pre-baked.
- **Fallback:** classic personal access token (PAT) for zero-OAuth setups.
- Tokens live in the **macOS Keychain**.

## Configuration surface

Injected at build time via `Tuist/Config/{Debug,Release}.xcconfig` → Info.plist:
- `GH_OAUTH_CLIENT_ID` — blank for self-host builds (prompt at runtime), pre-filled for paid.
- `GH_API_BASE_URL` — defaults to `https://api.github.com`; overridden for Enterprise.

## Distribution

The **paid build** ships as a **Developer ID Application–signed, notarized and stapled**
DMG attached to each GitHub Release, installable via a Homebrew cask
(`brew install --cask jaylann/tap/gbar`) — it opens with no Gatekeeper prompt. The release
workflow (`release.yml`) signs, notarizes, staples and publishes the DMG, then bumps the cask.

**Self-host** builds are still fully supported: a fork with no signing secrets produces an
ad-hoc-signed, un-notarized DMG (first launch needs right-click → Open), or you can
`just dmg` locally. Only the signed release bakes in the licensor's OAuth client ID; self-host
builds ship a blank one and prompt at runtime.
