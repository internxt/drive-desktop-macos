//
//  ThumbnailFolderLoaderTests.swift
//  InternxtDesktopTests
//

import InternxtSwiftCore
import XCTest

final class ThumbnailFolderLoaderTests: XCTestCase {

    private actor StubFolderDataSource: ThumbnailDataSource {
        typealias ResolveHandler = @Sendable (String) async throws -> String?
        typealias FetchHandler = @Sendable (String, String?, Int) async throws -> ThumbnailFolderPage

        private var resolveHandler: ResolveHandler
        private var fetchHandler: FetchHandler
        private(set) var resolveCalls: [String] = []
        private(set) var fetchCalls: [(folderUuid: String, cursor: String?)] = []

        init(
            onResolve: @escaping ResolveHandler = { _ in nil },
            onFetch: @escaping FetchHandler = { _, _, _ in ThumbnailFolderPage(entries: [], nextCursor: nil) }
        ) {
            self.resolveHandler = onResolve
            self.fetchHandler = onFetch
        }

        func resolveFolderUuid(forFileUuid fileUuid: String) async throws -> String? {
            resolveCalls.append(fileUuid)
            return try await resolveHandler(fileUuid)
        }

        func fetchFolderFilesPage(folderUuid: String, cursor: String?, limit: Int) async throws -> ThumbnailFolderPage {
            fetchCalls.append((folderUuid: folderUuid, cursor: cursor))
            return try await fetchHandler(folderUuid, cursor, limit)
        }

        func downloadThumbnailData(bucketId: String, bucketFile: String) async throws -> Data? { nil }
    }

    private func makeLoader(
        dataSource: ThumbnailDataSource,
        cache: ThumbnailCache = ThumbnailCache(),
        coordinator: ThumbnailInFlightCoordinator = ThumbnailInFlightCoordinator(),
        maxPagesPerFolder: Int = 10,
        pageSize: Int = 50
    ) -> ThumbnailFolderLoader {
        ThumbnailFolderLoader(
            userUuid: "user-1",
            dataSource: dataSource,
            cache: cache,
            inFlightCoordinator: coordinator,
            maxPagesPerFolder: maxPagesPerFolder,
            pageSize: pageSize,
            logger: .silent,
            describeError: { $0.localizedDescription }
        )
    }

