import Foundation

/// Lenient decoding of the persisted lists (accounts, saved queries). Split out of `AppStore` (which
/// is at its SwiftLint `file_length` budget) — the logic is pure and static, so it composes cleanly
/// here.
extension AppStore {
    /// Decode the persisted accounts blob **leniently**. A strict `[Account].self` decode would
    /// silently sign the user out of every account and orphan their Keychain tokens over one bad
    /// element. Returns empty if the blob isn't a JSON array.
    static func decodePersistedAccounts(from data: Data) -> [Account] {
        decodeLeniently([Account].self, from: data, what: "accounts") ?? []
    }

    /// Decode the persisted saved queries, just as leniently: one bad entry must not cost the user
    /// the others. An empty list is a choice and stays empty. If nothing of a list could be read,
    /// the defaults take over, so the menu isn't left without a single section.
    static func decodeSavedQueries(from data: Data) -> [SearchQuery.Section] {
        decodeLeniently([SearchQuery.Section].self, from: data, what: "saved queries") ?? SearchQuery.defaults
    }

    /// Decode an array element by element, skipping any malformed one (e.g. a field a newer build
    /// added, or a corrupt entry) and logging how many were dropped. nil if the data isn't a JSON
    /// array, or holds nothing but malformed elements.
    private static func decodeLeniently<Element: Decodable>(
        _: [Element].Type,
        from data: Data,
        what: String
    )
    -> [Element]? {
        do {
            let decoded = try JSONDecoder().decode([FailableDecodable<Element>].self, from: data)
            let elements = decoded.compactMap(\.value)
            let dropped = decoded.count - elements.count
            guard dropped > 0 else { return elements }
            Log.store
                .error("\(what, privacy: .public) decode dropped \(dropped, privacy: .public) malformed element(s)")
            return elements.isEmpty ? nil : elements
        } catch {
            Log.store
                .error("\(what, privacy: .public) decode failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}

/// Decodes `T`, capturing a per-element decode failure as `nil` rather than aborting the whole
/// container — so one corrupt element in a persisted array can't drop every sibling.
private struct FailableDecodable<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = try? container.decode(T.self)
    }
}
