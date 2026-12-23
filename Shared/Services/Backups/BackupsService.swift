//
//  BackupsService.swift
//  InternxtDesktop
//
//  Created by Richard Ascanio on 1/8/24.
//

import Foundation
import RealmSwift
import InternxtSwiftCore
import Combine
import AppKit


struct ItemBackup: Identifiable{
    let id = UUID()
    let itemId: String
    let device: Device
}


enum BackupError: Error {
    case cannotCreateURL
    case cannotAddFolder
    case cannotDeleteFolder
    case cannotFindFolder
    case emptyFolders
    case cannotGetMnemonic
    case cannotGetCurrentDevice
    case bucketIdIsNil
    case cannotInitializeXPCService
    case cannotCreateAuthToken
    case cannotGetDeviceId
    case folderToBackupRealmObjectNotFound
    case deviceCreatedButNotFound
    case deviceHasNoName
    case invalidDownloadURL
    case missingNetworkAuth
    case storageFull
    case downloadInProgress
}

enum BackupDevicesFetchingStatus {
    case LoadingDevices
    case Ready
    case Failed
}


class BackupsService: ObservableObject {
    private let logger = LogService.shared.createLogger(subsystem: .InternxtDesktop, category: "App")
    var currentDevice: Device? = nil
    let activityManager = ActivityManager()
    @Published var thereAreMissingFoldersToBackup = false
    
    private var userUuid: String? {
        return ConfigLoader().getUser()?.uuid
    }
    @Published var deviceResponse: Result<[Device], Error>? = nil
    @Published var foldersToBackup: [FolderToBackup] = []
    @Published var currentDeviceHasBackup = false
    private var xpcBackupService: XPCBackupServiceProtocol? = nil
    private var xpcConnection: NSXPCConnection? = nil
    @Published var selectedDevice: Device? = nil
    @Published var backupUploadProgress: Double = 0.0
    @Published var backupDownloadedItems: Int64 = 0
    @Published var backupDownloadProgress: Double = 0.0
    @Published var backupUploadStatus: BackupStatus = .Idle
    @Published var backupDownloadStatus: BackupStatus = .Idle
    @Published var deviceDownloading: Device? = nil
    @Published var devicesFetchingStatus: BackupDevicesFetchingStatus = .LoadingDevices
    @Published var backupsItemsInprogress: [ItemBackup] = []
    private var backupFoldersToBackup: [FolderToBackupRealmObject] = []
    private var backupUploadProgressTimer: AnyCancellable?
    private var backupDownloadProgressTimer: AnyCancellable?
    private var downloadSession: UUID? = nil
    private var downloadSessionItem: ItemBackup? = nil
    @Published private(set) var isStoppingDownload = false
    @Published var currentBackupState: BackupState = .active
    private let LAST_BACKUP_TIME_KEY = "INTERNXT_LAST_BACKUP_TIME_KEY"

    private func getRealm() -> Realm {
        do {
            return try Realm(configuration: Realm.Configuration(
                fileURL: ConfigLoader.realmURL,
                deleteRealmIfMigrationNeeded: true
            ))
        } catch {
            error.reportToSentry()
            fatalError("Unable to open Realm")
        }

    }

    func clean() throws {
        try self.stopBackupUpload()
        try self.stopBackupDownload()
        DispatchQueue.main.async {
            if let session = self.downloadSession {
                self.finishDownload(session: session, status: .Idle)
            }
            self.foldersToBackup = []
            self.backupUploadStatus = .Idle
            self.backupDownloadStatus = .Idle
            self.currentDeviceHasBackup = false
            self.selectedDevice = nil
            self.xpcBackupService = nil
            self.xpcConnection?.invalidate()
            self.xpcConnection = nil
            self.deviceResponse = nil
            self.devicesFetchingStatus = .LoadingDevices
            self.backupsItemsInprogress = []
        }
        print("Limpiando informacion de backups")
        let realm = getRealm()
        try realm.write {
            realm.delete(realm.objects(SyncedNode.self))
        }
    }

