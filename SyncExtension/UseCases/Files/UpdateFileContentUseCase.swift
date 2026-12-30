//
//  UpdateFileContentUseCase.swift
//  SyncExtension
//
//  Created by Robert Garcia on 14/11/23.
//


import Foundation
import FileProvider
import InternxtSwiftCore
import RealmSwift

enum UpdateFileContentUseCaseError: Error {
    case InvalidParentId
    case CannotOpenInputStream
    case MissingDocumentSize
}


struct UpdateFileContentUseCase {
    let logger = syncExtensionLogger
    private let cryptoUtils = CryptoUtils()
    private let encrypt: Encrypt = Encrypt()
    private let item: NSFileProviderItem
    private let encryptedFileDestination: URL
    private let fileContent: URL
    private let networkFacade: NetworkFacade
    private let completionHandler: (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    private let driveNewAPI = APIFactory.DriveNew
    private let config = ConfigLoader().get()
    private let user: DriveUser
    private let activityManager: ActivityManager
    private let relativePath: String?
    private let trackId = UUID().uuidString
    private let progress: Progress
    private let fileUuid: String
    init(
        networkFacade: NetworkFacade,
        user: DriveUser,
        activityManager: ActivityManager,
        item: NSFileProviderItem,
        fileUuid: String,
        url: URL,
        encryptedFileDestination: URL,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void,
        progress: Progress,
        relativePath: String? = nil
    ) {
        self.item = item
        self.fileContent = url
        self.encryptedFileDestination = encryptedFileDestination
        self.completionHandler = completionHandler
        self.networkFacade = networkFacade
        self.user = user
        self.activityManager = activityManager
        self.progress = progress
        self.fileUuid = fileUuid
        self.relativePath = relativePath
    }
    
    private func getParentId() -> String {
        return item.parentItemIdentifier == .rootContainer ? String(user.root_folder_id) : item.parentItemIdentifier.rawValue
    }
    public func run() -> Progress {
        self.logger.info("Updating file")
        let inProgressId = ObjectId.generate()
        activityManager.saveActivityEntry(
            entry: ActivityEntry(
                _id: inProgressId,
                filename: item.filename,
                kind: .upload,
                status: .inProgress,
                relativePath: self.relativePath
            )
        )
        Task {
            do {
                var isPackage = FileProviderItem.isPackage(filename: item.filename)

                if !isPackage, let resourceValues = try? fileContent.resourceValues(forKeys: [.isPackageKey]) {
                    isPackage = resourceValues.isPackage == true
                }

                if isPackage {
                    self.logger.info("📦 Starting package update for file \(item.filename)")
                    let folderMeta = try await driveNewAPI.getFolderMetaById(id: self.fileUuid)

                    let folderUuid = folderMeta.uuid

                    let packageService = PackageUploadService(
                        networkFacade: networkFacade,
                        user: user,
                        encryptedFileDestination: encryptedFileDestination
                    )
                    try await packageService.uploadDirectoryIteratively(
                        localURL: fileContent,
                        parentFolderUuid: folderUuid
                    )

                    let parentIsRootFolder = folderMeta.parentId == nil || folderMeta.parentId == user.root_folder_id
                    let fileProviderItem = FileProviderItem(
                        identifier: item.itemIdentifier,
                        filename: item.filename,
                        parentId: parentIsRootFolder ? .rootContainer : item.parentItemIdentifier,
                        createdAt: Time.dateFromISOString(folderMeta.createdAt) ?? Date(),
                        updatedAt: Time.dateFromISOString(folderMeta.updatedAt) ?? Date(),
                        itemExtension: (item.filename as NSString).pathExtension,
                        itemType: .file,
                        size: 0
                    )

                    activityManager.updateActivityEntryStatus(
                        id: inProgressId,
                        filename: item.filename,
                        kind: .upload,
                        status: .finished,
                        relativePath: self.relativePath
                    )
                    completionHandler(fileProviderItem, [], false, nil)
                    self.logger.info("✅ Updated package content correctly with identifier \(self.fileUuid)")
                    return
                }
               
                guard let inputStream = InputStream(url: fileContent) else {
                    throw UploadFileUseCaseError.CannotOpenInputStream
                }
                
                guard let size = item.documentSize else {
                    throw UploadFileUseCaseError.MissingDocumentSize
                }
                
                guard let sizeInt = size?.intValue else {
                    throw UploadFileUseCaseError.MissingDocumentSize
                }
                
                
                let filename = (item.filename as NSString)
                self.logger.info("Starting upload for file \(filename)")
                self.logger.info("Parent id: \(item.parentItemIdentifier.rawValue)")
                
                var uploadFileId: String? = nil
                var uploadSize: Int = sizeInt
                
                if sizeInt > 0 {
                    let result = try await networkFacade.uploadFile(
                        input: inputStream,
                        encryptedOutput: encryptedFileDestination,
                        fileSize: sizeInt,
                        bucketId: user.bucket,
                        progressHandler:{ completedProgress in
                            progress.completedUnitCount = Int64(completedProgress * 100)
                        }
                    )
                    
                    uploadFileId = result.id
                    uploadSize = result.size
                    
                    self.logger.info("Upload completed with id \(result.id)")
                } else {
                    self.logger.info("⚠️ Skipping network upload for empty file: \(filename)")
                    progress.completedUnitCount = 100
                }
               
                let parentIdIsRootFolder = FileProviderItem.parentIdIsRootFolder(identifier: item.parentItemIdentifier)
                
                
                self.logger.info("Getting file meta with UUID: \(self.fileUuid)")
                let existingFile = try await driveNewAPI.getFileMetaByUuidV2(uuid: fileUuid)
                            
                
                _ = try await driveNewAPI.replaceFileId(fileUuid: existingFile.uuid, newFileId: uploadFileId, newSize: uploadSize)
                
                let fileProviderItem = FileProviderItem(
                    identifier: NSFileProviderItemIdentifier(rawValue: String(existingFile.uuid)),
                    filename: item.filename,
                    parentId: parentIdIsRootFolder ? .rootContainer : item.parentItemIdentifier,
                    createdAt: Time.dateFromISOString(existingFile.createdAt) ?? Date(),
                    updatedAt: Time.dateFromISOString(existingFile.updatedAt) ?? Date(),
                    itemExtension: existingFile.type,
                    itemType: .file,
                    size: uploadSize
                )
                                
                activityManager.updateActivityEntryStatus(
                    id: inProgressId,
                    filename: item.filename,
                    kind: .upload,
                    status: .finished,
                    relativePath: self.relativePath
                )
                completionHandler(fileProviderItem, [], false, nil )
                
                self.logger.info("✅ Updated file content correctly with identifier \(fileUuid)")
                
                
                
            } catch {
                activityManager.updateActivityEntryStatus(
                    id: inProgressId,
                    filename: item.filename,
                    kind: .upload,
                    status: .failed,
                    errorMessage: error.getErrorDescription(),
                    relativePath: self.relativePath
                )
                error.reportToSentry()
                self.logger.error("❌ Failed to update file content: \(error.getErrorDescription())")
                completionHandler(nil, [], false, error.toFileProviderError())
            }
        }
        
        return progress
    }
}

