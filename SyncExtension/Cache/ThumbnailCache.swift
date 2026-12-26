//
//  ThumbnailCache.swift
//  SyncExtension
//

import Foundation

enum CachedFolderStatus: Equatable, Sendable {
    case needsLoad
    case cached(wasComplete: Bool)
}

struct ThumbnailFileSnapshot: Equatable, Sendable {
    let generation: UInt64
    let version: UInt64
}

struct ThumbnailSessionSnapshot: Equatable, Sendable {
    let generation: UInt64
    let invalidationSequence: UInt64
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
    private var invalidationSequence: UInt64 = 0
    private var metadataByFileUuid: [String: MetadataEntry] = [:]
    private var loadedFolders: [String: LoadedFolderEntry] = [:]
    private var imageBytesByFileUuid: [String: ImageEntry] = [:]
    private var fileVersions: [String: UInt64] = [:]
    private var currentImageBytes: Int = 0
    private var accessCounter: UInt64 = 0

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
        invalidationSequence = 0
        metadataByFileUuid.removeAll()
        loadedFolders.removeAll()
        imageBytesByFileUuid.removeAll()
        fileVersions.removeAll()
        currentImageBytes = 0
        accessCounter = 0
        activeUserUuid = nil
    }

    func beginUserSession(_ userUuid: String) -> ThumbnailSessionSnapshot {
        ensureUser(userUuid)
        return ThumbnailSessionSnapshot(generation: sessionGeneration, invalidationSequence: invalidationSequence)
    }

    func fileSnapshot(for fileUuid: String, userUuid: String) -> ThumbnailFileSnapshot {
        ensureUser(userUuid)
        return ThumbnailFileSnapshot(
            generation: sessionGeneration,
            version: fileVersions[fileUuid] ?? 0
        )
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

    /// Returns `false` only if the session generation or file version changed since `snapshot`.
    @discardableResult
    func storeMetadata(
        fileUuid: String,
        metadata: CachedThumbnailMetadata,
        userUuid: String,
        ifSnapshot snapshot: ThumbnailFileSnapshot
    ) -> Bool {
        guard isCurrent(userUuid: userUuid, fileUuid: fileUuid, snapshot: snapshot) else {
            return false
        }
        writeMetadataEntries([(fileUuid: fileUuid, metadata: metadata)], now: nowProvider())
        return true
    }

   
    @discardableResult
    func storeMetadataBatch(
        _ entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)],
        userUuid: String,
        ifSnapshot snapshot: ThumbnailSessionSnapshot
    ) -> Bool {
        guard activeUserUuid == userUuid, sessionGeneration == snapshot.generation else { return false }
        let validEntries = entries.filter { (fileVersions[$0.fileUuid] ?? 0) <= snapshot.invalidationSequence }
        guard !validEntries.isEmpty else { return true }
        writeMetadataEntries(validEntries, now: nowProvider())
        return true
    }

    func folderLoadStatus(
        for folderUuid: String,
        userUuid: String,
        reloadIfMissingComplete: Bool = false
    ) -> CachedFolderStatus {
        ensureUser(userUuid)
        let now = nowProvider()
        guard let entry = loadedFolders[folderUuid] else { return .needsLoad }
        if entry.expiresAt <= now {
            loadedFolders.removeValue(forKey: folderUuid)
            return .needsLoad
        }
        if reloadIfMissingComplete && entry.wasComplete {
            return .needsLoad
        }
        return .cached(wasComplete: entry.wasComplete)
    }

    @discardableResult
    func markFolderLoaded(
        folderUuid: String,
        wasComplete: Bool,
        userUuid: String,
        ifGeneration generation: UInt64
    ) -> Bool {
        guard activeUserUuid == userUuid, sessionGeneration == generation else { return false }
        let now = nowProvider()
        loadedFolders[folderUuid] = LoadedFolderEntry(
            expiresAt: now.addingTimeInterval(folderLoadTTL),
            wasComplete: wasComplete
        )
        evictLoadedFoldersIfNeeded(now: now)
        return true
    }

    func invalidate(fileUuid: String, userUuid: String) {
        ensureUser(userUuid)
        invalidationSequence &+= 1
        fileVersions[fileUuid] = invalidationSequence
        metadataByFileUuid.removeValue(forKey: fileUuid)
        if let removed = imageBytesByFileUuid.removeValue(forKey: fileUuid) {
            currentImageBytes = max(0, currentImageBytes - removed.data.count)
        }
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

    /// Returns `false` only if the session generation or file version changed since `snapshot`.
    @discardableResult
    func storeImageData(
        _ data: Data,
        for fileUuid: String,
        userUuid: String,
        ifSnapshot snapshot: ThumbnailFileSnapshot
    ) -> Bool {
        guard isCurrent(userUuid: userUuid, fileUuid: fileUuid, snapshot: snapshot) else {
            return false
        }
        writeImageData(data, for: fileUuid, now: nowProvider())
        return true
    }

    // MARK: - Helpers

    private func ensureUser(_ userUuid: String) {
        if activeUserUuid != userUuid {
            clear()
            activeUserUuid = userUuid
        }
    }

    private func isCurrent(
        userUuid: String,
        fileUuid: String,
        snapshot: ThumbnailFileSnapshot
    ) -> Bool {
        activeUserUuid == userUuid
            && sessionGeneration == snapshot.generation
            && (fileVersions[fileUuid] ?? 0) == snapshot.version
    }

    private func writeMetadataEntries(
        _ entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)],
        now: Date
    ) {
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

    private func writeImageData(_ data: Data, for fileUuid: String, now: Date) {
        guard !data.isEmpty, data.count <= maxImageBytes else { return }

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

    private func evictMetadataIfNeeded(now: Date) {
        guard metadataByFileUuid.count > maxMetadataEntries else { return }
        metadataByFileUuid = metadataByFileUuid.filter { $0.value.expiresAt > now }
        trimOldest(in: &metadataByFileUuid, maxEntries: maxMetadataEntries, expiresAt: \.expiresAt)
    }

    private func evictLoadedFoldersIfNeeded(now: Date) {
        guard loadedFolders.count > maxLoadedFolders else { return }
        loadedFolders = loadedFolders.filter { $0.value.expiresAt > now }
        trimOldest(in: &loadedFolders, maxEntries: maxLoadedFolders, expiresAt: \.expiresAt)
    }

    private func trimOldest<Value>(
        in dict: inout [String: Value],
        maxEntries: Int,
        expiresAt: KeyPath<Value, Date>
    ) {
        guard dict.count > maxEntries else { return }
        let overflow = dict.count - maxEntries
        let oldestKeys = dict
            .sorted { $0.value[keyPath: expiresAt] < $1.value[keyPath: expiresAt] }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            dict.removeValue(forKey: key)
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
