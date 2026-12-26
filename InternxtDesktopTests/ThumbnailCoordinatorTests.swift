//
//  ThumbnailCoordinatorTests.swift
//  InternxtDesktopTests
//

import XCTest

final class ThumbnailCoordinatorTests: XCTestCase {

    private typealias AsyncGate = ThumbnailTestHelpers.AsyncGate
    private typealias Counter = ThumbnailTestHelpers.Counter

    func test_coordinatorDeduplicatesConcurrentFolderLoadsAndRetriesAfterFailure() async {
        let coordinator = ThumbnailInFlightCoordinator()
        let gate = AsyncGate()
        let loadCalls = Counter()

        let failOutcome = await coordinator.loadFolder(folderUuid: "folder-err", userUuid: "user-1") {
            _ = await loadCalls.increment()
            return .failed(URLError(.timedOut))
        }
        if case .failed = failOutcome {} else {
            XCTFail("Expected .failed outcome")
        }

        let retryOutcome = await coordinator.loadFolder(folderUuid: "folder-err", userUuid: "user-1") {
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
                    _ = await coordinator.loadFolder(folderUuid: "folder-ok", userUuid: "user-1") {
                        _ = await dedupCalls.increment()
                        await gate.wait()
                        return .loaded(wasComplete: true)
                    }
                }
            }
            await ThumbnailTestHelpers.waitUntil { await dedupCalls.value == 1 }
            await gate.open()
        }

        let totalDedupCalls = await dedupCalls.value
        XCTAssertEqual(totalDedupCalls, 1)
    }

    func test_coordinatorDeduplicatesConcurrentDownloads() async {
        let cache = ThumbnailCache()
        let coordinator = ThumbnailInFlightCoordinator()
        let gate = AsyncGate()
        let downloadCalls = Counter()
        let expected = Data([1, 2, 3, 4])

        let results: [ThumbnailDownloadOutcome] = await withTaskGroup(of: ThumbnailDownloadOutcome.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    await coordinator.download(fileUuid: "file-1", userUuid: "user-1") {
                        let snapshot = await cache.fileSnapshot(for: "file-1", userUuid: "user-1")
                        _ = await downloadCalls.increment()
                        await gate.wait()
                        let stored = await cache.storeImageData(expected, for: "file-1", userUuid: "user-1", ifSnapshot: snapshot)
                        return stored ? .data(expected) : .failed(CancellationError())
                    }
                }
            }
            await ThumbnailTestHelpers.waitUntil { await downloadCalls.value == 1 }
            await gate.open()

            var collected: [ThumbnailDownloadOutcome] = []
            for await item in group { collected.append(item) }
            return collected
        }

        let totalCalls = await downloadCalls.value
        XCTAssertEqual(totalCalls, 1)
        XCTAssertEqual(results.count, 6)
        XCTAssertTrue(results.allSatisfy {
            if case .data(let bytes) = $0 { return bytes == expected }
            return false
        })
    }

    func test_coordinatorInvalidationAfterWaitersCancelPreventsOrphanedStaleWrite() async {
        let cache = ThumbnailCache()
        let coordinator = ThumbnailInFlightCoordinator()
        let startedGate = AsyncGate()
        let finishGate = AsyncGate()
        let staleBytes = Data([0x09, 0x08, 0x07])

        let downloadTask = Task {
            await coordinator.download(fileUuid: "file-orphan", userUuid: "user-1") {
                let snapshot = await cache.fileSnapshot(for: "file-orphan", userUuid: "user-1")
                await startedGate.open()
                await finishGate.wait()
                let stored = await cache.storeImageData(staleBytes, for: "file-orphan", userUuid: "user-1", ifSnapshot: snapshot)
                return stored ? .data(staleBytes) : .failed(CancellationError())
            }
        }

        await startedGate.wait()
        downloadTask.cancel()
        await ThumbnailTestHelpers.waitUntil { await coordinator.downloadWaiterCount(for: "file-orphan") == 0 }

        await coordinator.invalidate(fileUuid: "file-orphan", userUuid: "user-1", in: cache)
        await finishGate.open()
        let outcome = await downloadTask.value

        if case .data = outcome {
            XCTFail("Invalidated orphaned download must not resolve as valid data")
        }
        let cachedAfter = await cache.imageData(for: "file-orphan", userUuid: "user-1")
        XCTAssertNil(cachedAfter)
    }

    func test_coordinatorRetainsCompletedBytesWhenWaitersCancelWithoutInvalidation() async {
        let cache = ThumbnailCache()
        let coordinator = ThumbnailInFlightCoordinator()
        let startedGate = AsyncGate()
        let releaseGate = AsyncGate()
        let validBytes = Data([0xFF, 0xD8, 0x55, 0xFF, 0xD9])

        let downloadTask = Task {
            await coordinator.download(fileUuid: "file-scroll-cancel", userUuid: "user-1") {
                let snapshot = await cache.fileSnapshot(for: "file-scroll-cancel", userUuid: "user-1")
                await startedGate.open()
                await releaseGate.wait()
                let stored = await cache.storeImageData(validBytes, for: "file-scroll-cancel", userUuid: "user-1", ifSnapshot: snapshot)
                return stored ? .data(validBytes) : .failed(CancellationError())
            }
        }

        await startedGate.wait()
        downloadTask.cancel()
        await ThumbnailTestHelpers.waitUntil { await coordinator.downloadWaiterCount(for: "file-scroll-cancel") == 0 }
        await releaseGate.open()
        _ = await downloadTask.value

        let cachedAfter = await cache.imageData(for: "file-scroll-cancel", userUuid: "user-1")
        XCTAssertEqual(cachedAfter, validBytes)
    }

    func test_coordinatorResetSessionClearsCacheAndCancelsInFlightDownload() async {
        let cache = ThumbnailCache()
        let coordinator = ThumbnailInFlightCoordinator()
        let startedGate = AsyncGate()
        let finishGate = AsyncGate()
        let cachedSnapshot = await cache.fileSnapshot(for: "cached-file", userUuid: "user-1")
        await cache.storeImageData(Data([0x01]), for: "cached-file", userUuid: "user-1", ifSnapshot: cachedSnapshot)

        let downloadTask = Task {
            await coordinator.download(fileUuid: "in-flight", userUuid: "user-1") {
                let snapshot = await cache.fileSnapshot(for: "in-flight", userUuid: "user-1")
                await startedGate.open()
                await finishGate.wait()
                let stored = await cache.storeImageData(Data([0x02]), for: "in-flight", userUuid: "user-1", ifSnapshot: snapshot)
                return stored ? .data(Data([0x02])) : .failed(CancellationError())
            }
        }

        await startedGate.wait()
        await coordinator.resetSession(cache: cache)
        await finishGate.open()
        let outcome = await downloadTask.value

        if case .data = outcome {
            XCTFail("Download running before resetSession must not resolve as valid data")
        }
        let cachedAfter = await cache.imageData(for: "cached-file", userUuid: "user-1")
        let inFlightAfter = await cache.imageData(for: "in-flight", userUuid: "user-1")
        XCTAssertNil(cachedAfter)
        XCTAssertNil(inFlightAfter)
    }
}
