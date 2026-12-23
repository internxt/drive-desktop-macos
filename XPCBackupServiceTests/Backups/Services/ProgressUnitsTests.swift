import Foundation
import Testing

struct ProgressUnitsTests {

    @Test("Counts every unit completed from concurrent downloads")
    func countsConcurrentCompletions() {
        let progress = Progress()
        progress.addUnits(1000)

        DispatchQueue.concurrentPerform(iterations: 1000) { _ in
            progress.completeUnit()
        }

        #expect(progress.completedUnitCount == 1000)
    }

    @Test("Stays below 100% while open and counts only real items")
    func staysOpenWhileWorking() async {
        let progress = Progress()

        await progress.keepOpen {
            progress.addUnits(2)
            progress.completeUnit()
            progress.completeUnit()
            #expect(progress.fractionCompleted < 1)
        }

        #expect(progress.totalUnitCount == 2)
        #expect(progress.completedUnitCount == 2)
    }
}
