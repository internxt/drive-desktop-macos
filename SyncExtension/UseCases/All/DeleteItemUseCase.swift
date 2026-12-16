//
//  DeleteItemUseCase.swift
//  SyncExtension
//
//  Created by Robert Garcia on 26/9/23.
//

import Foundation
import FileProvider
import InternxtSwiftCore

enum DeleteItemError: Error {
    case invalidItemIdentifier
    case itemNotFound
    case trashRequestFailed

    static func isNotFound(_ error: Error) -> Bool {
        if case DeleteItemError.invalidItemIdentifier = error { return true }
        if case DeleteItemError.itemNotFound = error { return true }
        if let apiError = error as? APIClientError {
            return apiError.statusCode == 404
        }
        return false
    }

    static func isForbidden(_ error: Error) -> Bool {
        (error as? APIClientError)?.statusCode == 403
    }

    static func fileProviderError(for error: Error, identifier: NSFileProviderItemIdentifier) -> NSError {
        if isNotFound(error) {
            return NSError.fileProviderErrorForNonExistentItem(withIdentifier: identifier)
        }
        if isForbidden(error) {
            return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.cannotSynchronize.rawValue)
        }
        return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue)
    }
}

struct DeleteItemUseCase {
    private let logger = syncExtensionLogger
    private let trashAPI: TrashAPI = APIFactory.Trash
    private let identifier: NSFileProviderItemIdentifier
    private let completionHandler: (Error?) -> Void

    init(identifier: NSFileProviderItemIdentifier, completionHandler: @escaping (Error?) -> Void) {
        self.identifier = identifier
        self.completionHandler = completionHandler
    }

    public func run() -> Progress {
        Task {
            do {
                let rawId = identifier.rawValue
                if let folderId = Int(rawId) {
                    self.logger.info("Deleting folder with id \(rawId)")
                    guard try await trashAPI.trashFolders(itemsToTrash: [FolderToTrash(id: folderId)]) else {
                        throw DeleteItemError.trashRequestFailed
                    }
                    DeletedFolderCache.shared.markFolderAsDeleted(rawId)
                } else if UUID(uuidString: rawId) != nil {
                    self.logger.info("Deleting file with id \(rawId)")
                    guard try await trashAPI.trashItemsByUuid(itemsToTrash: [ItemToTrashV2(uuid: rawId, type: .File)]) else {
                        throw DeleteItemError.trashRequestFailed
                    }
                } else {
                    throw DeleteItemError.invalidItemIdentifier
                }
                self.logger.info("✅ Item with id \(rawId) deleted correctly")
                completionHandler(nil)
            } catch {
                if DeleteItemError.isNotFound(error) {
                    self.logger.warning("⚠️ Item \(identifier.rawValue) not found or invalid during delete, returning noSuchItem: \(error.getErrorDescription())")
                } else {
                    error.reportToSentry()
                    self.logger.error("❌ Failed to delete item \(identifier.rawValue): \(error.getErrorDescription())")
                }
                completionHandler(DeleteItemError.fileProviderError(for: error, identifier: identifier))
            }
        }
        return Progress()
    }
}