    @MainActor func addFolderToBackup(url: URL) throws {
        guard url.path != "/" else {
            throw BackupError.cannotAddFolder
        }

        do {
            let realm = getRealm()
            
            let folderToBackupRealmObject = FolderToBackupRealmObject(url: url, status: .selected, user: userUuid)
            try realm.write {
                realm.add(folderToBackupRealmObject)
            }
            
            self.foldersToBackup.append(FolderToBackup(folderToBackupRealmObject: folderToBackupRealmObject))
        } catch {
            error.reportToSentry()
            throw BackupError.cannotAddFolder
        }
    }

    func removeFolderToBackup(folderToBackupId: String) async throws {
       
        do {
            let realm = getRealm()

            guard let folderToBackupRealmObject = realm.object(ofType: FolderToBackupRealmObject.self, forPrimaryKey: try ObjectId(string:folderToBackupId)) else {
                throw BackupError.folderToBackupRealmObjectNotFound
            }
            
            let folderUrl = folderToBackupRealmObject.url
            
            try realm.write {
                realm.delete(folderToBackupRealmObject)
            }

            
            self.loadFoldersToBackup()
            
            try self.cleanBackupLocalData(folderUrl: folderUrl)
            //try await backupAPI.deleteBackupFolder(folderId: folderToBackupRealmObject.id, debug: true)
            
            await self.loadAllDevices()
        } catch {
            error.reportToSentry()
            throw BackupError.cannotDeleteFolder
        }
    }
    
    func restoreFolderToBackup() async {
        do {
            let realm = getRealm()
            
            try realm.write {
                let foldersToDelete = realm.objects(FolderToBackupRealmObject.self).filter { folder in
                    folder.user == self.userUuid || folder.user == nil
                }
                realm.delete(foldersToDelete)
                
                backupFoldersToBackup.forEach { realm.add($0) }
                self.loadFoldersToBackup()
            }
        } catch {
            logger.error("Error to restore folders to backup")

        }
    }
    
    func initFolderToBackup() async {
        let realm = getRealm()
        
        let allFolders = realm.objects(FolderToBackupRealmObject.self)
        let filteredFolders = allFolders.filter { folder in
            folder.user == self.userUuid || folder.user == nil
        }
        
        backupFoldersToBackup = filteredFolders.map { $0.clone() }
    }
    
    @MainActor func getFoldernames() -> [String] {
        let realm = getRealm()
        
        let allFolders = realm.objects(FolderToBackupRealmObject.self).sorted(byKeyPath: "createdAt", ascending: false)
        let foldernamesToBackup = allFolders.filter { folder in
            folder.user == self.userUuid || folder.user == nil
        }

        var array: [String] = []
        for foldername in foldernamesToBackup {
            if let url = URL(string: foldername.url) {
                array.append(url.lastPathComponent)
            }
        }

        return array
    }

    func loadFoldersToBackup() {
        let realm = getRealm()
        
        let allFolders = realm.objects(FolderToBackupRealmObject.self).sorted(byKeyPath: "createdAt", ascending: true)
        let folderToBackupRealmObjects = allFolders.filter { folder in
            folder.user == self.userUuid || folder.user == nil
        }
        
        var folderToBackupMissing = false
        var foldersToBackup: [FolderToBackup] = []
        for folderToBackupRealmObject in folderToBackupRealmObjects {
            let folderToBackup = FolderToBackup(folderToBackupRealmObject: folderToBackupRealmObject)
            if folderToBackupMissing == false {
                folderToBackupMissing = folderToBackup.folderIsMissing()
            }
                
            foldersToBackup.append(folderToBackup)
        }
        
        
        DispatchQueue.main.async {
            self.thereAreMissingFoldersToBackup = folderToBackupMissing
            self.foldersToBackup = foldersToBackup
            if self.thereAreMissingFoldersToBackup {
                self.logger.info(["Unable to locate some folders to backup"])
            }
            
            self.logger.info(["Got FoldersToBackup successfully", self.foldersToBackup])
        }
        
        
        
    }
    
