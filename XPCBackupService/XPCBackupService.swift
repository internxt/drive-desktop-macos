//
//  XPCBackupService.swift
//  XPCBackupService
//
//  Created by Richard Ascanio on 2/8/24.
//

import Foundation
import InternxtSwiftCore

let logger = LogService.shared.createLogger(subsystem: .XPCBackups, category: "XPCBackupService")
public class XPCBackupService: NSObject, XPCBackupServiceProtocol {
    
    
    private var backupUploadService: BackupUploadService? = nil
    private var backupDownloadService: BackupDownloadService? = nil
    private var trees: [BackupTreeNode] = []
    
    private var currentBackupSessionId: UUID? = nil
    private let backupSessionLock = NSLock()
    
    private var backupUploadProgress: Progress = Progress()
    private var backupDownloadProgress: Progress = Progress()
    private var uploadOperationQueue = OperationQueue()
    private var downloadOperationQueue = OperationQueue()
    private var backupUploadStatus: BackupStatus = .Idle
    private var backupDownloadStatus: BackupStatus = .Idle
    @objc func uploadDeviceBackup(
        backupAt backupURLs: [String],
        networkAuth: String?,
        deviceId: Int,
        deviceUuid: String,
        bucketId: String,
        with reply: @escaping (_ result: String?, _ error: String?) -> Void
    ) -> Void {
        let backupRealm = SyncedNodeRepository.shared
        let sessionBackupId = UUID()
        backupSessionLock.lock()
        self.currentBackupSessionId = sessionBackupId
        backupSessionLock.unlock()

        self.trees = []
        self.uploadOperationQueue = OperationQueue()
        self.uploadOperationQueue.maxConcurrentOperationCount = 5
        logger.info("Going to backup folders: \(backupURLs)")
        BackupErrorFileQueue.shared.startNewSession()
        self.backupUploadStatus = .InProgress
        self.backupUploadProgress = Progress()
        
        PowerAssertionManager.shared.acquire(operation: "BackupUpload")
        
        Task {
            var hasReplied = false
            let replyLock = NSLock()
            let sendReply: (_ result: String?, _ error: String?) -> Void = { result, error in
                replyLock.lock()
                defer { replyLock.unlock() }
                if !hasReplied {
                    hasReplied = true
                    PowerAssertionManager.shared.release(operation: "BackupUpload")
                    reply(result, error)
                }
            }
            
            guard let networkAuth = networkAuth else {
                logger.error("Cannot get network auth")
                sendReply(nil, "Cannot get network auth")
                return
            }
            
            guard let sharedDefaults = UserDefaults(suiteName: INTERNXT_GROUP_NAME) else {
                logger.error("Cannot get sharedDefaults")
                sendReply(nil, "Cannot get sharedDefaults")
                return
            }
            

            
            guard let newAuthToken = sharedDefaults.string(forKey: ConfigLoader.AUTH_TOKEN_KEY) else{
                logger.error("Cannot get AuthToken")
                sendReply(nil, "Cannot get AuthToken")
                return
            }
            
            guard let mnemonic = sharedDefaults.string(forKey: ConfigLoader.MNEMONIC_TOKEN_KEY) else{
                logger.error("Cannot get mnemonic")
                sendReply(nil, "Cannot get mnemonic")
                return
            }

            let configLoader = ConfigLoader()
            let config = configLoader.get()
            let networkAPI = NetworkAPI(baseUrl: config.NETWORK_API_URL, basicAuthToken: networkAuth, clientName: CLIENT_NAME, clientVersion: getVersion())

            backupUploadService = BackupUploadService(
                networkFacade: NetworkFacade(mnemonic: mnemonic, networkAPI: networkAPI, reduceBandwidth: configLoader.getReduceBandwidth()),
                encryptedContentDirectory: FileManager.default.temporaryDirectory,
                deviceId: deviceId,
                bucketId: bucketId,
                newAuthToken: newAuthToken,
                deviceUuid: deviceUuid
            )
            
            
            guard let backupUploadService = self.backupUploadService else {
                logger.error("Cannot create backup upload service")
                sendReply(nil, "Cannot create backup upload service")
                return
            }

            backupUploadService.canDoBackup = true

            
            var failedNodesCount = 0
            let failureLock = NSLock()
            var totalNodesCount = backupURLs.count

            for backupURL in backupURLs {
                do {
                    let startGeneratingTreeAt = Date()
                    
                    let backupTreeGenerator = BackupTreeGenerator(
                        root: URL(fileURLWithPath: backupURL),
                        deviceId: deviceId,
                        backupUploadService: backupUploadService,
                        backupTotalProgress: self.backupUploadProgress,
                        backupRealm: backupRealm
                    )

                    let (backupTree, nodesCount) = try await backupTreeGenerator.generateTree()
                    
                    totalNodesCount += nodesCount
                    let elapsedTime = Date().timeIntervalSince(startGeneratingTreeAt)
                    logger.info("🌳 Backup tree created successfully in \(Float(elapsedTime * 1000))ms with \(nodesCount) nodes ")

                    trees.append(backupTree)
                } catch {
                    logger.error(["Unable to create backup tree for \(backupURL)", error])
                }
                
            }
            
            backupUploadProgress.totalUnitCount = Int64(totalNodesCount)
            logger.info("Total progress to backup \(totalNodesCount)")

            var hasErrorOccurred = false
            let syncGroup = DispatchGroup()

            for backupTree in trees {
                if hasErrorOccurred {
                    break
                }
                do {
                    logger.info("Adding nodes sync operations")
                    try backupTree.syncBelowNodes(withOperationQueue: self.uploadOperationQueue, syncGroup: syncGroup) { [weak self] error in
                        guard let self = self else { return }
                        
                        if let backupUploadError = error as? BackupError, backupUploadError == .storageFull {
                            logger.error("Storage is full, cannot continue with the backup.")
                            self.backupUploadStatus = .Failed
                            self.uploadOperationQueue.cancelAllOperations()
                            hasErrorOccurred = true
                            sendReply(nil, "storageFull")
                        } else {
                            logger.error("Error backing up device \(error)")
                            failureLock.lock()
                            failedNodesCount += 1
                            failureLock.unlock()
                        }
                       
                    }
                } catch {
                    logger.error("Error setting up sync operations \(error)")
                    sendReply(nil, error.localizedDescription)
                }
            }
            
            syncGroup.notify(queue: .global()) { [weak self] in
                guard let self = self else { return }
                
                self.backupSessionLock.lock()
                let isCurrentSession = (self.currentBackupSessionId == sessionBackupId)
                self.backupSessionLock.unlock()

                guard isCurrentSession else {
                    return
                }

                logger.info("Sync nodes operations completed")
                
                let successCount = totalNodesCount - failedNodesCount
                if failedNodesCount > 0 {
                    logger.warning("⚠️ BACKUP SUMMARY: Finished with ERRORS. \(successCount) nodes synced successfully, \(failedNodesCount) nodes FAILED.")
                    if self.backupUploadStatus != .Stopped {
                        self.backupUploadStatus = .Failed
                    }
                    self.trees = []
                    self.backupUploadService = nil
                    URLCache.shared.removeAllCachedResponses()
                    sendReply(nil, "Backup completed with \(failedNodesCount) errors")
                } else {
                    logger.info("✅ BACKUP SUMMARY: All \(totalNodesCount) nodes synced successfully.")
                    if self.backupUploadStatus != .Stopped {
                        self.backupUploadStatus = .Done
                    }
                    self.trees = []
                    self.backupUploadService = nil
                    URLCache.shared.removeAllCachedResponses()
                    sendReply("synced all nodes for all trees", nil)
                }
            }

            logger.info("Backups scheduled in OperationQueue")
            
           
            
            logger.info(["Backup sync status: \(backupUploadProgress.completedUnitCount) of \(backupUploadProgress.totalUnitCount) nodes synced"])

        }

    }
    
