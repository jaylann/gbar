import AppKit
import SwiftUI

/// A circular user/org avatar. Loads from a URL, shimmers while loading, and falls
/// back to the login's initial on a color derived deterministically from the login —
/// so a missing image is still identifiable and stable across refreshes.
struct Avatar: View {
    let login: String
    var url: URL?
    var size: Size = .small

    enum Size {
        case small
        case medium
        case large

        var diameter: CGFloat {
            switch self {
            case .small: 20
            case .medium: 28
            case .large: 32
            }
        }
    }

    /// The loaded image once fetched. A cache hit is read synchronously in `body` (below), so this
    /// only matters for the async miss path: the same avatar sits on many rows, and each refresh
    /// can mount new ones, so decoding a fresh `NSImage` per mount would add up.
    @State private var loaded: NSImage?
    /// The load finished without an image (transport error / non-2xx / decode failure). Kept
    /// distinct from "still loading" so a failed avatar falls back to the identifiable monogram
    /// rather than a permanent gray placeholder.
    @State private var failed = false

    var body: some View {
        // Prefer the async-loaded image, else a synchronous cache hit — reading the decoded image
        // straight from the shared cache avoids a one-frame placeholder flash when a recycled row
        // rebinds to an already-seen avatar.
        let image = loaded ?? url.flatMap { AvatarImageCache.shared.cached($0) }
        // Treat a URL the shared cache already knows failed as failed straight away, so a recycled
        // row for a broken avatar shows the monogram without a redacted-placeholder flash.
        let didFail = failed || (url.map { AvatarImageCache.shared.hasFailed($0) } ?? false)
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else if url == nil || didFail {
                fallback
            } else {
                fallback.redacted(reason: .placeholder)
            }
        }
        .frame(width: size.diameter, height: size.diameter)
        .clipShape(Circle())
        // Re-run when the row recycles onto a different avatar; cancels the previous load.
        .task(id: url) {
            failed = false
            guard let url else {
                loaded = nil
                return
            }
            if let hit = AvatarImageCache.shared.cached(url) {
                loaded = hit
                return
            }
            let result = await AvatarImageCache.shared.image(for: url)
            // The view identity may have rebound to a new URL while the shared fetch was in flight;
            // don't write a stale result over the newer load.
            guard !Task.isCancelled else { return }
            if let result {
                loaded = result
            } else {
                failed = true
            }
        }
    }

    private var fallback: some View {
        generatedColor
            .overlay {
                Text(initial)
                    .font(.system(size: size.diameter * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
    }

    private var initial: String {
        guard let first = login.first else { return "?" }
        return String(first).uppercased()
    }

    /// Stable hue from the login so the same user always gets the same swatch.
    private var generatedColor: Color {
        let hash = login.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $0 &+ $1.value }
        let hue = Double(hash % 360) / 360
        return Color(hue: hue, saturation: 0.55, brightness: 0.65)
    }
}

/// Process-wide cache of decoded avatar images. Keyed by URL, it holds the already-decoded
/// `NSImage` so a newly mounted row with an already seen avatar renders synchronously
/// instead of re-fetching and re-decoding (which `AsyncImage` does on every mount). Concurrent
/// loads of the same URL are coalesced onto one in-flight task. `@MainActor`-isolated so the
/// non-`Sendable` `NSImage`s never cross an actor boundary — only `Data` is fetched off-actor.
@MainActor
final class AvatarImageCache {
    static let shared = AvatarImageCache()

    /// Soft cap on distinct cached avatars. A menu-bar session rarely sees this many, but bound it
    /// so a long-lived agent process can't grow the cache unboundedly; the oldest-inserted entry is
    /// evicted past the cap.
    private static let capacity = 256

    /// How long a failed URL is left alone. Long enough not to repeat a doomed fetch for every row,
    /// short enough that avatars missed while offline come back the next time the menu opens.
    static let retryInterval: TimeInterval = 5 * 60

    /// The clock and the network, replaceable in tests.
    private let now: () -> Date
    private let fetch: @Sendable (URL) async -> Data?

    init(
        now: @escaping () -> Date = Date.init,
        fetch: @escaping @Sendable (URL) async -> Data? = AvatarImageCache.fetchData
    ) {
        self.now = now
        self.fetch = fetch
    }

    private var images: [URL: NSImage] = [:]
    private var order: [URL] = []
    /// In-flight fetches, keyed by URL and coalesced. The task yields only `Sendable` `Data` — the
    /// `NSImage` decode happens back here on the main actor, so a non-`Sendable` `NSImage` never
    /// crosses an actor boundary (which Swift 6 strict concurrency rejects).
    private var inFlight: [URL: Task<Data?, Never>] = [:]
    /// When each URL last failed to load — a negative cache so scrolling past a broken avatar doesn't
    /// re-issue the doomed fetch on every row mount. Holds for `retryInterval`; bounded like `images`.
    private var failures: [URL: Date] = [:]

    /// A synchronous cache hit, if the image is already decoded and resident.
    func cached(_ url: URL) -> NSImage? {
        images[url]
    }

    /// Whether this URL failed to load a moment ago (used to show the monogram fallback without
    /// retrying).
    func hasFailed(_ url: URL) -> Bool {
        failures[url].map { now().timeIntervalSince($0) < Self.retryInterval } ?? false
    }

    /// Return the decoded image, fetching and caching it on a miss. Coalesces concurrent callers
    /// for the same URL onto a single download+decode; a recently failed URL returns `nil` fast.
    func image(for url: URL) async -> NSImage? {
        if let hit = images[url] { return hit }
        if hasFailed(url) { return nil }
        // Coalesce concurrent callers onto one download; the task returns Sendable Data only.
        let task: Task<Data?, Never>
        if let existing = inFlight[url] {
            task = existing
        } else {
            task = Task { [fetch] in await fetch(url) }
            inFlight[url] = task
        }
        let data = await task.value
        // A coalesced caller may have already decoded + cached (or negatively cached) this URL
        // while we were suspended — reuse that rather than decoding a second time.
        if let hit = images[url] { return hit }
        if hasFailed(url) { return nil }
        // Decode on the main actor so the non-Sendable NSImage never crosses an actor boundary.
        let image = data.flatMap { NSImage(data: $0) }
        finish(image, for: url)
        return image
    }

    /// Record a completed load: clear the in-flight entry, then cache the image or mark the URL
    /// failed.
    private func finish(_ image: NSImage?, for url: URL) {
        inFlight[url] = nil
        guard let image else {
            failures[url] = now()
            if failures.count > Self.capacity, let oldest = failures.min(by: { $0.value < $1.value }) {
                failures[oldest.key] = nil
            }
            return
        }
        failures[url] = nil
        if images[url] == nil { order.append(url) }
        images[url] = image
        if order.count > Self.capacity {
            let evicted = order.removeFirst()
            images[evicted] = nil
        }
    }

    /// Fetch the raw bytes off the main actor. Returns only `Sendable` `Data` so the `NSImage`
    /// decode happens back on the main actor; a non-2xx response or transport error yields `nil`.
    nonisolated static func fetchData(_ url: URL) async -> Data? {
        guard let (data, response) = try? await URLSession.shared.data(from: url) else { return nil }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
        return data
    }
}

#if DEBUG
#Preview("Avatar") {
    HStack(spacing: Theme.Spacing.md) {
        Avatar(login: "jaylann", size: .small)
        Avatar(login: "octocat", size: .medium)
        Avatar(login: "github", size: .large)
    }
    .padding(Theme.Spacing.xl)
}
#endif
