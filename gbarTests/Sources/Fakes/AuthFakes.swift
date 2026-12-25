import Foundation
import XCTest
@testable import gbar

/// In-memory Keychain stand-in, shared by the topic test files. Lock-guarded because the store's
/// token hooks are `@Sendable`.
final class TokenVault: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    func get(_ account: Account) -> String? {
        lock.withLock { storage[account.keychainKey] }
    }

    func set(_ token: String?, for account: Account) {
        lock.withLock { storage[account.keychainKey] = token }
    }

    func setKey(_ key: String, _ token: String?) {
        lock.withLock { storage[key] = token }
    }
}

/// The client IDs a store asked a device-flow client for, in order.
final class ClientIDLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _ids: [String] = []

    var ids: [String] {
        lock.withLock { _ids }
    }

    func record(_ id: String) {
        lock.withLock { _ids.append(id) }
    }
}

extension AppStore {
    /// Point token storage at `vault` and the device flow at `MockURLProtocol`, so auth tests touch
    /// neither the Keychain nor the network.
    func useFakeAuth(vault: TokenVault, clientIDs: ClientIDLog = ClientIDLog()) {
        tokenForAccount = { vault.get($0) }
        storeToken = { token, key in vault.setKey(key, token) }
        deleteToken = { vault.setKey($0, nil) }
        makeDeviceFlowClient = { clientID, webBaseURL in
            clientIDs.record(clientID)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MockURLProtocol.self]
            return DeviceFlowClient(
                clientID: clientID,
                webBaseURL: webBaseURL,
                session: URLSession(configuration: config)
            )
        }
    }
}

extension XCTestCase {
    /// Wait until something a background task does has happened.
    @MainActor
    func eventually(
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

extension MockURLProtocol {
    /// Refuse the request for a device code. An unknown client ID gets a 404.
    static func refuseDeviceCode(status: Int) {
        handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
            )
            return (response, Data(#"{"error": "Not Found"}"#.utf8))
        }
    }

    /// Answer both legs of the device flow: the code request, then the poll with `tokenJSON`.
    static func stubDeviceFlow(tokenJSON: String = #"{"access_token": "gho_new"}"#) {
        handler = { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            let code = """
            {
              "device_code": "device-123",
              "user_code": "ABCD-1234",
              "verification_uri": "https://github.com/login/device",
              "interval": 0,
              "expires_in": 30
            }
            """
            let json = url.path.hasSuffix("/login/device/code") ? code : tokenJSON
            return (response, Data(json.utf8))
        }
    }
}
