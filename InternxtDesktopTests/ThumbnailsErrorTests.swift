//
//  ThumbnailsErrorTests.swift
//  InternxtDesktopTests
//

import XCTest
import FileProvider
import InternxtSwiftCore

final class ThumbnailsErrorTests: XCTestCase {

    private typealias AsyncGate = ThumbnailsTests.AsyncGate
    private typealias MockThumbnailDataSource = ThumbnailsTests.MockThumbnailDataSource

    func test_fetchThumbnailsReportsTransientErrorsAndCachesPermanentMissingAsNil() async {
        let transientFile = UUID().uuidString
        let missingBlobFile = UUID().uuidString
        let cache = ThumbnailCache()
        await cache.storeMetadataBatch([
            (fileUuid: transientFile, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-err"))),
            (fileUuid: missingBlobFile, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-404")))
        ], userUuid: "user-1")

        let dataSource = MockThumbnailDataSource()
        let transientError = URLError(.timedOut)
        await dataSource.configure(
            downloadErrorByBucketFile: ["t-err": transientError],
            permanentMissingBucketFiles: ["t-404"]
        )

        let lock = NSLock()
        var results: [String: (Data?, Error?)] = [:]
        let done = expectation(description: "error classification completed")

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [
                NSFileProviderItemIdentifier(transientFile),
                NSFileProviderItemIdentifier(missingBlobFile)
            ],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            perThumbnailCompletionHandler: { identifier, data, error in
                lock.withLock { results[identifier.rawValue] = (data, error) }
            },
            completionHandler: { error in
                XCTAssertNil(error)
                done.fulfill()
            }
        ).run()

        await fulfillment(of: [done], timeout: 5.0)

        lock.withLock {
            XCTAssertNil(results[transientFile]?.0)
            XCTAssertNotNil(results[transientFile]?.1)
            XCTAssertNil(results[missingBlobFile]?.0)
            XCTAssertNil(results[missingBlobFile]?.1)
        }

        let transientMeta = await cache.metadata(for: transientFile, userUuid: "user-1")
        let missingMeta = await cache.metadata(for: missingBlobFile, userUuid: "user-1")
        XCTAssertEqual(transientMeta, .available(ThumbnailReference(bucketId: "b", bucketFile: "t-err")))
        XCTAssertEqual(missingMeta, .missing)
    }

    func test_fetchThumbnailsDoesNotStormWaitersWhenColdFolderLookupFails() async {
        let fileUuids = (0..<6).map { _ in UUID().uuidString }
        let gate = AsyncGate()
        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            folderByFileUuid: Dictionary(uniqueKeysWithValues: fileUuids.map { ($0, "shared-folder") }),
            resolveError: URLError(.notConnectedToInternet),
            resolveGate: gate
        )

        let lock = NSLock()
        var errorCount = 0
        let done = expectation(description: "failed cold lookup completed")

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: fileUuids.map { NSFileProviderItemIdentifier($0) },
            userUuid: "user-1",
            dataSource: dataSource,
            cache: ThumbnailCache(),
            limiter: AsyncConcurrencyLimiter(limit: 8),
            perThumbnailCompletionHandler: { _, data, error in
                XCTAssertNil(data)
                if error != nil {
                    lock.withLock { errorCount += 1 }
                }
            },
            completionHandler: { error in
                XCTAssertNil(error)
                done.fulfill()
            }
        ).run()

        await ThumbnailsTests.waitUntil { await dataSource.resolveFolderCalls == 1 }
        await gate.open()
        await fulfillment(of: [done], timeout: 5.0)

