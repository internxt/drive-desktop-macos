//
//  ThumbnailCoreTests.swift
//  InternxtDesktopTests
//

import FileProvider
import InternxtSwiftCore
import XCTest

final class ThumbnailCoreTests: XCTestCase {

    private actor AsyncGate {
        private var isOpen = false
        private var continuations: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen { return }
            await withCheckedContinuation { continuation in
                if isOpen {
                    continuation.resume()
                } else {
                    continuations.append(continuation)
                }
            }
        }

        func open() {
            isOpen = true
            let pending = continuations
            continuations.removeAll()
            pending.forEach { $0.resume() }
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        _ condition: () async -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Condition not met before timeout", file: file, line: line)
    }

    func test_errorPolicyClassifiesPermanentTransientAndColdLookupErrors() {
        XCTAssertTrue(ThumbnailErrorPolicy.isPermanentMissing(APIClientError(statusCode: 404, message: "not found")))
        XCTAssertFalse(ThumbnailErrorPolicy.isPermanentMissing(APIClientError(statusCode: 500, message: "server error")))
        XCTAssertFalse(ThumbnailErrorPolicy.isPermanentMissing(URLError(.timedOut)))

        for code in [ErrorCode.apiNotFound, .downloadInvalidBucket] {
            let err = EnrichedError(code: code, step: .downloadGetInfo, cause: URLError(.unknown))
            XCTAssertTrue(ThumbnailErrorPolicy.isPermanentMissing(err))
            XCTAssertFalse(ThumbnailErrorPolicy.shouldRetryTransientDownload(err))
        }
        for code in [ErrorCode.downloadFileEmpty, .downloadNoMirrors, .downloadMissingShards] {
            let err = EnrichedError(code: code, step: .downloadGetInfo, cause: URLError(.unknown))
            XCTAssertFalse(ThumbnailErrorPolicy.isPermanentMissing(err))
            XCTAssertTrue(ThumbnailErrorPolicy.shouldRetryTransientDownload(err))
        }
        for code in [ErrorCode.downloadS3Failed, .networkTimeout, .apiUnauthorized, .apiServerError] {
            let err = EnrichedError(code: code, step: .downloadGetInfo, cause: URLError(.unknown))
            XCTAssertFalse(ThumbnailErrorPolicy.isPermanentMissing(err))
            XCTAssertFalse(ThumbnailErrorPolicy.shouldRetryTransientDownload(err))
        }

        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(URLError(.notConnectedToInternet)))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(URLError(.cancelled)))
        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)))
        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 401, message: "unauth")))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 403, message: "forbidden")))
        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 429, message: "rate limit")))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 500, message: "boom")))
    }

    func test_errorPolicyMapsFileProviderErrorsWithServerUnreachableDefault() {
        let isAuth: (Error) -> Bool = { ($0 as NSError).domain == "TestAuthError" }
        let cases: [(error: Error, expectedDomain: String, expectedCode: Int)] = [
            (APIClientError(statusCode: 401, message: "expired"), NSFileProviderErrorDomain, NSFileProviderError.notAuthenticated.rawValue),
            (EnrichedError(code: .apiUnauthorized, step: .downloadGetInfo, cause: URLError(.unknown)), NSFileProviderErrorDomain, NSFileProviderError.notAuthenticated.rawValue),
            (NSError(domain: "TestAuthError", code: 1), NSFileProviderErrorDomain, NSFileProviderError.notAuthenticated.rawValue),
            (URLError(.notConnectedToInternet), NSFileProviderErrorDomain, NSFileProviderError.serverUnreachable.rawValue),
            (APIClientError(statusCode: 429, message: "rate limit"), NSFileProviderErrorDomain, NSFileProviderError.serverUnreachable.rawValue),
            (APIClientError(statusCode: 503, message: "down"), NSFileProviderErrorDomain, NSFileProviderError.serverUnreachable.rawValue),
            (NSError(domain: "Unknown", code: 99), NSFileProviderErrorDomain, NSFileProviderError.serverUnreachable.rawValue),
            (CancellationError(), NSFileProviderErrorDomain, NSFileProviderError.serverUnreachable.rawValue),
            (NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError), NSCocoaErrorDomain, NSUserCancelledError)
        ]

        for testCase in cases {
            let mapped = ThumbnailErrorPolicy.mapToFileProviderError(testCase.error, isAuthError: isAuth)
            XCTAssertEqual(mapped.domain, testCase.expectedDomain)
            XCTAssertEqual(mapped.code, testCase.expectedCode)
        }
    }

    func test_concurrencyLimiterPrioritizesMostRecentlyQueuedWaitersLIFO() async throws {
        let limiter = AsyncConcurrencyLimiter(limit: 1)
        let holderStarted = AsyncGate()
        let blockerGate = AsyncGate()
        let orderLock = NSLock()
        var acquiredOrder: [Int] = []

        let holder = Task {
            try await limiter.withPermit {
                await holderStarted.open()
                await blockerGate.wait()
            }
        }
        await holderStarted.wait()

        let waiter1 = Task {
            try await limiter.withPermit { orderLock.withLock { acquiredOrder.append(1) } }
        }
        await waitUntil { await limiter.waiterCount == 1 }

        let waiter2 = Task {
            try await limiter.withPermit { orderLock.withLock { acquiredOrder.append(2) } }
        }
        await waitUntil { await limiter.waiterCount == 2 }

        let waiter3 = Task {
            try await limiter.withPermit { orderLock.withLock { acquiredOrder.append(3) } }
        }
        await waitUntil { await limiter.waiterCount == 3 }

        await blockerGate.open()
        _ = try await (holder.value, waiter1.value, waiter2.value, waiter3.value)

        XCTAssertEqual(orderLock.withLock { acquiredOrder }, [3, 2, 1])
    }

    func test_requestCoordinatorCompletesOnceAndSuppressesDeliveryAfterCancel() {
        let lock = NSLock()
        var deliveredIds: [String] = []
        var completionCalls = 0
        var completionError: NSError?

        let coordinator = ThumbnailRequestCoordinator(
            perThumbnailCompletionHandler: { id, _, _ in
                lock.withLock { deliveredIds.append(id.rawValue) }
            },
            completionHandler: { error in
                lock.withLock {
                    completionCalls += 1
                    completionError = error as NSError?
                }
            }
        )

        coordinator.deliver(identifier: NSFileProviderItemIdentifier("before"), data: Data([1]), error: nil)
        coordinator.finish(with: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError), isCancellation: true)
        coordinator.deliver(identifier: NSFileProviderItemIdentifier("after"), data: Data([2]), error: nil)
        coordinator.finish(with: nil, isCancellation: false)

        lock.withLock {
            XCTAssertEqual(deliveredIds, ["before"])
            XCTAssertEqual(completionCalls, 1)
            XCTAssertEqual(completionError?.code, NSUserCancelledError)
        }
    }
}
