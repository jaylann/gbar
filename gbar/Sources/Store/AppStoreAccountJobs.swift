import Foundation

/// Running the many small requests of a CI hydration wave: a few at a time, and none for an account
/// that GitHub has asked to hold off.
extension AppStore {
    /// Something to fetch with one account's client. `run` deals with failures itself and throws for
    /// a rate limit only (see `GitHubClient.unlessLimited`).
    struct AccountJob<Output: Sendable> {
        let accountID: Account.ID
        let run: @Sendable () async throws -> Output
    }

    /// Run `jobs`, `checksConcurrency` at a time, and hand each output to `receive` as it comes in.
    /// The first rate limit an account runs into is recorded and drops the jobs it has left, while
    /// the other accounts carry on. Returns the accounts that were stopped that way. Once a newer
    /// wave has superseded `generation`, nothing more is started or received.
    @discardableResult
    func run<Output: Sendable>(
        _ jobs: [AccountJob<Output>],
        generation: Int,
        receive: (Output) -> Void
    ) async
    -> Set<Account.ID> {
        await withTaskGroup(of: (Account.ID, Result<Output, Error>).self) { group in
            var limited: Set<Account.ID> = []
            var next = 0
            func schedule() {
                while next < jobs.count, limited.contains(jobs[next].accountID) {
                    next += 1
                }
                guard next < jobs.count else { return }
                let job = jobs[next]
                next += 1
                group.addTask {
                    do {
                        return try await (job.accountID, .success(job.run()))
                    } catch {
                        return (job.accountID, .failure(error))
                    }
                }
            }
            for _ in 0..<Self.checksConcurrency {
                schedule()
            }
            while let (accountID, result) = await group.next() {
                guard checksGeneration == generation else { continue }
                switch result {
                case let .success(output): receive(output)
                case let .failure(error):
                    // Requests already under way run into the same limit; the first one said it all.
                    if limited.insert(accountID).inserted { recordRateLimit(from: error) }
                }
                schedule()
            }
            return limited
        }
    }

    private func recordRateLimit(from error: Error) {
        guard case let .rateLimited(until) = error as? GitHubClient.ClientError else { return }
        recordRateLimit(until: until)
    }
}
