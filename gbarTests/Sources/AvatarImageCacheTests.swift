import AppKit
import XCTest
@testable import gbar

/// A failed avatar is left alone for a while, not forever.
@MainActor
final class AvatarImageCacheTests: XCTestCase {
    private func url() throws -> URL {
        try XCTUnwrap(URL(string: "https://avatars.example/1"))
    }

    /// Bytes of a real image, so the cache can decode them.
    private func pixel() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testFailedAvatarIsRetriedAfterAWhile() async throws {
        let url = try url()
        let clock = TestClock()
        let network = AvatarNetwork()
        let cache = AvatarImageCache(now: { clock.now }, fetch: { _ in network.fetch() })

        let missing = await cache.image(for: url)
        XCTAssertNil(missing)
        XCTAssertTrue(cache.hasFailed(url))

        // Back online, but too soon: every row on screen would ask again.
        try network.answer(with: pixel())
        clock.now += AvatarImageCache.retryInterval - 1
        let tooSoon = await cache.image(for: url)
        XCTAssertNil(tooSoon)
        XCTAssertEqual(network.requests, 1)

        clock.now += 1
        XCTAssertFalse(cache.hasFailed(url))
        let loaded = await cache.image(for: url)
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(cache.cached(url))
        XCTAssertEqual(network.requests, 2)
    }

    func testRetryThatFailsWaitsAgain() async throws {
        let url = try url()
        let clock = TestClock()
        let network = AvatarNetwork()
        let cache = AvatarImageCache(now: { clock.now }, fetch: { _ in network.fetch() })
        _ = await cache.image(for: url)
        clock.now += AvatarImageCache.retryInterval

        _ = await cache.image(for: url)
        clock.now += 60
        _ = await cache.image(for: url)

        XCTAssertEqual(network.requests, 2)
        XCTAssertTrue(cache.hasFailed(url))
    }
}

@MainActor
private final class TestClock {
    var now = Date(timeIntervalSince1970: 1_000_000)
}

private final class AvatarNetwork: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    private var count = 0

    var requests: Int {
        lock.withLock { count }
    }

    func answer(with data: Data) {
        lock.withLock { self.data = data }
    }

    func fetch() -> Data? {
        lock.withLock {
            count += 1
            return data
        }
    }
}
