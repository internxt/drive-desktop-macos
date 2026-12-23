import XCTest

final class PaginatorTests: XCTestCase {
    private final class FetchLog {
        var offsets: [Int] = []
    }

    func testReturnsEveryItemAcrossPagesAndStopsOnAShortPage() async throws {
        let log = FetchLog()
        let stream = Paginator.paginate(limit: 2) { offset, limit -> [Int] in
            log.offsets.append(offset)
            return Array([1, 2, 3, 4, 5].dropFirst(offset).prefix(limit))
        }

        var items: [Int] = []
        for try await item in stream {
            items.append(item)
        }

        XCTAssertEqual(items, [1, 2, 3, 4, 5])
        XCTAssertEqual(log.offsets, [0, 2, 4])
    }

    func testEndsWithAnEmptyPageWhenItemsFillEveryPage() async throws {
        let log = FetchLog()
        let stream = Paginator.paginate(limit: 2) { offset, limit -> [Int] in
            log.offsets.append(offset)
            return Array([1, 2, 3, 4].dropFirst(offset).prefix(limit))
        }

        var items: [Int] = []
        for try await item in stream {
            items.append(item)
        }

        XCTAssertEqual(items, [1, 2, 3, 4])
        XCTAssertEqual(log.offsets, [0, 2, 4])
    }

    func testDoesNotFetchMorePagesWhenTheConsumerStops() async throws {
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

        XCTAssertEqual(log.offsets, [0])
    }

    func testThrowsTheFetchError() async {
        struct FetchFailed: Error {}
        let stream = Paginator.paginate(limit: 2) { offset, _ -> [Int] in
            if offset > 0 {
                throw FetchFailed()
            }
            return [1, 2]
        }

        var items: [Int] = []
        do {
            for try await item in stream {
                items.append(item)
            }
            XCTFail("Expected the fetch error")
        } catch {
            XCTAssertTrue(error is FetchFailed)
        }
        XCTAssertEqual(items, [1, 2])
    }
}
