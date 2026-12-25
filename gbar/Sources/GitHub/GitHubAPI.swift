import Foundation

/// Which GitHub merge strategy to use when merging a pull request. Raw values match the
/// `merge_method` strings the REST API expects.
enum MergeMethod: String, CaseIterable {
    case merge
    case squash
    case rebase

    /// Button text for the inline merge-method picker. Text (not an SF Symbol) reads clearer
    /// for three near-synonymous strategies, and the row is the only consumer.
    var label: String {
        switch self {
        case .merge: "Merge"
        case .squash: "Squash"
        case .rebase: "Rebase"
        }
    }
}

/// One PR to hydrate in a batch: repo `owner/name` slug + number.
struct PRRef: Hashable {
    let repo: String
    let number: Int
}

/// Detail + reviews + check-runs + the viewer's repo merge signals for one PR, in the same
/// decoded shapes the REST path produces — so the store's existing `deriveGate`/`ciRollup` logic
/// consumes a batched result unchanged. `mergeInfo` is nil when GraphQL omitted the repo's
/// permissions (→ an optimistic gate, matching a missing `repoMergeInfo` cache entry).
struct PullRequestBundle {
    let detail: PullRequestDetail
    var reviews: [PullRequestReview]
    var checkRuns: [CheckRun]
    let mergeInfo: RepoMergeInfo?
    /// The query reads one page of each list. Whether there was more, which `GitHubClient` then
    /// fetches over REST; still true in its answer only if that didn't get to the end either.
    var checksTruncated = false
    var reviewsTruncated = false
}

/// The GitHub data surface gbar needs. A protocol so the store can be tested against a
/// fake, and so a future hosted/webhook backend can drop in behind the same interface.
protocol GitHubAPI: Sendable {
    /// Fetch the authenticated user (`GET /user`) — resolves a token to its account, used to
    /// label and validate accounts on add.
    func currentUser() async throws -> GitHubUser
    /// Run a `/search/issues` query and return the matching PRs/issues, together with what GitHub
    /// said about how complete that answer is.
    func searchIssues(_ query: String) async throws -> SearchResponse
    /// Fetch the full detail for a single pull request (`owner/name` slug + number).
    func pullRequest(repo: String, number: Int) async throws -> PullRequestDetail
    /// Fetch the reviews submitted on a pull request (`owner/name` slug + number).
    func reviews(repo: String, number: Int) async throws -> [PullRequestReview]
    /// Batch-hydrate many PRs — detail + reviews + check-runs + repo merge signals — in one (or a
    /// few internally-chunked) GraphQL round-trip(s), collapsing the per-PR REST N+1. Best-effort
    /// per node: a PR the viewer can't resolve comes back absent (skipped, like a failed REST
    /// fetch). Throws on a transport/decode/whole-response GraphQL failure so the caller can fall
    /// back to the per-PR REST path (GitHub Enterprise servers may not expose every field), and
    /// `GitHubGraphQL.BudgetSpent` when it should wait instead.
    func pullRequestBatch(_ refs: [PRRef]) async throws -> [PRRef: PullRequestBundle]
    /// Fetch a repository's detail (`owner/name` slug) — used for the viewer's permissions.
    func repository(repo: String) async throws -> RepositoryInfo
    /// Submit an approving review on a pull request, with an optional review body.
    func approvePullRequest(repo: String, number: Int, body: String?) async throws
    /// Merge a pull request using the given strategy. `sha` is the head commit the user was shown:
    /// GitHub refuses the merge (409) when the PR's head has moved past it. `nil` merges whatever
    /// the head is.
    func mergePullRequest(repo: String, number: Int, method: MergeMethod, sha: String?) async throws
    /// Mark a notification thread as read.
    func markNotificationRead(threadID: String) async throws
    /// Mark the authenticated user's notifications as read (`PUT /notifications`), except threads
    /// updated after `lastReadAt` — those arrived since the inbox was fetched and are still unseen.
    func markAllNotificationsRead(lastReadAt: Date) async throws
    /// Fetch the signed-in user's unread notifications. Paginated internally, up to a page cap.
    func notifications() async throws -> [GitHubNotification]
    /// Fetch the check runs for a commit (`owner/name` slug + git ref/SHA). Paginated internally, up
    /// to a page cap; the list says whether it reached the end.
    func checkRuns(repo: String, ref: String) async throws -> CheckRunList
    /// Fetch the `owner/name` slugs of every repository the viewer has starred. Paginated
    /// internally; the result is a cross-tab "starred" signal, not a browsable list.
    func starredRepos() async throws -> [String]
    /// Fetch the most recent GitHub Actions workflow runs for a repo (`owner/name` slug).
    func workflowRuns(repo: String) async throws -> [WorkflowRun]
    /// Fetch the most recent releases for a repo (`owner/name` slug).
    func releases(repo: String) async throws -> [Release]
}

