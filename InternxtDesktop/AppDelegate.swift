//
//  AppDelegate.swift
//  InternxtDesktop
//
//  Created by Robert Garcia on 30/7/23.
//

import Foundation

import Cocoa
import SwiftUI
import FileProvider
import InternxtSwiftCore
import Combine
import Sparkle
import PushKit
import UserNotifications


extension AppDelegate: NSPopoverDelegate {
    func popoverWillShow(_ notification: Notification) {
        globalUIManager.setWidgetIsOpen(true)
    }
    
    func popoverWillClose(_ notification: Notification) {
        globalUIManager.setWidgetIsOpen(false)
    }
}

class AppDelegate: NSObject, NSApplicationDelegate , PKPushRegistryDelegate {
    let logger = LogService.shared.createLogger(subsystem: .InternxtDesktop, category: "App")
    let config = ConfigLoader()
    private let updaterController = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    private let DEVICE_TYPE = "macos"
    var pushRegistry: PKPushRegistry!
    
    // Managers
    var windowsManager: WindowsManager! = nil
    var domainManager = FileProviderDomainManager()
    let authManager = AuthManager()
    let usageManager = UsageManager()
    let activityManager = ActivityManager()
    var globalUIManager = GlobalUIManager()
    let backupsService = BackupsService()
    let settingsManager = SettingsTabManager()
    var scheduledManager: ScheduledBackupManager!
    let antivirusManager = AntivirusManager()
    let cleanerService = CleanerService()
    @MainActor let mailBridgeService = MailBridgeService()
    @MainActor let vpnService = VPNService()
    let notificationsManager = NotificationsManager.shared
    let issuesManager = IssuesManager()
    let networkMonitor = NetworkConnectivityMonitor()
    var popover: NSPopover?
    var statusBarItem: NSStatusItem?
    
    var listenToLoggedIn: AnyCancellable?
    var refreshTokensTimer: AnyCancellable?
    var notificationsTimer: AnyCancellable?
    var vpnMenuBarIndicator: VPNMenuBarIndicator?
    let fileSizeLimitState = FileSizeLimitState()
    let emptyFileLimitState = EmptyFileLimitState()
    let storageFullState = StorageFullState()
    let updateRequiredState = UpdateRequiredState()
    private var backupAlertsCoordinator: BackupAlertsCoordinator!
    var usageUpdateDebouncer = Debouncer(delay: 15.0)
    private var driveNewAPI: DriveAPI { APIFactory.DriveNew }
    private let notificationsPollingInterval: TimeInterval = 30 * 60
    
    var isPreview: Bool {
        return ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }
    
    override init() {
        super.init()
        self.scheduledManager = ScheduledBackupManager(backupsService: backupsService)
        self.requestNotificationsPermissions()
    }
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        logger.info("App starting")
        logSystemInformation()
      
                
        NotificationCenter.default.addObserver(self,
        selector: #selector(handleUserLogout),
        name: .userDidLogout,
        object: nil)

