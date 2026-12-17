//
//  SettingsMenuView.swift
//  InternxtDesktop
//
//  Created by Robert Garcia on 1/9/23.
//

import SwiftUI

struct SettingsMenuView: View {
    
    @EnvironmentObject var authManager: AuthManager
    @EnvironmentObject var usageManager: UsageManager
    @EnvironmentObject var settingsManager: SettingsTabManager
    @EnvironmentObject var antivirusManager: AntivirusManager
    @EnvironmentObject var issuesManager: IssuesManager
    @EnvironmentObject var vpnService: VPNService

    var openSendFeedback: () -> Void
    var isPreview: Bool = false;
    
    init(openSendFeedback: @escaping () -> Void, isPreview: Bool = false) {
        self.isPreview = isPreview
        self.openSendFeedback = openSendFeedback
    }
    var body: some View {
        GeometryReader { proxy in
            ZStack {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsMenuOption(label: "WIDGET_SETTINGS_PREFERENCES_OPTION", onPress: settingsHandler(for: .General))
                        .accessibilityIdentifier("menuItemPreferences")
                    SettingsMenuOption(label: "WIDGET_SETTINGS_ISSUES_OPTION", badgeCount: issueCount, onPress: handleOpenIssues)
                        .accessibilityIdentifier("menuItemIssues")
                    SettingsMenuOption(label: "WIDGET_SETTINGS_SUPPORT_OPTION", onPress: handleOpenSupport)
                        .accessibilityIdentifier("menuItemSupport")
                    SettingsMenuOption(label: "WIDGET_SETTINGS_ANTIVIRUS_OPTION", onPress: settingsHandler(for: .Antivirus))
                        .accessibilityIdentifier("menuItemAntivirus")
                    SettingsMenuOption(label: "WIDGET_SETTINGS_CLEANER_OPTION", onPress: settingsHandler(for: .Cleaner))
                        .accessibilityIdentifier("menuItemCleaner")
                    SettingsMenuOption(label: "WIDGET_SETTINGS_MAIL_BRIDGE_OPTION", onPress: settingsHandler(for: .MailBridge))
                        .accessibilityIdentifier("menuItemMailBridge")
                    SettingsMenuOption(label: "WIDGET_SETTINGS_VPN_OPTION", showNewDot: true, onPress: settingsHandler(for: .VPN))
                        .accessibilityIdentifier("menuItemVPN")
                    
                    SettingsMenuOption(label: "WIDGET_SETTINGS_REFERRAL_OPTION", onPress: handleOpenReferralLink)
                        .accessibilityIdentifier("menuItemRefer")
                    
                    SettingsMenuOption(label: "WIDGET_SETTINGS_LOGOUT_OPTION", onPress: handleLogout)
                    Rectangle()
                    .foregroundColor(.clear)
                    .frame(width: 140, height: 1)
                    .background(Color.Gray10)
                    .accessibilityIdentifier("menuItemLogout")
             
                    SettingsMenuOption(label: "WIDGET_SETTINGS_QUIT_OPTION", onPress: handleQuitApp)
                        .accessibilityIdentifier("menuItemQuit")
                }
                .padding(.vertical, 6).ifAvailable{view in
                    
                    view.overlay{
                        RoundedRectangle(cornerRadius: 8).stroke(Color.Gray20, lineWidth: 1)
                    }
                    
                }
                .background(Color.Gray1)
                .cornerRadius(8)
                .shadow(color: .black.opacity(0.1), radius: 12.5, x: 0, y: 20)
                .shadow(color: .black.opacity(0.1), radius: 5, x: 0, y: 8)
                
            }.offset(x: -(isPreview ? 0 : (140 - 32)), y: isPreview ? 0 : (proxy.size.height + 4)).zIndex(10)
            
        }.frame(width: 140)
    }
    


    private var issueCount: Int {
        issuesManager.totalIssueCount + (vpnService.dropWarning == .none ? 0 : 1)
    }

    func settingsHandler(for tab: TabView) -> () -> Void {
        return {
            settingsManager.focusedTab = tab
            Task { await usageManager.updateUsage() }
            NSApp.sendAction(#selector(AppDelegate.openSettingsWindow), to: nil, from: nil)
        }
    }

    
    func handleOpenIssues() {
        NSApp.sendAction(#selector(AppDelegate.openIssuesWindow), to: nil, from: nil)
    }

    func handleLogout() {
        Task {
            
            do {
                await authManager.logoutUser()
                try await MainActor.run {
                    try authManager.signOut(reason: .userInitiated)
                }
            } catch {
                error.reportToSentry()
            }
        }
    }

    
    func handleOpenSupport() -> Void {
        URLDictionary.HELP_CENTER.open()
    }
    
    func handleOpenReferralLink() -> Void {
        URLDictionary.REFERRAL.open()
    }
    
    func handleSendFeedback() -> Void {
        self.openSendFeedback()
    }
    
    func handleQuitApp() -> Void {
        NSApp.terminate(self)
    }
    
    
    
}

struct SettingsMenuOption: View {
    public var label: String
    public var onPress: () -> Void
    @State private var isHovering: Bool = false
    public var showNew: Bool = false
    public var showNewDot: Bool = false
    public var badgeCount: Int = 0

    init(label: String, showNew: Bool = false, showNewDot: Bool = false, badgeCount: Int = 0, onPress: @escaping () -> Void) {
        self.label = label
        self.showNew = showNew
        self.showNewDot = showNewDot
        self.badgeCount = badgeCount
        self.onPress = onPress
    }

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            AppText(label)
                .font(.SMRegular)
                .padding(.horizontal, 12)
                .frame(height: 32)
            
            Spacer()
            
            if badgeCount > 0 {
                Text("\(min(badgeCount, 99))")
                    .font(.XXSMedium)
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.Red))
                    .padding(.trailing, 8)
            } else if showNew {
                AppText("WIDGET_SETTINGS_NEW_OPTION")
                    .font(.XXSMedium)
                    .foregroundColor(.blue)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.blue.opacity(0.1))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Color.blue, lineWidth: 1)
                    )
                    .padding(.trailing, 4)
            } else if showNewDot {
                Circle()
                    .fill(Color.blue)
                    .frame(width: 6, height: 6)
                    .padding(.trailing, 12)
            }
        }
        .contentShape(Rectangle())
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.Gray5.opacity(isHovering ? 1: 0))
        .onTapGesture {
            withAnimation{
                onPress()
            }
        }
        .onHover{isHovering in
            self.isHovering = isHovering
        }
    }
}




struct SettingsMenu_Previews: PreviewProvider {
    static var previews: some View {
        SettingsMenuView(openSendFeedback: {}, isPreview: true).frame(height: 200).padding(10)
    }
}
