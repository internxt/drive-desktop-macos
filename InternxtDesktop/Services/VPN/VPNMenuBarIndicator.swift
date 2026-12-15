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
    private static let connectedIcon = icon(dot: .systemGreen)
    private static let droppedIcon = icon(dot: NSColor(named: "Orange") ?? .systemOrange)

    private let button: NSStatusBarButton
    private var subscription: AnyCancellable?

    init(button: NSStatusBarButton, vpnService: VPNService) {
        self.button = button
        subscription = vpnService.$viewState
            .combineLatest(vpnService.$dropWarning)
            .sink { [weak self] viewState, dropWarning in
                self?.show(viewState: viewState, dropWarning: dropWarning)
            }
    }

    private func show(viewState: VPNViewState, dropWarning: VPNDropWarning) {
        let status: (image: NSImage?, description: String?)
        switch (dropWarning, viewState) {
        case (.unseen, _):
            status = (Self.droppedIcon, NSLocalizedString("MENU_BAR_VPN_DISCONNECTED", comment: ""))
        case (_, .connected), (_, .reconnecting):
            status = (Self.connectedIcon, NSLocalizedString("MENU_BAR_VPN_CONNECTED", comment: ""))
        default:
            status = (NSImage(named: "Icon"), nil)
        }
        button.image = status.image
        button.toolTip = status.description
        button.setAccessibilityLabel(status.description.map { "Internxt Drive, \($0)" } ?? "Internxt Drive")
    }

    private static func icon(dot: NSColor) -> NSImage? {
        guard let glyph = NSImage(named: "Icon") else { return nil }
        let image = NSImage(size: glyph.size, flipped: false) { bounds in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let dotDiameter: CGFloat = 7
            let cutOut: CGFloat = 1.5
            let dotBounds = NSRect(x: bounds.maxX - dotDiameter - 0.5, y: bounds.minY + 0.5, width: dotDiameter, height: dotDiameter)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            glyph.draw(in: bounds)
            NSColor.labelColor.set()
            bounds.fill(using: .sourceAtop)
            context.setBlendMode(.clear)
            context.fillEllipse(in: dotBounds.insetBy(dx: -cutOut, dy: -cutOut))
            context.endTransparencyLayer()
            dot.setFill()
            NSBezierPath(ovalIn: dotBounds).fill()
            return true
        }
        image.isTemplate = false
        image.cacheMode = .never
        return image
    }
}