/// Live GitHub REST client. v1 uses polling over `/search/issues`; richer surfaces
/// (checks, notifications, quick actions) are on the roadmap in docs/PRODUCT.md.
struct GitHubClient: GitHubAPI {
    enum ClientError: Error, Equatable {
        case http(Int)
        case badURL
        /// GitHub reported a primary/secondary rate limit (any 429, or a 403 that says so — a plain
        /// 403 is a refusal and stays `.http(403)`). `until` is when access is expected back, nil
        /// when GitHub didn't say (see `rateLimitReset`). The poll loop backs off to this time
        /// instead of hammering the same cadence into a longer lockout.
        case rateLimited(until: Date?)
        /// A GraphQL response carried a top-level `errors` array with no usable `data` (a malformed
        /// query, a revoked scope, or a GHE version missing a requested field). The batch caller
        /// catches this and falls back to the per-PR REST hydration.
        case graphQL(String)

        var isRateLimit: Bool {
            if case .rateLimited = self { true } else { false }
        }
    }

    let baseURL: URL
    let token: String
    private let session: URLSession

    init(baseURL: URL, token: String, session: URLSession = Self.liveSession) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    /// The session backing every live request. Its private `URLCache` lets conditional requests
    /// (`If-None-Match`, driven by the per-request `.reloadRevalidatingCacheData` policy) return a
    /// `304 Not Modified` when a PR's detail/reviews/check-runs haven't changed since the last
    /// poll. A 304 doesn't count against GitHub's rate limit, so re-polling an idle inbox — the
    /// per-PR hydration N+1 that otherwise exhausts the hourly core limit — costs almost nothing.
    /// Tests inject their own ephemeral session, so this is only the production default.
    static let liveSession: URLSession = {
        let config = URLSessionConfiguration.default
        // Memory-only, sized to hold a large inbox's worth of PR responses: keeps within-session
        // revalidation (the steady-state poll that would otherwise exhaust the hourly limit) cheap
        // via 304s, without writing private-repo PR/review bodies to disk at rest. A cold launch
        // pays one full poll before the cache warms.
        config.urlCache = URLCache(memoryCapacity: 16 << 20, diskCapacity: 0)
        // How long a silent host may hold a request (the default is 60). An account's requests run
        // one after the other and a refresh waits for all accounts, so this is what an Enterprise
        // host behind a disconnected VPN costs every other account.
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    func currentUser() async throws -> GitHubUser {
        let request = try makeRequest(path: "user")
        let data = try await execute(request)
        return try Self.decoder.decode(GitHubUser.self, from: data)
    }

    /// One page is all a section shows, so it is also as far as a search goes.
    static let searchPageSize = 50

    func searchIssues(_ query: String) async throws -> SearchResponse {
        let request = try makeRequest(
            path: "search/issues",
            queryItems: [
                URLQueryItem(name: "q", value: query),
                // Sort by recency (not GitHub's default unstable `best-match`) so the fetched
                // window is deterministic across polls: with more matches than `per_page`, an
                // unsorted query returns a shifting subset, making dormant items churn in/out
                // and re-fire "new item" notifications. Newest-updated first also reads best.
                URLQueryItem(name: "sort", value: "updated"),
                URLQueryItem(name: "order", value: "desc"),
                URLQueryItem(name: "per_page", value: String(Self.searchPageSize)),
            ]
        )
        let (data, response) = try await executeWithResponse(request)
        var answer = try Self.decoder.decode(SearchResponse.self, from: data)
        answer.hidesOrganizations = Self.hidesOrganizations(response)
        return answer
    }

    func pullRequest(repo: String, number: Int) async throws -> PullRequestDetail {
        let request = try makeRequest(path: "repos/\(repo)/pulls/\(number)")
        let data = try await execute(request)
        return try Self.decoder.decode(PullRequestDetail.self, from: data)
    }

    /// Max pages of reviews to walk. `reviewsPerPage` (100) × this cap bounds the fetch on a
    /// pathologically-reviewed PR while still reaching well past the first page.
    static let reviewsPageCap = 10
    static let reviewsPerPage = 100

    func reviews(repo: String, number: Int) async throws -> [PullRequestReview] {
        // GitHub returns reviews ascending by `submitted_at`, and the gate derivation relies on
        // "the viewer's *last* definitive review wins" — so a busy PR with more than one page of
        // reviews must be walked to the end, not truncated at the first 100 (which would keep only
        // the oldest reviews and drop the current verdict). Paginate via the `Link` header, capped.
        var all: [PullRequestReview] = []
        var page = 1
        while page <= Self.reviewsPageCap {
            let request = try makeRequest(
                path: "repos/\(repo)/pulls/\(number)/reviews",
                queryItems: [
                    URLQueryItem(name: "per_page", value: String(Self.reviewsPerPage)),
                    URLQueryItem(name: "page", value: String(page)),
                ]
            )
            let (data, response) = try await executeWithResponse(request)
            try all.append(contentsOf: Self.decoder.decode([PullRequestReview].self, from: data))
            guard Self.hasNextPage(response) else { return all }
            page += 1
        }
        // Hit the cap with a `rel="next"` still advertised: we keep the OLDEST pages, so the
        // viewer's newest verdict may be missing and the derived gate can read stale. Rare (needs
        // >`reviewsPageCap * reviewsPerPage` reviews), but log it — same as `starredRepos`.
        let cap = Self.reviewsPageCap * Self.reviewsPerPage
        Log.network
            .warning("reviews for \(repo, privacy: .public)#\(number) truncated at \(cap, privacy: .public)")
        return all
    }

    func repository(repo: String) async throws -> RepositoryInfo {
        let request = try makeRequest(path: "repos/\(repo)")
        let data = try await execute(request)
        return try Self.decoder.decode(RepositoryInfo.self, from: data)
    }

    /// How many PRs to pack into a single GraphQL query. A point-based query stays well within
    /// GitHub's 500k-node limit at this width, and keeps any one request's response bounded; the
    /// chunks run sequentially so a large inbox never fans out a burst of concurrent POSTs.
    static let graphQLBatchSize = 25

    func pullRequestBatch(_ refs: [PRRef]) async throws -> [PRRef: PullRequestBundle] {
        guard !refs.isEmpty else { return [:] }
        let endpoint = AppConfig.graphQLURL(forAPI: baseURL)
        var result: [PRRef: PullRequestBundle] = [:]
        // Chunk sequentially: one POST per ≤`graphQLBatchSize` PRs, merged into the result. A
        // per-chunk failure propagates so the whole account falls back to REST (partial GraphQL +
        // partial REST would double-hydrate and muddy the request-budget win).
        for chunk in refs.chunked(into: Self.graphQLBatchSize) {
            let payload = GitHubGraphQL.batchQuery(for: chunk)
            let request = try makeGraphQLRequest(url: endpoint, body: payload)
            let (data, response) = try await executeWithResponse(request)
            let bundles = try GitHubGraphQL.decodeBatch(
                data,
                for: chunk,
                rateLimitReset: Self.rateLimitReset(from: response)
            )
            try await result.merge(completingLists(of: bundles)) { _, new in new }
        }
        return result
    }

    func approvePullRequest(repo: String, number: Int, body: String?) async throws {
        var payload = ["event": "APPROVE"]
        if let body, !body.isEmpty { payload["body"] = body }
        let request = try makeRequest(
            path: "repos/\(repo)/pulls/\(number)/reviews",
            method: "POST",
            body: payload
        )
        _ = try await execute(request)
    }

    func mergePullRequest(repo: String, number: Int, method: MergeMethod, sha: String?) async throws {
        var payload = ["merge_method": method.rawValue]
        if let sha { payload["sha"] = sha }
        let request = try makeRequest(
            path: "repos/\(repo)/pulls/\(number)/merge",
            method: "PUT",
            body: payload
        )
        _ = try await execute(request)
    }

    func markNotificationRead(threadID: String) async throws {
        let request = try makeRequest(path: "notifications/threads/\(threadID)", method: "PATCH")
        _ = try await execute(request)
    }

    func markAllNotificationsRead(lastReadAt: Date) async throws {
        let request = try makeRequest(
            path: "notifications",
            method: "PUT",
            body: ["last_read_at": Self.isoPlain.format(lastReadAt)]
        )
        _ = try await execute(request)
    }

    /// Max pages of the inbox to walk, at GitHub's largest page size for this endpoint. Older
    /// threads than that aren't listed; "Mark all read" still covers them.
    static let notificationsPageCap = 4
    static let notificationsPerPage = 50

    func notifications() async throws -> [GitHubNotification] {
        var threads: [GitHubNotification] = []
        // A thread arriving between two requests shifts the rest down a page, so one can come back
        // twice. The id is the row's identity, so keep the first only.
        var seen = Set<String>()
        for page in 1...Self.notificationsPageCap {
            let request = try makeRequest(
                path: "notifications",
                queryItems: [
                    URLQueryItem(name: "per_page", value: String(Self.notificationsPerPage)),
                    URLQueryItem(name: "page", value: String(page)),
                ]
            )
            let (data, response) = try await executeWithResponse(request)
            let batch = try Self.decoder.decode([GitHubNotification].self, from: data)
            threads.append(contentsOf: batch.filter { seen.insert($0.id).inserted })
            guard Self.hasNextPage(response) else { return threads }
        }
        let cap = Self.notificationsPageCap * Self.notificationsPerPage
        Log.network.info("inbox truncated at \(cap, privacy: .public) threads")
        return threads
    }

    /// Max pages of a commit's check runs to walk. Big monorepos run a few hundred.
    static let checkRunsPageCap = 10
    static let checkRunsPerPage = 100

    func checkRuns(repo: String, ref: String) async throws -> CheckRunList {
        var runs: [CheckRun] = []
        // As with the inbox, a run that starts between two requests can push another onto the next
        // page, where it comes back twice.
        var seen = Set<Int>()
        for page in 1...Self.checkRunsPageCap {
            let request = try makeRequest(
                path: "repos/\(repo)/commits/\(ref)/check-runs",
                queryItems: [
                    URLQueryItem(name: "per_page", value: String(Self.checkRunsPerPage)),
                    URLQueryItem(name: "page", value: String(page)),
                ]
            )
            let (data, response) = try await executeWithResponse(request)
            let batch = try Self.decoder.decode(CheckRunsResponse.self, from: data).checkRuns
            runs.append(contentsOf: batch.filter { seen.insert($0.id).inserted })
            guard Self.hasNextPage(response) else { return CheckRunList(runs: runs) }
        }
        let cap = Self.checkRunsPageCap * Self.checkRunsPerPage
        Log.network.info("check runs of \(repo, privacy: .public) truncated at \(cap, privacy: .public)")
        return CheckRunList(runs: runs, isTruncated: true)
    }

    /// Max pages of starred repos to walk. `starredPerPage` (100) × this cap bounds how many
    /// slugs the signal covers — plenty for a membership check, and a hard stop so an account
    /// that stars thousands of repos can't stall a refresh.
    static let starredPageCap = 5
    static let starredPerPage = 100

    func starredRepos() async throws -> [String] {
        var slugs: [String] = []
        var page = 1
        while page <= Self.starredPageCap {
            let request = try makeRequest(
                path: "user/starred",
                queryItems: [
                    URLQueryItem(name: "per_page", value: String(Self.starredPerPage)),
                    URLQueryItem(name: "page", value: String(page)),
                ]
            )
            let (data, response) = try await executeWithResponse(request)
            try slugs.append(contentsOf: Self.decoder.decode([StarredRepo].self, from: data).map(\.fullName))
            // Stop as soon as GitHub reports no `rel="next"` — the last page is usually short of
            // `per_page`, so this avoids a wasted trailing request.
            guard Self.hasNextPage(response) else { return slugs }
            page += 1
        }
        Log.network
            .info("starred list truncated at \(Self.starredPageCap * Self.starredPerPage, privacy: .public) repos")
        return slugs
    }

    func workflowRuns(repo: String) async throws -> [WorkflowRun] {
        let request = try makeRequest(
            path: "repos/\(repo)/actions/runs",
            queryItems: [URLQueryItem(name: "per_page", value: "10")]
        )
        let data = try await execute(request)
        return try Self.decoder.decode(WorkflowRunsResponse.self, from: data).workflowRuns
    }

    func releases(repo: String) async throws -> [Release] {
        let request = try makeRequest(
            path: "repos/\(repo)/releases",
            queryItems: [URLQueryItem(name: "per_page", value: "5")]
        )
        let data = try await execute(request)
        return try Self.decoder.decode([Release].self, from: data)
    }

    /// Whether the response's `Link` header advertises a `rel="next"` page.
    private static func hasNextPage(_ response: HTTPURLResponse) -> Bool {
        guard let link = response.value(forHTTPHeaderField: "Link") else { return false }
        return link.contains("rel=\"next\"")
    }

    /// Whether a successful answer left out organizations the token isn't authorized for:
    /// `X-GitHub-SSO: partial-results; organizations=21955855,20582480`. (On a 403 the same header
    /// says `required`, but that is an error like any other.)
    private static func hidesOrganizations(_ response: HTTPURLResponse) -> Bool {
        response.value(forHTTPHeaderField: "X-GitHub-SSO")?.lowercased().hasPrefix("partial-results") ?? false
    }
}

// MARK: - Request plumbing

extension GitHubClient {
    /// A JSON decoder configured the way every GitHub response expects.
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = parseISO8601(string) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO8601 date: \(string)"
                )
            }
            return date
        }
        return decoder
    }()

    /// GitHub currently emits second-precision `Z` timestamps, but an endpoint or GHE version can
    /// send fractional seconds (`…:05.123Z`). Accept both so one such field can't fail the entire
    /// page decode (which the plain `.iso8601` strategy would).
    ///
    /// Uses the `Sendable` value-type `Date.ISO8601FormatStyle` rather than a shared
    /// `ISO8601DateFormatter` (which is not documented thread-safe) — this parser runs
    /// concurrently across accounts inside `performRefresh`'s `TaskGroup`.
    private static func parseISO8601(_ string: String) -> Date? {
        (try? isoFractional.parse(string)) ?? (try? isoPlain.parse(string))
    }

    private static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoPlain = Date.ISO8601FormatStyle()

    /// A shared JSON encoder for request bodies — cheaper than allocating one per request.
    private static let encoder = JSONEncoder()

    /// Build a request against `baseURL` with gbar's standard headers, optional query items,
    /// and an optional JSON body (which also sets `Content-Type`).
    private func makeRequest(
        path: String,
        method: String = "GET",
        queryItems: [URLQueryItem]? = nil,
        body: [String: String]? = nil
    ) throws
    -> URLRequest {
        guard var components = URLComponents(
            url: baseURL.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        ) else {
            throw ClientError.badURL
        }
        components.queryItems = queryItems
        // `URLComponents` leaves a literal `+` unescaped in query values, so GitHub reads it as a
        // space — a saved search like `c++` would silently become `c  `. Re-encode `+` as `%2B`.
        if let query = components.percentEncodedQuery {
            components.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw ClientError.badURL }
        // Never send the bearer token over cleartext: reject a non-https base URL (e.g. a
        // misconfigured Enterprise host pasted as `http://…`) rather than leaking credentials.
        guard url.scheme?.lowercased() == "https" else { throw ClientError.badURL }

        var request = URLRequest(url: url)
        request.httpMethod = method
        // GitHub sends `Cache-Control: private, max-age=60` + an `ETag` on these endpoints. Rather
        // than serve a ≤60s-old cached body (which left the Approve/Merge buttons stale after an
        // approve/merge until the entry expired), always revalidate with the origin: URLSession
        // sends `If-None-Match`, so a *changed* resource returns a fresh 200 (a just-mutated PR
        // reflects at once — the freshness this app needs) while an *unchanged* one returns a
        // `304 Not Modified` served from cache. A 304 doesn't count against the rate limit, so
        // re-polling an idle inbox stops burning the hourly budget. See `liveSession`.
        request.cachePolicy = .reloadRevalidatingCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("gbar", forHTTPHeaderField: "User-Agent")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try Self.encoder.encode(body)
        }
        return request
    }

    /// Build a POST to the GraphQL endpoint (a different host/path than the REST `baseURL`, so it
    /// takes an explicit `url`) carrying gbar's standard auth/version headers and a JSON body.
    /// Reuses the https guard so the bearer token never crosses cleartext. Unlike the REST helper
    /// this uses the default cache policy — GraphQL POSTs aren't cached/revalidated (no ETag), and
    /// the batch's whole value is one fresh round-trip.
    private func makeGraphQLRequest(url: URL, body: GitHubGraphQL.RequestBody) throws -> URLRequest {
        guard url.scheme?.lowercased() == "https" else { throw ClientError.badURL }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("gbar", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.encoder.encode(body)
        return request
    }

    /// Run a request and return its body, throwing `ClientError.http` on any non-2xx status.
    private func execute(_ request: URLRequest) async throws -> Data {
        try await executeWithResponse(request).0
    }

    /// Run a request and return its body **and** response, throwing `ClientError.http` on any
    /// non-2xx status. Used where a response header matters (e.g. the `Link` pagination cursor).
    private func executeWithResponse(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ClientError.http(-1) }
        if (200..<300).contains(http.statusCode) {
            // Success-path budget telemetry: GitHub returns the remaining allowance on every 2xx.
            // Logged at debug so a refresh's request cost can be watched deplete — the per-poll
            // hydration N+1 over a large PR set can exhaust the hourly core limit, and the error
            // path only surfaces the budget once we're already limited.
            if let remaining = http.value(forHTTPHeaderField: "X-RateLimit-Remaining") {
                Log.network.debug("gh budget remaining: \(remaining, privacy: .public)")
            }
            return (data, http)
        }
        // A rate limit is distinct from a plain auth/permission failure: surface it as
        // `.rateLimited` so the store backs off instead of re-polling into GitHub's secondary limit.
        if Self.isRateLimit(http, body: data) {
            throw ClientError.rateLimited(until: Self.rateLimitReset(from: http))
        }
        throw ClientError.http(http.statusCode)
    }

    /// Whether a failed response is a rate limit. A 429 always is. A 403 is one only when it says
    /// so: spent budget, `Retry-After`, or the body text of a secondary limit, which can come with
    /// neither header. `X-RateLimit-Reset` alone is no signal — GitHub sends it on every response,
    /// permission refusals included, and one refused endpoint would then stall all polling.
    private static func isRateLimit(_ http: HTTPURLResponse, body: Data) -> Bool {
        switch http.statusCode {
        case 429: true
        case 403:
            isBudgetSpent(http)
                || http.value(forHTTPHeaderField: "Retry-After") != nil
                || bodyMentionsRateLimit(body)
        default: false
        }
    }

    private static func isBudgetSpent(_ http: HTTPURLResponse) -> Bool {
        http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
    }

    /// Whether a 403 body reads as a secondary/abuse rate limit rather than a permission failure.
    private static func bodyMentionsRateLimit(_ data: Data) -> Bool {
        guard let body = String(data: data, encoding: .utf8)?.lowercased() else { return false }
        return body.contains("secondary rate limit") || body.contains("abuse")
    }

    /// When GitHub says access resumes: the `X-RateLimit-Reset` epoch once the budget is spent,
    /// otherwise `Retry-After` (relative seconds). With budget left the epoch only says when the
    /// hourly budget refills, which has nothing to do with this limit. nil when GitHub didn't say
    /// (the store then applies its own ~60s default back-off).
    private static func rateLimitReset(from http: HTTPURLResponse) -> Date? {
        if isBudgetSpent(http),
           let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Double.init)
        {
            return Date(timeIntervalSince1970: reset)
        }
        return http.value(forHTTPHeaderField: "Retry-After")
            .flatMap(Double.init)
            .map { Date().addingTimeInterval($0) }
    }
}
