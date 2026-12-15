//
//  IssuesView.swift
//  InternxtDesktop
//
//  Created by Patricio Tovar on 10/8/26.
//

import SwiftUI

struct IssuesView: View {

    @EnvironmentObject var issuesManager: IssuesManager
    @EnvironmentObject var vpnService: VPNService
    @EnvironmentObject var settingsManager: SettingsTabManager
    @State private var selectedCategory: IssueCategory = .sync

    private var vpnDropped: Bool {
        vpnService.dropWarning != .none
    }

    var body: some View {
        VStack(alignment: .center, spacing: 0) {

            Picker("", selection: $selectedCategory) {
                ForEach(IssueCategory.allCases) { category in
                    Text(category.localizedTitle).tag(category)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 320)
            .padding(.vertical, 14)

            Divider()
                .frame(maxWidth: .infinity, maxHeight: 1)
                .overlay(Color.Gray10)

            if selectedCategory == .vpn {
                vpnIssues
            } else {
                fileIssues
            }

            if !issuesManager.allIssues.isEmpty || vpnDropped {
                issuesFooter
            }
        }
        .frame(width: 540, height: 440)
        .background(Color.Surface)
        .onChange(of: vpnDropped) { dropped in
            if dropped {
                selectedCategory = .vpn
            }
        }
    }

    @ViewBuilder
    private var vpnIssues: some View {
        if vpnDropped {
            ScrollView(.vertical, showsIndicators: true) {
                VPNIssueRowView(onOpenVPN: openVPN)
            }
            .background(Color.Gray1)
        } else {
            IssuesEmptyStateView(subtitle: "ISSUES_EMPTY_VPN_SUBTITLE")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.Gray1)
        }
    }

    @ViewBuilder
    private var fileIssues: some View {
        let visibleIssues = issuesManager.issues(for: selectedCategory)

        if visibleIssues.isEmpty {
            IssuesEmptyStateView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.Gray1)
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: 0) {
                    ForEach(visibleIssues) { issue in
                        IssueRowView(issue: issue)
                    }
                }
            }
            .background(Color.Gray1)
        }
    }

    private func openVPN() {
        vpnService.acknowledgeDrop()
        settingsManager.focusedTab = .VPN
        NSApp.sendAction(#selector(AppDelegate.openSettingsWindow), to: nil, from: nil)
    }

    private var issuesFooter: some View {
        HStack {
            Spacer()
            Button {
                withAnimation {
                    issuesManager.clearAll()
                    vpnService.acknowledgeDrop()
                }
            } label: {
                AppText("ISSUES_CLEAR_ALL")
                    .font(.XSMedium)
                    .foregroundColor(.Gray60)
            }
            .buttonStyle(.plain)
            .padding(.trailing, 16)
        }
        .frame(height: 36)
        .background(Color.Surface)
        .overlay(
            Divider()
                .frame(maxWidth: .infinity, maxHeight: 1)
                .overlay(Color.Gray10),
            alignment: .top
        )
    }
}

