//
//  WidgetView.swift
//  InternxtDesktop
//
//  Created by Robert Garcia on 4/8/23.
//

import SwiftUI
import RealmSwift

struct WidgetView: View {
    @EnvironmentObject var activityManager: ActivityManager
    @EnvironmentObject var authManager: AuthManager
    @EnvironmentObject var globalUIManager: GlobalUIManager
    @EnvironmentObject var usageManager: UsageManager
    @EnvironmentObject var settingsManager: SettingsTabManager
    @EnvironmentObject var backupsService: BackupsService
    @EnvironmentObject var domainManager: FileProviderDomainManager
    @EnvironmentObject var antivirusManager: AntivirusManager
    @EnvironmentObject var issuesManager: IssuesManager
    @EnvironmentObject var networkMonitor: NetworkConnectivityMonitor
    @ObservedObject private var updateEnforcementManager = UpdateEnforcementManager.shared
    
    @State private var showBackupBanner = false
    var openFileProviderRoot: () -> Void
    var openSendFeedback: () -> Void
    let configLoader = ConfigLoader()
    init(openFileProviderRoot:  @escaping () -> Void,openSendFeedback:  @escaping () -> Void) {
        self.openFileProviderRoot = openFileProviderRoot
        self.openSendFeedback = openSendFeedback
    }
    
    
    func shouldDisplayBackupBanner() -> Bool {
        return !self.shouldDisplayActivityEntries() && self.showBackupBanner
    }
    
    private var isSyncingAnything: Bool {
        activityManager.isSyncing ||
        backupsService.backupUploadStatus == .InProgress ||
        backupsService.backupDownloadStatus == .InProgress
    }

    private var footerState: WidgetSyncFooterState {
        WidgetSyncFooterState.resolve(
            isOnline: networkMonitor.isOnline,
            isSyncing: isSyncingAnything,
            hasFailedUploads: issuesManager.failedUploadCount > 0
        )
    }

    func shouldDisplayActivityEntries() -> Bool {
        if backupsService.backupDownloadStatus == .InProgress {
            return true
        }
        
        if !activityManager.activityEntries.isEmpty {
            return true
        }
        
        return false
    }
    
    private func openFileProvider() {
        if domainManager.domainStatus == .FailedToInitialize {
            guard let user = authManager.user else {
                    return
            }
            Task {
                try? await self.domainManager.retryFileProviderInit(user: user)
            }
            return
        }
        
        if domainManager.domainStatus == .Ready {
            return self.openFileProviderRoot()
        }
    }
    var body: some View {
        AppSettingsManagerView {
            VStack(alignment: .leading, spacing: 0) {
                if authManager.user != nil {
                    
                    WidgetHeaderView(
                        user: authManager.user,
                        openFileProviderRoot: self.openFileProvider,
                        openSendFeedback: self.openSendFeedback
                    )
                        .zIndex(100)
                        .environmentObject(self.globalUIManager)
                        .environmentObject(self.usageManager)
                        .environmentObject(self.settingsManager)
                        .environmentObject(self.antivirusManager)
                        .environmentObject(self.issuesManager)

                    if updateEnforcementManager.isBlocked {
                        WidgetUpdateRequiredBannerView(onUpdate: {
                            NSApp.sendAction(#selector(AppDelegate.openUpdateRequiredWindow), to: nil, from: nil)
                        })
                    } else if updateEnforcementManager.isDeprecated {
                        WidgetDeprecatedBannerView(
                            sunsetDateText: updateEnforcementManager.formattedSunsetDate,
                            onUpdate: {
                                NSApp.sendAction(#selector(AppDelegate.checkForUpdates), to: nil, from: nil)
                            }
                        )
                    } else if shouldDisplayBackupBanner() {
                        WidgetBackupBannerView() {
                            self.showBackupBanner = false
                        }
                        .environmentObject(self.settingsManager)
                    }

                    VStack(alignment: .center) {
                        if !shouldDisplayActivityEntries() {
                            Image("SyncedStack")
                               .resizable()
                               .scaledToFit()
                               .frame(maxWidth: 128)
                            VStack {
                                AppText("WIDGET_EMPTY_STATE")
                                    .font(.BaseMedium)
                                    .foregroundColor(.Gray60)
                                    .multilineTextAlignment(.center)
                            }
                            .padding(.top, 22)
                        } else {
                            WidgetContentView(activityEntries: $activityManager.activityEntries).environmentObject(backupsService)
                        }
                    }.frame(maxWidth: .infinity,maxHeight: .infinity)
                    WidgetFooterView(state: footerState)
                } else {
                    Spacer()
                    AppText("Loading user...").foregroundColor(.Highlight)
                    Spacer()
                }
                
            }
            .frame(width: 330, height: 400)
            .background(Color.Surface)
            .cornerRadius(10)
        }
        .onAppear {
            self.showBackupBanner = configLoader.shouldShowBackupsBanner()
        }

    }
}

struct WidgetView_Previews: PreviewProvider {
    static var previews: some View {
        WidgetView(openFileProviderRoot: {}, openSendFeedback: {})
            .environmentObject(AuthManager())
            .environmentObject(GlobalUIManager())
            .environmentObject(SettingsTabManager())
            .environmentObject(UsageManager())
            .environmentObject(ActivityManager())
            .environmentObject(BackupsService())
            .environmentObject(IssuesManager())
            .environmentObject(NetworkConnectivityMonitor())
    }
}
