//
//  ThumbnailCacheTests.swift
//  InternxtDesktopTests
//

import XCTest

final class ThumbnailCacheTests: XCTestCase {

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

    func test_cacheIsolatesMetadataAndImageBytesAcrossUsers() async {
        let cache = ThumbnailCache()
        let ref = ThumbnailReference(bucketId: "bucket-1", bucketFile: "thumb-1")
        let bytes = Data([0xFF, 0xD8, 0xFF, 0xD9])

        let snapshot = await cache.fileSnapshot(for: "file-1", userUuid: "user-1")
        await cache.storeMetadata(fileUuid: "file-1", metadata: .available(ref), userUuid: "user-1", ifSnapshot: snapshot)
        await cache.storeImageData(bytes, for: "file-1", userUuid: "user-1", ifSnapshot: snapshot)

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

    func test_cacheMetadataExpiresAccordingToAvailableAndMissingTTLs() async {
        let clock = MutableClock()
        let cache = ThumbnailCache(
            availableMetadataTTL: 600,
            missingMetadataTTL: 60,
            nowProvider: { clock.now() }
        )
        let ref = ThumbnailReference(bucketId: "b", bucketFile: "f")

        let withThumbSnapshot = await cache.fileSnapshot(for: "with-thumb", userUuid: "user-1")
        let withoutThumbSnapshot = await cache.fileSnapshot(for: "without-thumb", userUuid: "user-1")
        await cache.storeMetadata(fileUuid: "with-thumb", metadata: .available(ref), userUuid: "user-1", ifSnapshot: withThumbSnapshot)
        await cache.storeMetadata(fileUuid: "without-thumb", metadata: .missing, userUuid: "user-1", ifSnapshot: withoutThumbSnapshot)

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

        let snapA = await cache.fileSnapshot(for: "a", userUuid: "user-1")
        let snapB = await cache.fileSnapshot(for: "b", userUuid: "user-1")
        await cache.storeImageData(dataA, for: "a", userUuid: "user-1", ifSnapshot: snapA)
        await cache.storeImageData(dataB, for: "b", userUuid: "user-1", ifSnapshot: snapB)
        let hitA = await cache.imageData(for: "a", userUuid: "user-1")
        XCTAssertEqual(hitA, dataA)

        let snapC = await cache.fileSnapshot(for: "c", userUuid: "user-1")
        await cache.storeImageData(dataC, for: "c", userUuid: "user-1", ifSnapshot: snapC)

        let remainingA = await cache.imageData(for: "a", userUuid: "user-1")
        let remainingB = await cache.imageData(for: "b", userUuid: "user-1")
        let remainingC = await cache.imageData(for: "c", userUuid: "user-1")
        XCTAssertEqual(remainingA, dataA)
        XCTAssertNil(remainingB)
        XCTAssertEqual(remainingC, dataC)
    }

    func test_cacheRejectsStaleWritesAfterInvalidationAndABASwitch() async {
        let cache = ThumbnailCache()
        let ref = ThumbnailReference(bucketId: "b", bucketFile: "f")
        let staleBytes = Data([0xAA])
        let freshBytes = Data([0xBB])
        let batchSession = await cache.beginUserSession("user-A")
        let initialSnapshot = await cache.fileSnapshot(for: "f1", userUuid: "user-A")
        await cache.invalidate(fileUuid: "f1", userUuid: "user-A")
        let storedAfterInvalidate = await cache.storeImageData(staleBytes, for: "f1", userUuid: "user-A", ifSnapshot: initialSnapshot)
        let metaStoredAfterInvalidate = await cache.storeMetadata(fileUuid: "f1", metadata: .missing, userUuid: "user-A", ifSnapshot: initialSnapshot)
        let batchStored = await cache.storeMetadataBatch([(fileUuid: "f1", metadata: .available(ref)), (fileUuid: "f2", metadata: .available(ref))], userUuid: "user-A", ifSnapshot: batchSession)
        let f1BatchMeta = await cache.metadata(for: "f1", userUuid: "user-A")
        let f2BatchMeta = await cache.metadata(for: "f2", userUuid: "user-A")
        XCTAssertFalse(storedAfterInvalidate)
        XCTAssertFalse(metaStoredAfterInvalidate)
        XCTAssertTrue(batchStored)
        XCTAssertNil(f1BatchMeta)
        XCTAssertEqual(f2BatchMeta, .available(ref))
        let postInvalidateSnapshot = await cache.fileSnapshot(for: "f1", userUuid: "user-A")
        _ = await cache.metadata(for: "f1", userUuid: "user-B")
        let staleBatchAfterSwitch = await cache.storeMetadataBatch([(fileUuid: "f3", metadata: .available(ref))], userUuid: "user-A", ifSnapshot: batchSession)
        XCTAssertFalse(staleBatchAfterSwitch)
        let freshSnapshot = await cache.fileSnapshot(for: "f1", userUuid: "user-A")
        await cache.storeImageData(freshBytes, for: "f1", userUuid: "user-A", ifSnapshot: freshSnapshot)
        let storedAfterABA = await cache.storeImageData(staleBytes, for: "f1", userUuid: "user-A", ifSnapshot: postInvalidateSnapshot)
        XCTAssertFalse(storedAfterABA)
        let current = await cache.imageData(for: "f1", userUuid: "user-A")
        XCTAssertEqual(current, freshBytes)
    }

    func test_cacheFolderLoadStatusRespectsTTLAndCompleteness() async {
        let clock = MutableClock()
        let cache = ThumbnailCache(folderLoadTTL: 300, nowProvider: { clock.now() })
        let session = await cache.beginUserSession("user-1")

        await cache.markFolderLoaded(folderUuid: "complete", wasComplete: true, userUuid: "user-1", ifGeneration: session.generation)
        await cache.markFolderLoaded(folderUuid: "capped", wasComplete: false, userUuid: "user-1", ifGeneration: session.generation)

        let completeDefault = await cache.folderLoadStatus(for: "complete", userUuid: "user-1")
        let completeReload = await cache.folderLoadStatus(for: "complete", userUuid: "user-1", reloadIfMissingComplete: true)
        let cappedReload = await cache.folderLoadStatus(for: "capped", userUuid: "user-1", reloadIfMissingComplete: true)
        XCTAssertEqual(completeDefault, .cached(wasComplete: true))
        XCTAssertEqual(completeReload, .needsLoad)
        XCTAssertEqual(cappedReload, .cached(wasComplete: false))

        clock.advance(by: 301)
        let expired = await cache.folderLoadStatus(for: "capped", userUuid: "user-1")
        XCTAssertEqual(expired, .needsLoad)
    }
}
