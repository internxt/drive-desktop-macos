//
//  Windows.swift
//  InternxtDesktop
//
//  Created by Robert Garcia on 18/9/23.
//

import Foundation
import SwiftUI
import Sparkle


/// Return the default windows config, this
/// windows will be available without needing to explicitly
/// creating them
func defaultWindows(settingsManager: SettingsTabManager, authManager: AuthManager, usageManager: UsageManager, backupsService: BackupsService, scheduleManager: ScheduledBackupManager, antivirusManager: AntivirusManager,
                    cleanerService: CleanerService, mailBridgeService: MailBridgeService, vpnService: VPNService, issuesManager: IssuesManager, updater: SPUUpdater, closeSendFeedbackWindow: @escaping () -> Void, finishOrSkipOnboarding: @escaping () -> Void,
                    fileSizeLimitState: FileSizeLimitState, emptyFileLimitState: EmptyFileLimitState, storageFullState: StorageFullState, updateRequiredState: UpdateRequiredState) -> [WindowConfig] {
    let windows = [
        WindowConfig(
            view: AnyView(AppSettingsManagerView{SignInWithBrowserView().environmentObject(authManager)}),
            title: nil,
            id: "auth",
            width: 480,
            height: 320,
            fixedToFront: false
        ),
        WindowConfig(
            view:  AnyView(AppSettingsManagerView{ SettingsView(updater: updater)
                    .environmentObject(authManager)
                    .environmentObject(usageManager)
                    .environmentObject(backupsService)
                    .environmentObject(settingsManager)
                    .environmentObject(scheduleManager)
                    .environmentObject(antivirusManager)
                    .environmentObject(cleanerService)
                    .environmentObject(mailBridgeService)
                    .environmentObject(vpnService)
            }),
            title: "Internxt",
            id: "settings",
            width: 400,
            height: 290,
            backgroundColor: Color.Gray5
        ),
        WindowConfig(
            view: AnyView(AppSettingsManagerView { OnboardingView(finishOrSkipOnboarding: finishOrSkipOnboarding) }),
            id: "onboarding",
            width: 800,
            height: 470
        ),
        WindowConfig(
            view: AnyView(AppSettingsManagerView { SendFeedbackView(closeWindow: closeSendFeedbackWindow ) }),
            title: "Internxt Desktop Feedback",
            id: "send-feedback",
            width: 380,
            height: 320
        ),
        WindowConfig(
            view: AnyView(
                AppSettingsManagerView {
                    IssuesView()
                        .environmentObject(issuesManager)
                        .environmentObject(vpnService)
                        .environmentObject(settingsManager)
                }
            ),
            title: "Issues",
            id: "issues",
            width: 540,
            height: 440,
            fixedToFront: true,
            backgroundColor: Color.Surface
        ),
        WindowConfig(
            view: AnyView(
                FileSizeLimitWindowView()
                    .environmentObject(fileSizeLimitState)
            ),
            title: nil,
            id: "file-size-limit",
            width: 420,
            height: 270,
            fixedToFront: true,
            backgroundColor: Color.clear
        ),
        WindowConfig(
            view: AnyView(
                EmptyFileLimitWindowView()
                    .environmentObject(emptyFileLimitState)
            ),
            title: nil,
            id: "empty-file-limit",
            width: 420,
            height: 200,
            fixedToFront: true,
            backgroundColor: Color.clear
        ),
        WindowConfig(
            view: AnyView(
                StorageFullWindowView()
                    .environmentObject(storageFullState)
            ),
            title: nil,
            id: "storage-full",
            width: 420,
            height: 200,
            fixedToFront: true,
            backgroundColor: Color.clear
        ),
        WindowConfig(
            view: AnyView(
                UpdateRequiredWindowView(onUpdate: {
                    let wasAccessory = (NSApp.activationPolicy() == .accessory)
                    if wasAccessory {
                        NSApp.setActivationPolicy(.regular)
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    updater.checkForUpdates()
                })
                .environmentObject(updateRequiredState)
            ),
            title: nil,
            id: "update-required",
            width: 420,
            height: 200,
            fixedToFront: true,
            backgroundColor: Color.clear,
            closable: false
        )
    ]
    
    
    return windows
}
