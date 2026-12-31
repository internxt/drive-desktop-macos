//
//  WidgetFooterView.swift
//  InternxtDesktop
//
//  Created by Robert Garcia on 4/8/23.
//

import SwiftUI

enum WidgetSyncFooterState: Equatable {
    case hidden
    case syncing
    case offline
    case failed

    static func resolve(isOnline: Bool, isSyncing: Bool, hasFailedUploads: Bool) -> WidgetSyncFooterState {
        if !isOnline {
            return .offline
        }
        if isSyncing {
            return .syncing
        }
        if hasFailedUploads {
            return .failed
        }
        return .hidden
    }
}

struct WidgetFooterView: View {
    @Environment(\.colorScheme) var colorScheme
    let state: WidgetSyncFooterState
    
    var body: some View {
        if state != .hidden {
            VStack(alignment: .leading, spacing: 0) {
                Divider()
                    .frame(maxWidth: .infinity, maxHeight: 1).overlay(Color.Gray10)
                HStack(alignment: .center, spacing: 0) {
                    DisplayStatus()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 0)
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading)
            }
            .background(colorScheme == .dark ? Color.Gray1 : Color.Gray1)
        }
    }
    
    @ViewBuilder
    func DisplayStatus() -> some View {
        HStack(alignment: .center, spacing: 8) {
            switch state {
            case .syncing:
                ProgressView()
                    .scaleEffect(0.65)
                    .frame(width: 20, height: 20)
                AppText("SYNC_STATUS_SYNCING")
                    .font(.SMMedium)
                    .foregroundColor(.Gray100)
            case .offline:
                Image(systemName: "wifi.slash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.Gray60)
                    .frame(width: 20, height: 20)
                AppText("SYNC_STATUS_OFFLINE")
                    .font(.SMMedium)
                    .foregroundColor(.Gray80)
            case .failed:
                AppIcon(iconName: .WarningCircle, size: 18, color: .Red)
                    .frame(width: 20, height: 20)
                AppText("SYNC_STATUS_FAILED")
                    .font(.SMMedium)
                    .foregroundColor(.Red)
            case .hidden:
                EmptyView()
            }
        }
    }
}

struct WidgetFooterView_Previews: PreviewProvider {
    static var previews: some View {
        VStack {
            WidgetFooterView(state: .syncing)
            WidgetFooterView(state: .offline)
            WidgetFooterView(state: .failed)
            WidgetFooterView(state: .hidden)
        }.frame(maxWidth: 300)
    }
}
