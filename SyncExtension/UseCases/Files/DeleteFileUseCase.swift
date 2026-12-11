//
//  DeleteFileUseCase.swift
//  SyncExtension
//
//  Created by Robert Garcia on 26/9/23.
//

import Foundation
import FileProvider
import InternxtSwiftCore



struct DeleteFileUseCase {
    let logger = syncExtensionLogger
    private let trashAPI: TrashAPI = APIFactory.Trash
    private let driveNewAPI: DriveAPI = APIFactory.DriveNew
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
                    let trashed = try await trashAPI.trashFolders(itemsToTrash: [FolderToTrash(id: folderId)])
                    guard trashed else {
                        throw TrashFolderUseCaseError.RequestNotSuccessful
                    }
                    DeletedFolderCache.shared.markFolderAsDeleted(rawId)
                    self.logger.info("✅ Folder with id \(rawId) deleted correctly")
                } else {
                    self.logger.info("Deleting file with id \(rawId)")
                    let _ = try await DriveFileService.shared.trashFile(uuid: rawId)
                    self.logger.info("✅ File with id \(rawId) deleted correctly")
                }
                completionHandler(nil)
            } catch {
                self.logger.error("❌ Failed to delete item \(identifier.rawValue): \(error.getErrorDescription())")
                completionHandler(NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue))
            }
        }
        return Progress()
    }
}
