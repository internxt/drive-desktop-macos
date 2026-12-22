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

    actor AsyncGate {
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

    static func waitUntil(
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

    private actor Counter {
        private(set) var value = 0
        func increment() -> Int { value += 1; return value }
    }

    actor MockThumbnailDataSource: ThumbnailDataSource {
        var folderByFileUuid: [String: String] = [:]
        var pagesByFolderAndCursor: [String: [String: ThumbnailFolderPage]] = [:]
        var bytesByBucketFile: [String: Data] = [:]
        var permanentMissingBucketFiles: Set<String> = []
        var resolveError: Error?
        var resolveErrorByFileUuid: [String: Error] = [:]
        var downloadErrorByBucketFile: [String: Error] = [:]
        var transientErrorsOnceByBucketFile: [String: Error] = [:]
        var downloadGate: AsyncGate?
        var downloadGateByBucketFile: [String: AsyncGate] = [:]
        var downloadStartedGateByBucketFile: [String: AsyncGate] = [:]
        var resolveGate: AsyncGate?
        var resolveGateByFileUuid: [String: AsyncGate] = [:]
        var downloadDelayNanoseconds: UInt64 = 0

        private(set) var resolveFolderCalls = 0
        private(set) var fetchPageCalls = 0
        private(set) var downloadCalls = 0
        private(set) var currentDownloads = 0
        private(set) var maxObservedDownloads = 0

        func configure(
            folderByFileUuid: [String: String] = [:],
            pagesByFolderAndCursor: [String: [String: ThumbnailFolderPage]] = [:],
            bytesByBucketFile: [String: Data] = [:],
            downloadErrorByBucketFile: [String: Error] = [:],
            transientErrorsOnceByBucketFile: [String: Error] = [:],
            downloadGate: AsyncGate? = nil,
            downloadGateByBucketFile: [String: AsyncGate] = [:],
            downloadStartedGateByBucketFile: [String: AsyncGate] = [:],
            downloadDelayNanoseconds: UInt64 = 0,
            permanentMissingBucketFiles: Set<String> = [],
            resolveError: Error? = nil,
            resolveErrorByFileUuid: [String: Error] = [:],
            resolveGate: AsyncGate? = nil,
            resolveGateByFileUuid: [String: AsyncGate] = [:]
        ) {
            self.folderByFileUuid = folderByFileUuid
            self.pagesByFolderAndCursor = pagesByFolderAndCursor
            self.bytesByBucketFile = bytesByBucketFile
            self.downloadErrorByBucketFile = downloadErrorByBucketFile
            self.transientErrorsOnceByBucketFile = transientErrorsOnceByBucketFile
            self.downloadGate = downloadGate
            self.downloadGateByBucketFile = downloadGateByBucketFile
            self.downloadStartedGateByBucketFile = downloadStartedGateByBucketFile
            self.downloadDelayNanoseconds = downloadDelayNanoseconds
            self.permanentMissingBucketFiles = permanentMissingBucketFiles
            self.resolveError = resolveError
            self.resolveErrorByFileUuid = resolveErrorByFileUuid
            self.resolveGate = resolveGate
            self.resolveGateByFileUuid = resolveGateByFileUuid
        }

        func setPages(for folderUuid: String, pages: [String: ThumbnailFolderPage]) {
            pagesByFolderAndCursor[folderUuid] = pages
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
            return pagesByFolderAndCursor[folderUuid]?[cursor ?? ""] ?? ThumbnailFolderPage(entries: [], nextCursor: nil)
        }

        func downloadThumbnailData(bucketId: String, bucketFile: String) async throws -> Data? {
            downloadCalls += 1
            currentDownloads += 1
            if currentDownloads > maxObservedDownloads {
                maxObservedDownloads = currentDownloads
            }
            defer { currentDownloads -= 1 }
            if let startedGate = downloadStartedGateByBucketFile[bucketFile] {
                await startedGate.open()
            }
            if let gate = downloadGateByBucketFile[bucketFile] {
                await gate.wait()
            }
            if let downloadGate { await downloadGate.wait() }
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

    // MARK: - Core Cache Tests

    func test_cacheIsolatesMetadataAndImageBytesAcrossUsers() async {
        let cache = ThumbnailCache()
        let ref = ThumbnailReference(bucketId: "bucket-1", bucketFile: "thumb-1")
        let bytes = Data([0xFF, 0xD8, 0xFF, 0xD9])

        await cache.storeMetadata(fileUuid: "file-1", metadata: .available(ref), userUuid: "user-1")
        await cache.storeImageData(bytes, for: "file-1", userUuid: "user-1")

        let u1Meta = await cache.metadata(for: "file-1", userUuid: "user-1")
        let u1Bytes = await cache.imageData(for: "file-1", userUuid: "user-1")
        XCTAssertEqual(u1Meta, .available(ref))
        XCTAssertEqual(u1Bytes, bytes)

        let u2Meta = await cache.metadata(for: "file-1", userUuid: "user-2")
        let u2Bytes = await cache.imageData(for: "file-1", userUuid: "user-2")
        XCTAssertNil(u2Meta)
        XCTAssertNil(u2Bytes)

        let u1MetaAfterSwitch = await cache.metadata(for: "file-1", userUuid: "user-1")
        XCTAssertNil(u1MetaAfterSwitch)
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
        await Self.waitUntil { await cache.downloadWaiterCount(for: "file-orphan") == 0 }
        await Self.waitUntil { await cache.orphanedDownloadCount(for: "file-orphan") == 1 }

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
        let hitA = await cache.imageData(for: "a", userUuid: "user-1")
        XCTAssertEqual(hitA, dataA)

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
            await Self.waitUntil { await dedupCalls.value == 1 }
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
            await Self.waitUntil { await downloadCalls.value == 1 }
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
        _ = await cache.metadata(for: "same-file", userUuid: "user-B")
        await cache.storeImageData(freshBytes, for: "same-file", userUuid: "user-A")

        await firstARelease.open()
        _ = await firstATask.value

        let currentBytes = await cache.imageData(for: "same-file", userUuid: "user-A")
        XCTAssertEqual(currentBytes, freshBytes)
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
        await Self.waitUntil { await cache.downloadWaiterCount(for: "file-scroll-cancel") == 0 }
        await releaseGate.open()
        _ = await downloadTask.value

        let cachedAfter = await cache.imageData(for: "file-scroll-cancel", userUuid: "user-1")
        XCTAssertEqual(cachedAfter, validBytes)
    }

    // MARK: - Core FetchThumbnailsUseCase Tests

    func test_fetchThumbnailsEmptyIdentifiersCompletesImmediately() {
        var perItemCalls = 0
        var completionCalls = 0
        var completionError: Error?

        let progress = FetchThumbnailsUseCase(
            itemIdentifiers: [],
            userUuid: "user-1",
            dataSource: MockThumbnailDataSource(),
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

    func test_fetchThumbnailsPaginatesFolderCachesResultsAndSkipsNonUUIDItems() async {
        let file1 = UUID().uuidString
        let file2 = UUID().uuidString
        let fileNoThumb = UUID().uuidString
        let folderNumericId = "284557704"
        let jpeg1 = Data([0xFF, 0xD8, 0x01, 0xFF, 0xD9])
        let jpeg2 = Data([0xFF, 0xD8, 0x02, 0xFF, 0xD9])

        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            folderByFileUuid: [file1: "folder-1", file2: "folder-1", fileNoThumb: "folder-1"],
            pagesByFolderAndCursor: [
                "folder-1": [
                    "": ThumbnailFolderPage(
                        entries: [
                            (file1, .available(ThumbnailReference(bucketId: "b1", bucketFile: "t1"))),
                            (fileNoThumb, .missing)
                        ],
                        nextCursor: "cursor-2"
                    ),
                    "cursor-2": ThumbnailFolderPage(
                        entries: [(file2, .available(ThumbnailReference(bucketId: "b1", bucketFile: "t2")))],
                        nextCursor: nil
                    )
                ]
            ],
            bytesByBucketFile: ["t1": jpeg1, "t2": jpeg2]
        )

        let cache = ThumbnailCache()
        let limiter = AsyncConcurrencyLimiter(limit: 4)
        let tokenChecks = Counter()
        let lock = NSLock()
        var delivered: [String: Data?] = [:]
        let firstDone = expectation(description: "first batch")

        let progress = FetchThumbnailsUseCase(
            itemIdentifiers: [file1, file2, fileNoThumb, folderNumericId].map { NSFileProviderItemIdentifier($0) },
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: limiter,
            ensureFreshToken: { _ = await tokenChecks.increment() },
            perThumbnailCompletionHandler: { id, data, error in
                XCTAssertNil(error)
                lock.withLock { delivered[id.rawValue] = data }
            },
            completionHandler: { error in
                XCTAssertNil(error)
                firstDone.fulfill()
            }
        ).run()

        await fulfillment(of: [firstDone], timeout: 5.0)
        XCTAssertEqual(progress.completedUnitCount, 4)
        lock.withLock {
            XCTAssertEqual(delivered[file1] ?? nil, jpeg1)
            XCTAssertEqual(delivered[file2] ?? nil, jpeg2)
            XCTAssertTrue(delivered.keys.contains(fileNoThumb))
            XCTAssertNil(delivered[fileNoThumb] ?? Data())
            XCTAssertTrue(delivered.keys.contains(folderNumericId))
            XCTAssertNil(delivered[folderNumericId] ?? Data())
        }

        let pagesAfterFirst = await dataSource.fetchPageCalls
        let downloadsAfterFirst = await dataSource.downloadCalls
        let tokensAfterFirst = await tokenChecks.value
        XCTAssertEqual(pagesAfterFirst, 2)
        XCTAssertEqual(downloadsAfterFirst, 2)
        XCTAssertGreaterThan(tokensAfterFirst, 0)

        let secondDone = expectation(description: "cached batch")
        var cached: [String: Data?] = [:]
        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(file1), NSFileProviderItemIdentifier(file2)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            limiter: limiter,
            ensureFreshToken: { _ = await tokenChecks.increment() },
            perThumbnailCompletionHandler: { id, data, error in
                XCTAssertNil(error)
                lock.withLock { cached[id.rawValue] = data }
            },
            completionHandler: { error in
                XCTAssertNil(error)
                secondDone.fulfill()
            }
        ).run()

        await fulfillment(of: [secondDone], timeout: 5.0)
        lock.withLock {
            XCTAssertEqual(cached[file1] ?? nil, jpeg1)
            XCTAssertEqual(cached[file2] ?? nil, jpeg2)
        }
        let pagesAfterSecond = await dataSource.fetchPageCalls
        let downloadsAfterSecond = await dataSource.downloadCalls
        let tokensAfterSecond = await tokenChecks.value
        XCTAssertEqual(pagesAfterSecond, pagesAfterFirst)
        XCTAssertEqual(downloadsAfterSecond, downloadsAfterFirst)
        XCTAssertEqual(tokensAfterSecond, tokensAfterFirst)
    }

    func test_fetchThumbnailsCancelsViaProgressAndReturnsUserCancelledErrorOnce() async {
        let fileUuids = (0..<6).map { _ in UUID().uuidString }
        let cache = ThumbnailCache()
        await cache.storeMetadataBatch(
            fileUuids.enumerated().map { idx, uuid in
                (uuid, .available(ThumbnailReference(bucketId: "b", bucketFile: "t-\(idx)")))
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
        let lock = NSLock()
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
                lock.withLock {
                    completionCalls += 1
                    receivedError = error as NSError?
                }
                done.fulfill()
            }
        ).run()

        await Self.waitUntil { await dataSource.downloadCalls == 2 }
        progress.cancel()
        await fulfillment(of: [done], timeout: 5.0)
        await Self.waitUntil { await limiter.waiterCount == 0 }
        await gate.open()

        lock.withLock {
            XCTAssertEqual(completionCalls, 1)
            XCTAssertEqual(receivedError?.domain, NSCocoaErrorDomain)
            XCTAssertEqual(receivedError?.code, NSUserCancelledError)
        }
        let totalDownloads = await dataSource.downloadCalls
        XCTAssertLessThanOrEqual(totalDownloads, 2)
    }

    func test_thumbnailErrorPolicyClassifiesPermanentMissingAndGlobalLookupErrors() {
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

        XCTAssertEqual(ThumbnailErrorPolicy.mapTokenError(URLError(.notConnectedToInternet)).code, NSFileProviderError.serverUnreachable.rawValue)
        XCTAssertEqual(ThumbnailErrorPolicy.mapTokenError(APIClientError(statusCode: 429, message: "rate limit")).code, NSFileProviderError.serverUnreachable.rawValue)
        XCTAssertEqual(ThumbnailErrorPolicy.mapTokenError(APIClientError(statusCode: 503, message: "down")).code, NSFileProviderError.serverUnreachable.rawValue)
        XCTAssertEqual(ThumbnailErrorPolicy.mapTokenError(APIClientError(statusCode: 401, message: "expired")).code, NSFileProviderError.notAuthenticated.rawValue)
        XCTAssertEqual(ThumbnailErrorPolicy.mapTokenError(NSError(domain: "AuthError", code: 1)).code, NSFileProviderError.notAuthenticated.rawValue)

        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(URLError(.notConnectedToInternet)))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(URLError(.cancelled)))
        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 401, message: "unauth")))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 403, message: "forbidden")))
        XCTAssertTrue(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 429, message: "rate limit")))
        XCTAssertFalse(ThumbnailErrorPolicy.shouldPropagateColdLookupError(APIClientError(statusCode: 500, message: "boom")))
    }

    func test_fetchThumbnailsRetriesTransientDownloadErrorsAndDoesNotCacheMissing() async {
        let recoverFile = UUID().uuidString
        let persistentFailFile = UUID().uuidString
        let recoveredBytes = Data([0xFF, 0xD8, 0x33, 0xFF, 0xD9])
        let cache = ThumbnailCache()
        await cache.storeMetadataBatch([
            (recoverFile, .available(ThumbnailReference(bucketId: "b", bucketFile: "t-recover"))),
            (persistentFailFile, .available(ThumbnailReference(bucketId: "b", bucketFile: "t-shards")))
        ], userUuid: "user-1")

        let dataSource = MockThumbnailDataSource()
        await dataSource.configure(
            bytesByBucketFile: ["t-recover": recoveredBytes],
            downloadErrorByBucketFile: ["t-shards": EnrichedError(code: .downloadMissingShards, step: .downloadGetUrl, cause: URLError(.unknown))],
            transientErrorsOnceByBucketFile: ["t-recover": EnrichedError(code: .downloadFileEmpty, step: .downloadDecrypt, cause: URLError(.unknown))]
        )

        let lock = NSLock()
        var results: [String: (Data?, Error?)] = [:]
        let done = expectation(description: "transient retry completed")

        _ = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(recoverFile), NSFileProviderItemIdentifier(persistentFailFile)],
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            perThumbnailCompletionHandler: { id, data, error in
                lock.withLock { results[id.rawValue] = (data, error) }
            },
            completionHandler: { error in XCTAssertNil(error); done.fulfill() }
        ).run()

        await fulfillment(of: [done], timeout: 5.0)
        lock.withLock {
            XCTAssertEqual(results[recoverFile]?.0, recoveredBytes)
            XCTAssertNil(results[recoverFile]?.1)
            XCTAssertNil(results[persistentFailFile]?.0)
            XCTAssertNotNil(results[persistentFailFile]?.1)
        }
        let totalDownloads = await dataSource.downloadCalls
        let failedMeta = await cache.metadata(for: persistentFailFile, userUuid: "user-1")
        XCTAssertEqual(totalDownloads, 4)
        XCTAssertEqual(failedMeta, .available(ThumbnailReference(bucketId: "b", bucketFile: "t-shards")))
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
            let done = expectation(description: "token failure \(testCase.expectedCode)")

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
                        if let nsError = error as NSError? { errors.append(nsError) }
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
                XCTAssertTrue(errors.allSatisfy { $0.domain == NSFileProviderErrorDomain && $0.code == testCase.expectedCode })
            }
            let resolveCalls = await dataSource.resolveFolderCalls
            let pageCalls = await dataSource.fetchPageCalls
            let downloadCalls = await dataSource.downloadCalls
            let meta1 = await cache.metadata(for: file1, userUuid: "user-1")
            let meta2 = await cache.metadata(for: file2, userUuid: "user-1")
            XCTAssertEqual(resolveCalls, 0)
            XCTAssertEqual(pageCalls, 0)
            XCTAssertEqual(downloadCalls, 0)
            XCTAssertNil(meta1)
            XCTAssertNil(meta2)
        }
    }
}
