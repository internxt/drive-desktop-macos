//
//  ThumbnailsTests.swift
//  InternxtDesktopTests
//

import XCTest
import FileProvider
import InternxtSwiftCore

final class ThumbnailsTests: XCTestCase {

    // MARK: - Helpers

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
            self.current = start
        }

        func now() -> Date {
            lock.withLock { current }
        }

        func advance(by seconds: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(seconds) }
        }
    }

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
            if await condition() {
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("Condition not met before timeout", file: file, line: line)
    }

    private actor MockThumbnailDataSource: ThumbnailDataSource {
        var folderByFileUuid: [String: String] = [:]
        var pagesByFolderAndCursor: [String: [String: ThumbnailFolderPage]] = [:]
        var bytesByBucketFile: [String: Data] = [:]
        var permanentMissingBucketFiles: Set<String> = []
        var resolveError: Error?
        var resolveErrorByFileUuid: [String: Error] = [:]
        var fetchPageError: Error?
        var downloadErrorByBucketFile: [String: Error] = [:]
        var transientErrorsOnceByBucketFile: [String: Error] = [:]
        var downloadDelayNanoseconds: UInt64 = 0
        var downloadGate: AsyncGate?
        var downloadGateByBucketFile: [String: AsyncGate] = [:]
        var downloadStartedGateByBucketFile: [String: AsyncGate] = [:]
        var resolveGate: AsyncGate?
        var resolveGateByFileUuid: [String: AsyncGate] = [:]

        private(set) var resolveFolderCalls = 0
        private(set) var fetchPageCalls = 0
        private(set) var downloadCalls = 0
        private(set) var currentDownloads = 0
        private(set) var maxObservedDownloads = 0

        func configure(
            folderByFileUuid: [String: String] = [:],
            pagesByFolderAndCursor: [String: [String: ThumbnailFolderPage]] = [:],
            bytesByBucketFile: [String: Data] = [:],
            permanentMissingBucketFiles: Set<String> = [],
            resolveError: Error? = nil,
            resolveErrorByFileUuid: [String: Error] = [:],
            fetchPageError: Error? = nil,
            downloadErrorByBucketFile: [String: Error] = [:],
            transientErrorsOnceByBucketFile: [String: Error] = [:],
            downloadDelayNanoseconds: UInt64 = 0,
            downloadGate: AsyncGate? = nil,
            downloadGateByBucketFile: [String: AsyncGate] = [:],
            downloadStartedGateByBucketFile: [String: AsyncGate] = [:],
            resolveGate: AsyncGate? = nil,
            resolveGateByFileUuid: [String: AsyncGate] = [:]
        ) {
            self.folderByFileUuid = folderByFileUuid
            self.pagesByFolderAndCursor = pagesByFolderAndCursor
            self.bytesByBucketFile = bytesByBucketFile
            self.permanentMissingBucketFiles = permanentMissingBucketFiles
            self.resolveError = resolveError
            self.resolveErrorByFileUuid = resolveErrorByFileUuid
            self.fetchPageError = fetchPageError
            self.downloadErrorByBucketFile = downloadErrorByBucketFile
            self.transientErrorsOnceByBucketFile = transientErrorsOnceByBucketFile
            self.downloadDelayNanoseconds = downloadDelayNanoseconds
            self.downloadGate = downloadGate
            self.downloadGateByBucketFile = downloadGateByBucketFile
            self.downloadStartedGateByBucketFile = downloadStartedGateByBucketFile
            self.resolveGate = resolveGate
            self.resolveGateByFileUuid = resolveGateByFileUuid
        }

        func setPages(for folderUuid: String, pages: [String: ThumbnailFolderPage]) {
            pagesByFolderAndCursor[folderUuid] = pages
        }

        func setFolder(for fileUuid: String, folderUuid: String) {
            folderByFileUuid[fileUuid] = folderUuid
        }

        func setBytes(for bucketFile: String, data: Data) {
            bytesByBucketFile[bucketFile] = data
        }

        func resolveFolderUuid(forFileUuid fileUuid: String) async throws -> String? {
            resolveFolderCalls += 1
            if let fileGate = resolveGateByFileUuid[fileUuid] {
                await fileGate.wait()
            } else if let resolveGate {
                await resolveGate.wait()
            }
            if let fileError = resolveErrorByFileUuid[fileUuid] {
                throw fileError
            }
            if let resolveError {
                throw resolveError
            }
            return folderByFileUuid[fileUuid]
        }

        func fetchFolderFilesPage(folderUuid: String, cursor: String?, limit: Int) async throws -> ThumbnailFolderPage {
            fetchPageCalls += 1
            if let fetchPageError {
                throw fetchPageError
            }
            let key = cursor ?? ""
            return pagesByFolderAndCursor[folderUuid]?[key] ?? ThumbnailFolderPage(entries: [], nextCursor: nil)
        }

        func downloadThumbnailData(bucketId: String, bucketFile: String) async throws -> Data? {
            downloadCalls += 1
            currentDownloads += 1
            maxObservedDownloads = max(maxObservedDownloads, currentDownloads)
            defer { currentDownloads -= 1 }

            if let startedGate = downloadStartedGateByBucketFile[bucketFile] {
                await startedGate.open()
            }
            if let fileGate = downloadGateByBucketFile[bucketFile] {
                await fileGate.wait()
            } else if let downloadGate {
                await downloadGate.wait()
            }
            if downloadDelayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: downloadDelayNanoseconds)
            }
            try Task.checkCancellation()

            if permanentMissingBucketFiles.contains(bucketFile) {
                return nil
            }
            if let onceError = transientErrorsOnceByBucketFile.removeValue(forKey: bucketFile) {
                throw onceError
            }
            if let error = downloadErrorByBucketFile[bucketFile] {
                throw error
            }
            guard let data = bytesByBucketFile[bucketFile] else {
                throw NSError(domain: "MockThumbnailDataSource", code: 500)
            }
            return data
        }
    }

    private actor Counter {
        private(set) var value = 0
        func increment() -> Int {
            value += 1
            return value
        }
    }

    // MARK: - ThumbnailCache Tests

    func test_cacheIsolatesMetadataAndImageBytesAcrossUsers() async {
        let cache = ThumbnailCache()
        let ref = ThumbnailReference(bucketId: "bucket-1", bucketFile: "thumb-1")
        let bytes = Data([0xFF, 0xD8, 0xFF, 0xD9])

        await cache.storeMetadata(fileUuid: "file-1", metadata: .available(ref), userUuid: "user-1")
        await cache.storeImageData(bytes, for: "file-1", userUuid: "user-1")

        let user1Meta = await cache.metadata(for: "file-1", userUuid: "user-1")
        let user1Bytes = await cache.imageData(for: "file-1", userUuid: "user-1")
        XCTAssertEqual(user1Meta, .available(ref))
        XCTAssertEqual(user1Bytes, bytes)

        let user2Meta = await cache.metadata(for: "file-1", userUuid: "user-2")
        let user2Bytes = await cache.imageData(for: "file-1", userUuid: "user-2")
        XCTAssertNil(user2Meta)
        XCTAssertNil(user2Bytes)

        // Switching back to user-1 confirms previous account data was cleared
        let user1MetaAfterSwitch = await cache.metadata(for: "file-1", userUuid: "user-1")
        XCTAssertNil(user1MetaAfterSwitch)
    }

    func test_cacheMetadataExpiresAccordingToAvailableAndMissingTTLs() async {
        let clock = MutableClock()
        let cache = ThumbnailCache(
            availableMetadataTTL: 600,
            missingMetadataTTL: 60,
            nowProvider: { clock.now() }
        )
        let ref = ThumbnailReference(bucketId: "b", bucketFile: "f")

        await cache.storeMetadata(fileUuid: "with-thumb", metadata: .available(ref), userUuid: "user-1")
        await cache.storeMetadata(fileUuid: "without-thumb", metadata: .missing, userUuid: "user-1")

        clock.advance(by: 61)
        let missingAfter61s = await cache.metadata(for: "without-thumb", userUuid: "user-1")
        let availableAfter61s = await cache.metadata(for: "with-thumb", userUuid: "user-1")
        XCTAssertNil(missingAfter61s)
        XCTAssertEqual(availableAfter61s, .available(ref))

        clock.advance(by: 600)
        let availableAfter661s = await cache.metadata(for: "with-thumb", userUuid: "user-1")
        XCTAssertNil(availableAfter661s)
    }

    func test_cacheImageBytesEvictsLeastRecentlyUsedByByteBudget() async {
        let cache = ThumbnailCache(maxImageEntries: 10, maxImageBytes: 10)
        let dataA = Data(repeating: 0x0A, count: 4)
        let dataB = Data(repeating: 0x0B, count: 4)
        let dataC = Data(repeating: 0x0C, count: 4)

        await cache.storeImageData(dataA, for: "a", userUuid: "user-1")
        await cache.storeImageData(dataB, for: "b", userUuid: "user-1")
        // Touch A so B becomes least-recently-used
        let hitA = await cache.imageData(for: "a", userUuid: "user-1")
        XCTAssertEqual(hitA, dataA)

        // Inserting C (4 bytes) brings total to 12 > 10, so B must be evicted while A and C remain
        await cache.storeImageData(dataC, for: "c", userUuid: "user-1")

        let remainingA = await cache.imageData(for: "a", userUuid: "user-1")
        let remainingB = await cache.imageData(for: "b", userUuid: "user-1")
        let remainingC = await cache.imageData(for: "c", userUuid: "user-1")
        XCTAssertEqual(remainingA, dataA)
        XCTAssertNil(remainingB)
        XCTAssertEqual(remainingC, dataC)
    }

    func test_cacheDeduplicatesConcurrentFolderLoadsAndRetriesAfterFailure() async {
        let cache = ThumbnailCache()
        let gate = AsyncGate()
        let loadCalls = Counter()

        let failOutcome = await cache.loadFolderIfNeeded(folderUuid: "folder-err", userUuid: "user-1") {
            _ = await loadCalls.increment()
            return .failed(URLError(.timedOut))
        }
        if case .failed = failOutcome {} else {
            XCTFail("Expected .failed outcome")
        }

        // Failed load must NOT mark folder as loaded
        let retryOutcome = await cache.loadFolderIfNeeded(folderUuid: "folder-err", userUuid: "user-1") {
            _ = await loadCalls.increment()
            return .loaded(wasComplete: true)
        }
        if case .loaded(let complete) = retryOutcome {
            XCTAssertTrue(complete)
        } else {
            XCTFail("Expected .loaded outcome")
        }
        let callsAfterRetry = await loadCalls.value
        XCTAssertEqual(callsAfterRetry, 2)

        // Concurrent calls for the same folder coalesce into 1 loader call
        let dedupCalls = Counter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    _ = await cache.loadFolderIfNeeded(folderUuid: "folder-ok", userUuid: "user-1") {
                        _ = await dedupCalls.increment()
                        await gate.wait()
                        return .loaded(wasComplete: true)
                    }
                }
            }
            await waitUntil { await dedupCalls.value == 1 }
            await gate.open()
        }

        let totalDedupCalls = await dedupCalls.value
        XCTAssertEqual(totalDedupCalls, 1)
    }

    func test_cacheDeduplicatesConcurrentDownloadsAndInvalidatesCleanly() async {
        let cache = ThumbnailCache()
        let gate = AsyncGate()
        let downloadCalls = Counter()
        let expected = Data([1, 2, 3, 4])

        let results: [ThumbnailDownloadOutcome] = await withTaskGroup(of: ThumbnailDownloadOutcome.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    await cache.downloadIfNeeded(fileUuid: "file-1", userUuid: "user-1") {
                        _ = await downloadCalls.increment()
                        await gate.wait()
                        return .data(expected)
                    }
                }
            }
            await waitUntil { await downloadCalls.value == 1 }
            await gate.open()

            var collected: [ThumbnailDownloadOutcome] = []
            for await item in group {
                collected.append(item)
            }
            return collected
        }

        let totalCalls = await downloadCalls.value
        XCTAssertEqual(totalCalls, 1)
        XCTAssertEqual(results.count, 6)
        XCTAssertTrue(results.allSatisfy {
            if case .data(let bytes) = $0 { return bytes == expected }
            return false
        })

        await cache.invalidate(fileUuid: "file-1", userUuid: "user-1")
        let afterInvalidate = await cache.imageData(for: "file-1", userUuid: "user-1")
        XCTAssertNil(afterInvalidate)
    }

    // MARK: - FetchThumbnailsUseCase Tests

    func test_fetchThumbnailsPaginatesFolderCachesResultsAndSkipsNonUUIDItems() async {
        let file1 = UUID().uuidString
        let file2 = UUID().uuidString
        let fileNoThumb = UUID().uuidString
        let folderNumericId = "284557704"
        let jpeg1 = Data([0xFF, 0xD8, 0x01, 0xFF, 0xD9])
        let jpeg2 = Data([0xFF, 0xD8, 0x02, 0xFF, 0xD9])

        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            folderByFileUuid: [
                file1: "folder-uuid-1",
                file2: "folder-uuid-1",
                fileNoThumb: "folder-uuid-1"
            ],
            pagesByFolderAndCursor: [
                "folder-uuid-1": [
                    "": ThumbnailFolderPage(
                        entries: [
                            (fileUuid: file1, metadata: .available(ThumbnailReference(bucketId: "b1", bucketFile: "t1"))),
                            (fileUuid: fileNoThumb, metadata: .missing)
                        ],
                        nextCursor: "cursor-2"
                    ),
                    "cursor-2": ThumbnailFolderPage(
                        entries: [
                            (fileUuid: file2, metadata: .available(ThumbnailReference(bucketId: "b1", bucketFile: "t2")))
                        ],
                        nextCursor: nil
                    )
                ]
            ],
            bytesByBucketFile: [
                "t1": jpeg1,
                "t2": jpeg2
            ]
        )

        let cache = ThumbnailCache()
        let limiter = AsyncConcurrencyLimiter(limit: 4)
        let tokenChecks = Counter()

        let deliveredLock = NSLock()
        var delivered: [String: Data?] = [:]
        let firstBatchDone = expectation(description: "first thumbnail batch completed")

        let identifiers = [file1, file2, fileNoThumb, folderNumericId].map { NSFileProviderItemIdentifier($0) }
        let progress = FetchThumbnailsUseCase(
            itemIdentifiers: identifiers,
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: limiter,
            ensureFreshToken: { _ = await tokenChecks.increment() },
            perThumbnailCompletionHandler: { identifier, data, error in
                XCTAssertNil(error)
                deliveredLock.withLock {
                    delivered[identifier.rawValue] = data
                }
            },
            completionHandler: { error in
                XCTAssertNil(error)
                firstBatchDone.fulfill()
            }
        ).run()

        await fulfillment(of: [firstBatchDone], timeout: 5.0)
        XCTAssertEqual(progress.completedUnitCount, 4)

        deliveredLock.withLock {
            XCTAssertEqual(delivered[file1] ?? nil, jpeg1)
            XCTAssertEqual(delivered[file2] ?? nil, jpeg2)
            XCTAssertTrue(delivered.keys.contains(fileNoThumb))
            XCTAssertNil(delivered[fileNoThumb] ?? Data())
            XCTAssertTrue(delivered.keys.contains(folderNumericId))
            XCTAssertNil(delivered[folderNumericId] ?? Data())
        }

        let pageCallsAfterFirst = await dataSource.fetchPageCalls
        let downloadCallsAfterFirst = await dataSource.downloadCalls
        let tokenCallsAfterFirst = await tokenChecks.value
        XCTAssertEqual(pageCallsAfterFirst, 2)
        XCTAssertEqual(downloadCallsAfterFirst, 2)
        XCTAssertGreaterThan(tokenCallsAfterFirst, 0)

        // Second request for already-cached files must hit in-memory image bytes with 0 extra network or token calls
        let secondBatchDone = expectation(description: "second cached batch completed")
        var cachedDeliveries: [String: Data?] = [:]
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(file1), NSFileProviderItemIdentifier(file2)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: limiter,
            ensureFreshToken: { _ = await tokenChecks.increment() },
            perThumbnailCompletionHandler: { identifier, data, error in
                XCTAssertNil(error)
                deliveredLock.withLock {
                    cachedDeliveries[identifier.rawValue] = data
                }
            },
            completionHandler: { error in
                XCTAssertNil(error)
                secondBatchDone.fulfill()
            }
        ).run()

        await fulfillment(of: [secondBatchDone], timeout: 5.0)

        deliveredLock.withLock {
            XCTAssertEqual(cachedDeliveries[file1] ?? nil, jpeg1)
            XCTAssertEqual(cachedDeliveries[file2] ?? nil, jpeg2)
        }

        let pageCallsAfterSecond = await dataSource.fetchPageCalls
        let downloadCallsAfterSecond = await dataSource.downloadCalls
        let tokenCallsAfterSecond = await tokenChecks.value
        XCTAssertEqual(pageCallsAfterSecond, pageCallsAfterFirst)
        XCTAssertEqual(downloadCallsAfterSecond, downloadCallsAfterFirst)
        XCTAssertEqual(tokenCallsAfterSecond, tokenCallsAfterFirst)
    }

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

    func test_fetchThumbnailsCancelsViaProgressAndReturnsUserCancelledErrorOnce() async {
        let fileUuids = (0..<6).map { _ in UUID().uuidString }
        let cache = ThumbnailCache()
        await cache.storeMetadataBatch(
            fileUuids.enumerated().map { idx, uuid in
                (fileUuid: uuid, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-\(idx)")))
            },
            userUuid: "user-1"
        )

        let gate = AsyncGate()
        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            bytesByBucketFile: Dictionary(uniqueKeysWithValues: (0..<6).map { ("t-\($0)", Data([0x01])) }),
            downloadGate: gate
        )

        let limiter = AsyncConcurrencyLimiter(limit: 2)
        let completionCountLock = NSLock()
        var completionCalls = 0
        var receivedError: NSError?
        let done = expectation(description: "cancelled completion")

        let progress = FetchThumbnailsUseCase(
            itemIdentifiers: fileUuids.map { NSFileProviderItemIdentifier($0) },
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: limiter,
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { error in
                completionCountLock.withLock {
                    completionCalls += 1
                    receivedError = error as NSError?
                }
                done.fulfill()
            }
        ).run()

        await waitUntil { await dataSource.downloadCalls == 2 }
        progress.cancel()
        await fulfillment(of: [done], timeout: 5.0)
        await waitUntil { await limiter.waiterCount == 0 }
        await gate.open()

        completionCountLock.withLock {
            XCTAssertEqual(completionCalls, 1)
            XCTAssertEqual(receivedError?.domain, NSCocoaErrorDomain)
            XCTAssertEqual(receivedError?.code, NSUserCancelledError)
        }

        // Queued items should not have started downloading after cancellation
        let totalDownloads = await dataSource.downloadCalls
        XCTAssertLessThanOrEqual(totalDownloads, 2)
    }

    func test_fetchThumbnailsStopsOnRepeatingCursorAndPageCap() async {
        let file1 = UUID().uuidString
        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            folderByFileUuid: [file1: "folder-loop"],
            pagesByFolderAndCursor: [
                "folder-loop": [
                    "": ThumbnailFolderPage(entries: [], nextCursor: "same-cursor"),
                    "same-cursor": ThumbnailFolderPage(entries: [], nextCursor: "same-cursor")
                ]
            ]
        )

        let done = expectation(description: "loop guard completed")
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(file1)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: ThumbnailCache(),
            limiter: AsyncConcurrencyLimiter(limit: 2),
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
        XCTAssertEqual(fetchCalls, 2)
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
        await waitUntil { await limiter.waiterCount == 1 }

        let waiter2 = Task {
            try await limiter.withPermit {
                orderLock.withLock { acquiredOrder.append(2) }
            }
        }
        await waitUntil { await limiter.waiterCount == 2 }

        let waiter3 = Task {
            try await limiter.withPermit {
                orderLock.withLock { acquiredOrder.append(3) }
            }
        }
        await waitUntil { await limiter.waiterCount == 3 }

        await blockerGate.open()
        _ = try await (holder.value, waiter1.value, waiter2.value, waiter3.value)

        let order = orderLock.withLock { acquiredOrder }
        XCTAssertEqual(order, [3, 2, 1])
    }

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
            permanentMissingBucketFiles: ["t-404"],
            downloadErrorByBucketFile: ["t-err": transientError]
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

    func test_cacheInvalidateDuringInFlightDownloadPreventsStaleWrite() async {
        let cache = ThumbnailCache()
        let startedGate = AsyncGate()
        let finishGate = AsyncGate()
        let staleBytes = Data([0x01, 0x02])

        let downloadTask = Task {
            await cache.downloadIfNeeded(fileUuid: "file-stale", userUuid: "user-1") {
                await startedGate.open()
                await finishGate.wait()
                return .data(staleBytes)
            }
        }

        await startedGate.wait()
        await cache.invalidate(fileUuid: "file-stale", userUuid: "user-1")
        await finishGate.open()
        let outcome = await downloadTask.value

        if case .data = outcome {
            XCTFail("Invalidated download should not resolve as valid data")
        }
        let cachedAfter = await cache.imageData(for: "file-stale", userUuid: "user-1")
        XCTAssertNil(cachedAfter)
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

        await waitUntil { await dataSource.resolveFolderCalls == 1 }
        await gate.open()
        await fulfillment(of: [done], timeout: 5.0)

        let resolveCalls = await dataSource.resolveFolderCalls
        XCTAssertEqual(resolveCalls, 1)
        XCTAssertEqual(lock.withLock { errorCount }, 6)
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

        // Now verify a folder that hits pageCap does NOT re-paginate and marks overflow item as .missing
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

    func test_cacheSessionGenerationProtectsAgainstABASwitch() async {
        let cache = ThumbnailCache()
        let firstAStarted = AsyncGate()
        let firstARelease = AsyncGate()
        let staleBytes = Data([0xAA])
        let freshBytes = Data([0xBB])

        let firstATask = Task {
            await cache.downloadIfNeeded(fileUuid: "same-file", userUuid: "user-A") {
                await firstAStarted.open()
                await firstARelease.wait()
                return .data(staleBytes)
            }
        }

        await firstAStarted.wait()
        // Switch A -> B -> A while the first A download is still running
        _ = await cache.metadata(for: "same-file", userUuid: "user-B")
        await cache.storeImageData(freshBytes, for: "same-file", userUuid: "user-A")

        await firstARelease.open()
        _ = await firstATask.value

        let currentBytes = await cache.imageData(for: "same-file", userUuid: "user-A")
        XCTAssertEqual(currentBytes, freshBytes)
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

    func test_fetchThumbnailsCancelsPromptlyEvenWhileDataSourceIsBlocked() async {
        let file1 = UUID().uuidString
        let gate = AsyncGate()
        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            folderByFileUuid: [file1: "folder-blocked"],
            resolveGate: gate
        )

        let lock = NSLock()
        var perItemCalls = 0
        var completionError: NSError?
        let done = expectation(description: "prompt cancel completion")

        let progress = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(file1)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: ThumbnailCache(),
            perThumbnailCompletionHandler: { _, _, _ in
                lock.withLock { perItemCalls += 1 }
            },
            completionHandler: { error in
                lock.withLock { completionError = error as NSError? }
                done.fulfill()
            }
        ).run()

        await waitUntil { await dataSource.resolveFolderCalls == 1 }
        progress.cancel()

        // Must complete promptly BEFORE gate is ever opened
        await fulfillment(of: [done], timeout: 1.0)
        await gate.open()

        lock.withLock {
            XCTAssertEqual(perItemCalls, 0)
            XCTAssertEqual(completionError?.domain, NSCocoaErrorDomain)
            XCTAssertEqual(completionError?.code, NSUserCancelledError)
        }
    }

    func test_thumbnailErrorPolicyClassifiesPermanentMissingAndGlobalLookupErrors() {
        XCTAssertTrue(ThumbnailErrorPolicy.isPermanentMissing(APIClientError(statusCode: 404, message: "not found")))
        XCTAssertFalse(ThumbnailErrorPolicy.isPermanentMissing(APIClientError(statusCode: 500, message: "server error")))
        XCTAssertFalse(ThumbnailErrorPolicy.isPermanentMissing(URLError(.timedOut)))

        let permanentCodes: [ErrorCode] = [
            .apiNotFound,
            .downloadInvalidBucket
        ]
        for code in permanentCodes {
            let err = EnrichedError(code: code, step: .downloadGetInfo, cause: URLError(.unknown))
            XCTAssertTrue(ThumbnailErrorPolicy.isPermanentMissing(err), "Expected \(code) to be permanent missing")
            XCTAssertFalse(ThumbnailErrorPolicy.shouldRetryTransientDownload(err))
        }

        let retryableCodes: [ErrorCode] = [
            .downloadFileEmpty,
            .downloadNoMirrors,
            .downloadMissingShards
        ]
        for code in retryableCodes {
            let err = EnrichedError(code: code, step: .downloadGetInfo, cause: URLError(.unknown))
            XCTAssertFalse(ThumbnailErrorPolicy.isPermanentMissing(err), "Expected \(code) to be transient")
            XCTAssertTrue(ThumbnailErrorPolicy.shouldRetryTransientDownload(err), "Expected \(code) to be retryable")
        }

        let transientCodes: [ErrorCode] = [.downloadS3Failed, .networkTimeout, .apiUnauthorized, .apiServerError]
        for code in transientCodes {
            let err = EnrichedError(code: code, step: .downloadGetInfo, cause: URLError(.unknown))
            XCTAssertFalse(ThumbnailErrorPolicy.isPermanentMissing(err), "Expected \(code) to be transient")
            XCTAssertFalse(ThumbnailErrorPolicy.shouldRetryTransientDownload(err))
        }

        let networkMapped = ThumbnailErrorPolicy.mapTokenError(URLError(.notConnectedToInternet))
        XCTAssertEqual(networkMapped.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(networkMapped.code, NSFileProviderError.serverUnreachable.rawValue)

        let rateLimitMapped = ThumbnailErrorPolicy.mapTokenError(APIClientError(statusCode: 429, message: "rate limit"))
        XCTAssertEqual(rateLimitMapped.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(rateLimitMapped.code, NSFileProviderError.serverUnreachable.rawValue)

        let serverErrorMapped = ThumbnailErrorPolicy.mapTokenError(APIClientError(statusCode: 503, message: "down"))
        XCTAssertEqual(serverErrorMapped.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(serverErrorMapped.code, NSFileProviderError.serverUnreachable.rawValue)

        let unauthMapped = ThumbnailErrorPolicy.mapTokenError(APIClientError(statusCode: 401, message: "expired"))
        XCTAssertEqual(unauthMapped.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(unauthMapped.code, NSFileProviderError.notAuthenticated.rawValue)

        let invalidTokenMapped = ThumbnailErrorPolicy.mapTokenError(NSError(domain: "AuthError", code: 1))
        XCTAssertEqual(invalidTokenMapped.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(invalidTokenMapped.code, NSFileProviderError.notAuthenticated.rawValue)

        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(URLError(.notConnectedToInternet)))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(URLError(.cancelled)))
        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 401, message: "unauth")))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 403, message: "forbidden")))
        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 429, message: "rate limit")))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 500, message: "boom")))
        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(
            EnrichedError(code: .networkConnectionLost, step: .downloadGetInfo, cause: URLError(.networkConnectionLost))
        ))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(
            EnrichedError(code: .downloadMissingShards, step: .downloadGetUrl, cause: URLError(.unknown))
        ))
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

        await waitUntil { await dataSource.resolveFolderCalls == 1 }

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

        await waitUntil { await cache.coldLookupWaiterCount == 1 }
        await failingGate.open()
        await fulfillment(of: [doneA, doneB], timeout: 5.0)

        lock.withLock {
            XCTAssertNil(results[failingFile]?.0)
            XCTAssertNotNil(results[failingFile]?.1)
            XCTAssertEqual(results[healthyFile]?.0, healthyBytes)
            XCTAssertNil(results[healthyFile]?.1)
        }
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

        await waitUntil { await cache.downloadWaiterCount(for: fileA) == 3 }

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

    func test_cacheRetainsCompletedBytesWhenWaitersCancelWithoutInvalidation() async {
        let cache = ThumbnailCache()
        let startedGate = AsyncGate()
        let releaseGate = AsyncGate()
        let validBytes = Data([0xFF, 0xD8, 0x55, 0xFF, 0xD9])

        let downloadTask = Task {
            await cache.downloadIfNeeded(fileUuid: "file-scroll-cancel", userUuid: "user-1") {
                await startedGate.open()
                await releaseGate.wait()
                return .data(validBytes)
            }
        }

        await startedGate.wait()
        downloadTask.cancel()
        await waitUntil { await cache.downloadWaiterCount(for: "file-scroll-cancel") == 0 }
        await releaseGate.open()
        _ = await downloadTask.value

        let cachedAfter = await cache.imageData(for: "file-scroll-cancel", userUuid: "user-1")
        XCTAssertEqual(cachedAfter, validBytes)
    }

    func test_fetchThumbnailsUsesCustomErrorFormatter() async {
        final class MessageRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var messages: [String] = []
            func append(_ message: String) {
                lock.withLock { messages.append(message) }
            }
            func all() -> [String] {
                lock.withLock { messages }
            }
        }

        let fileUuid = UUID().uuidString
        let cache = ThumbnailCache()
        await cache.storeMetadata(
            fileUuid: fileUuid,
            metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-api-err")),
            userUuid: "user-1"
        )

        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            downloadErrorByBucketFile: ["t-api-err": APIClientError(statusCode: 503, message: "service unavailable")]
        )

        let recorder = MessageRecorder()
        let logger = ThumbnailLogger(
            info: { _ in },
            warning: { _ in },
            error: { recorder.append($0) }
        )

        let done = expectation(description: "custom error formatter completed")
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(fileUuid)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            logger: logger,
            describeError: { error in
                if let apiError = error as? APIClientError {
                    return "APIClientError \(apiError.statusCode) | \(apiError.message)"
                }
                return error.localizedDescription
            },
            perThumbnailCompletionHandler: { _, _, _ in },
            completionHandler: { _ in done.fulfill() }
        ).run()

        await fulfillment(of: [done], timeout: 5.0)
        let messages = recorder.all()
        XCTAssertEqual(messages.count, 1)
        XCTAssertTrue(messages[0].contains("APIClientError 503 | service unavailable"))
    }

    func test_fetchThumbnailsRetriesTransientDownloadErrorsAndDoesNotCacheMissing() async {
        let recoverFile = UUID().uuidString
        let persistentFailFile = UUID().uuidString
        let recoveredBytes = Data([0xFF, 0xD8, 0x33, 0xFF, 0xD9])
        let cache = ThumbnailCache()
        await cache.storeMetadataBatch([
            (fileUuid: recoverFile, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-recover"))),
            (fileUuid: persistentFailFile, metadata: .available(ThumbnailReference(bucketId: "b", bucketFile: "t-shards")))
        ], userUuid: "user-1")

        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            bytesByBucketFile: ["t-recover": recoveredBytes],
            downloadErrorByBucketFile: [
                "t-shards": EnrichedError(code: .downloadMissingShards, step: .downloadGetUrl, cause: URLError(.unknown))
            ],
            transientErrorsOnceByBucketFile: [
                "t-recover": EnrichedError(code: .downloadFileEmpty, step: .downloadDecrypt, cause: URLError(.unknown))
            ]
        )

        let lock = NSLock()
        var results: [String: (Data?, Error?)] = [:]
        let done = expectation(description: "transient retry completed")

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [
                NSFileProviderItemIdentifier(recoverFile),
                NSFileProviderItemIdentifier(persistentFailFile)
            ],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            perThumbnailCompletionHandler: { id, data, error in
                lock.withLock { results[id.rawValue] = (data, error) }
            },
            completionHandler: { error in
                XCTAssertNil(error)
                done.fulfill()
            }
        ).run()

        await fulfillment(of: [done], timeout: 5.0)

        lock.withLock {
            XCTAssertEqual(results[recoverFile]?.0, recoveredBytes)
            XCTAssertNil(results[recoverFile]?.1)
            XCTAssertNil(results[persistentFailFile]?.0)
            XCTAssertNotNil(results[persistentFailFile]?.1)
        }

        // 2 attempts for t-recover + 2 attempts for t-shards
        let totalDownloads = await dataSource.downloadCalls
        XCTAssertEqual(totalDownloads, 4)

        let failedMeta = await cache.metadata(for: persistentFailFile, userUuid: "user-1")
        XCTAssertEqual(failedMeta, .available(ThumbnailReference(bucketId: "b", bucketFile: "t-shards")))
    }

    func test_cacheInvalidationAfterWaitersCancelPreventsOrphanedStaleWrite() async {
        let cache = ThumbnailCache()
        let startedGate = AsyncGate()
        let finishGate = AsyncGate()
        let staleBytes = Data([0x09, 0x08, 0x07])

        let downloadTask = Task {
            await cache.downloadIfNeeded(fileUuid: "file-orphan", userUuid: "user-1") {
                await startedGate.open()
                await finishGate.wait()
                return .data(staleBytes)
            }
        }

        await startedGate.wait()
        downloadTask.cancel()
        await waitUntil { await cache.downloadWaiterCount(for: "file-orphan") == 0 }
        await waitUntil { await cache.orphanedDownloadCount(for: "file-orphan") == 1 }

        await cache.invalidate(fileUuid: "file-orphan", userUuid: "user-1")
        await finishGate.open()
        let outcome = await downloadTask.value

        if case .data = outcome {
            XCTFail("Invalidated orphaned download must not resolve as valid data")
        }
        let cachedAfter = await cache.imageData(for: "file-orphan", userUuid: "user-1")
        let orphanedAfter = await cache.orphanedDownloadCount(for: "file-orphan")
        XCTAssertNil(cachedAfter)
        XCTAssertEqual(orphanedAfter, 0)
    }

    func test_fetchThumbnailsEmptyIdentifiersCompletesImmediately() {
        let dataSource = MockThumbnailDataSource()
        var perItemCalls = 0
        var completionCalls = 0
        var completionError: Error?

        let progress = FetchThumbnailsUseCase(
            itemIdentifiers: [],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: ThumbnailCache(),
            perThumbnailCompletionHandler: { _, _, _ in perItemCalls += 1 },
            completionHandler: { error in
                completionCalls += 1
                completionError = error
            }
        ).run()

        XCTAssertEqual(perItemCalls, 0)
        XCTAssertEqual(completionCalls, 1)
        XCTAssertNil(completionError)
        XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount)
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

    func test_fetchThumbnailsTokenFailureSkipsAPICallsAndMapsErrors() async {
        let cases: [(error: Error, expectedCode: Int)] = [
            (NSError(domain: "AuthError", code: 1), NSFileProviderError.notAuthenticated.rawValue),
            (URLError(.notConnectedToInternet), NSFileProviderError.serverUnreachable.rawValue)
        ]

        for testCase in cases {
            let file1 = UUID().uuidString
            let file2 = UUID().uuidString
            let cache = ThumbnailCache()
            let dataSource = MockThumbnailDataSource()
            let lock = NSLock()
            var perItemCounts: [String: Int] = [:]
            var errors: [NSError] = []
            var completionCalls = 0
            let done = expectation(description: "token failure completed for \(testCase.expectedCode)")

            _ = FetchThumbnailsUseCase(
                itemIdentifiers: [NSFileProviderItemIdentifier(file1), NSFileProviderItemIdentifier(file2)],
                userUuid: "user-1",
                dataSource: dataSource,
                cache: cache,
                ensureFreshToken: { throw testCase.error },
                perThumbnailCompletionHandler: { id, data, error in
                    XCTAssertNil(data)
                    lock.withLock {
                        perItemCounts[id.rawValue, default: 0] += 1
                        if let nsError = error as NSError? {
                            errors.append(nsError)
                        }
                    }
                },
                completionHandler: { error in
                    XCTAssertNil(error)
                    lock.withLock { completionCalls += 1 }
                    done.fulfill()
                }
            ).run()

            await fulfillment(of: [done], timeout: 5.0)

            lock.withLock {
                XCTAssertEqual(perItemCounts[file1], 1)
                XCTAssertEqual(perItemCounts[file2], 1)
                XCTAssertEqual(completionCalls, 1)
                XCTAssertEqual(errors.count, 2)
                for err in errors {
                    XCTAssertEqual(err.domain, NSFileProviderErrorDomain)
                    XCTAssertEqual(err.code, testCase.expectedCode)
                }
            }

            let resolveCalls = await dataSource.resolveFolderCalls
            let pageCalls = await dataSource.fetchPageCalls
            let downloadCalls = await dataSource.downloadCalls
            XCTAssertEqual(resolveCalls, 0)
            XCTAssertEqual(pageCalls, 0)
            XCTAssertEqual(downloadCalls, 0)

            let meta1 = await cache.metadata(for: file1, userUuid: "user-1")
            let meta2 = await cache.metadata(for: file2, userUuid: "user-1")
            XCTAssertNil(meta1)
            XCTAssertNil(meta2)
        }
    }
}