    func updateFolderToBackupURL(folderId: String, newURL: URL) throws {
        guard newURL.path != "/" else {
            return
        }
        let realm = getRealm()
        let folderToBackupRealmObject = realm.object(ofType: FolderToBackupRealmObject.self,
                                                     forPrimaryKey: try ObjectId(string: folderId))
        
        guard let folderToBackupRealmObjectUnwrapped = folderToBackupRealmObject else {
            return
        }
        try realm.write{
            folderToBackupRealmObjectUnwrapped.url = newURL.absoluteString
        }
        
    }

    func loadAllDevices() async {
        
        do {
            
            DispatchQueue.main.sync{
                self.devicesFetchingStatus = .LoadingDevices
            }
            
            let currentDeviceName = ConfigLoader().getDeviceName()
            var allDevices = try await BackupsDeviceService.shared.getAllDevices(deviceName: currentDeviceName)
            
            logger.info("Got \(allDevices.count) devices successfully")
            
            if allDevices.isEmpty {
                logger.info("No backup devices found, attempting to register current device...")
                await self.addCurrentDevice()
                allDevices = (try? await BackupsDeviceService.shared.getAllDevices(deviceName: currentDeviceName)) ?? []
                logger.info("After registration attempt, got \(allDevices.count) devices")
            }
            
            let response: Result<[Device], Error> = .success(allDevices)
            
            DispatchQueue.main.async {
                self.deviceResponse = response
                let currentDevice = allDevices.first{device in
                    return device.plainName == currentDeviceName && DriveItemStatus(rawValue: device.status) == .exists
                }
                if self.selectedDevice == nil {
                    self.selectedDevice = currentDevice 
                }
                
                self.logger.info("Device updated at date is: \(self.selectedDevice?.updatedAt ?? "unknown") ")
                self.currentDevice = currentDevice
                self.devicesFetchingStatus = allDevices.isEmpty ? .Failed : .Ready
            }
        } catch {
            logger.error("Error fetching devices \(error)")
            
            DispatchQueue.main.async{
                self.devicesFetchingStatus = .Failed
                self.deviceResponse = .failure(error)
            }
            
            error.reportToSentry()
        }
    }

    func addCurrentDevice() async -> Void {
        do {
            if let currentDeviceName = ConfigLoader().getDeviceName() {
                try await BackupsDeviceService.shared.addCurrentDevice(deviceName: currentDeviceName)
                logger.info("Added current device \(currentDeviceName)")
            }
        } catch {
          
            guard let apiError = error as? APIClientError else {
                return logger.error("Error adding device \(error)")
            }
            
            if(apiError.statusCode != 409) {
                error.reportToSentry()
            }
            
            
        }
    }

    private func getCurrentDevice() async throws -> Device {
        guard let currentDevice = try await BackupsDeviceService.shared.getCurrentDevice() else {
            throw BackupError.cannotGetCurrentDevice
        }

        return currentDevice
    }

    func updateDeviceDate(device: Device) async throws {
        
        guard let deviceName = ConfigLoader.shared.getDeviceName() else {
            throw BackupError.deviceHasNoName
        }
        logger.info("Updating device \(device.id) date with name: \(deviceName) at \(Date())")
        let updatedCurrentDevice = try await BackupsDeviceService.shared.editDevice(deviceUuid: device.uuid, deviceName: deviceName )
        DispatchQueue.main.sync {
            self.currentDevice = updatedCurrentDevice
            self.selectedDevice = self.currentDevice
        }
        
    }

    func deleteBackup(deviceUuid: String?) async throws -> Bool {
        guard let deviceUuid = deviceUuid else {
            throw BackupError.cannotGetDeviceId
        }

        var foldersIds: [Int] = []

        let getFoldersResponse = try await APIFactory.getNewBackupsClient().getBackupChilds(folderUuid: "\(deviceUuid)")

        foldersIds = getFoldersResponse.folders.compactMap { result in
            return result.id
        }

        for folderId in foldersIds {
            let _ = try await APIFactory.getBackupsClient().deleteBackupFolder(folderId: folderId)
        }

        let realm = getRealm()
        try realm.write {
            let allSyncedNodes = realm.objects(SyncedNode.self)
            realm.delete(allSyncedNodes)
            let foldersToBackup = realm.objects(FolderToBackupRealmObject.self)
            realm.delete(foldersToBackup)
        }
        
        DispatchQueue.main.async {
            self.foldersToBackup = []
        }
        

        return true
    }

