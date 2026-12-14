//
//  DeleteFileUseCase.swift
//  SyncExtension
//
//  Created by Robert Garcia on 26/9/23.
//

import Foundation
import FileProvider
import InternxtSwiftCore

enum DeleteFileUseCaseError: Error {
    case invalidItemIdentifier
    case trashRequestFailed
}

struct DeleteFileUseCase {
    private let logger: DDLoggerWrapper
    private let isWorkspace: Bool
    private let trashAPI: TrashAPI
    private let driveNewAPI: DriveAPI
    private let identifier: NSFileProviderItemIdentifier
    private let completionHandler: (Error?) -> Void

    init(
        identifier: NSFileProviderItemIdentifier,
        isWorkspace: Bool = false,
        completionHandler: @escaping (Error?) -> Void
    ) {
        self.identifier = identifier
        self.isWorkspace = isWorkspace
        self.logger = isWorkspace ? syncExtensionWorkspaceLogger : syncExtensionLogger
        self.trashAPI = isWorkspace ? APIFactory.TrashWorkspace : APIFactory.Trash
        self.driveNewAPI = isWorkspace ? APIFactory.DriveWorkspace : APIFactory.DriveNew
        self.completionHandler = completionHandler
    }

    public func run() -> Progress {
        Task {
            do {
                let rawId = identifier.rawValue
                if isWorkspace {
                    try await deleteWorkspaceItem(rawId: rawId)
                } else {
                    try await deletePersonalItem(rawId: rawId)
                }
                self.logger.info("✅ Item with id \(rawId) deleted correctly")
                completionHandler(nil)
            } catch DeleteFileUseCaseError.invalidItemIdentifier {
                self.logger.error("❌ Invalid identifier \(identifier.rawValue) in deleteItem, returning noSuchItem")
                completionHandler(NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier))
            } catch let apiError as APIClientError where apiError.statusCode == 400 || apiError.statusCode == 404 {
                self.logger.warning("⚠️ Item \(identifier.rawValue) returned HTTP \(apiError.statusCode) during delete, returning noSuchItem to stop retries")
                completionHandler(NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier))
            } catch {
                error.reportToSentry()
                self.logger.error("❌ Failed to delete item \(identifier.rawValue): \(error.getErrorDescription())")
                completionHandler(NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue))
            }
        }
        return Progress()
    }

    private func deletePersonalItem(rawId: String) async throws {
        if let folderId = Int(rawId) {
            self.logger.info("Deleting folder with id \(rawId)")
            if try await trashAPI.trashFolders(itemsToTrash: [FolderToTrash(id: folderId)]) {
                DeletedFolderCache.shared.markFolderAsDeleted(rawId)
                return
            }
            if try await isPersonalItemAlreadyDeleted({
                let meta = try await driveNewAPI.getFolderMetaById(id: rawId)
                return (meta.status, meta.parentId)
            }) {
                DeletedFolderCache.shared.markFolderAsDeleted(rawId)
                return
            }
            throw DeleteFileUseCaseError.trashRequestFailed
        }

        guard UUID(uuidString: rawId) != nil else {
            throw DeleteFileUseCaseError.invalidItemIdentifier
        }

        self.logger.info("Deleting file with id \(rawId)")
        if try await trashAPI.trashItemsByUuid(itemsToTrash: [ItemToTrashV2(uuid: rawId, type: .File)]) {
            return
        }
        if try await isPersonalItemAlreadyDeleted({
            let meta = try await driveNewAPI.getFileMetaByUuidV2(uuid: rawId)
            return (meta.status, meta.folderId)
        }) {
            return
        }
        throw DeleteFileUseCaseError.trashRequestFailed
    }

    private func deleteWorkspaceItem(rawId: String) async throws {
        guard UUID(uuidString: rawId) != nil else {
            throw DeleteFileUseCaseError.invalidItemIdentifier
        }

        let itemType: ItemToTrashType
        if let fileMeta = try await fetchIfPresent({ try await driveNewAPI.getFileMetaByUuid(uuid: rawId) }),
           fileMeta.uuid == rawId {
            guard fileMeta.status == "EXISTS" else { return }
            itemType = .File
        } else if let folderMeta = try await fetchIfPresent({ try await driveNewAPI.getFolderMetaByUuid(uuid: rawId) }),
                  folderMeta.uuid == rawId {
            guard folderMeta.status == "EXISTS" else { return }
            itemType = .Folder
        } else {
            return
        }

        self.logger.info("Deleting workspace \(itemType.rawValue) with id \(rawId)")
        guard try await trashAPI.trashItemsByUuid(itemsToTrash: [ItemToTrashV2(uuid: rawId, type: itemType)]) else {
            throw DeleteFileUseCaseError.trashRequestFailed
        }
    }

    private func fetchIfPresent<T>(_ fetch: () async throws -> T) async throws -> T? {
        do {
            return try await fetch()
        } catch let apiError as APIClientError where apiError.statusCode == 400 || apiError.statusCode == 404 {
            return nil
        }
    }

    private func isPersonalItemAlreadyDeleted(_ fetch: () async throws -> (status: String, parentId: Int?)) async throws -> Bool {
        do {
            let result = try await fetch()
            if result.status != "EXISTS" {
                return true
            }
            if let parentId = result.parentId, DeletedFolderCache.shared.isFolderDeleted(String(parentId)) {
                return true
            }
            return false
        } catch let apiError as APIClientError where apiError.statusCode == 404 {
            return true
        }
    }
}