    @objc func downloadDeviceBackup(
        downloadAt downloadAtURL: String,
        networkAuth: String,
        deviceUuid: String,
        bucketId: String,
        with reply: @escaping (_ result: String?, _ error: String?) -> Void
    ) {
        runDownload(operation: "DownloadDeviceBackup", networkAuth: networkAuth, bucketId: bucketId, reply: reply) { service in
            try await service.downloadDeviceBackup(deviceUuid: deviceUuid, downloadAt: URL(fileURLWithPath: downloadAtURL))
        }
    }
    
    @objc func downloadFolderBackup(
        downloadAt downloadAtURL: String,
        networkAuth: String,
        folderId: String,
        bucketId: String,
        folderName: String,
        with reply: @escaping (_ result: String?, _ error: String?) -> Void
    ) {
        runDownload(operation: "DownloadFolderBackup", networkAuth: networkAuth, bucketId: bucketId, reply: reply) { service in
            try await service.downloadFolderBackup(folderId: folderId, downloadAtPath: URL(fileURLWithPath: downloadAtURL), folderName: folderName)
        }
    }
    
    private func runDownload(
        operation: String,
        networkAuth: String,
        bucketId: String,
        reply: @escaping (_ result: String?, _ error: String?) -> Void,
        download: @escaping (BackupDownloadService) async throws -> Void
    ) {
        PowerAssertionManager.shared.acquire(operation: operation)
        BackupErrorFileQueue.shared.startNewSession()
        self.backupDownloadStatus = .InProgress
        self.backupDownloadProgress = Progress()
        
        let configManager = BackupConfigurationManager(groupName: INTERNXT_GROUP_NAME, clientName: CLIENT_NAME)
        guard let (backupAPI, driveNewAPI, networkFacade) = configManager.setupAPIs(networkAuth: networkAuth) else {
            self.backupDownloadStatus = .Failed
            PowerAssertionManager.shared.release(operation: operation)
            reply(nil, "Setup failed")
            return
        }
        
        self.downloadOperationQueue.maxConcurrentOperationCount = 10
        let backupDownloadService = BackupDownloadService(
            downloadOperationQueue: downloadOperationQueue,
            backupAPI: backupAPI,
            driveNewAPI: driveNewAPI,
            networkFacade: networkFacade,
            encryptedContentURL: FileManager.default.temporaryDirectory,
            decrypt: Decrypt(),
            backupBucket: bucketId,
            backupDownloadProgress: backupDownloadProgress
        )
        self.backupDownloadService = backupDownloadService
        
        Task {
            var failure: Error? = nil
            do {
                try await download(backupDownloadService)
            } catch {
                failure = error
                if !backupDownloadService.isStopped {
                    logger.error(["Failed to download backup", error])
                    error.reportToSentry()
                }
            }
            
            self.downloadOperationQueue.addBarrierBlock {
                PowerAssertionManager.shared.release(operation: operation)
                if backupDownloadService.isStopped {
                    logger.info("Download stopped")
                    reply(nil, "stopped")
                } else if let failure {
                    self.backupDownloadStatus = .Failed
                    reply(nil, failure.localizedDescription)
                } else {
                    logger.info("Download operations completed")
                    self.backupDownloadStatus = .Done
                    reply(nil, nil)
                }
            }
        }
    }