        APIClient.onUnauthorized = {
            DispatchQueue.main.async {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    NotificationCenter.default.post(
                        name: .userDidLogout,
                        object: nil,
                        userInfo: [SIGN_OUT_REASON_USER_INFO_KEY: SignOutReason.sessionExpired]
                    )
                }
            }
        }

        APIClient.onUpdateRequired = {
            DispatchQueue.main.async {
                UpdateEnforcementManager.shared.triggerEnforcement(reason: "CLIENT_VERSION_UNSUPPORTED received in main app")
            }
        }

        NotificationCenter.default.addObserver(
            forName: .updateRequiredNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleMandatoryUpdateRequired()
        }

        NotificationCenter.default.addObserver(
            forName: .updateRequiredClearedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleMandatoryUpdateCleared()
        }

        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(NOTIFICATION_UNAUTHORIZED),
            object: nil,
            queue: .main
        ) { _ in
            NotificationCenter.default.post(
                name: .userDidLogout,
                object: nil,
                userInfo: [SIGN_OUT_REASON_USER_INFO_KEY: SignOutReason.sessionExpired]
            )
        }

       
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(NOTIFICATION_FILE_SIZE_EXCEEDED),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            self?.backupAlertsCoordinator?.handleFileSizeExceeded(notification)
        }

        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(NOTIFICATION_EMPTY_FILE_LIMIT),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.backupAlertsCoordinator?.handleEmptyFileLimitReached()
        }

        DistributedNotificationCenter.default().addObserver(
            forName: .storageFull,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.backupAlertsCoordinator?.handleStorageFullReached()
        }

        checkVolumeAndEjectIfNeeded()
        
        self.windowsManager = WindowsManager(
            initialWindows: defaultWindows(settingsManager: settingsManager, authManager: authManager, usageManager: usageManager, backupsService: backupsService, scheduleManager: scheduledManager, antivirusManager: antivirusManager, cleanerService: cleanerService, mailBridgeService: mailBridgeService, vpnService: vpnService, issuesManager: issuesManager, updater: updaterController.updater, closeSendFeedbackWindow: closeSendFeedbackWindow, finishOrSkipOnboarding: self.finishOrSkipOnboarding, fileSizeLimitState: fileSizeLimitState, emptyFileLimitState: emptyFileLimitState, storageFullState: storageFullState, updateRequiredState: updateRequiredState),
            onWindowClose: receiveOnWindowClose
        )
        self.windowsManager.loadInitialWindows()
        self.notificationsManager.onOpenIssues = { [weak self] in
            self?.openIssuesWindow()
        }
        self.issuesManager.onNewFailedUploads = { [weak self] _ in
            guard let self, self.authManager.isLoggedIn else { return }
            let totalFailedUploads = self.issuesManager.failedUploadCount
            Task { @MainActor in
                await self.notificationsManager.notifyFailedUploadsIfAllowed(count: totalFailedUploads)
            }
        }
        self.issuesManager.startObserving()
        self.networkMonitor.start()
        self.vpnService.start()

        if UpdateEnforcementManager.shared.isBlocked {
            self.handleMandatoryUpdateRequired()
        }

        self.backupAlertsCoordinator = BackupAlertsCoordinator(
            fileSizeLimitState: fileSizeLimitState,
            emptyFileLimitState: emptyFileLimitState,
            storageFullState: storageFullState,
            windowsManager: windowsManager
        )

        
        
        self.activityManager.observeLatestActivityEntries()
        
        // Load the config, or die with a fatalError
        config.load()
        _ = config.getVPNConfiguration()
        
        Task {
            await UpdateEnforcementManager.shared.checkCompatibility()
        }
        UpdateEnforcementManager.shared.startPeriodicCompatibilityCheck()
        
        if(isPreview) {
            // Running in preview mode
            self.initPreviewMode()
            logger.info("Preview mode did start succesfully")
            return
        }
        
        self.listenToLoggedIn = authManager.$isLoggedIn.sink(receiveValue: {isLoggedIn in
            if(isLoggedIn) {
                self.logger.info("User is logged in, starting session")
                self.globalUIManager.setAppStatus(.loading)
                self.loginSuccess()
            } else {
                let reason = self.authManager.lastSignOutReason ?? (self.config.isSessionExpired() ? .sessionExpired : nil)
                self.destroyWidget()
                self.logger.info("User is logged out, closing session (reason: \(reason?.rawValue ?? "none"))")
                self.refreshTokensTimer?.cancel()
                self.globalUIManager.setAppStatus(.loading)
                
                self.logoutSuccess(reason: reason)
                if reason != .sessionExpired {
                    do {
                        try self.activityManager.clean()
                    } catch {
                        error.reportToSentry()
                    }
                }
            }
            
        })
        if ConfigLoader.isDevMode == false && self.updaterController.updater.canCheckForUpdates == true {
            self.updaterController.updater.checkForUpdatesInBackground()
        }
        
        logger.info("App did start successfully")
        pushRegistry = PKPushRegistry(queue: nil)
        pushRegistry.delegate = self
        pushRegistry.desiredPushTypes = [.fileProvider]
        
    }
    
    
    @objc func handleUserLogout(_ notification: Notification) {
        let reason = (notification.userInfo?[SIGN_OUT_REASON_USER_INFO_KEY] as? SignOutReason) ?? .sessionExpired
        self.logger.info("🔴 User logout triggered (reason: \(reason.rawValue))")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if reason == .sessionExpired && !self.authManager.isLoggedIn {
                if self.authManager.lastSignOutReason == .userInitiated {
                    self.logger.info("ℹ️ Ignoring late sessionExpired notification after manual logout")
                    return
                }
                if self.config.isSessionExpired() {
                    self.logger.info("ℹ️ Session expiration already handled, surfacing auth window")
                    self.openAuthWindow()
                    return
                }
            }
            do {
                try self.authManager.signOut(reason: reason)
                self.logger.info("✅ Successfully signed out user from main app (reason: \(reason.rawValue))")
            } catch {
                self.logger.error("❌ Failed to sign out user in main app: \(error)")
                error.reportToSentry()
            }
        }
        
    }
    
    
    func pushRegistry(
        _ registry: PKPushRegistry,
        didUpdate credentials: PKPushCredentials,
        for type: PKPushType
    ){
        logger.info("📍 Got Device token for push notifications from AppDelegate")
        let deviceToken = credentials.token

        
        
        guard let newAuthToken = config.getAuthToken() else{
            logger.error("Cannot get AuthToken")
            return
        }
        let deviceTokenString = deviceToken.map { String(format: "%02.2hhx", $0) }.joined()
        
        Task {
            do {
                let result = try await driveNewAPI.registerPushDeviceToken(currentAuthToken: newAuthToken, deviceToken: deviceTokenString, type: DEVICE_TYPE)
                logger.info(["📍 Push device token \(deviceTokenString) registered", result])
                
            }catch{
                error.reportToSentry()
            }
        }
    }
    
    func pushRegistry(
        _ registry: PKPushRegistry,
        didReceiveIncomingPushWith payload: PKPushPayload,
        for type: PKPushType,
        completion: @escaping () -> Void
    ) {
        guard type == .fileProvider else {
            completion()
            return
        }
        
        guard let customKeys = payload.dictionaryPayload["customKeys"] as? [String: Any],
              let event = customKeys["event"] as? String else {
            enumerateAllDomains()
            completion()
            return
        }
        
        Task {
            switch event {
            case "WORKSPACE_JOINED":
                self.logger.info("Workspace Joined Event Received")
                workspaceJoined()
            case "WORKSPACE_LEFT":
                self.logger.info("Workspace LEFT Event Received")
                await workspaceLeft()
            default:
                self.logger.info("Update Info Event Received")
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { await FeaturesService.shared.fetchFeaturesStatus() }
                    group.addTask { await self.usageManager.updateUsage() }
                    group.addTask { await self.antivirusManager.fetchAntivirusStatus() }
                    group.addTask { await self.backupsService.fetchBackupStatus()}
                    
                }
            }
            completion()
        }
    }
    
    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first {
            if url.host == "session-expired" {
                self.logger.info("🔴 Received session-expired deeplink, handling session expiration")
                NotificationCenter.default.post(
                    name: .userDidLogout,
                    object: nil,
                    userInfo: [SIGN_OUT_REASON_USER_INFO_KEY: SignOutReason.sessionExpired]
                )
                NSApp.activate(ignoringOtherApps: true)
                return
            }

            if url.host == "update-required" {
 
                self.logger.warning("🚨 Received update-required deeplink — verifying App Group flag")
                if isUpdateMandatory {
                    DispatchQueue.main.async {
                        UpdateEnforcementManager.shared.triggerEnforcement(reason: "CLIENT_VERSION_UNSUPPORTED confirmed via App Group flag")
                    }
                } else {
                    self.logger.info("ℹ️ Deeplink received but App Group flag is not set — running compatibility check")
                    Task { await UpdateEnforcementManager.shared.checkCompatibility() }
                }
                return
            }
            
            do {
                let success = try authManager.handleSignInDeeplink(url: url)
                
                if success == true {
                    NSApp.activate(ignoringOtherApps: true)
                    self.windowsManager.closeWindow(id: "auth")
                }
            } catch {
                error.reportToSentry()
            }
            
        }
        
    }
    
    func receiveOnWindowClose(id: String) {
        if id == "onboarding" && authManager.isLoggedIn == true {
            do {
                try config.completeOnboarding()
                openFileProviderRoot()
            } catch {
                error.reportToSentry()
            }
            
        }
    }
    
    private func closeSendFeedbackWindow() {
        self.windowsManager.closeWindow(id: "send-feedback")
    }
    
    private func initializeBackups() async -> Void {
        self.logger.info("🔨 Initializing backups...")
        await backupsService.addCurrentDevice()
        self.logger.info("✅ Backups device registered")
        /**  Attempt to prevent this https://inxt.atlassian.net/browse/PB-1446 **/
        try! await Task.sleep(nanoseconds: 1_000_000_000)
        await backupsService.loadAllDevices()
        self.logger.info("✅ Backups devices loaded")
        backupsService.loadFoldersToBackup()
        self.scheduledManager.resumeBackupScheduler()
    }
    
    private func checkVolumeAndEjectIfNeeded() {
        do {
            let mountedVolumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [])
            
            if let matchedVolumeURL = mountedVolumes?.first(where: {$0.lastPathComponent.contains("Internxt")}) {
                try NSWorkspace.shared.unmountAndEjectDevice(at: matchedVolumeURL)
                self.logger.info("Installer ejected correctly")
            } else {
                self.logger.info("Internxt installer was not found")
            }
        } catch {
            self.logger.error("Failed to eject the Internxt installer: \(error.localizedDescription)")
        }
    }
    
    private func finishOrSkipOnboarding() {
        do {
            self.openFileProviderRoot()
            self.windowsManager.closeWindow(id: "onboarding")
            try config.completeOnboarding()
        } catch {
            error.reportToSentry()
        }
        
    }
    
    private func refreshTokens() async {
        self.logger.info("Refreshing tokens...")
        do {
            try await authManager.refreshTokens()
            self.logger.info("Tokens refreshed correctly")
        } catch{
            AuthError.UnableToRefreshToken.reportToSentry()
        }
    }
    
   
    
    private func signalFileProvider(_ domainManager: NSFileProviderManager) {
        Task {
            do {
                try await domainManager.signalEnumerator(for: .workingSet)
            } catch {
                error.reportToSentry()
                self.logger.error(["Failed to signal enumerator: ", error])
            }
        }
    }
    
    private func startTokensRefreshing() {
        self.refreshTokensTimer?.cancel()
        self.refreshTokensTimer =  Timer.publish(every: 30, on:.main, in: .common).autoconnect().sink(
            receiveValue: {_ in
                self.checkRefreshToken()
            })
    }
    
    private func startNotificationsPolling() {
        self.notificationsTimer = Timer.publish(every: notificationsPollingInterval, on: .main, in: .common)
            .autoconnect()
            .sink { _ in
                Task {
                    await self.notificationsManager.getNotifications()
                    // to keep features updated 
                    await FeaturesService.shared.fetchFeaturesStatus()
                }
            }
    }

    
    private func loginSuccess() {
        self.windowsManager.hideDockIcon()
        self.windowsManager.closeWindow(id: "auth")
        FileLimitsService.shared.startPolling()
        
        Task {
            do {
                let previousUserUUID = config.getLastUserUUID() ?? config.getUser()?.uuid
                self.startTokensRefreshing()
                try await authManager.initializeCurrentUser()
                self.logger.info("✅ Current user initialized")
                Task {
                    await self.usageManager.updateUsage()
                    self.logger.info("✅ Usage updated")
                }
                
                guard let user = self.authManager.user else {
                    throw AuthError.noUserFound
                }

                let workspaces = self.authManager.availableWorkspaces ?? []
                let currentDomainIdentifiers = Set([user.uuid] + workspaces.map { $0.workspaceUser.workspaceId })

                if let previousUserUUID, previousUserUUID != user.uuid {
                    self.logger.info("🔄 Account switch detected (\(previousUserUUID) -> \(user.uuid)), cleaning up previous user's activity and backups")
                    try? await MainActor.run {
                        try self.activityManager.clean()
                    }
                    try? backupsService.clean()
                }

                await domainManager.removeForeignDomains(keeping: currentDomainIdentifiers)

                authManager.completeSessionActivation(forUserUUID: user.uuid)

                try await domainManager.initFileProviderForUser(user: user)

                
                self.logger.info("Login success")
                try await domainManager.initFileProviderForUserWorkspace(user: user, workspaces: workspaces)
                
                self.logger.info("Workspaces setted correctly")
            } catch {
                self.logger.error("Failed to start the app: \(error)" )
                error.reportToSentry()
                DispatchQueue.main.async {
                    self.globalUIManager.setAppStatus(.failedToInit)
                }
            }
        }
        
        Task {
            await withTaskGroup(of: Void.self) { group in
               
                group.addTask {
                    await self.notificationsManager.getNotifications()
                    self.startNotificationsPolling()
                }
                
             
                group.addTask {
                    await FeaturesService.shared.fetchFeaturesStatus()
                    if FeaturesService.shared.cleanerEnabled {
                        await self.cleanerService.ensureHelperInstalled()
                    } else {
                        self.logger.info("⚠️ Cleaner helper registration skipped (feature disabled)")
                    }
                }
                
                group.addTask {
                    await self.initializeBackups()
                    await self.backupsService.fetchBackupStatus()
                }
                
                group.addTask {
                    await self.antivirusManager.fetchAntivirusStatus()
                    self.antivirusManager.downloadDatabases()
                }
            }
        }
        
        self.setupWidget()
        if config.onboardingIsCompleted() == false {
            self.openOnboardingWindow()
        } else {
            self.openWidget(delayed: true)
        }
        
    }
    
    private func workspaceJoined(){
        guard let user = self.authManager.user else {
            return
        }
        Task{
            let workspaces = try await authManager.initializeWorkspace()
            try await domainManager.initFileProviderForUserWorkspace(user: user, workspaces: workspaces)
        }
        
    }
    
    
    private func workspaceLeft() async{
        
        do{
            guard let workspaces = config.getWorkspaces() else {
                return
            }
            if !workspaces.isEmpty {
                let workspaceId = workspaces[0].workspaceUser.workspaceId
                try authManager.removeWorkspaceUserInfo()
                try await domainManager.removeSpecificDomain(workspaceId: workspaceId)
            }
        }
        catch {
            self.logger.error("Failed to remove workspace domain: \(error)" )
        }
        
        
    }
    
    private func logoutSuccess(reason: SignOutReason?) {
        FeaturesService.shared.clearCachedFeatures()
        Task { @MainActor in self.mailBridgeService.reset() }
        Task { @MainActor in self.vpnService.reset() }
        FileLimitsService.shared.stopPolling()
        FileLimitsService.shared.clearCache()
        self.windowsManager.displayDockIcon()
        self.openAuthWindow()
        self.windowsManager.closeAll(except: ["auth"])
        self.destroyWidget()
        self.cleanUpTimers()

        switch reason {
        case .sessionExpired:
            do {
                try backupsService.stopBackupUpload()
                try backupsService.stopBackupDownload()
            } catch {
                error.reportToSentry()
            }
            var domainIds = authManager.lastSignedOutDomainIdentifiers
            if domainIds.isEmpty {
                if let lastUUID = config.getLastUserUUID() ?? config.getUser()?.uuid {
                    domainIds.append(lastUUID)
                }
                domainIds.append(contentsOf: (config.getWorkspaces() ?? []).map { $0.workspaceUser.workspaceId })
            }
            domainManager.scheduleDisconnectDomains(scope: .only(domainIds))

        case .userInitiated, .accountSwitch:
            do {
                try backupsService.clean()
            } catch {
                error.reportToSentry()
            }
            domainManager.scheduleExitDomain(scope: .only(authManager.lastSignedOutDomainIdentifiers))

        case nil:
            self.logger.info("ℹ️ Logged out state with no sign-out reason (fresh launch); keeping FileProvider domains untouched")
        }
    }
    
    
    private func openAuthWindow() {
        self.windowsManager.openWindow(id: "auth")
    }
    
    @objc func openSettingsWindow() {
        self.windowsManager.openWindow(id: "settings")
    }

    @objc func openUpdateRequiredWindow() {
        self.windowsManager.openWindow(id: "update-required")
    }

    @objc func checkForUpdates() {
        self.updaterController.updater.checkForUpdates()
    }

    private func handleMandatoryUpdateRequired() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.logger.warning("🚨 Presenting mandatory update dialog")
            if NSApp.activationPolicy() == .accessory {
                NSApp.setActivationPolicy(.regular)
            }
            NSApp.activate(ignoringOtherApps: true)
            self.updateRequiredState.isVisible = true
            self.windowsManager.openWindow(id: "update-required")
        }
    }

    private func handleMandatoryUpdateCleared() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.logger.info("Closing mandatory update dialog because enforcement was cleared")
            self.updateRequiredState.isVisible = false
            self.windowsManager.closeWindow(id: "update-required")
            if NSApp.activationPolicy() == .regular {
                NSApp.setActivationPolicy(.accessory)
            }
            if let manager = self.domainManager.manager {
                self.signalFileProvider(manager)
            }
        }
    }

    @objc func openIssuesWindow() {
        self.windowsManager.openWindow(id: "issues")
    }
    
    @objc func openOnboardingWindow() {
        self.windowsManager.openWindow(id: "onboarding")
    }
    
    @objc func openSendFeedbackWindow() {
        self.windowsManager.openWindow(id: "send-feedback")
    }
    
    func applicationWillTerminate(_ notification: Notification) {
        networkMonitor.stop()
        vpnService.shutdown()
        UpdateEnforcementManager.shared.stopPeriodicCompatibilityCheck()
        destroyWidget()
        NotificationCenter.default.removeObserver(self)
    }
    
    private func initPreviewMode() {
        // Nothing to do here in preview mode
    }
    

    
    private func destroyWidget() {
        vpnMenuBarIndicator = nil
        if let statusBarItemUnwrapped = self.statusBarItem {
            NSStatusBar.system.removeStatusItem(statusBarItemUnwrapped)
            statusBarItem = nil
        }
    }
    
    private func setupWidget() {
        NSApp.setActivationPolicy(.accessory)
        NSApp.hide(self)
        statusBarItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        
        if let button = statusBarItem?.button {
            button.image = NSImage(named: "Icon")
            button.action = #selector(togglePopover)
            Task { @MainActor in
                guard self.statusBarItem?.button === button else { return }
                self.vpnMenuBarIndicator = VPNMenuBarIndicator(
                    button: button,
                    vpnService: self.vpnService,
                    issuesManager: self.issuesManager
                )
            }
        }
        
        self.popover = NSPopover()
        self.popover?.animates = false
        self.popover?.contentSize = NSSize(width: 300, height: 400)
        self.popover?.behavior = .transient
        self.popover?.delegate = self
        self.popover?.setValue(true, forKeyPath: "shouldHideAnchor")
        self.popover?.contentViewController = NSHostingController(
            rootView: WidgetView(openFileProviderRoot: openFileProviderRoot, openSendFeedback: openSendFeedbackWindow)
                .environmentObject(self.authManager)
                .environmentObject(self.globalUIManager)
                .environmentObject(self.usageManager)
                .environmentObject(self.activityManager)
                .environmentObject(self.settingsManager)
                .environmentObject(self.backupsService)
                .environmentObject(self.domainManager)
                .environmentObject(self.antivirusManager)
                .environmentObject(self.issuesManager)
                .environmentObject(self.vpnService)
                .environmentObject(self.networkMonitor)
        )
    }
    
    private func openFileProviderRoot() {
        closeWidget()
        Task{
            do {
                guard let fileProviderManager = domainManager.manager else {
                    throw FileProviderError.CannotGetFileProviderManager
                }
                let fileProviderFolderURL = try await fileProviderManager.getUserVisibleURL(for: .rootContainer)
                
                _ = fileProviderFolderURL.startAccessingSecurityScopedResource()
                NSWorkspace.shared.open(fileProviderFolderURL)
                fileProviderFolderURL.stopAccessingSecurityScopedResource()
                
            } catch {
                error.reportToSentry()
            }
            
        }
    }
    
    @objc private func togglePopover() {
        if self.statusBarItem != nil {
            if authManager.isLoggedIn == false {
                openAuthWindow()
                return
            }
            
            if let popoverUnwrapped = popover {
                if popoverUnwrapped.isShown {
                    closeWidget()
                } else {
                    openWidget()
                }
            }
            
        }
    }
    
    
    private func closeWidget() {
        globalUIManager.setWidgetIsOpen(false)
        if popover?.isShown == true {
            popover?.performClose(nil)
            popover?.contentViewController?.view.window?.resignKey()
        }
        
    }
    
    private func cleanUpTimers() {
        self.refreshTokensTimer?.cancel()
        self.notificationsTimer?.cancel()
    }

  


    
    
    private func openWidget(delayed: Bool = false) {
        
        func display() {
            Task { @MainActor in self.vpnService.markDropSeen() }
            
            if let statusBarItemButton = self.statusBarItem?.button {
                popover?.show(relativeTo: statusBarItemButton.bounds, of: statusBarItemButton, preferredEdge: NSRectEdge.minY)
                popover?.contentViewController?.view.window?.makeKey()
            }
            
            guard let manager = domainManager.manager else {
                self.logger.error("Cannot signal file provider, FileProvider manager not found")
                return
            }
            self.signalFileProvider(manager)
        }
        
        if delayed == true {
            // Prevent
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                display()
            }
        } else {
            display()
        }
       
        usageUpdateDebouncer.debounce { [weak self] in
            self?.updateUsage()
        }
    }
    
    private func checkRefreshToken(){
        do {
            let refreshTokenCheckResult = try authManager.needRefreshToken()
            if refreshTokenCheckResult.needsRefresh {
                Task {await self.refreshTokens()}
            }
        }
        catch {
            self.logger.error("Error check refreshing token \(error)")
        }

    }
    
    private func updateUsage() {
        Task { await usageManager.updateUsage() }
    }
    
    private func requestNotificationsPermissions() {
        Task {
            let center = UNUserNotificationCenter.current()


            do {
                try await center.requestAuthorization(options: [.alert, .sound, .badge])
                logger.info("Got notifications permission")
            } catch {
                logger.error(["Failed to get notifications permission:" , error])
                error.reportToSentry()
            }
        }
        
    }
    
    func enumerateAllDomains() {
        Task {
            do {
                let domains = try await NSFileProviderManager.domains()
                
                guard !domains.isEmpty else {
                    logger.info("📍 No domains registered")
                    return
                }
                
                for domain in domains {
                    await processDomain(domain)
                }
            } catch {
                logger.error("❌ Error getting domains: \(error.localizedDescription)")
            }
        }
    }

    func processDomain(_ domain: NSFileProviderDomain) async {

        guard let manager = NSFileProviderManager(for: domain) else {
            logger.error("⚠️ ⚠️ Could not get manager for domain: \(domain.identifier.rawValue)")
            return
        }

        do {

            try await manager.signalEnumerator(for: .workingSet)
        } catch {
            logger.error("❌ Error enumerating changes for \(domain.identifier.rawValue): \(error.localizedDescription)")
        }
    }
    
    private func logSystemInformation() {
        let processInfo = ProcessInfo.processInfo
        let osVersion = processInfo.operatingSystemVersion
        
        var arch = "Unknown"
        #if arch(arm64)
        arch = "Apple Silicon (ARM64)"
        #elseif arch(x86_64)
        arch = "Intel (x86_64)"
        #endif
        
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "Unknown"
        
        logger.info("========================================")
        logger.info("System Information")
        logger.info("========================================")
        logger.info("macOS: \(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)")
        logger.info("Architecture: \(arch)")
        logger.info("App Version: \(appVersion)")
        logger.info("========================================")
    }

}