        let resolveCalls = await dataSource.resolveFolderCalls
        XCTAssertEqual(resolveCalls, 1)
        XCTAssertEqual(lock.withLock { errorCount }, 6)
    }

    func test_fetchThumbnailsMapsInFlightInvalidationToRetryableErrorNotCancellationError() async {
        let fileUuid = UUID().uuidString
        let cache = ThumbnailCache()
        await cache.storeMetadata(
            fileUuid: fileUuid,
            metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-inv")),
            userUuid: "user-1"
        )

        let startedGate = AsyncGate()
        let releaseGate = AsyncGate()
        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            bytesByBucketFile: ["t-inv": Data([0xAA, 0xBB])],
            downloadGateByBucketFile: ["t-inv": releaseGate],
            downloadStartedGateByBucketFile: ["t-inv": startedGate]
        )

        let lock = NSLock()
        var receivedError: Error?
        let done = expectation(description: "invalidated fetch completed")

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(fileUuid)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            perThumbnailCompletionHandler: { _, data, error in
                XCTAssertNil(data)
                lock.withLock { receivedError = error }
            },
            completionHandler: { error in
                XCTAssertNil(error)
                done.fulfill()
            }
        ).run()

        await startedGate.wait()
        await cache.invalidate(fileUuid: fileUuid, userUuid: "user-1")
        await releaseGate.open()
        await fulfillment(of: [done], timeout: 5.0)

        let nsError = lock.withLock { receivedError as NSError? }
        XCTAssertNotNil(nsError)
        XCTAssertFalse(lock.withLock { receivedError is CancellationError })
        XCTAssertEqual(nsError?.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(nsError?.code, NSFileProviderError.serverUnreachable.rawValue)
    }

    func test_fetchThumbnailsDoesNotFailUnrelatedWaitersOnFileSpecificColdLookupError() async {
        let failingFile = UUID().uuidString
        let healthyFile = UUID().uuidString
        let healthyBytes = Data([0xFF, 0xD8, 0x77, 0xFF, 0xD9])
        let failingGate = AsyncGate()
        let dataSource = MockThumbnailDataSource()

        await dataSource.configure(
            folderByFileUuid: [healthyFile: "folder-healthy"],
            pagesByFolderAndCursor: [
                "folder-healthy": [
                    "": ThumbnailFolderPage(
                        entries: [(healthyFile, .available(ThumbnailReference(bucketId: "b", bucketFile: "t-ok")))],
                        nextCursor: nil
                    )
                ]
            ],
            bytesByBucketFile: ["t-ok": healthyBytes],
            resolveErrorByFileUuid: [failingFile: APIClientError(statusCode: 500, message: "file meta boom")],
            resolveGateByFileUuid: [failingFile: failingGate]
        )

        let cache = ThumbnailCache()
        let lock = NSLock()
        var results: [String: (Data?, Error?)] = [:]
        let doneA = expectation(description: "failing leader done")
        let doneB = expectation(description: "healthy waiter done")

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(failingFile)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            perThumbnailCompletionHandler: { id, data, error in
                lock.withLock { results[id.rawValue] = (data, error) }
            },
            completionHandler: { _ in doneA.fulfill() }
        ).run()

        await ThumbnailsTests.waitUntil { await dataSource.resolveFolderCalls == 1 }

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(healthyFile)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            perThumbnailCompletionHandler: { id, data, error in
                lock.withLock { results[id.rawValue] = (data, error) }
            },
            completionHandler: { _ in doneB.fulfill() }
        ).run()

        await ThumbnailsTests.waitUntil { await cache.coldLookupWaiterCount == 1 }
        await failingGate.open()
        await fulfillment(of: [doneA, doneB], timeout: 5.0)

        lock.withLock {
            XCTAssertNil(results[failingFile]?.0)
            XCTAssertNotNil(results[failingFile]?.1)
            XCTAssertEqual(results[healthyFile]?.0, healthyBytes)
            XCTAssertNil(results[healthyFile]?.1)
        }
    }

    func test_fetchThumbnailsSucceedsForMixedFoldersInSingleBatch() async {
        let fileA = UUID().uuidString
        let fileB = UUID().uuidString
        let bytesA = Data([0xFF, 0xD8, 0x11, 0xFF, 0xD9])
        let bytesB = Data([0xFF, 0xD8, 0x22, 0xFF, 0xD9])

        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            folderByFileUuid: [
                fileA: "folder-A",
                fileB: "folder-B"
            ],
            pagesByFolderAndCursor: [
                "folder-A": [
                    "": ThumbnailFolderPage(
                        entries: [(fileA, .available(ThumbnailReference(bucketId: "b", bucketFile: "t-a")))],
                        nextCursor: nil
                    )
                ],
                "folder-B": [
                    "": ThumbnailFolderPage(
                        entries: [(fileB, .available(ThumbnailReference(bucketId: "b", bucketFile: "t-b")))],
                        nextCursor: nil
                    )
                ]
            ],
            bytesByBucketFile: ["t-a": bytesA, "t-b": bytesB]
        )

        let lock = NSLock()
        var delivered: [String: (Data?, Error?)] = [:]
        let done = expectation(description: "mixed folder batch completed")

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(fileA), NSFileProviderItemIdentifier(fileB)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: ThumbnailCache(),
            perThumbnailCompletionHandler: { id, data, error in
                lock.withLock { delivered[id.rawValue] = (data, error) }
            },
            completionHandler: { error in
                XCTAssertNil(error)
                done.fulfill()
            }
        ).run()

        await fulfillment(of: [done], timeout: 5.0)

        lock.withLock {
            XCTAssertEqual(delivered.count, 2)
            XCTAssertEqual(delivered[fileA]?.0, bytesA)
            XCTAssertNil(delivered[fileA]?.1)
            XCTAssertEqual(delivered[fileB]?.0, bytesB)
            XCTAssertNil(delivered[fileB]?.1)
        }

        let pageCalls = await dataSource.fetchPageCalls
        let downloadCalls = await dataSource.downloadCalls
        XCTAssertEqual(pageCalls, 2)
        XCTAssertEqual(downloadCalls, 2)
    }
}
