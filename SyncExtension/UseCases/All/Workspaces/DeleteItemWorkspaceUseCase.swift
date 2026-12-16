//
//  DeleteItemWorkspaceUseCase.swift
//  SyncExtension
//

import Foundation
import FileProvider
import InternxtSwiftCore

struct DeleteItemWorkspaceUseCase {
    private let logger = syncExtensionWorkspaceLogger
    private let trashAPI: TrashAPI = APIFactory.TrashWorkspace
    private let driveAPI: DriveAPI = APIFactory.DriveWorkspace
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
                guard UUID(uuidString: rawId) != nil else {
                    throw DeleteItemError.invalidItemIdentifier
                }

                guard let itemType = try await resolveItemType(uuid: rawId) else {
                    throw DeleteItemError.itemNotFound
                }

                self.logger.info("Deleting workspace \(itemType.rawValue) with id \(rawId)")
                guard try await trashAPI.trashItemsByUuid(itemsToTrash: [ItemToTrashV2(uuid: rawId, type: itemType)]) else {
                    throw DeleteItemError.trashRequestFailed
                }

                self.logger.info("✅ Workspace \(itemType.rawValue) with id \(rawId) deleted correctly")
                completionHandler(nil)
            } catch {
                if DeleteItemError.isNotFound(error) {
                    self.logger.warning("⚠️ Workspace item \(identifier.rawValue) not found or invalid during delete, returning noSuchItem: \(error.getErrorDescription())")
                } else if DeleteItemError.isForbidden(error) {
                    self.logger.warning("⚠️ Workspace item \(identifier.rawValue) cannot be deleted (403 forbidden), returning cannotSynchronize: \(error.getErrorDescription())")
                } else {
                    error.reportToSentry()
                    self.logger.error("❌ Failed to delete workspace item \(identifier.rawValue): \(error.getErrorDescription())")
                }
                completionHandler(DeleteItemError.fileProviderError(for: error, identifier: identifier))
            }
        }
        return Progress()
    }

    private func resolveItemType(uuid: String) async throws -> ItemToTrashType? {
        do {
            let fileMeta = try await driveAPI.getFileMetaByUuid(uuid: uuid)
            return fileMeta.status == "EXISTS" ? .File : nil
        } catch where DeleteItemError.isNotFound(error) {}

        do {
            let folderMeta = try await driveAPI.getFolderMetaByUuid(uuid: uuid)
            return folderMeta.status == "EXISTS" ? .Folder : nil
        } catch where DeleteItemError.isNotFound(error) {
            return nil
        }
    }
}