    @objc func stopBackupUpload() {
        logger.debug("STOP BACKUP UPLOAD")
        PowerAssertionManager.shared.release(operation: "BackupUpload")
        backupSessionLock.lock()
        self.currentBackupSessionId = nil
        backupSessionLock.unlock()
        
        trees = []
        
        self.backupUploadStatus = .Stopped
        self.uploadOperationQueue.cancelAllOperations()
        backupUploadService?.stopSync()
    }
    
    @objc func stopBackupDownload() {
        logger.debug("STOP BACKUP DOWNLOAD")
        self.backupDownloadStatus = .Stopped
        self.backupDownloadService?.stop()
        self.downloadOperationQueue.operations
            .filter { $0 is BackupDownloadItemOperation }
            .forEach { $0.cancel() }
    }
    
    
    
    func getBackupUploadStatus(with reply: @escaping (BackupProgressUpdate?, String?) -> Void) {
        reply(BackupProgressUpdate(status: self.backupUploadStatus, progress: backupUploadProgress), nil)
    }
    
    func getBackupDownloadStatus(with reply: @escaping (BackupProgressUpdate?, String?) -> Void) {
        reply(BackupProgressUpdate(status: self.backupDownloadStatus, progress: backupDownloadProgress), nil)
    }
    
    @objc func downloadFileBackup(downloadAt downloadAtURL: String, networkAuth: String, fileId: String, bucketId: String, with reply: @escaping (String?, String?) -> Void) {
        runDownload(operation: "DownloadFileBackup", networkAuth: networkAuth, bucketId: bucketId, reply: reply) { service in
            service.backupDownloadProgress.totalUnitCount = 1
            service.downloadFile(fileId: fileId, bucketId: bucketId, downloadAt: URL(fileURLWithPath: downloadAtURL))
        }
    }
    
}
