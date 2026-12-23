//
//  AsyncConcurrencyLimiter.swift
//  SyncExtension
//

import Foundation

actor AsyncConcurrencyLimiter {
    static let shared = AsyncConcurrencyLimiter(limit: 8)

    private let limit: Int
    private var activeCount = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    #if DEBUG
    var waiterCount: Int {
        waiters.count
    }
    #endif

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func withPermit<T>(_ operation: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < limit {
            activeCount += 1
            return
        }

        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeCount < limit {
                    activeCount += 1
                    continuation.resume()
                    return
                }
                waiters.append((id: waiterId, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterId) }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeLast()
            next.continuation.resume()
        } else if activeCount > 0 {
            activeCount -= 1
        }
    }
}
