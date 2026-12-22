//
//  ThumbnailsPaginationTests.swift
//  InternxtDesktopTests
//

import XCTest
import FileProvider

final class ThumbnailsPaginationTests: XCTestCase {

    private typealias AsyncGate = ThumbnailsTests.AsyncGate
    private typealias MockThumbnailDataSource = ThumbnailsTests.MockThumbnailDataSource

    func test_fetchThumbnailsEnforcesGlobalBoundedConcurrencyAcrossBatches() async {
        let fileUuids = (0..<10).map { _ in UUID().uuidString }
        var entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)] = []
        var bytesMap: [String: Data] = [:]
        for (idx, uuid) in fileUuids.enumerated() {
            let bucketFile = "thumb-\(idx)"
            entries.append((fileUuid: uuid, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: bucketFile))))
            bytesMap[bucketFile] = Data([UInt8(idx)])
        }

        let cache = ThumbnailCache()
        await cache.storeMetadataBatch(entries, userUuid: "user-1")

        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            bytesByBucketFile: bytesMap,
            downloadDelayNanoseconds: 30_000_000
        )

        let sharedLimiter = AsyncConcurrencyLimiter(limit: 2)
        let batch1Done = expectation(description: "batch 1")
        let batch2Done = expectation(description: "batch 2")
        let batch3Done = expectation(description: "batch 3")

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: fileUuids[0..<4].map { NSFileProviderItemIdentifier($0) },
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: sharedLimiter,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { error in
                XCTAssertNil(error)
                batch1Done.fulfill()
            }
        ).run()

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: fileUuids[4..<7].map { NSFileProviderItemIdentifier($0) },
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: sharedLimiter,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { error in
                XCTAssertNil(error)
                batch2Done.fulfill()
            }
        ).run()

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: fileUuids[7..<10].map { NSFileProviderItemIdentifier($0) },
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: sharedLimiter,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { error in
                XCTAssertNil(error)
                batch3Done.fulfill()
            }
        ).run()

        await fulfillment(of: [batch1Done, batch2Done, batch3Done], timeout: 5.0)

        let maxConcurrent = await dataSource.maxObservedDownloads
        let totalDownloads = await dataSource.downloadCalls
        XCTAssertEqual(totalDownloads, 10)
        XCTAssertEqual(maxConcurrent, 2)
    }

    func test_fetchThumbnailsCoalescesColdFolderLookupAcrossConcurrentFiles() async {
        let fileUuids = (0..<8).map { _ in UUID().uuidString }
        let entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)] = fileUuids.enumerated().map { idx, uuid in
            (fileUuid: uuid, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-\(idx)")))
        }

        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            folderByFileUuid: Dictionary(uniqueKeysWithValues: fileUuids.map { ($0, "shared-folder") }),
            pagesByFolderAndCursor: [
                "shared-folder": [
                    "": ThumbnailFolderPage(entries: entries, nextCursor: nil)
                ]
            ],
            bytesByBucketFile: Dictionary(uniqueKeysWithValues: (0..<8).map { ("t-\($0)", Data([UInt8($0)])) })
        )

        let done = expectation(description: "coalesced cold lookup completed")
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: fileUuids.map { NSFileProviderItemIdentifier($0) },
            userUuid: "user-1",
            dataSource: dataSource,
            cache: ThumbnailCache(),
            limiter: AsyncConcurrencyLimiter(limit: 8),
            perThumbnailCompletionHandler: { _, data, error in
                XCTAssertNotNil(data)
                XCTAssertNil(error)
            },
            completionHandler: { error in
                XCTAssertNil(error)
                done.fulfill()
            }
        ).run()

        await fulfillment(of: [done], timeout: 5.0)
        let resolveCalls = await dataSource.resolveFolderCalls
        let pageCalls = await dataSource.fetchPageCalls
        XCTAssertEqual(resolveCalls, 1)
        XCTAssertEqual(pageCalls, 1)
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
            try await limiter.withPermit {
                orderLock.withLock { acquiredOrder.append(1) }
            }
        }
        await ThumbnailsTests.waitUntil { await limiter.waiterCount == 1 }

        let waiter2 = Task {
            try await limiter.withPermit {
                orderLock.withLock { acquiredOrder.append(2) }
            }
        }
        await ThumbnailsTests.waitUntil { await limiter.waiterCount == 2 }

        let waiter3 = Task {
            try await limiter.withPermit {
                orderLock.withLock { acquiredOrder.append(3) }
            }
        }
        await ThumbnailsTests.waitUntil { await limiter.waiterCount == 3 }

        await blockerGate.open()
        _ = try await (holder.value, waiter1.value, waiter2.value, waiter3.value)

        let order = orderLock.withLock { acquiredOrder }
        XCTAssertEqual(order, [3, 2, 1])
    }

    func test_fetchThumbnailsReloadsCompleteFolderForNewFile_andMarksBeyondPageCapMissing() async {
        let existingFile = UUID().uuidString
        let newlySyncedFile = UUID().uuidString
        let cache = ThumbnailCache()
        let dataSource = MockThumbnailDataSource()
        let jpegNew = Data([0xFF, 0xD8, 0x09, 0xFF, 0xD9])

        await dataSource.configure(
            folderByFileUuid: [
                existingFile: "folder-complete",
                newlySyncedFile: "folder-complete"
            ],
            pagesByFolderAndCursor: [
                "folder-complete": [
                    "": ThumbnailFolderPage(
                        entries: [(fileUuid: existingFile, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-old")))],
                        nextCursor: nil
                    )
                ]
            ],
            bytesByBucketFile: [
                "t-old": Data([0x01]),
                "t-new": jpegNew
            ]
        )

        let firstDone = expectation(description: "initial complete load")
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(existingFile)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { _ in firstDone.fulfill() }
        ).run()
        await fulfillment(of: [firstDone], timeout: 5.0)

        // Simulate a newly synced file appearing on the server within folderLoadTTL
        await dataSource.setPages(for: "folder-complete", pages: [
            "": ThumbnailFolderPage(
                entries: [
                    (fileUuid: existingFile, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-old"))),
                    (fileUuid: newlySyncedFile, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-new")))
                ],
                nextCursor: nil
            )
        ])

        let lock = NSLock()
        var newFileData: Data?
        let secondDone = expectation(description: "reloaded for new file")
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(newlySyncedFile)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            perThumbnailCompletionHandler: { _, data, error in
                XCTAssertNil(error)
                lock.withLock { newFileData = data }
            },
            completionHandler: { _ in secondDone.fulfill() }
        ).run()
        await fulfillment(of: [secondDone], timeout: 5.0)
        XCTAssertEqual(lock.withLock { newFileData }, jpegNew)

        // Verify a folder that hits pageCap does NOT re-paginate and marks overflow item as .missing
        let cappedFile1 = UUID().uuidString
        let overflowFile = UUID().uuidString
        let cappedCache = ThumbnailCache()
        let cappedDS = MockThumbnailDataSource()
        await cappedDS.configure(
            folderByFileUuid: [cappedFile1: "folder-cap", overflowFile: "folder-cap"],
            pagesByFolderAndCursor: [
                "folder-cap": [
                    "": ThumbnailFolderPage(entries: [(cappedFile1, .missing)], nextCursor: "c1"),
                    "c1": ThumbnailFolderPage(entries: [], nextCursor: "c2")
                ]
            ]
        )

        let capDone1 = expectation(description: "cap load 1")
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(cappedFile1)],
            userUuid: "user-1",
            dataSource: cappedDS,
            cache: cappedCache,
            maxPagesPerFolder: 2,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { _ in capDone1.fulfill() }
        ).run()
        await fulfillment(of: [capDone1], timeout: 5.0)
        let pagesAfterCap1 = await cappedDS.fetchPageCalls
        XCTAssertEqual(pagesAfterCap1, 2)

        let capDone2 = expectation(description: "overflow lookup")
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(overflowFile)],
            userUuid: "user-1",
            dataSource: cappedDS,
            cache: cappedCache,
            maxPagesPerFolder: 2,
            perThumbnailCompletionHandler: { _, data, error in
                XCTAssertNil(data)
                XCTAssertNil(error)
            },
            completionHandler: { _ in capDone2.fulfill() }
        ).run()
        await fulfillment(of: [capDone2], timeout: 5.0)

        let pagesAfterOverflow = await cappedDS.fetchPageCalls
        XCTAssertEqual(pagesAfterOverflow, 2)
        let overflowMeta = await cappedCache.metadata(for: overflowFile, userUuid: "user-1")
        XCTAssertEqual(overflowMeta, .missing)
    }

    func test_fetchThumbnailsStopsOnMultiStepCursorCycle() async {
        let file1 = UUID().uuidString
        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            folderByFileUuid: [file1: "folder-cycle"],
            pagesByFolderAndCursor: [
                "folder-cycle": [
                    "": ThumbnailFolderPage(entries: [], nextCursor: "cursor-A"),
                    "cursor-A": ThumbnailFolderPage(entries: [], nextCursor: "cursor-B"),
                    "cursor-B": ThumbnailFolderPage(entries: [], nextCursor: "cursor-A")
                ]
            ]
        )

        let done = expectation(description: "multi-step cycle guard completed")
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(file1)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: ThumbnailCache(),
            maxPagesPerFolder: 10,
            perThumbnailCompletionHandler: { _, data, error in
                XCTAssertNil(data)
                XCTAssertNil(error)
            },
            completionHandler: { error in
                XCTAssertNil(error)
                done.fulfill()
            }
        ).run()

        await fulfillment(of: [done], timeout: 5.0)
        let fetchCalls = await dataSource.fetchPageCalls
        XCTAssertEqual(fetchCalls, 3)
    }

    func test_fetchThumbnailsDuplicateWaitersDoNotConsumeLimiterPermits() async {
        let fileA = UUID().uuidString
        let fileB = UUID().uuidString
        let bytesA = Data([0x0A])
        let bytesB = Data([0x0B])

        let cache = ThumbnailCache()
        await cache.storeMetadataBatch([
            (fileUuid: fileA, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-a"))),
            (fileUuid: fileB, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-b")))
        ], userUuid: "user-1")

        let startedA = AsyncGate()
        let releaseA = AsyncGate()
        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            bytesByBucketFile: ["t-a": bytesA, "t-b": bytesB],
            downloadGateByBucketFile: ["t-a": releaseA],
            downloadStartedGateByBucketFile: ["t-a": startedA]
        )

        let limiter = AsyncConcurrencyLimiter(limit: 2)
        let doneA1 = expectation(description: "A1")
        let doneA2 = expectation(description: "A2")
        let doneA3 = expectation(description: "A3")
        let doneB = expectation(description: "B")

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(fileA)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: limiter,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { _ in doneA1.fulfill() }
        ).run()

        await startedA.wait()

        // Two duplicate waiters for fileA must NOT consume the second limiter permit
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(fileA)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: limiter,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { _ in doneA2.fulfill() }
        ).run()
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(fileA)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: limiter,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { _ in doneA3.fulfill() }
        ).run()

        await ThumbnailsTests.waitUntil { await cache.downloadWaiterCount(for: fileA) == 3 }

        // fileB must still start and complete while fileA is blocked
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(fileB)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: limiter,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { _ in doneB.fulfill() }
        ).run()

        await fulfillment(of: [doneB], timeout: 2.0)
        await releaseA.open()
        await fulfillment(of: [doneA1, doneA2, doneA3], timeout: 5.0)

        let totalDownloads = await dataSource.downloadCalls
        XCTAssertEqual(totalDownloads, 2)
    }
}
