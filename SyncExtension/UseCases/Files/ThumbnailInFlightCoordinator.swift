//
//  ThumbnailInFlightCoordinator.swift
//  SyncExtension
//

import Foundation

enum FolderLoadOutcome: Sendable {
    case loaded(wasComplete: Bool)
    case skippedCached(wasComplete: Bool)
    case failed(Error)
}

enum ThumbnailDownloadOutcome: Sendable {
    case data(Data)
    case missing
    case failed(Error)
}

enum FolderResolveOutcome: Sendable {
    case ran(Result<String?, Error>)
    case joined(Result<String?, Error>)
}

actor ThumbnailInFlightCoordinator {
    static let shared = ThumbnailInFlightCoordinator()

    private struct InFlightDownload {
        let id: UUID
        let task: Task<ThumbnailDownloadOutcome, Never>
        var waiterCount: Int
    }

    private var activeUserUuid: String?
    private var generation: UInt64 = 0
    private var activeResolve: (id: UUID, task: Task<Result<String?, Error>, Never>)?
    private var inFlightFolderLoads: [String: (id: UUID, task: Task<FolderLoadOutcome, Never>)] = [:]
    private var inFlightDownloads: [String: InFlightDownload] = [:]

    #if DEBUG
    private var debugResolveWaiters = 0

    var resolveWaiterCount: Int {
        debugResolveWaiters
    }

    func downloadWaiterCount(for fileUuid: String) -> Int {
        inFlightDownloads[fileUuid]?.waiterCount ?? 0
    }
    #endif

    /// Invalidates cached state first so any concurrent start sees the new version, then cancels in-flight work.
    func invalidate(fileUuid: String, userUuid: String, in cache: ThumbnailCache = .shared) async {
        await cache.invalidate(fileUuid: fileUuid, userUuid: userUuid)
        cancelDownload(for: fileUuid, userUuid: userUuid)
    }

    /// Clears cached state and cancels all in-flight thumbnail work in a single call.
    func resetSession(cache: ThumbnailCache = .shared) async {
        await cache.clear()
        cancelAll()
    }

    private func cancelAll() {
        generation &+= 1
        activeResolve?.task.cancel()
        activeResolve = nil
        inFlightFolderLoads.values.forEach { $0.task.cancel() }
        inFlightFolderLoads.removeAll()
        inFlightDownloads.values.forEach { $0.task.cancel() }
        inFlightDownloads.removeAll()
        activeUserUuid = nil
        #if DEBUG
        debugResolveWaiters = 0
        #endif
    }

    private func cancelDownload(for fileUuid: String, userUuid: String) {
        guard activeUserUuid == userUuid,
              let removed = inFlightDownloads.removeValue(forKey: fileUuid) else {
            return
        }
        removed.task.cancel()
    }

    /// Coalesces only the folder UUID lookup so pagination runs outside the shared slot.
    func resolveFolder(
        userUuid: String,
        resolve: @escaping @Sendable () async throws -> String?
    ) async -> FolderResolveOutcome {
        ensureUser(userUuid)
        let currentGeneration = generation

        if let existing = activeResolve {
            #if DEBUG
            debugResolveWaiters += 1
            defer {
                if generation == currentGeneration {
                    debugResolveWaiters = max(0, debugResolveWaiters - 1)
                }
            }
            #endif
            return .joined(await existing.task.value)
        }

        let resolveId = UUID()
        let task = Task<Result<String?, Error>, Never> {
            let result: Result<String?, Error>
            do {
                result = .success(try await resolve())
            } catch {
                result = .failure(error)
            }
            self.finishResolve(id: resolveId, generation: currentGeneration)
            return result
        }
        activeResolve = (id: resolveId, task: task)
        return .ran(await task.value)
    }

    func loadFolder(
        folderUuid: String,
        userUuid: String,
        loader: @escaping @Sendable () async -> FolderLoadOutcome
    ) async -> FolderLoadOutcome {
        ensureUser(userUuid)
        let currentGeneration = generation

        if let existing = inFlightFolderLoads[folderUuid] {
            return await existing.task.value
        }

        let loadId = UUID()
        let task = Task<FolderLoadOutcome, Never> {
            let outcome = await loader()
            self.finishFolderLoad(folderUuid: folderUuid, id: loadId, generation: currentGeneration)
            return outcome
        }
        inFlightFolderLoads[folderUuid] = (id: loadId, task: task)
        return await task.value
    }

    func download(
        fileUuid: String,
        userUuid: String,
        downloader: @escaping @Sendable () async -> ThumbnailDownloadOutcome
    ) async -> ThumbnailDownloadOutcome {
        if Task.isCancelled {
            return .failed(CancellationError())
        }
        ensureUser(userUuid)
        let currentGeneration = generation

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
                self.finishDownload(fileUuid: fileUuid, id: newId, generation: currentGeneration)
                return outcome
            }
            inFlightDownloads[fileUuid] = InFlightDownload(id: newId, task: newTask, waiterCount: 1)
            downloadId = newId
            task = newTask
        }

        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task {
                await self.releaseDownloadWaiter(fileUuid: fileUuid, id: downloadId, generation: currentGeneration)
            }
        }
    }

    // MARK: - Private

    private func ensureUser(_ userUuid: String) {
        if activeUserUuid != userUuid {
            cancelAll()
            activeUserUuid = userUuid
        }
    }

    private func finishResolve(id: UUID, generation expectedGeneration: UInt64) {
        if generation == expectedGeneration, activeResolve?.id == id {
            activeResolve = nil
        }
    }

    private func finishFolderLoad(folderUuid: String, id: UUID, generation expectedGeneration: UInt64) {
        if generation == expectedGeneration, inFlightFolderLoads[folderUuid]?.id == id {
            inFlightFolderLoads.removeValue(forKey: folderUuid)
        }
    }

    private func finishDownload(fileUuid: String, id: UUID, generation expectedGeneration: UInt64) {
        if generation == expectedGeneration, inFlightDownloads[fileUuid]?.id == id {
            inFlightDownloads.removeValue(forKey: fileUuid)
        }
    }

    private func releaseDownloadWaiter(fileUuid: String, id: UUID, generation expectedGeneration: UInt64) {
        guard generation == expectedGeneration,
              var existing = inFlightDownloads[fileUuid],
              existing.id == id else {
            return
        }
        existing.waiterCount = max(0, existing.waiterCount - 1)
        if existing.waiterCount == 0 {
            inFlightDownloads.removeValue(forKey: fileUuid)
            existing.task.cancel()
        } else {
            inFlightDownloads[fileUuid] = existing
        }
    }
}
