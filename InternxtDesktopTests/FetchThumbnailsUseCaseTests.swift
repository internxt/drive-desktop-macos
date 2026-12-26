//
//  FetchThumbnailsUseCaseTests.swift
//  InternxtDesktopTests
//

import FileProvider
import InternxtSwiftCore
import XCTest

final class FetchThumbnailsUseCaseTests: XCTestCase {

    private actor StubDataSource: ThumbnailDataSource {
        typealias DownloadHandler = @Sendable (Int) async throws -> Data?
        private let entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)]
        private let onDownload: DownloadHandler
        private(set) var resolveCalls = 0
        private(set) var downloadCalls = 0

        init(
            entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)] = [],
            onDownload: @escaping DownloadHandler = { _ in nil }
        ) {
            self.entries = entries
            self.onDownload = onDownload
        }

        func resolveFolderUuid(forFileUuid fileUuid: String) async throws -> String? {
            resolveCalls += 1
            return "folder-1"
        }

        func fetchFolderFilesPage(folderUuid: String, cursor: String?, limit: Int) async throws -> ThumbnailFolderPage {
            ThumbnailFolderPage(entries: entries, nextCursor: nil)
        }

        func downloadThumbnailData(bucketId: String, bucketFile: String) async throws -> Data? {
            downloadCalls += 1
            return try await onDownload(downloadCalls)
        }
    }

    private final class CallbackCollector: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var items: [String: (Data?, Error?)] = [:]
        private(set) var perItemCount = 0
        private(set) var completionErrors: [Error?] = []
        private var finished: AsyncStream<Void>.Continuation?
        let done: AsyncStream<Void>

        init() {
            var cont: AsyncStream<Void>.Continuation?
            self.done = AsyncStream<Void> { cont = $0 }
            self.finished = cont
        }

        func recordItem(_ id: NSFileProviderItemIdentifier, data: Data?, error: Error?) {
            lock.withLock { perItemCount += 1; items[id.rawValue] = (data, error) }
        }

        func recordCompletion(_ error: Error?) {
            let cont = lock.withLock { () -> AsyncStream<Void>.Continuation? in
                completionErrors.append(error)
                let c = finished; finished = nil; return c
            }
            cont?.finish()
        }
    }

    private func runUseCase(
        ids: [String],
        dataSource: ThumbnailDataSource,
        cache: ThumbnailCache = ThumbnailCache(),
        ensureFreshToken: (@Sendable () async throws -> Void)? = nil
    ) async -> (CallbackCollector, Progress) {
        let collector = CallbackCollector()
        let progress = FetchThumbnailsUseCase(
            itemIdentifiers: ids.map { NSFileProviderItemIdentifier($0) },
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            inFlightCoordinator: ThumbnailInFlightCoordinator(),
            limiter: AsyncConcurrencyLimiter(limit: 4),
            ensureFreshToken: ensureFreshToken,
            perThumbnailCompletionHandler: { collector.recordItem($0, data: $1, error: $2) },
            completionHandler: { collector.recordCompletion($0) }
        ).run()
        for await _ in collector.done {}
        return (collector, progress)
    }

    func test_emptyIdentifiersCompletesOnceWithoutNetworkCalls() async {
        let ds = StubDataSource()
        let (collector, progress) = await runUseCase(ids: [], dataSource: ds)
        let resolves = await ds.resolveCalls
        XCTAssertEqual(collector.perItemCount, 0)
        XCTAssertEqual(collector.completionErrors.count, 1)
        XCTAssertNil(collector.completionErrors.first ?? nil)
        XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount)
        XCTAssertEqual(resolves, 0)
    }

    func test_skipsNonUUIDAndServesCachedBytesWithoutNetwork() async {
        let cachedId = "00000000-0000-0000-0000-000000000001"
        let liveId = "00000000-0000-0000-0000-000000000002"
        let cachedBytes = Data([1, 2, 3])
        let liveBytes = Data([4, 5, 6])
        let cache = ThumbnailCache()
        let cachedSnapshot = await cache.fileSnapshot(for: cachedId, userUuid: "user-1")
        await cache.storeImageData(cachedBytes, for: cachedId, userUuid: "user-1", ifSnapshot: cachedSnapshot)
        let ds = StubDataSource(
            entries: [(liveId, .available(ThumbnailReference(bucketId: "b", bucketFile: "t")))],
            onDownload: { _ in liveBytes }
        )

        let (collector, progress) = await runUseCase(ids: ["not-a-uuid", cachedId, liveId], dataSource: ds, cache: cache)
        let downloads = await ds.downloadCalls
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(collector.perItemCount, 3)
        XCTAssertEqual(collector.completionErrors.count, 1)
        XCTAssertNil(collector.items["not-a-uuid"]?.0)
        XCTAssertNil(collector.items["not-a-uuid"]?.1)
        XCTAssertEqual(collector.items[cachedId]?.0, cachedBytes)
        XCTAssertEqual(collector.items[liveId]?.0, liveBytes)
        XCTAssertEqual(progress.completedUnitCount, 3)
    }

    func test_retriesTransientDownloadOnceAndMapsAuthAndPermanentErrors() async {
        let idRetry = "00000000-0000-0000-0000-000000000010"
        let idFail = "00000000-0000-0000-0000-000000000011"
        let ref = ThumbnailReference(bucketId: "b", bucketFile: "t")
        let expected = Data([9, 8, 7])
        let authDS = StubDataSource(entries: [(idRetry, .available(ref))], onDownload: { _ in expected })
        let retryDS = StubDataSource(entries: [(idRetry, .available(ref))], onDownload: { attempt in
            if attempt == 1 { throw EnrichedError(code: .downloadFileEmpty, step: .downloadGetInfo, cause: URLError(.unknown)) }
            return expected
        })
        let (retryCol, _) = await runUseCase(ids: [idRetry], dataSource: retryDS)
        let retryDownloads = await retryDS.downloadCalls
        XCTAssertEqual(retryDownloads, 2)
        XCTAssertEqual(retryCol.items[idRetry]?.0, expected)

        let failCache = ThumbnailCache()
        let failDS = StubDataSource(entries: [(idFail, .available(ref))], onDownload: { _ in
            throw EnrichedError(code: .downloadNoMirrors, step: .downloadGetInfo, cause: URLError(.unknown))
        })
        let (failCol, _) = await runUseCase(ids: [idFail], dataSource: failDS, cache: failCache)
        let failErr = failCol.items[idFail]?.1 as NSError?
        let cachedAfterFail = await failCache.metadata(for: idFail, userUuid: "user-1")
        XCTAssertEqual(failErr?.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(failErr?.code, NSFileProviderError.serverUnreachable.rawValue)
        XCTAssertEqual(cachedAfterFail, .available(ref))

        let (authCol, _) = await runUseCase(ids: [idFail], dataSource: authDS, ensureFreshToken: { throw APIClientError(statusCode: 401, message: "expired") })
        let authErr = authCol.items[idFail]?.1 as NSError?
        let authResolves = await authDS.resolveCalls
        XCTAssertEqual(authErr?.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(authErr?.code, NSFileProviderError.notAuthenticated.rawValue)
        XCTAssertEqual(authResolves, 0)
    }

    func test_permanentNilDownloadCachesMissingAndSkipsRedownload() async {
        let id = "00000000-0000-0000-0000-000000000020"
        let cache = ThumbnailCache()
        let ds = StubDataSource(entries: [(id, .available(ThumbnailReference(bucketId: "b", bucketFile: "t")))])

        let (first, _) = await runUseCase(ids: [id], dataSource: ds, cache: cache)
        let (second, _) = await runUseCase(ids: [id], dataSource: ds, cache: cache)
        let downloads = await ds.downloadCalls
        let cachedMeta = await cache.metadata(for: id, userUuid: "user-1")
        XCTAssertNil(first.items[id]?.0); XCTAssertNil(first.items[id]?.1)
        XCTAssertNil(second.items[id]?.0); XCTAssertNil(second.items[id]?.1)
        XCTAssertEqual(downloads, 1)
        XCTAssertEqual(cachedMeta, .missing)
    }

    func test_progressCancellationAndInFlightInvalidation() async {
        let cancelId = "00000000-0000-0000-0000-000000000030"
        let ref = ThumbnailReference(bucketId: "b", bucketFile: "t")
        let (cStarted, cStartedCont) = AsyncStream<Void>.makeStream()
        let (cRelease, cReleaseCont) = AsyncStream<Void>.makeStream()
        defer { cReleaseCont.finish() }
        let cancelDS = StubDataSource(entries: [(cancelId, .available(ref))], onDownload: { _ in
            cStartedCont.finish(); for await _ in cRelease {}; return Data([1])
        })
        let cancelCol = CallbackCollector()
        let progress = FetchThumbnailsUseCase(
            itemIdentifiers: [NSFileProviderItemIdentifier(cancelId)], userUuid: "user-1", dataSource: cancelDS,
            cache: ThumbnailCache(), inFlightCoordinator: ThumbnailInFlightCoordinator(),
            perThumbnailCompletionHandler: { cancelCol.recordItem($0, data: $1, error: $2) },
            completionHandler: { cancelCol.recordCompletion($0) }
        ).run()
        for await _ in cStarted {}
        progress.cancel(); cReleaseCont.finish()
        for await _ in cancelCol.done {}
        let cancelErr = (cancelCol.completionErrors.first ?? nil) as NSError?
        XCTAssertEqual(cancelCol.completionErrors.count, 1)
        XCTAssertEqual(cancelErr?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(cancelErr?.code, NSUserCancelledError)
        XCTAssertEqual(cancelCol.perItemCount, 0)

        let invId = "00000000-0000-0000-0000-000000000031"
        let invCache = ThumbnailCache()
        let (iStarted, iStartedCont) = AsyncStream<Void>.makeStream()
        let (iRelease, iReleaseCont) = AsyncStream<Void>.makeStream()
        defer { iReleaseCont.finish() }
        let invDS = StubDataSource(entries: [(invId, .available(ref))], onDownload: { _ in
            iStartedCont.finish(); for await _ in iRelease {}; return Data([9])
        })
        let runTask = Task { await self.runUseCase(ids: [invId], dataSource: invDS, cache: invCache) }
        for await _ in iStarted {}
        await invCache.invalidate(fileUuid: invId, userUuid: "user-1")
        iReleaseCont.finish()
        let (invCol, _) = await runTask.value
        let invErr = invCol.items[invId]?.1 as NSError?
        let staleBytes = await invCache.imageData(for: invId, userUuid: "user-1")
        XCTAssertNil(staleBytes)
        XCTAssertEqual(invErr?.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(invErr?.code, NSFileProviderError.serverUnreachable.rawValue)
    }
}
