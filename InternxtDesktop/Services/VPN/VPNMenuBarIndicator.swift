//
//  VPNMenuBarIndicator.swift
//  InternxtDesktop
//
//  Created by Xavier Abad Gomez on 15/12/2026.
//

import AppKit
import Combine

struct MenuBarStatus: Equatable {
    let vpnDropped: Bool
    let failedUploadCount: Int

    var showsAlert: Bool {
        vpnDropped || failedUploadCount > 0
    }

    var localizedDescription: String? {
        var parts: [String] = []
        if vpnDropped {
            parts.append(NSLocalizedString("MENU_BAR_VPN_DISCONNECTED", comment: ""))
        }
        if failedUploadCount > 0 {
            let uploadMessage: String
            if failedUploadCount == 1 {
                uploadMessage = NSLocalizedString("MENU_BAR_FILES_NOT_UPLOADED_ONE", comment: "")
            } else {
                uploadMessage = String(
                    format: NSLocalizedString("MENU_BAR_FILES_NOT_UPLOADED_MANY", comment: ""),
                    failedUploadCount
                )
            }
            parts.append(uploadMessage)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

@MainActor
final class VPNMenuBarIndicator {
    private static let alertIcon = warningIcon()

    private let button: NSStatusBarButton
    private var subscription: AnyCancellable?

    init(button: NSStatusBarButton, vpnService: VPNService, issuesManager: IssuesManager) {
        self.button = button
        subscription = Publishers.CombineLatest(
            vpnService.$dropWarning.map { $0 == .unseen }.removeDuplicates(),
            issuesManager.$failedUploadCount.removeDuplicates()
        )
        .sink { [weak self] vpnDropped, failedUploadCount in
            self?.show(MenuBarStatus(vpnDropped: vpnDropped, failedUploadCount: failedUploadCount))
        }
    }

    private func show(_ status: MenuBarStatus) {
        let description = status.localizedDescription
        button.image = status.showsAlert ? Self.alertIcon : NSImage(named: "Icon")
        button.toolTip = description
        button.setAccessibilityLabel(description.map { "Internxt Drive, \($0)" } ?? "Internxt Drive")
    }

    private static func warningIcon() -> NSImage? {
        guard let glyph = NSImage(named: "Icon") else { return nil }
        let image = NSImage(size: glyph.size, flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let side: CGFloat = 10
            let badge = NSRect(x: bounds.maxX - side - 1, y: bounds.minY + 1, width: side, height: side * 0.9)
            let triangle = NSBezierPath()
            triangle.move(to: NSPoint(x: badge.midX, y: badge.maxY))
            triangle.line(to: NSPoint(x: badge.maxX, y: badge.minY))
            triangle.line(to: NSPoint(x: badge.minX, y: badge.minY))
            triangle.close()
            triangle.lineJoinStyle = .round

            context.saveGState()
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            glyph.draw(in: bounds)
            NSColor.labelColor.set()
            bounds.fill(using: .sourceAtop)
            context.setBlendMode(.clear)
            triangle.lineWidth = 4
            triangle.stroke()
            triangle.fill()
            context.endTransparencyLayer()
            context.restoreGState()

            (NSColor(named: "Orange") ?? .systemOrange).set()
            triangle.lineWidth = 1.5
            triangle.stroke()
            triangle.fill()
            NSColor.white.setFill()
            NSBezierPath(roundedRect: NSRect(x: badge.midX - 0.6, y: badge.minY + 3, width: 1.2, height: 3.6), xRadius: 0.6, yRadius: 0.6).fill()
            NSBezierPath(ovalIn: NSRect(x: badge.midX - 0.65, y: badge.minY + 1, width: 1.3, height: 1.3)).fill()
            return true
        }
        image.isTemplate = false
        image.cacheMode = .never
        return image
    }
}