    private func cleanBackupLocalData(folderUrl: String) throws -> Void {
        let realm = getRealm()
        let syncedNodesToDelete = realm.objects(SyncedNode.self).filter("url BEGINSWITH[c] %@", folderUrl)
        try realm.write {
            realm.delete(syncedNodesToDelete)
        }
    }

    func getDeviceFolders(deviceId: Int) async throws -> [GetFolderFoldersResult] {
        let folders = try await BackupsDeviceService.shared.getDeviceFolders(deviceId: deviceId)
        if BackupsDeviceService.shared.currentDeviceId == deviceId {
            self.currentDeviceHasBackup = !folders.isEmpty
        }
        return folders
    }

    private func formatFolderURL(url: String) -> String {
        return url.replacingOccurrences(of: "file://", with: "")
    }

    private func propagateError(errorMessage: String) {
        logger.info("Error backing up device")

      
        let individualErrors = BackupErrorFileQueue.shared.readAndClear()

        if individualErrors.isEmpty {
            let deviceName = currentDevice?.name ?? "Backup"
            let entry = ActivityEntry(filename: deviceName, kind: .backupUpload, status: .failed, errorMessage: errorMessage)
            activityManager.saveActivityEntry(entry: entry)
        } else {
            let entries = individualErrors.map { fileError in
                ActivityEntry(filename: fileError.filename, kind: .backupUpload, status: .failed, errorMessage: fileError.error)
            }
            activityManager.saveActivityEntries(entries: entries)
            updateDeviceDateAfterPartialBackup()
        }

        DispatchQueue.main.async { [weak self] in
            self?.currentDeviceHasBackup = true
            self?.backupUploadStatus = .Failed
        }
    }

    private func updateDeviceDateAfterPartialBackup() {
        Task {
            do {
                guard let currentDevice = self.currentDevice else {
                    throw BackupError.cannotGetCurrentDevice
                }
                try await self.updateDeviceDate(device: currentDevice)
                UserDefaults.standard.set(Date(), forKey: LAST_BACKUP_TIME_KEY)
                await UsageManager.shared.updateUsage()
            } catch {
                if let apiError = error as? APIClientError {
                    logger.error("Cannot update device date after partial backup \(String(decoding: apiError.responseBody, as: UTF8.self))")
                } else {
                    logger.error("Cannot update device date after partial backup \(error)")
                }
                error.reportToSentry()
            }
        }
    }

    private func propagateDownloadErrors(fallbackFilename: String, error: String?, onSuccess: (() -> Void)? = nil) -> BackupStatus {
        let individualErrors = BackupErrorFileQueue.shared.readAndClear()

        if !individualErrors.isEmpty {
            let entries = individualErrors.map { fileError in
                ActivityEntry(
                    filename: fileError.filename,
                    kind: .backupDownload,
                    status: .failed,
                    errorMessage: fileError.error,
                    relativePath: fileError.relativePath
                )
            }
            activityManager.saveActivityEntries(entries: entries)
            return .Failed
        }
        
        if let error = error {
            let entry = ActivityEntry(
                filename: fallbackFilename,
                kind: .backupDownload,
                status: .failed,
                errorMessage: error
            )
            activityManager.saveActivityEntry(entry: entry)
            return .Failed
        }
        
        onSuccess?()
        return .Done
    }

    private func propagateUploadSuccess() {
        logger.info("Device backed up successfully, tracking backup success event")
        UserDefaults.standard.set(Date(), forKey: LAST_BACKUP_TIME_KEY)
        
        DispatchQueue.main.async { [weak self] in
            self?.backupUploadProgress = 1
            self?.currentDeviceHasBackup = true
        }
        Task {
            do {
                

                guard let currentDevice = self.currentDevice else {
                    throw BackupError.cannotGetCurrentDevice
                }
                try await self.updateDeviceDate(device: currentDevice)
                DispatchQueue.main.async {
                    self.backupUploadStatus = .Done
                }
                
                await UsageManager.shared.updateUsage()
            } catch {
                if let apiError = error as? APIClientError {
                    logger.error("Cannot update device date \(String(decoding:apiError.responseBody, as:  UTF8.self))")
                } else {
                    logger.error("Cannot update device date \(error)")
                }
                
                error.reportToSentry()
            }
        }
    }

