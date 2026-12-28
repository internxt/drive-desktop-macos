import Foundation

actor AsyncSemaphore {
    private var availableSlots: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []


    init(maxConcurrent: Int) {
        precondition(maxConcurrent > 0, "AsyncSemaphore requires at least 1 concurrent slot")
        self.availableSlots = maxConcurrent
    }

    func wait() async {
        if availableSlots > 0 {
            availableSlots -= 1
            return
        }
       
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

   
    func run<T>(_ work: () async throws -> T) async rethrows -> T {
        await wait()
        defer { signal() }
        return try await work()
    }

    func signal() {
        if waiters.isEmpty {
            availableSlots += 1
        } else {
            let next = waiters.removeFirst()
            next.resume()
        }
    }
}
