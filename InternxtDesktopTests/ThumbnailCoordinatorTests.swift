//
//  ThumbnailCoordinatorTests.swift
//  InternxtDesktopTests
//

import XCTest

final class ThumbnailCoordinatorTests: XCTestCase {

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

    private actor Counter {
        private(set) var value = 0
        func increment() -> Int { value += 1; return value }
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
            await waitUntil { await dedupCalls.value == 1 }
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
            await waitUntil { await downloadCalls.value == 1 }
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
        await waitUntil { await coordinator.downloadWaiterCount(for: "file-orphan") == 0 }

        await cache.invalidate(fileUuid: "file-orphan", userUuid: "user-1")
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
        await waitUntil { await coordinator.downloadWaiterCount(for: "file-scroll-cancel") == 0 }
        await releaseGate.open()
        _ = await downloadTask.value

        let cachedAfter = await cache.imageData(for: "file-scroll-cancel", userUuid: "user-1")
        XCTAssertEqual(cachedAfter, validBytes)
    }
}
