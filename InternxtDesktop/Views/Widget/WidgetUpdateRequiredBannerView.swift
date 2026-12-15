//
//  WidgetUpdateRequiredBannerView.swift
//  InternxtDesktop
//
//  Created by Patricio Tovar on 3/11/26.
//

import SwiftUI

public struct WidgetUpdateRequiredBannerView: View {
    public var onUpdate: () -> Void

    public init(onUpdate: @escaping () -> Void = {}) {
        self.onUpdate = onUpdate
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .foregroundColor(.Orange)
                .padding(.top, 4)

            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    AppText("WIDGET_UPDATE_REQUIRED_TITLE")
                        .font(.XSSemibold)
                        .foregroundColor(.DefaultTextStrong)

                    AppText("WIDGET_UPDATE_REQUIRED_BODY")
                        .font(.XSRegular)
                        .foregroundColor(.Gray60)
                        .fixedSize(horizontal: false, vertical: true)
                }

                AppButton(
                    title: "UPDATE_REQUIRED_BUTTON",
                    onClick: {
                        onUpdate()
                    },
                    type: .primary,
                    size: .SM
                )
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.Gray1)
        .cornerRadius(8)
        .shadow(color: .black.opacity(0.05), radius: 1, x: 0.0, y: 1.0)
        .padding([.horizontal, .top], 12)
    }
}

public struct WidgetDeprecatedBannerView: View {
    public var sunsetDateText: String?
    public var onUpdate: () -> Void

    public init(sunsetDateText: String? = nil, onUpdate: @escaping () -> Void = {}) {
        self.sunsetDateText = sunsetDateText
        self.onUpdate = onUpdate
    }

    private var bodyText: String {
        if let dateText = sunsetDateText {
            let format = NSLocalizedString("WIDGET_DEPRECATED_BODY_%@", comment: "Deprecation warning with date")
            return String(format: format, dateText)
        } else {
            return NSLocalizedString("WIDGET_DEPRECATED_BODY_NO_DATE", comment: "Deprecation warning without date")
        }
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.circle.fill")
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .foregroundColor(.Orange)
                .padding(.top, 4)

            VStack(alignment: .leading, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    AppText("WIDGET_DEPRECATED_TITLE")
                        .font(.XSSemibold)
                        .foregroundColor(.DefaultTextStrong)

                    Text(bodyText)
                        .font(.XSRegular)
                        .foregroundColor(.Gray60)
                        .fixedSize(horizontal: false, vertical: true)
                }

                AppButton(
                    title: "UPDATE_REQUIRED_BUTTON",
                    onClick: {
                        onUpdate()
                    },
                    type: .primary,
                    size: .SM
                )
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color.Gray1)
        .cornerRadius(8)
        .shadow(color: .black.opacity(0.05), radius: 1, x: 0.0, y: 1.0)
        .padding([.horizontal, .top], 12)
    }
}

struct WidgetVPNDisconnectedBannerView: View {
    var onOpenVPN: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundColor(.Orange)

            VStack(alignment: .leading, spacing: 1) {
                AppText("WIDGET_VPN_DISCONNECTED_TITLE")
                    .font(.XSSemibold)
                    .foregroundColor(.DefaultTextStrong)

                AppText("WIDGET_VPN_DISCONNECTED_BODY")
                    .font(.XSRegular)
                    .foregroundColor(.Gray60)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            AppButton(
                title: "WIDGET_VPN_DISCONNECTED_OPEN",
                onClick: onOpenVPN,
                type: .secondary,
                size: .SM
            )
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.Gray1))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.Orange.opacity(0.4), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 12, x: 0, y: 4)
        .accessibilityIdentifier("vpnDisconnectedBanner")
    }
}

#Preview {
    WidgetUpdateRequiredBannerView()
}

#Preview("VPN disconnected") {
    WidgetVPNDisconnectedBannerView(onOpenVPN: {})
        .padding(12)
        .frame(width: 330)
}
