//
//  ThumbnailTestHelpers.swift
//  InternxtDesktopTests
//

import XCTest

enum ThumbnailTestHelpers {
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

    actor Counter {
        private(set) var value = 0
        func increment() -> Int { value += 1; return value }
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
}
