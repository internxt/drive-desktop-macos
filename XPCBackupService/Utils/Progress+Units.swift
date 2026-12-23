import Foundation

private let unitsLock = NSLock()

extension Progress {
    func addUnits(_ count: Int64) {
        unitsLock.lock()
        defer { unitsLock.unlock() }
        totalUnitCount += count
    }

    func completeUnit() {
        unitsLock.lock()
        defer { unitsLock.unlock() }
        completedUnitCount += 1
    }

    func keepOpen(while work: () async throws -> Void) async rethrows {
        addUnits(1)
        defer { addUnits(-1) }
        try await work()
    }
}
