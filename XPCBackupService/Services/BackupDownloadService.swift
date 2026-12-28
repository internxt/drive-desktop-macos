//
//  BackupDownloadService.swift
//  XPCBackupService
//
//  Created by Robert Garcia on 12/6/24.
//

import Foundation
import InternxtSwiftCore

struct BackupDownloadService {
    let downloadOperationQueue: OperationQueue
    let backupAPI: BackupAPI
    let driveNewAPI: DriveAPI
    let networkFacade: NetworkFacade
    let encryptedContentURL: URL
    let decrypt: Decrypt
    let backupBucket: String
    let backupDownloadProgress: Progress
    private let listingSemaphore = AsyncSemaphore(maxConcurrent: 8)
    var isStopped: Bool { backupDownloadProgress.isCancelled }
    
    func stop() {
        backupDownloadProgress.cancel()
    }
    
    func downloadDeviceBackup(deviceUuid: String, downloadAt: URL) async throws {
        try await downloadSubfolders(folderId: deviceUuid, downloadAtPath: downloadAt)
    }
    
    func downloadBackupFolderAtPath(folderId: String, downloadAtPath: URL) async {
        do {
            try await downloadFiles(folderId: folderId, downloadAtPath: downloadAtPath)
        } catch {
            recordListingError(at: downloadAtPath, error: error)
        }
        do {
            try await downloadSubfolders(folderId: folderId, downloadAtPath: downloadAtPath)
        } catch {
            recordListingError(at: downloadAtPath, error: error)
        }
    }
    
    private func downloadFiles(folderId: String, downloadAtPath: URL) async throws {
        let fileStream = Paginator.paginate { offset, limit -> [GetFolderFilesResultV2] in
            let files = try await listingSemaphore.run { () -> [GetFolderFilesResultV2] in
                guard !isStopped else { return [] }
                return try await backupAPI.getBackupFiles(folderUuid: folderId, offset: offset, limit: limit).files
            }
            backupDownloadProgress.addUnits(Int64(files.count))
            return files
        }

        for try await backupFile in fileStream {
            guard !isStopped else { return }

            let backupFileName = backupFile.plainName
            logger.info("📄 Filename to download \(backupFileName)")
            let fileURL = self.getURLForItem(baseURL: downloadAtPath, itemName: backupFileName, itemType: backupFile.type)
            
            if let fileId = backupFile.fileId {
                self.downloadFile(
                    fileId: fileId,
                    bucketId: backupBucket,
                    downloadAt: fileURL
                )
            } else {
                logger.info("⚠️ File \(backupFileName) has no fileId, creating empty file locally")
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
                backupDownloadProgress.completeUnit()
            }
        }
    }
    
    private func downloadSubfolders(folderId: String, downloadAtPath: URL) async throws {
        let folderStream = Paginator.paginate { offset, limit -> [GetFolderFoldersResult] in
            let folders = try await listingSemaphore.run { () -> [GetFolderFoldersResult] in
                guard !isStopped else { return [] }
                return try await backupAPI.getBackupChilds(folderUuid: folderId, offset: offset, limit: limit).folders
            }
            backupDownloadProgress.addUnits(Int64(folders.count))
            return folders
        }

        let listingError = await withTaskGroup(of: Void.self, returning: Error?.self) { group in
            do {
                for try await backupFolder in folderStream {
                    guard !isStopped else { return nil }
                    group.addTask { await downloadSubfolder(backupFolder, parentURL: downloadAtPath) }
                }
                return nil
            } catch {
                return error
            }
        }
        if let listingError {
            throw listingError
        }
    }
    
    private func downloadSubfolder(_ folder: GetFolderFoldersResult, parentURL: URL) async {
        guard !isStopped else { return }
        let folderURL = getURLForItem(baseURL: parentURL, itemName: folder.plainName ?? "")
        defer { backupDownloadProgress.completeUnit() }
        do {
            try createFolder(folderURL: folderURL, creationDate: Time.dateFromISOString(folder.createdAt) ?? Date())
        } catch {
            recordFolderError(at: folderURL, message: error.localizedDescription)
            return
        }
        logger.info("📁 Folder created at \(folderURL.path)")
        guard let folderUuid = folder.uuid else {
            recordFolderError(at: folderURL, message: "Missing folder uuid")
            return
        }
        await downloadBackupFolderAtPath(folderId: folderUuid, downloadAtPath: folderURL)
    }
    
    private func recordListingError(at folderURL: URL, error: Error) {
        guard !isStopped else { return }
        error.reportToSentry()
        recordFolderError(at: folderURL, message: error.localizedDescription)
    }
    
    private func recordFolderError(at folderURL: URL, message: String) {
        guard !isStopped else { return }
        let name = folderURL.lastPathComponent
        logger.error("❌ Failed to download backup folder at \(folderURL.path): \(message)")
        BackupErrorFileQueue.shared.append(
            filename: name,
            errorMessage: message,
            relativePath: "\(folderURL.deletingLastPathComponent().lastPathComponent)/\(name)"
        )
    }
    
    func downloadFolderBackup(folderId: String, downloadAtPath: URL,folderName: String) async throws {
        if folderName.isEmpty {
            await self.downloadBackupFolderAtPath(
                folderId: folderId,
                downloadAtPath: downloadAtPath
            )
        }else{
            let folderURL = self.getURLForItem(
                baseURL: downloadAtPath, itemName: folderName
            )
            let creationDate = Date()
            try self.createFolder(folderURL: folderURL, creationDate: creationDate)
            await self.downloadBackupFolderAtPath(
                folderId: folderId,
                downloadAtPath: folderURL
            )
        }

    }
    
    func downloadFile(fileId: String, bucketId: String, downloadAt: URL) {
        let downloadFileOperation = BackupDownloadItemOperation(
            networkFacade: self.networkFacade,
            bucketId: bucketId,
            fileId: fileId,
            encryptedContentURL: encryptedContentURL,
            downloadAt: downloadAt,
            backupDownloadProgress: self.backupDownloadProgress
        )
        self.downloadOperationQueue.addOperation(downloadFileOperation)
    }
    

    
    
    
    private func createFolder(folderURL: URL, creationDate: Date) throws {
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories:true, attributes: [.creationDate: creationDate])
    }
    
    
    
    private func getURLForItem(baseURL: URL, itemName: String, itemType: String? = nil) -> URL {
        let type: String = (itemType != nil) ? ".\(itemType!)" : ""
        
        return baseURL.appendingPathComponent("\(itemName)\(type)")
    }
    
    func decryptName(name: String, bucketId: String) throws -> String {
        return try decrypt.decrypt(base64String: name, password: DecryptUtils().getDecryptPassword(bucketId: bucketId))
    }
}
