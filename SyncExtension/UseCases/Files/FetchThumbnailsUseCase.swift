//
//  FetchThumbnailsUseCase.swift
//  SyncExtension
//

import FileProvider
import Foundation

struct FetchThumbnailsUseCase {
    private struct ItemResult: Sendable {
        let identifier: NSFileProviderItemIdentifier
        let data: Data?
        let error: Error?
        let wasCancelled: Bool
    }

    private let itemIdentifiers: [NSFileProviderItemIdentifier]
    private let userUuid: String
    private let dataSource: ThumbnailDataSource
    private let cache: ThumbnailCache
    private let inFlightCoordinator: ThumbnailInFlightCoordinator
    private let folderLoader: ThumbnailFolderLoader
    private let limiter: AsyncConcurrencyLimiter
    private let maxBatchConcurrency: Int
    private let ensureFreshToken: (@Sendable () async throws -> Void)?
    private let isAuthError: @Sendable (Error) -> Bool
    private let logger: ThumbnailLogger
    private let describeError: @Sendable (Error) -> String
    private let perThumbnailCompletionHandler: (NSFileProviderItemIdentifier, Data?, Error?) -> Void
    private let completionHandler: (Error?) -> Void

    init(
        itemIdentifiers: [NSFileProviderItemIdentifier],
        userUuid: String,
        dataSource: ThumbnailDataSource,
        cache: ThumbnailCache = .shared,
        inFlightCoordinator: ThumbnailInFlightCoordinator = .shared,
        limiter: AsyncConcurrencyLimiter = .shared,
        maxBatchConcurrency: Int = 8,
        maxPagesPerFolder: Int = 40,
        pageSize: Int = 50,
        ensureFreshToken: (@Sendable () async throws -> Void)? = nil,
        isAuthError: @escaping @Sendable (Error) -> Bool = { _ in false },
        logger: ThumbnailLogger = .silent,
        describeError: @escaping @Sendable (Error) -> String = { $0.localizedDescription },
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) {
        self.itemIdentifiers = itemIdentifiers
        self.userUuid = userUuid
        self.dataSource = dataSource
        self.cache = cache
        self.inFlightCoordinator = inFlightCoordinator
        self.folderLoader = ThumbnailFolderLoader(
            userUuid: userUuid,
            dataSource: dataSource,
            cache: cache,
            inFlightCoordinator: inFlightCoordinator,
            maxPagesPerFolder: max(1, maxPagesPerFolder),
            pageSize: max(1, pageSize),
            logger: logger,
            describeError: describeError
        )
        self.limiter = limiter
        self.maxBatchConcurrency = max(1, maxBatchConcurrency)
        self.ensureFreshToken = ensureFreshToken
        self.isAuthError = isAuthError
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

                let mappedError = result.error.map {
                    ThumbnailErrorPolicy.mapToFileProviderError($0, isAuthError: isAuthError)
                }
                coordinator.deliver(identifier: result.identifier, data: result.data, error: mappedError)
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
            try await ensureFreshToken?()
            try Task.checkCancellation()

            let thumbRef: ThumbnailReference
            switch try await folderLoader.resolveThumbnailReference(forFileUuid: rawId) {
            case .available(let reference):
                thumbRef = reference
            case .missing:
                return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: false)
            case .failed(let error):
                return ItemResult(identifier: identifier, data: nil, error: error, wasCancelled: false)
            }

            try Task.checkCancellation()

            let outcome = await downloadAndCache(fileUuid: rawId, reference: thumbRef)
            if Task.isCancelled {
                return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: true)
            }

            switch outcome {
            case .data(let bytes):
                return ItemResult(identifier: identifier, data: bytes, error: nil, wasCancelled: false)
            case .missing:
                return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: false)
            case .failed(let error):
                return ItemResult(identifier: identifier, data: nil, error: error, wasCancelled: false)
            }
        } catch is CancellationError {
            return ItemResult(identifier: identifier, data: nil, error: nil, wasCancelled: true)
        } catch {
            logger.error("❌ Unexpected thumbnail error for \(rawId): \(describeError(error))")
            return ItemResult(identifier: identifier, data: nil, error: error, wasCancelled: false)
        }
    }

    private func downloadAndCache(fileUuid: String, reference: ThumbnailReference) async -> ThumbnailDownloadOutcome {
        await inFlightCoordinator.download(fileUuid: fileUuid, userUuid: userUuid) { [cache, limiter, dataSource, userUuid, logger, describeError] in
            let snapshot = await cache.fileSnapshot(for: fileUuid, userUuid: userUuid)
            do {
                let fetched = try await limiter.withPermit {
                    try await Self.fetchThumbnailBytesWithRetry(
                        fileUuid: fileUuid,
                        reference: reference,
                        dataSource: dataSource,
                        logger: logger,
                        describeError: describeError
                    )
                }
                guard let bytes = fetched else {
                    let stored = await cache.storeMetadata(
                        fileUuid: fileUuid,
                        metadata: .missing,
                        userUuid: userUuid,
                        ifSnapshot: snapshot
                    )
                    return stored ? .missing : .failed(CancellationError())
                }
                let stored = await cache.storeImageData(
                    bytes,
                    for: fileUuid,
                    userUuid: userUuid,
                    ifSnapshot: snapshot
                )
                return stored ? .data(bytes) : .failed(CancellationError())
            } catch is CancellationError {
                return .failed(CancellationError())
            } catch {
                logger.error("❌ Failed downloading thumbnail for \(fileUuid): \(describeError(error))")
                return .failed(error)
            }
        }
    }

    private static func fetchThumbnailBytesWithRetry(
        fileUuid: String,
        reference: ThumbnailReference,
        dataSource: ThumbnailDataSource,
        logger: ThumbnailLogger,
        describeError: @Sendable (Error) -> String
    ) async throws -> Data? {
        try Task.checkCancellation()
        do {
            return try await dataSource.downloadThumbnailData(
                bucketId: reference.bucketId,
                bucketFile: reference.bucketFile
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard ThumbnailErrorPolicy.shouldRetryTransientDownload(error) else {
                throw error
            }
            logger.warning("⚠️ Transient thumbnail error for \(fileUuid), retrying once: \(describeError(error))")
            try Task.checkCancellation()
            return try await dataSource.downloadThumbnailData(
                bucketId: reference.bucketId,
                bucketFile: reference.bucketFile
            )
        }
    }
}
