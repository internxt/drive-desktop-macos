//
//  ThumbnailCache.swift
//  SyncExtension
//

import Foundation

struct ThumbnailReference: Equatable, Sendable {
    let bucketId: String
    let bucketFile: String
}

enum CachedThumbnailMetadata: Equatable, Sendable {
    case available(ThumbnailReference)
    case missing
}

enum FolderLoadOutcome: Sendable {
    case loaded(wasComplete: Bool)
    case skippedCached(wasComplete: Bool)
    case failed(Error)
}

struct ColdLookupFailure: Sendable {
    let error: Error
    let isGlobal: Bool
}

enum ThumbnailDownloadOutcome: Sendable {
    case data(Data)
    case missing
    case failed(Error)
}

enum ColdLookupOutcome: Sendable {
    case ran(failure: ColdLookupFailure?)
    case joined(failure: ColdLookupFailure?)
}

actor ThumbnailCache {
    static let shared = ThumbnailCache()

    private struct MetadataEntry {
        let value: CachedThumbnailMetadata
        let expiresAt: Date
    }

    private struct LoadedFolderEntry {
        let expiresAt: Date
        let wasComplete: Bool
    }

    private struct ImageEntry {
        let data: Data
        var lastAccess: UInt64
        let expiresAt: Date
    }

    private let availableMetadataTTL: TimeInterval
    private let missingMetadataTTL: TimeInterval
    private let folderLoadTTL: TimeInterval
    private let imageDataTTL: TimeInterval
    private let maxMetadataEntries: Int
    private let maxLoadedFolders: Int
    private let maxImageEntries: Int
    private let maxImageBytes: Int
    private let nowProvider: @Sendable () -> Date

    private var activeUserUuid: String?
    private var sessionGeneration: UInt64 = 0
    private var metadataByFileUuid: [String: MetadataEntry] = [:]
    private var loadedFolders: [String: LoadedFolderEntry] = [:]
    private var inFlightFolderLoads: [String: (id: UUID, task: Task<FolderLoadOutcome, Never>)] = [:]
    private struct InFlightDownload {
        let id: UUID
        let task: Task<ThumbnailDownloadOutcome, Never>
        var waiterCount: Int
    }

    private var activeColdLookup: (id: UUID, task: Task<ColdLookupFailure?, Never>)?
    private var coldLookupWaiters = 0
    private var imageBytesByFileUuid: [String: ImageEntry] = [:]
    private var inFlightDownloads: [String: InFlightDownload] = [:]
    private var orphanedDownloads: [String: Set<UUID>] = [:]
    private var invalidatedDownloadIds: Set<UUID> = []
    private var currentImageBytes: Int = 0
    private var accessCounter: UInt64 = 0

    var coldLookupWaiterCount: Int {
        coldLookupWaiters
    }

    func downloadWaiterCount(for fileUuid: String) -> Int {
        inFlightDownloads[fileUuid]?.waiterCount ?? 0
    }

    func orphanedDownloadCount(for fileUuid: String) -> Int {
        orphanedDownloads[fileUuid]?.count ?? 0
    }

    init(
        availableMetadataTTL: TimeInterval = 30 * 60,
        missingMetadataTTL: TimeInterval = 5 * 60,
        folderLoadTTL: TimeInterval = 5 * 60,
        imageDataTTL: TimeInterval = 30 * 60,
        maxMetadataEntries: Int = 5_000,
        maxLoadedFolders: Int = 1_000,
        maxImageEntries: Int = 500,
        maxImageBytes: Int = 20 * 1024 * 1024,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.availableMetadataTTL = availableMetadataTTL
        self.missingMetadataTTL = missingMetadataTTL
        self.folderLoadTTL = folderLoadTTL
        self.imageDataTTL = imageDataTTL
        self.maxMetadataEntries = max(1, maxMetadataEntries)
        self.maxLoadedFolders = max(1, maxLoadedFolders)
        self.maxImageEntries = max(1, maxImageEntries)
        self.maxImageBytes = max(1, maxImageBytes)
        self.nowProvider = nowProvider
    }

    func clear() {
        sessionGeneration &+= 1
        inFlightFolderLoads.values.forEach { $0.task.cancel() }
        inFlightDownloads.values.forEach { $0.task.cancel() }
        activeColdLookup?.task.cancel()
        activeColdLookup = nil
        coldLookupWaiters = 0
        inFlightFolderLoads.removeAll()
        inFlightDownloads.removeAll()
        orphanedDownloads.removeAll()
        invalidatedDownloadIds.removeAll()
        metadataByFileUuid.removeAll()
        loadedFolders.removeAll()
        imageBytesByFileUuid.removeAll()
        currentImageBytes = 0
        accessCounter = 0
        activeUserUuid = nil
    }

    func metadata(for fileUuid: String, userUuid: String) -> CachedThumbnailMetadata? {
        ensureUser(userUuid)
        let now = nowProvider()
        guard let entry = metadataByFileUuid[fileUuid] else { return nil }
        if entry.expiresAt <= now {
            metadataByFileUuid.removeValue(forKey: fileUuid)
            return nil
        }
        return entry.value
    }

    func storeMetadata(
        fileUuid: String,
        metadata: CachedThumbnailMetadata,
        userUuid: String
    ) {
        storeMetadataBatch([(fileUuid: fileUuid, metadata: metadata)], userUuid: userUuid)
    }

    func storeMetadataBatch(
        _ entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)],
        userUuid: String
    ) {
        ensureUser(userUuid)
        guard !entries.isEmpty else { return }

        let now = nowProvider()
        for entry in entries {
            let ttl: TimeInterval
            switch entry.metadata {
            case .available:
                ttl = availableMetadataTTL
            case .missing:
                ttl = missingMetadataTTL
            }
            metadataByFileUuid[entry.fileUuid] = MetadataEntry(
                value: entry.metadata,
                expiresAt: now.addingTimeInterval(ttl)
            )
        }

        evictMetadataIfNeeded(now: now)
    }

    func invalidate(fileUuid: String, userUuid: String) {
        ensureUser(userUuid)
        metadataByFileUuid.removeValue(forKey: fileUuid)
        if let removed = imageBytesByFileUuid.removeValue(forKey: fileUuid) {
            currentImageBytes = max(0, currentImageBytes - removed.data.count)
        }
        if let removedDownload = inFlightDownloads.removeValue(forKey: fileUuid) {
            invalidatedDownloadIds.insert(removedDownload.id)
            removedDownload.task.cancel()
        }
        if let orphanedIds = orphanedDownloads.removeValue(forKey: fileUuid) {
            invalidatedDownloadIds.formUnion(orphanedIds)
        }
    }

    func runCoalescedColdLookup(
        userUuid: String,
        lookup: @escaping @Sendable () async -> ColdLookupFailure?
    ) async -> ColdLookupOutcome {
        ensureUser(userUuid)
        let generation = sessionGeneration

        if let existing = activeColdLookup {
            coldLookupWaiters += 1
            let failure = await existing.task.value
            if sessionGeneration == generation {
                coldLookupWaiters = max(0, coldLookupWaiters - 1)
            }
            return .joined(failure: failure)
        }

        let lookupId = UUID()
        let task = Task<ColdLookupFailure?, Never> {
            let failure = await lookup()
            self.finishColdLookup(id: lookupId, generation: generation)
            return failure
        }
        activeColdLookup = (id: lookupId, task: task)
        let failure = await task.value
        return .ran(failure: failure)
    }

    private func finishColdLookup(id: UUID, generation: UInt64) {
        if sessionGeneration == generation, activeColdLookup?.id == id {
            activeColdLookup = nil
        }
    }

    func loadFolderIfNeeded(
        folderUuid: String,
        userUuid: String,
        reloadIfMissingComplete: Bool = false,
        loader: @escaping @Sendable () async -> FolderLoadOutcome
    ) async -> FolderLoadOutcome {
        ensureUser(userUuid)
        let generation = sessionGeneration
        let now = nowProvider()

        if let entry = loadedFolders[folderUuid] {
            if entry.expiresAt > now {
                if !(reloadIfMissingComplete && entry.wasComplete) {
                    return .skippedCached(wasComplete: entry.wasComplete)
                }
            } else {
                loadedFolders.removeValue(forKey: folderUuid)
            }
        }

        if let existing = inFlightFolderLoads[folderUuid] {
            return await existing.task.value
        }

        let loadId = UUID()
        let task = Task<FolderLoadOutcome, Never> {
            await loader()
        }
        inFlightFolderLoads[folderUuid] = (id: loadId, task: task)
        let outcome = await task.value

        guard sessionGeneration == generation, inFlightFolderLoads[folderUuid]?.id == loadId else {
            return outcome
        }
        inFlightFolderLoads.removeValue(forKey: folderUuid)

        if case .loaded(let wasComplete) = outcome {
            let completionNow = nowProvider()
            loadedFolders[folderUuid] = LoadedFolderEntry(
                expiresAt: completionNow.addingTimeInterval(folderLoadTTL),
                wasComplete: wasComplete
            )
            evictLoadedFoldersIfNeeded(now: completionNow)
        }
        return outcome
    }

    func imageData(for fileUuid: String, userUuid: String) -> Data? {
        ensureUser(userUuid)
        let now = nowProvider()

        guard var entry = imageBytesByFileUuid[fileUuid] else { return nil }
        if entry.expiresAt <= now {
            imageBytesByFileUuid.removeValue(forKey: fileUuid)
            currentImageBytes = max(0, currentImageBytes - entry.data.count)
            return nil
        }

        accessCounter += 1
        entry.lastAccess = accessCounter
        imageBytesByFileUuid[fileUuid] = entry
        return entry.data
    }

    func storeImageData(_ data: Data, for fileUuid: String, userUuid: String) {
        ensureUser(userUuid)
        guard !data.isEmpty, data.count <= maxImageBytes else { return }

        let now = nowProvider()
        if let existing = imageBytesByFileUuid.removeValue(forKey: fileUuid) {
            currentImageBytes = max(0, currentImageBytes - existing.data.count)
        }

        accessCounter += 1
        imageBytesByFileUuid[fileUuid] = ImageEntry(
            data: data,
            lastAccess: accessCounter,
            expiresAt: now.addingTimeInterval(imageDataTTL)
        )
        currentImageBytes += data.count

        evictImagesIfNeeded(now: now)
    }

    func downloadIfNeeded(
        fileUuid: String,
        userUuid: String,
        downloader: @escaping @Sendable () async -> ThumbnailDownloadOutcome
    ) async -> ThumbnailDownloadOutcome {
        if Task.isCancelled {
            return .failed(CancellationError())
        }
        if let cached = imageData(for: fileUuid, userUuid: userUuid) {
            return .data(cached)
        }

        let generation = sessionGeneration
        let downloadId: UUID
        let task: Task<ThumbnailDownloadOutcome, Never>

        if var existing = inFlightDownloads[fileUuid] {
            existing.waiterCount += 1
            inFlightDownloads[fileUuid] = existing
            downloadId = existing.id
            task = existing.task
        } else {
            let newId = UUID()
            let newTask = Task<ThumbnailDownloadOutcome, Never> {
                let outcome = await downloader()
                return self.finishDownload(
                    id: newId,
                    fileUuid: fileUuid,
                    userUuid: userUuid,
                    generation: generation,
                    outcome: outcome
                )
            }
            inFlightDownloads[fileUuid] = InFlightDownload(id: newId, task: newTask, waiterCount: 1)
            downloadId = newId
            task = newTask
        }

        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task {
                await self.releaseDownloadWaiter(fileUuid: fileUuid, id: downloadId, generation: generation)
            }
        }
    }

    private func finishDownload(
        id: UUID,
        fileUuid: String,
        userUuid: String,
        generation: UInt64,
        outcome: ThumbnailDownloadOutcome
    ) -> ThumbnailDownloadOutcome {
        let wasInvalidated = invalidatedDownloadIds.remove(id) != nil
        if sessionGeneration == generation {
            if var orphaned = orphanedDownloads[fileUuid] {
                orphaned.remove(id)
                if orphaned.isEmpty {
                    orphanedDownloads.removeValue(forKey: fileUuid)
                } else {
                    orphanedDownloads[fileUuid] = orphaned
                }
            }
            if inFlightDownloads[fileUuid]?.id == id {
                inFlightDownloads.removeValue(forKey: fileUuid)
            }
        }
        guard sessionGeneration == generation, !wasInvalidated else {
            return .failed(CancellationError())
        }

        switch outcome {
        case .data(let data):
            storeImageData(data, for: fileUuid, userUuid: userUuid)
        case .missing:
            storeMetadata(fileUuid: fileUuid, metadata: .missing, userUuid: userUuid)
        case .failed:
            break
        }
        return outcome
    }

    private func releaseDownloadWaiter(fileUuid: String, id: UUID, generation: UInt64) {
        guard sessionGeneration == generation, var existing = inFlightDownloads[fileUuid], existing.id == id else {
            return
        }
        existing.waiterCount = max(0, existing.waiterCount - 1)
        if existing.waiterCount == 0 {
            inFlightDownloads.removeValue(forKey: fileUuid)
            orphanedDownloads[fileUuid, default: []].insert(existing.id)
            existing.task.cancel()
        } else {
            inFlightDownloads[fileUuid] = existing
        }
    }

    // MARK: - Helpers

    private func ensureUser(_ userUuid: String) {
        if activeUserUuid != userUuid {
            clear()
            activeUserUuid = userUuid
        }
    }

    private func evictMetadataIfNeeded(now: Date) {
        guard metadataByFileUuid.count > maxMetadataEntries else { return }
        metadataByFileUuid = metadataByFileUuid.filter { $0.value.expiresAt > now }

        if metadataByFileUuid.count > maxMetadataEntries {
            let overflow = metadataByFileUuid.count - maxMetadataEntries
            let oldestKeys = metadataByFileUuid
                .sorted { $0.value.expiresAt < $1.value.expiresAt }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                metadataByFileUuid.removeValue(forKey: key)
            }
        }
    }

    private func evictLoadedFoldersIfNeeded(now: Date) {
        guard loadedFolders.count > maxLoadedFolders else { return }
        loadedFolders = loadedFolders.filter { $0.value.expiresAt > now }

        if loadedFolders.count > maxLoadedFolders {
            let overflow = loadedFolders.count - maxLoadedFolders
            let oldestKeys = loadedFolders
                .sorted { $0.value.expiresAt < $1.value.expiresAt }
                .prefix(overflow)
                .map(\.key)
            for key in oldestKeys {
                loadedFolders.removeValue(forKey: key)
            }
        }
    }

    private func evictImagesIfNeeded(now: Date) {
        if currentImageBytes > maxImageBytes || imageBytesByFileUuid.count > maxImageEntries {
            let expiredKeys = imageBytesByFileUuid
                .filter { $0.value.expiresAt <= now }
                .map(\.key)
            for key in expiredKeys {
                if let removed = imageBytesByFileUuid.removeValue(forKey: key) {
                    currentImageBytes = max(0, currentImageBytes - removed.data.count)
                }
            }
        }

        while currentImageBytes > maxImageBytes || imageBytesByFileUuid.count > maxImageEntries {
            guard let lruKey = imageBytesByFileUuid.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key else {
                break
            }
            if let removed = imageBytesByFileUuid.removeValue(forKey: lruKey) {
                currentImageBytes = max(0, currentImageBytes - removed.data.count)
            }
        }
    }
}
