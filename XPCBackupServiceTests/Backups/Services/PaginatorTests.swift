import Foundation
import Testing

struct PaginatorTests {

    private final class FetchLog {
        var offsets: [Int] = []
    }

    @Test("Returns every item across pages and stops on a short page")
    func returnsEveryItemAcrossPages() async throws {
        let log = FetchLog()
        let stream = Paginator.paginate(limit: 2) { offset, limit -> [Int] in
            log.offsets.append(offset)
            return Array([1, 2, 3, 4, 5].dropFirst(offset).prefix(limit))
        }

        var items: [Int] = []
        for try await item in stream {
            items.append(item)
        }

        #expect(items == [1, 2, 3, 4, 5])
        #expect(log.offsets == [0, 2, 4])
    }

    @Test("Ends with an empty page when items fill every page")
    func endsWithAnEmptyPage() async throws {
        let log = FetchLog()
        let stream = Paginator.paginate(limit: 2) { offset, limit -> [Int] in
            log.offsets.append(offset)
            return Array([1, 2, 3, 4].dropFirst(offset).prefix(limit))
        }

        var items: [Int] = []
        for try await item in stream {
            items.append(item)
        }

        #expect(items == [1, 2, 3, 4])
        #expect(log.offsets == [0, 2, 4])
    }

    @Test("Does not fetch more pages when the consumer stops")
    func doesNotFetchAfterConsumerStops() async throws {
        let log = FetchLog()
        let stream = Paginator.paginate(limit: 2) { offset, limit -> [Int] in
            log.offsets.append(offset)
            return Array((0..<100).dropFirst(offset).prefix(limit))
        }

        for try await item in stream {
            if item == 0 {
                break
            }
        }

        #expect(log.offsets == [0])
    }

    @Test("Throws the fetch error after the items already fetched")
    func throwsTheFetchError() async {
        struct FetchFailed: Error {}
        let stream = Paginator.paginate(limit: 2) { offset, _ -> [Int] in
            if offset > 0 {
                throw FetchFailed()
            }
            return [1, 2]
        }

        var items: [Int] = []
        await #expect(throws: FetchFailed.self) {
            for try await item in stream {
                items.append(item)
            }
        }
        #expect(items == [1, 2])
    }
}
