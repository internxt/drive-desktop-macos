//
//  FetchThumbnailsUseCase.swift
//  SyncExtension
//

import Foundation
import FileProvider
import InternxtSwiftCore

enum ThumbnailErrorPolicy {
    static func isPermanentMissing(_ error: Error) -> Bool {
        if let apiError = error as? APIClientError {
            return apiError.statusCode == 404
        }
        if let enriched = error as? EnrichedError {
            switch enriched.code {
            case .apiNotFound, .downloadInvalidBucket:
                return true
            default:
                return false
            }
        }
        return false
    }

    static func shouldRetryTransientDownload(_ error: Error) -> Bool {
        guard let enriched = error as? EnrichedError else {
            return false
        }
        switch enriched.code {
        case .downloadFileEmpty, .downloadNoMirrors, .downloadMissingShards:
            return true
        default:
            return false
        }
    }

    static func shouldPropagateColdLookupError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            return nsError.code != NSURLErrorCancelled
        }
        if let apiError = error as? APIClientError {
            return apiError.statusCode == 401 || apiError.statusCode == 429
        }
        if let enriched = error as? EnrichedError {
            switch enriched.code {
            case .apiUnauthorized, .networkNoConnection, .networkTimeout, .networkConnectionLost, .networkCannotConnect:
                return true
            default:
                return false
            }
        }
        return false
    }

    static func mapTokenError(_ error: Error) -> NSError {
        let nsError = error as NSError
        if nsError.domain == NSFileProviderErrorDomain {
            return nsError
        }
        if shouldPropagateColdLookupError(error) {
            if let apiError = error as? APIClientError, apiError.statusCode == 401 {
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.notAuthenticated.rawValue
                )
            }
            if let enriched = error as? EnrichedError, enriched.code == .apiUnauthorized {
                return NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.notAuthenticated.rawValue
                )
            }
            return NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.serverUnreachable.rawValue
            )
        }
        if let apiError = error as? APIClientError,
           apiError.statusCode >= 500 || apiError.statusCode == -1 || apiError.statusCode == -2 {
            return NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.serverUnreachable.rawValue
            )
        }
        if let enriched = error as? EnrichedError, enriched.code == .apiServerError {
            return NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.serverUnreachable.rawValue
            )
        }
        return NSError(
            domain: NSFileProviderErrorDomain,
            code: NSFileProviderError.notAuthenticated.rawValue
        )
    }
}

struct ThumbnailFolderPage: Sendable {
    let entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)]
    let nextCursor: String?
}

protocol ThumbnailDataSource: Sendable {
    func resolveFolderUuid(forFileUuid fileUuid: String) async throws -> String?
    func fetchFolderFilesPage(folderUuid: String, cursor: String?, limit: Int) async throws -> ThumbnailFolderPage
    /// Returns thumbnail bytes, `nil` when permanently unavailable on the server (e.g. 404/invalid blob),
    /// or throws on transient/auth/network errors.
    func downloadThumbnailData(bucketId: String, bucketFile: String) async throws -> Data?
}

struct ThumbnailLogger: Sendable {
    let info: @Sendable (String) -> Void
    let warning: @Sendable (String) -> Void
    let error: @Sendable (String) -> Void

    static let silent = ThumbnailLogger(
        info: { _ in },
        warning: { _ in },
        error: { _ in }
    )
}

