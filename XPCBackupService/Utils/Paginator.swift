import Foundation

struct Paginator {
    static func paginate<T>(
        limit: Int = 50,
        fetchPage: @escaping (_ offset: Int, _ limit: Int) async throws -> [T]
    ) -> AsyncThrowingStream<T, Error> {
        let state = PageState<T>()
        return AsyncThrowingStream {
            if state.items.isEmpty && !state.isLastPage {
                let page = try await fetchPage(state.offset, limit)
                state.offset += limit
                state.isLastPage = page.count < limit
                state.items = page[...]
            }
            return state.items.popFirst()
        }
    }
}

private final class PageState<T> {
    var items: ArraySlice<T> = []
    var offset = 0
    var isLastPage = false
}