    func startBackup(onProgress: @escaping (Double) -> Void) async throws {
        logger.info("Backup started")
        logger.info("Going to backup folders \(self.foldersToBackup)")
        
        if self.foldersToBackup.isEmpty {
            logger.error("There are no folders selected for backup, cannot start one.")
            return
        }

        DispatchQueue.main.sync {
            self.backupUploadStatus = .InProgress
            self.backupUploadProgress = 0
        }
        
        let currentDevice = try await self.getCurrentDevice()
        logger.info("Current device id \(currentDevice.id)")

        guard let bucketId = currentDevice.bucket else {
            logger.error("Bucket id is nil")
            throw BackupError.bucketIdIsNil
        }

        logger.info("Setting connection to XPCBackupService...")
        //Connection to xpc service
        let xpcBackupService = try await getXPCBackupServiceProtocol(onConnectionIssue: {
            self.logger.error("❌ XPCBackupService connection interrupted")
        })
        
        logger.info("✅ Connection to XPCBackupService stablished")
        let configLoader = ConfigLoader()
        let networkAuth = configLoader.getNetworkAuth()
    

        let urlsStrings = foldersToBackup.map { folderToBackup in folderToBackup.url.absoluteString.replacingOccurrences(of: "file://", with: "").removingPercentEncoding ?? "" }


        PowerAssertionManager.shared.acquire(operation: "BackupsServiceUpload")
        xpcBackupService.uploadDeviceBackup(backupAt: urlsStrings,networkAuth: networkAuth,deviceId: currentDevice.id, deviceUuid: currentDevice.uuid, bucketId: bucketId, with: { response, error in
            PowerAssertionManager.shared.release(operation: "BackupsServiceUpload")
            if let error = error {
                if error == "storageFull"{
                    self.showAlert()
                }else {
                    self.propagateError(errorMessage: error)
                }
            } else {
                self.propagateUploadSuccess()
            }
        })
        
        
        backupUploadProgressTimer?.cancel()
        self.backupUploadProgressTimer = Timer.publish(every: 2, on:.main, in: .common)
            .autoconnect()
            .sink(
             receiveValue: {_ in
                 self.checkBackupUploadProgress()
            })
    }
    
    func downloadBackup(device: Device, downloadAt: URL) async throws {
        logger.info("Device to download is \(device.plainName ?? "unknown") with ID \(device.id)")
        try await runDownload(
            device: device,
            downloadAt: downloadAt,
            fallbackFilename: device.plainName ?? "Backup",
            onSuccess: { self.completeBackupDownload() },
            start: { xpcBackupService, downloadAtPath, networkAuth, bucketId, reply in
                xpcBackupService.downloadDeviceBackup(
                    downloadAt: downloadAtPath,
                    networkAuth: networkAuth,
                    deviceUuid: device.uuid,
                    bucketId: bucketId,
                    with: reply
                )
            }
        )
    }
    
    func downloadFolderBackup(device: Device, downloadAt: URL, folderId: String, folderName: String? = "") async throws {
        let fallback = (folderName?.isEmpty == false) ? folderName! : (device.plainName ?? "Backup Folder")
        try await runDownload(
            device: device,
            downloadAt: downloadAt,
            item: ItemBackup(itemId: folderId, device: device),
            fallbackFilename: fallback,
            onSuccess: { self.logger.info("Backup Folder downloaded✅") },
            start: { xpcBackupService, downloadAtPath, networkAuth, bucketId, reply in
                xpcBackupService.downloadFolderBackup(
                    downloadAt: downloadAtPath,
                    networkAuth: networkAuth,
                    folderId: folderId,
                    bucketId: bucketId,
                    folderName: folderName ?? "",
                    with: reply
                )
            }
        )
    }
    
