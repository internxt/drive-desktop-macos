//
//  VPNMenuBarIndicator.swift
//  InternxtDesktop
//
//  Created by Xavier Abad Gomez on 15/12/2026.
//

import AppKit
import Combine

@MainActor
final class VPNMenuBarIndicator {
    private static let droppedIcon = warningIcon()

    private let button: NSStatusBarButton
    private var subscription: AnyCancellable?

    init(button: NSStatusBarButton, vpnService: VPNService) {
        self.button = button
        subscription = vpnService.$dropWarning
            .sink { [weak self] dropWarning in
                self?.show(dropped: dropWarning == .unseen)
            }
    }

    private func show(dropped: Bool) {
        let description = dropped ? NSLocalizedString("MENU_BAR_VPN_DISCONNECTED", comment: "") : nil
        button.image = dropped ? Self.droppedIcon : NSImage(named: "Icon")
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