actor AsyncConcurrencyLimiter {
    static let shared = AsyncConcurrencyLimiter(limit: 8)

    private let limit: Int
    private var activeCount = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    var waiterCount: Int {
        waiters.count
    }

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

struct FetchThumbnailsUseCase {
    private struct ItemResult: Sendable {
        let identifier: NSFileProviderItemIdentifier
        let data: Data?
        let error: Error?
        let wasCancelled: Bool
    }

    private enum ThumbnailReferenceResult {
        case available(ThumbnailReference)
        case missing
        case failed(Error)
    }

    private final class ThumbnailRequestCoordinator: @unchecked Sendable {
        private let lock = NSLock()
        private var isFinished = false
        private var cancelRequested = false
        private var activePerItemCallbacks = 0
        private var pendingCompletionError: Error?
        private var hasPendingCompletion = false
        private let perThumbnailCompletionHandler: (NSFileProviderItemIdentifier, Data?, Error?) -> Void
        private let completionHandler: (Error?) -> Void

        init(
            perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
            completionHandler: @escaping (Error?) -> Void
        ) {
            self.perThumbnailCompletionHandler = perThumbnailCompletionHandler
            self.completionHandler = completionHandler
        }

        func deliver(identifier: NSFileProviderItemIdentifier, data: Data?, error: Error?) {
            let shouldDeliver = lock.withLock { () -> Bool in
                guard !isFinished, !cancelRequested else { return false }
                activePerItemCallbacks += 1
                return true
            }
            guard shouldDeliver else { return }

            perThumbnailCompletionHandler(identifier, data, error)

            let completionToInvoke: (shouldCall: Bool, error: Error?) = lock.withLock {
                activePerItemCallbacks -= 1
                guard activePerItemCallbacks == 0, hasPendingCompletion, !isFinished else {
                    return (false, nil)
                }
                isFinished = true
                let error = pendingCompletionError
                pendingCompletionError = nil
                hasPendingCompletion = false
                return (true, error)
            }
            if completionToInvoke.shouldCall {
                completionHandler(completionToInvoke.error)
            }
        }

        func finish(with error: Error?, isCancellation: Bool = false) {
            let completionToInvoke: (shouldCall: Bool, error: Error?) = lock.withLock {
                guard !isFinished else { return (false, nil) }
                if isCancellation {
                    cancelRequested = true
                    pendingCompletionError = error
                    hasPendingCompletion = true
                } else if !hasPendingCompletion {
                    pendingCompletionError = error
                    hasPendingCompletion = true
                }

                guard activePerItemCallbacks == 0 else {
                    return (false, nil)
                }
                isFinished = true
                let resolvedError = pendingCompletionError
                pendingCompletionError = nil
                hasPendingCompletion = false
                return (true, resolvedError)
            }
            if completionToInvoke.shouldCall {
                completionHandler(completionToInvoke.error)
            }
        }
    }

    private let itemIdentifiers: [NSFileProviderItemIdentifier]
    private let userUuid: String
    private let dataSource: ThumbnailDataSource
    private let cache: ThumbnailCache
    private let limiter: AsyncConcurrencyLimiter
    private let maxBatchConcurrency: Int
    private let maxPagesPerFolder: Int
    private let pageSize: Int
    private let ensureFreshToken: (@Sendable () async throws -> Void)?
    private let logger: ThumbnailLogger
    private let describeError: @Sendable (Error) -> String
    private let perThumbnailCompletionHandler: (NSFileProviderItemIdentifier, Data?, Error?) -> Void
    private let completionHandler: (Error?) -> Void

    init(
        itemIdentifiers: [NSFileProviderItemIdentifier],
        userUuid: String,
        dataSource: ThumbnailDataSource,
        cache: ThumbnailCache = .shared,
        limiter: AsyncConcurrencyLimiter = .shared,
        maxBatchConcurrency: Int = 8,
        maxPagesPerFolder: Int = 40,
        pageSize: Int = 50,
        ensureFreshToken: (@Sendable () async throws -> Void)? = nil,
        logger: ThumbnailLogger = .silent,
        describeError: @escaping @Sendable (Error) -> String = { $0.localizedDescription },
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) {
        self.itemIdentifiers = itemIdentifiers
        self.userUuid = userUuid
        self.dataSource = dataSource
        self.cache = cache
        self.limiter = limiter
        self.maxBatchConcurrency = max(1, maxBatchConcurrency)
        self.maxPagesPerFolder = max(1, maxPagesPerFolder)
        self.pageSize = max(1, pageSize)
        self.ensureFreshToken = ensureFreshToken
        self.logger = logger
        self.describeError = describeError
        self.perThumbnailCompletionHandler = perThumbnailCompletionHandler
        self.completionHandler = completionHandler
    }

    func run() -> Progress {
        let progress = Progress(totalUnitCount: Int64(max(itemIdentifiers.count, 1)))

        if itemIdentifiers.isEmpty {
            progress.completedUnitCount = progress.totalUnitCount
            completionHandler(nil)
            return progress
        }

        let coordinator = ThumbnailRequestCoordinator(
            perThumbnailCompletionHandler: perThumbnailCompletionHandler,
            completionHandler: completionHandler
        )
        let useCase = self
        let task = Task {
            let wasCancelled = await useCase.execute(progress: progress, coordinator: coordinator)
            let cancelled = wasCancelled || Task.isCancelled || progress.isCancelled
            coordinator.finish(
                with: cancelled ? NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError) : nil,
                isCancellation: cancelled
            )
        }

        progress.cancellationHandler = {
            coordinator.finish(
                with: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError),
                isCancellation: true
            )
            task.cancel()
        }

        return progress
    }

    private func execute(progress: Progress, coordinator: ThumbnailRequestCoordinator) async -> Bool {
        var wasCancelled = false

        await withTaskGroup(of: ItemResult.self) { group in
            var iterator = itemIdentifiers.makeIterator()

            for _ in 0..<maxBatchConcurrency {
                guard !Task.isCancelled, !progress.isCancelled else {
                    wasCancelled = true
                    break
                }
                guard let identifier = iterator.next() else { break }
                group.addTask {
                    await self.processItem(identifier: identifier)
                }
            }

            for await result in group {
                if result.wasCancelled || Task.isCancelled || progress.isCancelled {
                    wasCancelled = true
                    group.cancelAll()
                    continue
                }

                coordinator.deliver(identifier: result.identifier, data: result.data, error: result.error)
                progress.completedUnitCount += 1

                if let nextIdentifier = iterator.next() {
                    group.addTask {
                        await self.processItem(identifier: nextIdentifier)
                    }
                }
            }
        }

        return wasCancelled
    }

    private func processItem(identifier: NSFileProviderItemIdentifier) async -> ItemResult {
        if Task.isCancelled {
            return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: true)
        }

        let rawId = identifier.rawValue
        guard UUID(uuidString: rawId) != nil else {
            return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: false)
        }

        if let cachedBytes = await cache.imageData(for: rawId, userUuid: userUuid) {
            return ItemResult(identifier: identifier, data: cachedBytes, error: nil, wasCancelled: false)
        }

        do {
            do {
                try await ensureFreshToken?()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return ItemResult(
                    identifier: identifier,
                    data: nil,
                    error: ThumbnailErrorPolicy.mapTokenError(error),
                    wasCancelled: false
                )
            }
            try Task.checkCancellation()

            let thumbRef: ThumbnailReference
            switch try await resolveThumbnailReference(forFileUuid: rawId) {
            case .available(let reference):
                thumbRef = reference
            case .missing:
                return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: false)
            case .failed(let error):
                return ItemResult(identifier: identifier, data: nil, error: error, wasCancelled: false)
            }

            try Task.checkCancellation()

            let outcome = await cache.downloadIfNeeded(fileUuid: rawId, userUuid: userUuid) { [limiter, dataSource, logger, describeError] in
                do {
                    return try await limiter.withPermit {
                        let maxAttempts = 2
                        for attempt in 1...maxAttempts {
                            try Task.checkCancellation()
                            do {
                                if let bytes = try await dataSource.downloadThumbnailData(
                                    bucketId: thumbRef.bucketId,
                                    bucketFile: thumbRef.bucketFile
                                ) {
                                    return .data(bytes)
                                }
                                return .missing
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                if attempt < maxAttempts && ThumbnailErrorPolicy.shouldRetryTransientDownload(error) {
                                    logger.warning("⚠️ Transient thumbnail error for \(rawId), retrying once: \(describeError(error))")
                                    continue
                                }
                                throw error
                            }
                        }
                        return .missing
                    }
                } catch is CancellationError {
                    return .failed(CancellationError())
                } catch {
                    logger.error("❌ Failed downloading thumbnail for \(rawId): \(describeError(error))")
                    return .failed(error)
                }
            }

            if Task.isCancelled {
                return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: true)
            }

            switch outcome {
            case .data(let bytes):
                return ItemResult(identifier: identifier, data: bytes, error: nil, wasCancelled: false)
            case .missing:
                return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: false)
            case .failed(let error):
                if error is CancellationError {
                    return ItemResult(identifier: identifier, data: nil, error: Self.mapNonTaskCancellation(error), wasCancelled: false)
                }
                return ItemResult(identifier: identifier, data: nil, error: error, wasCancelled: false)
            }
        } catch is CancellationError {
            return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: true)
        } catch {
            logger.error("❌ Unexpected thumbnail error for \(rawId): \(describeError(error))")
            return ItemResult(identifier: identifier, data: nil, error: error, wasCancelled: false)
        }
    }

    private static func mapNonTaskCancellation(_ error: Error) -> Error {
        if error is CancellationError {
            return NSError(
                domain: NSFileProviderErrorDomain,
                code: NSFileProviderError.serverUnreachable.rawValue
            )
        }
        return error
    }

    private func resolveThumbnailReference(forFileUuid fileUuid: String) async throws -> ThumbnailReferenceResult {
        var unrequestedCancelRetries = 0
        while await cache.metadata(for: fileUuid, userUuid: userUuid) == nil {
            try Task.checkCancellation()

            let outcome = await cache.runCoalescedColdLookup(userUuid: userUuid) {
                if await cache.metadata(for: fileUuid, userUuid: userUuid) != nil {
                    return nil
                }
                guard !Task.isCancelled else {
                    return ColdLookupFailure(error: CancellationError(), isGlobal: false)
                }

                let folderUuid: String?
                do {
                    folderUuid = try await dataSource.resolveFolderUuid(forFileUuid: fileUuid)
                } catch is CancellationError {
                    return ColdLookupFailure(error: CancellationError(), isGlobal: false)
                } catch {
                    logger.error("❌ Failed resolving folderUuid for thumbnail \(fileUuid): \(describeError(error))")
                    return ColdLookupFailure(
                        error: error,
                        isGlobal: ThumbnailErrorPolicy.shouldPropagateColdLookupError(error)
                    )
                }

                guard let folderUuid else {
                    await cache.storeMetadata(fileUuid: fileUuid, metadata: .missing, userUuid: userUuid)
                    return nil
                }

                let loadOutcome = await loadFolderThumbnails(folderUuid: folderUuid)
                switch loadOutcome {
                case .loaded, .skippedCached:
                    if await cache.metadata(for: fileUuid, userUuid: userUuid) == nil {
                        await cache.storeMetadata(fileUuid: fileUuid, metadata: .missing, userUuid: userUuid)
                    }
                    return nil
                case .failed(let error):
                    return ColdLookupFailure(
                        error: error,
                        isGlobal: ThumbnailErrorPolicy.shouldPropagateColdLookupError(error)
                    )
                }
            }

            switch outcome {
            case .ran(let failure):
                if let failure {
                    if failure.error is CancellationError, Task.isCancelled {
                        throw CancellationError()
                    }
                    return .failed(Self.mapNonTaskCancellation(failure.error))
                }
            case .joined(let failure):
                if await cache.metadata(for: fileUuid, userUuid: userUuid) != nil {
                    break
                }
                if let failure {
                    if failure.error is CancellationError {
                        if Task.isCancelled {
                            throw CancellationError()
                        }
                        if unrequestedCancelRetries < 1 {
                            unrequestedCancelRetries += 1
                            continue
                        }
                        return .failed(Self.mapNonTaskCancellation(failure.error))
                    }
                    if failure.isGlobal {
                        return .failed(failure.error)
                    }
                }
            }

            if case .ran = outcome {
                break
            }
        }

        try Task.checkCancellation()
        switch await cache.metadata(for: fileUuid, userUuid: userUuid) {
        case .available(let reference):
            return .available(reference)
        case .missing, nil:
            return .missing
        }
    }

    private func loadFolderThumbnails(folderUuid: String) async -> FolderLoadOutcome {
        await cache.loadFolderIfNeeded(
            folderUuid: folderUuid,
            userUuid: userUuid,
            reloadIfMissingComplete: true
        ) {
            var cursor: String? = nil
            var seenCursors = Set<String>()
            var pagesLoaded = 0
            var totalCount = 0
            var withThumbCount = 0

            while pagesLoaded < maxPagesPerFolder {
                do {
                    let page = try await dataSource.fetchFolderFilesPage(
                        folderUuid: folderUuid,
                        cursor: cursor,
                        limit: pageSize
                    )
                    await cache.storeMetadataBatch(page.entries, userUuid: userUuid)
                    pagesLoaded += 1
                    totalCount += page.entries.count
                    for entry in page.entries {
                        if case .available = entry.metadata {
                            withThumbCount += 1
                        }
                    }

                    guard let nextCursor = page.nextCursor,
                          !nextCursor.isEmpty,
                          seenCursors.insert(nextCursor).inserted else {
                        logger.info("🖼️ Cached \(withThumbCount)/\(totalCount) thumbnails for folder \(folderUuid) (\(pagesLoaded) pages)")
                        return .loaded(wasComplete: true)
                    }
                    cursor = nextCursor
                } catch is CancellationError {
                    return .failed(CancellationError())
                } catch {
                    logger.error("❌ Failed fetching v2 folder thumbnails for \(folderUuid): \(describeError(error))")
                    return .failed(error)
                }
            }

            logger.warning("⚠️ Reached thumbnail page cap (\(maxPagesPerFolder)) for folder \(folderUuid) (\(withThumbCount)/\(totalCount) thumbnails cached)")
            return .loaded(wasComplete: false)
        }
    }
}
