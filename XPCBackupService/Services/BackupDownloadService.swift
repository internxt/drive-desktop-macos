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
    private let stopFlag = StopFlag()
    
    var isStopped: Bool { stopFlag.isStopped }
    
    func stop() {
        stopFlag.stop()
    }
    
    func downloadDeviceBackup(deviceUuid: String, downloadAt: URL) async throws {
        let deviceBackupFolders = try await backupAPI.getBackupChilds(folderUuid: deviceUuid)
        backupDownloadProgress.totalUnitCount += Int64(deviceBackupFolders.folders.count)
        for deviceBackupFolder in deviceBackupFolders.folders {
            guard !isStopped else { return }
            let backupFolderName = deviceBackupFolder.plainName ?? ""
            let backupFolderURL = self.getURLForItem(baseURL: downloadAt, itemName: backupFolderName)
            let creationDate = Time.dateFromISOString(deviceBackupFolder.createdAt) ?? Date()
            try self.createFolder(folderURL: backupFolderURL, creationDate: creationDate)
            backupDownloadProgress.completedUnitCount += 1
            guard let deviceBackupFolderUuid = deviceBackupFolder.uuid else {
                logger.error("❌ Failed to download backup folder cannot get folderUuid from \(backupFolderName)")
                return
            }
            try await self.downloadBackupFolderAtPath(
                folderId: deviceBackupFolderUuid,
                downloadAtPath: backupFolderURL
            )
        }
    }
    
    func downloadBackupFolderAtPath(folderId: String, downloadAtPath: URL) async throws {
      
        let folderStream = Paginator.paginate { offset, limit in
            let response = try await backupAPI.getBackupChilds(folderUuid: folderId, offset: offset, limit: limit)
            return response.folders
        }

        for try await backupFolder in folderStream {
            guard !isStopped else { return }
            backupDownloadProgress.totalUnitCount += 1

            let backupFolderName = backupFolder.plainName ?? ""
            let folderURL = self.getURLForItem(baseURL: downloadAtPath, itemName: backupFolderName)
            let creationDate = Time.dateFromISOString(backupFolder.createdAt) ?? Date()
            try self.createFolder(folderURL: folderURL, creationDate: creationDate)
            logger.info("📁 Folder created at \(folderURL.path)")
            Task {
                do {
                    
                    guard let folderUuid = backupFolder.uuid else {
                        logger.error("❌ Failed to download backup folder cannot get folderUuid from \(backupFolderName)")
                        return
                    }
                    try await self.downloadBackupFolderAtPath(folderId: folderUuid, downloadAtPath: folderURL)
                } catch {
                    logger.error("❌ Failed to download backup folder \(backupFolderName) at \(downloadAtPath.path): \(error.localizedDescription)")
                }
            }
        }

        let fileStream = Paginator.paginate { offset, limit in
            let response = try await backupAPI.getBackupFiles(folderUuid: folderId, offset: offset, limit: limit)
            return response.files
        }

        for try await backupFile in fileStream {
            guard !isStopped else { return }
            backupDownloadProgress.totalUnitCount += 1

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
                backupDownloadProgress.completedUnitCount += 1
            }
        }
    }
    
    func downloadFolderBackup(folderId: String, downloadAtPath: URL,folderName: String) async throws {
        if folderName.isEmpty {
            try await self.downloadBackupFolderAtPath(
                folderId: folderId,
                downloadAtPath: downloadAtPath
            )
        }else{
            let folderURL = self.getURLForItem(
                baseURL: downloadAtPath, itemName: folderName
            )
            let creationDate = Date()
            try self.createFolder(folderURL: folderURL, creationDate: creationDate)
            try await self.downloadBackupFolderAtPath(
                folderId: folderId,
                downloadAtPath: folderURL
            )
        }

    }
    
    func downloadFile(fileId: String, bucketId: String, downloadAt: URL) {
        guard !isStopped else { return }
        let downloadFileOperation = BackupDownloadItemOperation(
            networkFacade: self.networkFacade,
            bucketId: bucketId,
            fileId: fileId,
            encryptedContentURL: encryptedContentURL,
            downloadAt: downloadAt,
            backupDownloadProgress: self.backupDownloadProgress
        )
        self.downloadOperationQueue.addOperation(downloadFileOperation)
        if isStopped {
            downloadFileOperation.cancel()
        }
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

private final class StopFlag {
    private let lock = NSLock()
    private var stopped = false
    
    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
    
    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
}