    private func runDownload(
        device: Device,
        downloadAt: URL,
        item: ItemBackup? = nil,
        fallbackFilename: String,
        onSuccess: @escaping () -> Void,
        start: @escaping (XPCBackupServiceProtocol, String, String, String, @escaping (String?, String?) -> Void) -> Void
    ) async throws {
        guard let session = await beginDownload(device: device, item: item) else {
            logger.error("A backup download is already running, cannot start another one")
            throw BackupError.downloadInProgress
        }
        
        do {
            guard let bucketId = device.bucket else {
                throw BackupError.bucketIdIsNil
            }
            guard let downloadAtPath = downloadAt.absoluteString.replacingOccurrences(of: "file://", with: "").removingPercentEncoding else {
                throw BackupError.invalidDownloadURL
            }
            guard let networkAuth = ConfigLoader().getNetworkAuth() else {
                throw BackupError.missingNetworkAuth
            }
            
            logger.info("Setting connection to XPCBackupService...")
            let xpcBackupService = try await getXPCBackupServiceProtocol(onConnectionIssue: {
                self.logger.error("❌ XPCBackupService connection interrupted")
            })
            logger.info("✅ Connection to XPCBackupService stablished")
            
            await MainActor.run {
                guard self.downloadSession == session, !self.isStoppingDownload else {
                    self.logger.info("Backup download stopped before it started")
                    self.finishDownload(session: session, status: .Idle)
                    return
                }
                
                PowerAssertionManager.shared.acquire(operation: "BackupsServiceDownload")
                start(xpcBackupService, downloadAtPath, networkAuth, bucketId) { result, error in
                    self.logger.info(["Received backup download response", result, error])
                    if error == "stopped" {
                        self.finishDownload(session: session, status: .Idle)
                        return
                    }
                    let status = self.propagateDownloadErrors(
                        fallbackFilename: fallbackFilename,
                        error: error,
                        onSuccess: onSuccess
                    )
                    self.finishDownload(session: session, status: status)
                }
                
                self.backupDownloadProgressTimer = Timer.publish(every: 2, on: .main, in: .common)
                    .autoconnect()
                    .sink { _ in
                        self.checkBackupDownloadProgress(xpcBackupService: xpcBackupService, session: session)
                    }
            }
        } catch {
            let wasStopped = await MainActor.run { () -> Bool in
                let stopping = self.isStoppingDownload
                self.finishDownload(session: session, status: stopping ? .Idle : .Failed)
                return stopping
            }
            if wasStopped {
                return
            }
            throw error
        }
    }
    
    private func beginDownload(device: Device, item: ItemBackup?) async -> UUID? {
        await MainActor.run {
            guard self.downloadSession == nil else {
                return nil
            }
            let session = UUID()
            self.downloadSession = session
            self.downloadSessionItem = item
            self.isStoppingDownload = false
            self.deviceDownloading = device
            self.backupDownloadStatus = .InProgress
            self.backupDownloadedItems = 0
            self.backupDownloadProgress = 0
            if let item {
                self.backupsItemsInprogress.append(item)
            }
            return session
        }
    }
    
