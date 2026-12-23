//
//  ThumbnailFolderLoader.swift
//  SyncExtension
//

import Foundation

enum ThumbnailReferenceResult {
    case available(ThumbnailReference)
    case missing
    case failed(Error)
}

struct ThumbnailFolderLoader {
    private let userUuid: String
    private let dataSource: ThumbnailDataSource
    private let cache: ThumbnailCache
    private let inFlightCoordinator: ThumbnailInFlightCoordinator
    private let maxPagesPerFolder: Int
    private let pageSize: Int
    private let logger: ThumbnailLogger
    private let describeError: @Sendable (Error) -> String

    init(
        userUuid: String,
        dataSource: ThumbnailDataSource,
        cache: ThumbnailCache,
        inFlightCoordinator: ThumbnailInFlightCoordinator,
        maxPagesPerFolder: Int,
        pageSize: Int,
        logger: ThumbnailLogger,
        describeError: @escaping @Sendable (Error) -> String
    ) {
        self.userUuid = userUuid
        self.dataSource = dataSource
        self.cache = cache
        self.inFlightCoordinator = inFlightCoordinator
        self.maxPagesPerFolder = maxPagesPerFolder
        self.pageSize = pageSize
        self.logger = logger
        self.describeError = describeError
    }

    func resolveThumbnailReference(forFileUuid fileUuid: String) async throws -> ThumbnailReferenceResult {
        if let cached = await cache.metadata(for: fileUuid, userUuid: userUuid) {
            return referenceResult(from: cached)
        }

        let outcome = await inFlightCoordinator.resolveFolder(userUuid: userUuid) { [dataSource] in
            try await dataSource.resolveFolderUuid(forFileUuid: fileUuid)
        }
        try Task.checkCancellation()

        switch outcome {
        case .ran(let resolveResult):
            return try await handleLeaderResolve(resolveResult, forFileUuid: fileUuid)
        case .joined(let resolveResult):
            return try await handleJoinerResolve(resolveResult, forFileUuid: fileUuid)
        }
    }

    private func handleLeaderResolve(
        _ resolveResult: Result<String?, Error>,
        forFileUuid fileUuid: String
    ) async throws -> ThumbnailReferenceResult {
        switch resolveResult {
        case .failure(let error):
            if error is CancellationError, Task.isCancelled {
                throw CancellationError()
            }
            if !(error is CancellationError) {
                logger.error("❌ Failed resolving folderUuid for thumbnail \(fileUuid): \(describeError(error))")
            }
            return .failed(error)
        case .success(nil):
            await cache.storeMetadata(fileUuid: fileUuid, metadata: .missing, userUuid: userUuid)
            return .missing
        case .success(let folderUuid?):
            if let cached = await cache.metadata(for: fileUuid, userUuid: userUuid) {
                return referenceResult(from: cached)
            }
            let loadOutcome = await loadFolder(
                folderUuid: folderUuid,
                reloadIfMissingComplete: true,
                skipIfCachedFileUuid: fileUuid
            )
            return try await finalizeAfterFolderLoad(loadOutcome, forFileUuid: fileUuid)
        }
    }

    private func handleJoinerResolve(
        _ resolveResult: Result<String?, Error>,
        forFileUuid fileUuid: String
    ) async throws -> ThumbnailReferenceResult {
        if let cached = await cache.metadata(for: fileUuid, userUuid: userUuid) {
            return referenceResult(from: cached)
        }

        switch resolveResult {
        case .failure(let error):
            if error is CancellationError {
                if Task.isCancelled { throw CancellationError() }
                return try await resolveAndLoadDirectly(forFileUuid: fileUuid, alreadyLoadedFolder: nil)
            }
            if ThumbnailErrorPolicy.shouldPropagateColdLookupError(error) {
                return .failed(error)
            }
            return try await resolveAndLoadDirectly(forFileUuid: fileUuid, alreadyLoadedFolder: nil)
        case .success(nil):
            return try await resolveAndLoadDirectly(forFileUuid: fileUuid, alreadyLoadedFolder: nil)
        case .success(let folderUuid?):
            let loadOutcome = await loadFolder(
                folderUuid: folderUuid,
                reloadIfMissingComplete: false,
                skipIfCachedFileUuid: fileUuid
            )
            if let cached = await cache.metadata(for: fileUuid, userUuid: userUuid) {
                return referenceResult(from: cached)
            }
            return try await resolveAndLoadDirectly(
                forFileUuid: fileUuid,
                alreadyLoadedFolder: (uuid: folderUuid, outcome: loadOutcome)
            )
        }
    }

