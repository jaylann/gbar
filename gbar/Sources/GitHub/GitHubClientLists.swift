import Foundation

/// Reading the lists that didn't fit into a GraphQL batch to the end. The batch asks for one page of
/// check runs and reviews per PR, which nearly always is all there is.
extension GitHubClient {
    /// Fetch the cut-off lists of `bundles` over REST, which pages. Only those: everything else in
    /// the bundle is complete. Throws on a rate limit, so the caller backs off. After any other
    /// failure a list stays cut short and says so, and then it doesn't count as a pass.
    func completingLists(of bundles: [PRRef: PullRequestBundle]) async throws -> [PRRef: PullRequestBundle] {
        let cut = bundles.filter { $0.value.checksTruncated || $0.value.reviewsTruncated }
        guard !cut.isEmpty else { return bundles }
        return try await withThrowingTaskGroup(of: (PRRef, PullRequestBundle).self) { group in
            for (ref, bundle) in cut {
                group.addTask { try await (ref, completing(bundle, of: ref)) }
            }
            var result = bundles
            for try await (ref, bundle) in group {
                result[ref] = bundle
            }
            return result
        }
    }

    private func completing(_ bundle: PullRequestBundle, of ref: PRRef) async throws -> PullRequestBundle {
        var completed = bundle
        if bundle.checksTruncated {
            let head = bundle.detail.head.sha
            let list = try await Self.unlessLimited { try await checkRuns(repo: ref.repo, ref: head) }
            if let list {
                completed.checkRuns = list.runs
                completed.checksTruncated = list.isTruncated
            }
        }
        if bundle.reviewsTruncated {
            // Not named `reviews`: Xcode 16.4 can't tell the constant from the method it calls.
            let list = try await Self.unlessLimited { try await reviews(repo: ref.repo, number: ref.number) }
            if let list {
                completed.reviews = list
                completed.reviewsTruncated = false
            }
        }
        return completed
    }

    /// `try?` for a request the caller can do without, except that a rate limit still throws: it
    /// means to stop asking, not to go on with the next request.
    static func unlessLimited<Answer: Sendable>(_ request: () async throws -> Answer) async throws -> Answer? {
        do {
            return try await request()
        } catch let error as ClientError where error.isRateLimit {
            throw error
        } catch {
            Log.network.debug("optional request failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