    private func waitForResolveWaiters(_ expected: Int, in coordinator: ThumbnailInFlightCoordinator) async {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if await coordinator.resolveWaiterCount == expected { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for \(expected) resolve waiters")
    }

    func test_paginatesFolderCachesEntriesAndMarksMissingOnlyWhenComplete() async throws {
        let ref1 = ThumbnailReference(bucketId: "b", bucketFile: "t1")
        let ref2 = ThumbnailReference(bucketId: "b", bucketFile: "t2")
        let cache = ThumbnailCache()
        let dataSource = StubFolderDataSource(
            onResolve: { _ in "folder-1" },
            onFetch: { _, cursor, _ in
                if cursor == nil {
                    return ThumbnailFolderPage(entries: [("f1", .available(ref1))], nextCursor: "p2")
                }
                return ThumbnailFolderPage(entries: [("f2", .available(ref2))], nextCursor: nil)
            }
        )
        let loader = makeLoader(dataSource: dataSource, cache: cache)

        let first = try await loader.resolveThumbnailReference(forFileUuid: "f1")
        guard case .available(let loadedRef1) = first else { return XCTFail("Expected .available for f1") }
        XCTAssertEqual(loadedRef1, ref1)

        let second = try await loader.resolveThumbnailReference(forFileUuid: "f2")
        guard case .available(let loadedRef2) = second else { return XCTFail("Expected .available for f2") }
        XCTAssertEqual(loadedRef2, ref2)

        let missing = try await loader.resolveThumbnailReference(forFileUuid: "f3")
        guard case .missing = missing else { return XCTFail("Expected .missing for f3") }
        let cachedMissing = await cache.metadata(for: "f3", userUuid: "user-1")
        let status = await cache.folderLoadStatus(for: "folder-1", userUuid: "user-1")
        XCTAssertEqual(cachedMissing, .missing)
        XCTAssertEqual(status, .cached(wasComplete: true))
    }

    func test_pageCapDoesNotCacheMissingAndSkipsReloadWhileCapped() async throws {
        let cache = ThumbnailCache()
        let dataSource = StubFolderDataSource(
            onResolve: { _ in "folder-cap" },
            onFetch: { _, cursor, _ in
                let next = cursor == nil ? "p2" : "p3"
                return ThumbnailFolderPage(entries: [], nextCursor: next)
            }
        )
        let loader = makeLoader(dataSource: dataSource, cache: cache, maxPagesPerFolder: 2)

        let first = try await loader.resolveThumbnailReference(forFileUuid: "beyond-cap")
        let second = try await loader.resolveThumbnailReference(forFileUuid: "beyond-cap")
        guard case .missing = first, case .missing = second else { return XCTFail("Expected .missing beyond cap") }

        let fetchCount = await dataSource.fetchCalls.count
        let cachedMeta = await cache.metadata(for: "beyond-cap", userUuid: "user-1")
        let status = await cache.folderLoadStatus(for: "folder-cap", userUuid: "user-1")
        XCTAssertEqual(fetchCount, 2)
        XCTAssertNil(cachedMeta)
        XCTAssertEqual(status, .cached(wasComplete: false))
    }

    func test_stopsOnMultiStepCursorCycle() async throws {
        let cache = ThumbnailCache()
        let dataSource = StubFolderDataSource(
            onResolve: { _ in "folder-cycle" },
            onFetch: { _, cursor, _ in
                let next: String = cursor == nil ? "c1" : (cursor == "c1" ? "c2" : "c1")
                return ThumbnailFolderPage(entries: [], nextCursor: next)
            }
        )
        let loader = makeLoader(dataSource: dataSource, cache: cache, maxPagesPerFolder: 10)

        _ = try await loader.resolveThumbnailReference(forFileUuid: "missing-in-cycle")
        let fetchCount = await dataSource.fetchCalls.count
        let status = await cache.folderLoadStatus(for: "folder-cycle", userUuid: "user-1")
        XCTAssertEqual(fetchCount, 3)
        XCTAssertEqual(status, .cached(wasComplete: true))
    }

    func test_cachesMissingWhenResolveReturnsNil() async throws {
        let cache = ThumbnailCache()
        let dataSource = StubFolderDataSource(onResolve: { _ in nil })
        let loader = makeLoader(dataSource: dataSource, cache: cache)

        let first = try await loader.resolveThumbnailReference(forFileUuid: "deleted")
        let second = try await loader.resolveThumbnailReference(forFileUuid: "deleted")
        guard case .missing = first, case .missing = second else { return XCTFail("Expected .missing") }
        let resolveCount = await dataSource.resolveCalls.count
        let cachedMeta = await cache.metadata(for: "deleted", userUuid: "user-1")
        XCTAssertEqual(resolveCount, 1)
        XCTAssertEqual(cachedMeta, .missing)
    }

    func test_joinerDoesNotLoadLeadersFolderBeforeResolvingOwnFolder() async throws {
        let refA = ThumbnailReference(bucketId: "b", bucketFile: "a")
        let refB = ThumbnailReference(bucketId: "b", bucketFile: "b")
        let coordinator = ThumbnailInFlightCoordinator()
        let (started, startedCont) = AsyncStream<Void>.makeStream()
        let (releaseLeader, releaseLeaderCont) = AsyncStream<Void>.makeStream()
        let (folderBStarted, folderBStartedCont) = AsyncStream<Void>.makeStream()
        defer { releaseLeaderCont.finish(); folderBStartedCont.finish() }

        let dataSource = StubFolderDataSource(
            onResolve: { fileUuid in
                if fileUuid == "file-A" {
                    startedCont.finish()
                    for await _ in releaseLeader {}
                    return "folder-A"
                }
                return "folder-B"
            },
            onFetch: { folderUuid, _, _ in
                if folderUuid == "folder-A" {
                    for await _ in folderBStarted {}
                    return ThumbnailFolderPage(entries: [("file-A", .available(refA))], nextCursor: nil)
                }
                folderBStartedCont.finish()
                return ThumbnailFolderPage(entries: [("file-B", .available(refB))], nextCursor: nil)
            }
        )
        let loader = makeLoader(dataSource: dataSource, coordinator: coordinator)

        let taskA = Task { try await loader.resolveThumbnailReference(forFileUuid: "file-A") }
        for await _ in started {}
        let taskB = Task { try await loader.resolveThumbnailReference(forFileUuid: "file-B") }
        await waitForResolveWaiters(1, in: coordinator)
        releaseLeaderCont.finish()

        let resultA = try await taskA.value
        let resultB = try await taskB.value
        guard case .available(let gotA) = resultA, case .available(let gotB) = resultB else {
            return XCTFail("Expected both files to resolve")
        }
        XCTAssertEqual(gotA, refA)
        XCTAssertEqual(gotB, refB)
    }

    func test_joinerPropagatesGlobalLookupErrorAndRetriesFileSpecificError() async throws {
        let globalCoord = ThumbnailInFlightCoordinator()
        let (gStarted, gStartedCont) = AsyncStream<Void>.makeStream()
        let (gRelease, gReleaseCont) = AsyncStream<Void>.makeStream()
        defer { gReleaseCont.finish() }

        let globalDS = StubFolderDataSource(onResolve: { _ in
            gStartedCont.finish()
            for await _ in gRelease {}
            throw URLError(.timedOut)
        })
        let globalLoader = makeLoader(dataSource: globalDS, coordinator: globalCoord)
        let gA = Task { try await globalLoader.resolveThumbnailReference(forFileUuid: "g-1") }
        for await _ in gStarted {}
        let gB = Task { try await globalLoader.resolveThumbnailReference(forFileUuid: "g-2") }
        await waitForResolveWaiters(1, in: globalCoord)
        gReleaseCont.finish()
        let gResA = try await gA.value
        let gResB = try await gB.value
        guard case .failed = gResA, case .failed = gResB else { return XCTFail("Expected .failed") }
        let globalCalls = await globalDS.resolveCalls.count
        XCTAssertEqual(globalCalls, 1)

        let ref = ThumbnailReference(bucketId: "b", bucketFile: "ok")
        let specificCoord = ThumbnailInFlightCoordinator()
        let (sStarted, sStartedCont) = AsyncStream<Void>.makeStream()
        let (sRelease, sReleaseCont) = AsyncStream<Void>.makeStream()
        defer { sReleaseCont.finish() }

        let specificDS = StubFolderDataSource(
            onResolve: { fileUuid in
                if fileUuid == "missing-404" {
                    sStartedCont.finish()
                    for await _ in sRelease {}
                    throw APIClientError(statusCode: 404, message: "not found")
                }
                return "folder-ok"
            },
            onFetch: { _, _, _ in ThumbnailFolderPage(entries: [("ok-file", .available(ref))], nextCursor: nil) }
        )
        let specificLoader = makeLoader(dataSource: specificDS, coordinator: specificCoord)
        let sA = Task { try await specificLoader.resolveThumbnailReference(forFileUuid: "missing-404") }
        for await _ in sStarted {}
        let sB = Task { try await specificLoader.resolveThumbnailReference(forFileUuid: "ok-file") }
        await waitForResolveWaiters(1, in: specificCoord)
        sReleaseCont.finish()
        let sResA = try await sA.value
        let sResB = try await sB.value
        guard case .failed = sResA, case .available(let gotRef) = sResB else {
            return XCTFail("Expected 404 on leader and .available on joiner")
        }
        XCTAssertEqual(gotRef, ref)
    }
}