    private func finishDownload(session: UUID, status: BackupStatus) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.finishDownload(session: session, status: status) }
            return
        }
        guard downloadSession == session else {
            return
        }
        backupDownloadProgressTimer?.cancel()
        PowerAssertionManager.shared.release(operation: "BackupsServiceDownload")
        if let item = downloadSessionItem {
            removeItem(item: item)
        }
        downloadSession = nil
        downloadSessionItem = nil
        isStoppingDownload = false
        backupDownloadStatus = status
    }
    
    private func endDownloadOnConnectionLoss() {
        DispatchQueue.main.async {
            guard let session = self.downloadSession else {
                return
            }
            self.logger.error("Lost connection with XPCBackupService during a backup download")
            self.finishDownload(session: session, status: self.isStoppingDownload ? .Idle : .Failed)
        }
    }
    
    func downloadFileBackup(device: Device, downloadAt: URL, fileId: String) async throws {
        try await runDownload(
            device: device,
            downloadAt: downloadAt,
            item: ItemBackup(itemId: fileId, device: device),
            fallbackFilename: downloadAt.lastPathComponent,
            onSuccess: { self.logger.info("Backup file downloaded✅") },
            start: { xpcBackupService, downloadAtPath, networkAuth, bucketId, reply in
                xpcBackupService.downloadFileBackup(
                    downloadAt: downloadAtPath,
                    networkAuth: networkAuth,
                    fileId: fileId,
                    bucketId: bucketId,
                    with: reply
                )
            }
        )
    }

    func stopBackupUpload() throws {
        logger.debug("Going to stop backup upload")
        PowerAssertionManager.shared.release(operation: "BackupsServiceUpload")
        DispatchQueue.main.async {
            self.backupUploadStatus = .Idle
        }
        
        xpcBackupService?.stopBackupUpload()
    }
    
    func stopBackupDownload() throws {
        logger.debug("Going to stop backup download")
        let stop = {
            if self.downloadSession != nil {
                self.isStoppingDownload = true
            }
            self.xpcBackupService?.stopBackupDownload()
        }
        if Thread.isMainThread {
            stop()
        } else {
            DispatchQueue.main.sync(execute: stop)
        }
    }
    
    private func getXPCBackupServiceProtocol(onConnectionIssue: @escaping () -> Void) async throws -> XPCBackupServiceProtocol {
        if let service = self.xpcBackupService {
            return service
        }

        let connectionToService = NSXPCConnection(serviceName: "com.internxt.XPCBackupService")
        connectionToService.remoteObjectInterface = NSXPCInterface(with: XPCBackupServiceProtocol.self)
        connectionToService.interruptionHandler = { [weak self, weak connectionToService] in
            appLogger.error("Connection with XPCBackupsService interrupted")
            guard let self, self.xpcConnection === connectionToService else { return }
            self.xpcBackupService = nil
            connectionToService?.invalidate()
            onConnectionIssue()
        }
        connectionToService.invalidationHandler = { [weak self, weak connectionToService] in
            appLogger.error("Connection with XPCBackupsService invalidated")
            guard let self, self.xpcConnection === connectionToService else { return }
            self.xpcBackupService = nil
            self.xpcConnection = nil
            self.endDownloadOnConnectionLoss()
            onConnectionIssue()
        }
        self.xpcConnection = connectionToService
        connectionToService.resume()

        guard let service = connectionToService.remoteObjectProxyWithErrorHandler({ [weak self, weak connectionToService] error in
            appLogger.error("XPCBackupService error: \(error.localizedDescription)")
            guard let self, self.xpcConnection === connectionToService else { return }
            self.xpcBackupService = nil
            connectionToService?.invalidate()
            onConnectionIssue()
        }) as? XPCBackupServiceProtocol else {
            throw BackupError.cannotInitializeXPCService
        }

        self.xpcBackupService = service
        return service
    }
             
    private func checkBackupUploadProgress() {
        self.logger.info("Getting progress")
        self.xpcBackupService?.getBackupUploadStatus{backupStatusUpdate, error in
            
            guard let backupStatus = backupStatusUpdate else {
                return
            }
            
            self.logger.info(["Backup status update received", backupStatus.totalSyncs, backupStatus.status])
            
            DispatchQueue.main.async {
                self.backupUploadStatus = backupStatus.status
                if backupStatus.totalSyncs > 0 {
                    self.backupUploadProgress = backupStatus.progress
                }
                self.logger.info(["Backup upload is in \(backupStatus.status) status, \(backupStatus.completedSyncs) of \(backupStatus.totalSyncs) nodes synced, \(self.backupUploadProgress * 100)% synced"])
            }
            
            if(backupStatus.status == .Done || backupStatus.status == .Failed || backupStatus.status == .Stopped) {
                PowerAssertionManager.shared.release(operation: "BackupsServiceUpload")
                self.backupUploadProgressTimer?.cancel()
            }
        }
    }
    
    private func checkBackupDownloadProgress(xpcBackupService: XPCBackupServiceProtocol, session: UUID) {
        xpcBackupService.getBackupDownloadStatus { backupStatusUpdate, error in
            guard let backupStatusUpdate else {
                return
            }
            
            DispatchQueue.main.async {
                guard self.downloadSession == session else {
                    return
                }
                self.backupDownloadedItems = backupStatusUpdate.completedSyncs
                self.backupDownloadProgress = backupStatusUpdate.progress
                self.logger.info("Backup download is in \(backupStatusUpdate.status) status, \(backupStatusUpdate.completedSyncs) items downloaded")
            }
        }
    }
    
    private func completeBackupDownload() {
        self.backupDownloadProgressTimer?.cancel()
        Task {
            guard let deviceDownloading = self.deviceDownloading else {
                return
            }
            let activityEntry = ActivityEntry(filename: "Backup — “\(deviceDownloading.plainName ?? String(deviceDownloading.id))”", kind: .backupDownload, status: .finished)
            self.activityManager.saveActivityEntry(entry: activityEntry)
        }
        
    }
    
    private func removeItem(item: ItemBackup){
        if let index = backupsItemsInprogress.firstIndex(where: { $0.id == item.id }) {
            backupsItemsInprogress.remove(at: index)
        }
    }
    
    private func showAlert() {
        DistributedNotificationCenter.default().postNotificationName(
            .storageFull,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    @MainActor
    func fetchBackupStatus() async {
        self.currentBackupState = FeaturesService.shared.backupState
        
        if !FeaturesService.shared.backupEnabled {
            removeScheduledBackup()
        }
    }
    
    private func removeScheduledBackup() {
        UserDefaults.standard.removeObject(forKey: LAST_BACKUP_TIME_KEY)
        UserDefaults.standard.removeObject(forKey: "INTERNXT_NEXT_SCHEDULED_BACKUP_KEY")
    }
}



class FolderToBackup {
    var name: String
    var type: String
    var id: String
    let url: URL
    let status: FolderToBackupStatus
    let createdAt: Date
    let user: String?
    
    
    init(folderToBackupRealmObject: FolderToBackupRealmObject) {
        self.id = folderToBackupRealmObject.id
        self.url = URL(fileURLWithPath: folderToBackupRealmObject.url.removingPercentEncoding?.replacingOccurrences(of: "file://", with: "") ?? "")
        self.status = folderToBackupRealmObject.status
        self.createdAt = folderToBackupRealmObject.createdAt
        self.user = folderToBackupRealmObject.user
        self.name = self.url.lastPathComponent.removingPercentEncoding ?? "Unknown folder"
        self.type = (self.name as NSString).pathExtension
    }
    
    init(id: String, url: URL, status: FolderToBackupStatus, createdAt: Date, user: String? = nil) {
        self.id = id
        self.url = url
        self.status = status
        self.createdAt = createdAt
        self.user = user
        self.name = self.url.lastPathComponent.removingPercentEncoding ?? "Unknown folder"
        self.type = (self.name as NSString).pathExtension
    }
    
    
    
    
    func folderIsMissing() -> Bool {
        var isDirectory: ObjCBool = true
        return !FileManager.default.fileExists(atPath: self.url.path, isDirectory: &isDirectory)
    }
}


class FolderToBackupRealmObject: Object {
    @Persisted(primaryKey: true) var _id: ObjectId
    @Persisted var url: String
    @Persisted var status: FolderToBackupStatus
    @Persisted var createdAt: Date
    @Persisted var user: String?

    convenience init(
        url: URL,
        status: FolderToBackupStatus,
        user: String? = nil
    ) {
        self.init()
        self.url = url.absoluteString
        self.createdAt = Date()
        self.status = status
        self.user = user
    }
}

extension FolderToBackupRealmObject {
    func clone() -> FolderToBackupRealmObject {
        let clonedObject = FolderToBackupRealmObject()
        clonedObject.url = self.url
        clonedObject.status = self.status
        clonedObject.createdAt = self.createdAt
        clonedObject.user = self.user
        return clonedObject
    }
}

extension FolderToBackupRealmObject: Identifiable {
    var id: String {
        return _id.stringValue
    }
}

enum FolderToBackupStatus: String, PersistableEnum {
    case hasIssues
    case selected
    case inProgress
}
