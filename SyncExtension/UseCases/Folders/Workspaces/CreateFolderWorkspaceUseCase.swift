//
//  CreateFolderWorkspaceUseCase.swift
//  SyncExtension
//
//  Created by Patricio Tovar on 8/11/24.
//

import Foundation
import FileProvider
import InternxtSwiftCore

struct CreateFolderWorkspaceUseCase {
    let logger = syncExtensionWorkspaceLogger
    let driveNewAPI = APIFactory.DriveWorkspace
    let itemTemplate: NSFileProviderItem
    let completionHandler: (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    let user: DriveUser
    let workspace: [AvailableWorkspace]
    init(user: DriveUser, itemTemplate: NSFileProviderItem,workspace:[AvailableWorkspace] ,completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) {
        self.itemTemplate = itemTemplate
        self.user = user
        self.completionHandler = completionHandler
        self.workspace = workspace
    }
    
    
    func run() -> Progress {
        Task {
            guard let activeWorkspace = workspace.first else {
                self.logger.error("Workspace array is empty, cannot proceed with item access.")
                completionHandler(
                    nil,
                    [],
                    false,
                    NSError(
                        domain: NSFileProviderErrorDomain,
                        code: NSFileProviderError.cannotSynchronize.rawValue,
                        userInfo: [NSLocalizedDescriptionKey: "Workspace is not configured"]
                    )
                )
                return
            }

            let workspaceId = activeWorkspace.workspaceUser.workspaceId
            let rootFolderUuid = activeWorkspace.workspaceUser.rootFolderId
            let parentFolderUuid = itemTemplate.parentItemIdentifier == .rootContainer  ? rootFolderUuid : itemTemplate.parentItemIdentifier.rawValue
            
            do {
                let filename = itemTemplate.filename as NSString
                self.logger.info("✅ Parent Folder id to create: \(parentFolderUuid)")

                let createdFolder = try await driveNewAPI.createFolderWorkspace(parentFolderUuid: parentFolderUuid, folderName: filename.deletingPathExtension, workspaceUuid: workspaceId,debug: true)
                completionHandler(FileProviderItem(
                    identifier: NSFileProviderItemIdentifier(rawValue: createdFolder.uuid),
                    filename: createdFolder.plainName,
                    parentId: itemTemplate.parentItemIdentifier,
                    createdAt: Time.dateFromISOString(createdFolder.createdAt) ?? Date(),
                    updatedAt: Time.dateFromISOString(createdFolder.updatedAt) ?? Date(),
                    itemExtension: nil,
                    itemType: .folder
                ), [], false, nil)
                
                self.logger.info("✅ Folder created successfully: \(createdFolder.uuid)")
            } catch {
                
                if let apiClientError = error as? APIClientError, apiClientError.statusCode == 409 {
                    // Handle duplicated folder error
                    do {
                        let folderResult = try await driveNewAPI.getFolderExistencesInFolder(folderParentUuid: parentFolderUuid, folderName: itemTemplate.filename)

                        
                        if let folder = folderResult.existentFolders.first(where: {
                            $0.plainName == itemTemplate.filename &&
                            DriveItemStatus(rawValue: $0.status) == .exists &&
                            !$0.uuid.isEmpty
                        }) {
                            completionHandler(FileProviderItem(
                                identifier: NSFileProviderItemIdentifier(rawValue: folder.uuid),
                                filename: folder.plainName ?? itemTemplate.filename,
                                parentId: itemTemplate.parentItemIdentifier,
                                createdAt: Time.dateFromISOString(folder.createdAt) ?? Date(),
                                updatedAt: Time.dateFromISOString(folder.updatedAt) ?? Date(),
                                itemExtension: nil,
                                itemType: .folder
                            ), [], false, nil)
                        } else if let collidingFolder = folderResult.existentFolders.first(where: {
                            $0.plainName?.caseInsensitiveCompare(itemTemplate.filename) == .orderedSame &&
                            DriveItemStatus(rawValue: $0.status) == .exists &&
                            !$0.uuid.isEmpty
                        }) {
                            let existingItem = FileProviderItem(
                                identifier: NSFileProviderItemIdentifier(rawValue: collidingFolder.uuid),
                                filename: collidingFolder.plainName ?? itemTemplate.filename,
                                parentId: itemTemplate.parentItemIdentifier,
                                createdAt: Time.dateFromISOString(collidingFolder.createdAt) ?? Date(),
                                updatedAt: Time.dateFromISOString(collidingFolder.updatedAt) ?? Date(),
                                itemExtension: nil,
                                itemType: .folder
                            )
                            self.logger.warning("⚠️ Workspace folder 409 case-insensitive collision for '\(itemTemplate.filename)' with existing '\(existingItem.filename)'")
                            completionHandler(nil, [], false, NSError.fileProviderErrorForCollision(with: existingItem))
                        } else {
                            self.logger.error("❌ Workspace folder 409 conflict for '\(itemTemplate.filename)' but no active matching folder was found (existentFolders: \(folderResult.existentFolders.count))")
                            completionHandler(
                                nil,
                                [],
                                false,
                                NSError(
                                    domain: NSFileProviderErrorDomain,
                                    code: NSFileProviderError.cannotSynchronize.rawValue,
                                    userInfo: [NSLocalizedDescriptionKey: "Folder already exists on server but could not be resolved"]
                                )
                            )
                        }
                        
                    } catch {
                        self.logger.error("❌ Failed to get folder: \(error.getErrorDescription())")
                        completionHandler(nil, [], false, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue))
                    }
                }else {
                    error.reportToSentry()
                    self.logger.error("❌ Failed to create folder: \(error.getErrorDescription())")
                    completionHandler(nil, [], false, NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue))
                }
            }
        }
        
        return Progress()
    }
}
