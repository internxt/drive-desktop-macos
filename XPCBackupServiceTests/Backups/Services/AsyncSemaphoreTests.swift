import Foundation
import Testing

struct AsyncSemaphoreTests {

    private actor InFlight {
        var current = 0
        var highest = 0

        func start() {
            current += 1
            highest = max(highest, current)
        }

        func end() {
            current -= 1
        }
    }

    private actor Gate {
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if isOpen {
                return
            }
            await withCheckedContinuation { waiting.append($0) }
        }

        func open() {
            isOpen = true
            waiting.forEach { $0.resume() }
            waiting = []
        }
    }

    private func settle() async {
        for _ in 0..<200 {
            await Task.yield()
        }
    }

    @Test("Runs at most the limit at once and fills it", .timeLimit(.minutes(1)))
    func runsUpToTheLimit() async {
        let semaphore = AsyncSemaphore(maxConcurrent: 2)
        let inFlight = InFlight()
        let gate = Gate()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    await semaphore.run {
                        await inFlight.start()
                        await gate.wait()
                        await inFlight.end()
                    }
                }
            }
            await settle()
            #expect(await inFlight.current == 2)
            await gate.open()
        }

        #expect(await inFlight.highest == 2)
        #expect(await inFlight.current == 0)
    }

    @Test("Hands the slot to a waiting task when the work throws", .timeLimit(.minutes(1)))
    func handsTheSlotOnError() async {
        struct WorkFailed: Error {}
        let semaphore = AsyncSemaphore(maxConcurrent: 1)
        let inFlight = InFlight()
        let gate = Gate()

        let holder = Task {
            try await semaphore.run {
                await inFlight.start()
                await gate.wait()
                throw WorkFailed()
            }
        }
        await settle()
        let waiter = Task { await semaphore.run { 42 } }
        await settle()
        await gate.open()

        await #expect(throws: WorkFailed.self) { try await holder.value }
        #expect(await waiter.value == 42)
    }
}