    private func resolveAndLoadDirectly(
        forFileUuid fileUuid: String,
        alreadyLoadedFolder: (uuid: String, outcome: FolderLoadOutcome)?
    ) async throws -> ThumbnailReferenceResult {
        if let cached = await cache.metadata(for: fileUuid, userUuid: userUuid) {
            return referenceResult(from: cached)
        }

        let folderUuid: String?
        do {
            folderUuid = try await dataSource.resolveFolderUuid(forFileUuid: fileUuid)
        } catch is CancellationError {
            if Task.isCancelled { throw CancellationError() }
            return .failed(CancellationError())
        } catch {
            logger.error("❌ Failed resolving folderUuid for thumbnail \(fileUuid): \(describeError(error))")
            return .failed(error)
        }

        guard let folderUuid else {
            await cache.storeMetadata(fileUuid: fileUuid, metadata: .missing, userUuid: userUuid)
            return .missing
        }
        if let previous = alreadyLoadedFolder, previous.uuid == folderUuid {
            return try await finalizeAfterFolderLoad(previous.outcome, forFileUuid: fileUuid)
        }
        let loadOutcome = await loadFolder(
            folderUuid: folderUuid,
            reloadIfMissingComplete: true,
            skipIfCachedFileUuid: fileUuid
        )
        return try await finalizeAfterFolderLoad(loadOutcome, forFileUuid: fileUuid)
    }

    private func finalizeAfterFolderLoad(
        _ loadOutcome: FolderLoadOutcome,
        forFileUuid fileUuid: String
    ) async throws -> ThumbnailReferenceResult {
        switch loadOutcome {
        case .failed(let error):
            if error is CancellationError, Task.isCancelled {
                throw CancellationError()
            }
            return .failed(error)
        case .loaded(let wasComplete), .skippedCached(let wasComplete):
            try Task.checkCancellation()
            if let cached = await cache.metadata(for: fileUuid, userUuid: userUuid) {
                return referenceResult(from: cached)
            }
            if wasComplete {
                await cache.storeMetadata(fileUuid: fileUuid, metadata: .missing, userUuid: userUuid)
            }
            return .missing
        }
    }

    private func referenceResult(from metadata: CachedThumbnailMetadata) -> ThumbnailReferenceResult {
        switch metadata {
        case .available(let reference):
            return .available(reference)
        case .missing:
            return .missing
        }
    }

    private func loadFolder(
        folderUuid: String,
        reloadIfMissingComplete: Bool,
        skipIfCachedFileUuid: String? = nil
    ) async -> FolderLoadOutcome {
        await inFlightCoordinator.loadFolder(folderUuid: folderUuid, userUuid: userUuid) { [cache, dataSource, userUuid, maxPagesPerFolder, pageSize, logger, describeError] in
            if let skipIfCachedFileUuid,
               await cache.metadata(for: skipIfCachedFileUuid, userUuid: userUuid) != nil {
                return .skippedCached(wasComplete: true)
            }
            switch await cache.folderLoadStatus(
                for: folderUuid,
                userUuid: userUuid,
                reloadIfMissingComplete: reloadIfMissingComplete
            ) {
            case .cached(let wasComplete):
                return .skippedCached(wasComplete: wasComplete)
            case .needsLoad:
                break
            }

            let generation = await cache.beginUserSession(userUuid)
            var cursor: String?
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
                    await cache.storeMetadataBatch(page.entries, userUuid: userUuid, ifGeneration: generation)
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
                        await cache.markFolderLoaded(
                            folderUuid: folderUuid,
                            wasComplete: true,
                            userUuid: userUuid,
                            ifGeneration: generation
                        )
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

            await cache.markFolderLoaded(
                folderUuid: folderUuid,
                wasComplete: false,
                userUuid: userUuid,
                ifGeneration: generation
            )
            logger.warning("⚠️ Reached thumbnail page cap (\(maxPagesPerFolder)) for folder \(folderUuid) (\(withThumbCount)/\(totalCount) thumbnails cached)")
            return .loaded(wasComplete: false)
        }
    }
}
