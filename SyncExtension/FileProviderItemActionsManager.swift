//
//  FileProviderItemActionsManager.swift
//  SyncExtension
//
//  Created by Robert Garcia on 12/9/23.
//

import Foundation
import FileProvider

class FileProviderItemActionsManager{
    static let MakeAvailableOnline = NSFileProviderExtensionActionIdentifier(rawValue: "internxt.InternxtDesktop.sync.Action.AvailableOnlineOnly")
    static let MakeAvailableOffline = NSFileProviderExtensionActionIdentifier(rawValue: "internxt.InternxtDesktop.sync.Action.AvailableOffline")
    static let RefreshContent = NSFileProviderExtensionActionIdentifier(rawValue: "internxt.InternxtDesktop.sync.Action.RefreshContent")
    static let OpenWebBrowser = NSFileProviderExtensionActionIdentifier(rawValue: "internxt.InternxtDesktop.sync.Action.OpenWebBrowser")
    static let CopyInternxtLink = NSFileProviderExtensionActionIdentifier(rawValue: "internxt.InternxtDesktop.sync.Action.CopyInternxtLink")
    private static let sharedDefaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: INTERNXT_GROUP_NAME)!
        migrateLegacyOfflineItems(to: defaults)
        return defaults
    }()

    let userDefaults: UserDefaults

    init(userDefaults: UserDefaults? = nil) {
        self.userDefaults = userDefaults ?? Self.sharedDefaults
    }

    private static func migrateLegacyOfflineItems(from legacyDefaults: UserDefaults = .standard, to targetDefaults: UserDefaults) {
        guard let legacyItems = legacyDefaults.object(forKey: ConfigLoader.OFFLINE_ITEMS_KEY) as? [String] else {
            return
        }
        if !legacyItems.isEmpty {
            var merged = targetDefaults.object(forKey: ConfigLoader.OFFLINE_ITEMS_KEY) as? [String] ?? []
            for item in legacyItems where !merged.contains(item) {
                merged.append(item)
            }
            targetDefaults.set(merged, forKey: ConfigLoader.OFFLINE_ITEMS_KEY)
        }
        legacyDefaults.removeObject(forKey: ConfigLoader.OFFLINE_ITEMS_KEY)
    }
    
    private func getOfflineItemsIdentifiers() -> [String] {
        return userDefaults.object(forKey: ConfigLoader.OFFLINE_ITEMS_KEY) as? [String] ?? []
    }
        
    func makeAvailableOffline(identifier: NSFileProviderItemIdentifier) {
        var offlineItemsIdentifiers: [String] = self.getOfflineItemsIdentifiers()
            
        let alreadyOffline = offlineItemsIdentifiers.contains(where: { $0 == identifier.rawValue })
        if(alreadyOffline) {
            return
        }
        offlineItemsIdentifiers.append(identifier.rawValue)

        userDefaults.set(offlineItemsIdentifiers, forKey: ConfigLoader.OFFLINE_ITEMS_KEY)
    }
    
    func makeAvailableOnlineOnly(identifier: NSFileProviderItemIdentifier) {
        removeOfflineItems(identifiers: [identifier])
    }

    func removeOfflineItems(identifiers: [NSFileProviderItemIdentifier]) {
        guard !identifiers.isEmpty else { return }
        let offlineItemsIdentifiers: [String] = self.getOfflineItemsIdentifiers()
        guard !offlineItemsIdentifiers.isEmpty else { return }

        let idsToRemove = Set(identifiers.map(\.rawValue))
        let remaining = offlineItemsIdentifiers.filter { !idsToRemove.contains($0) }
        if remaining.count != offlineItemsIdentifiers.count {
            userDefaults.set(remaining, forKey: ConfigLoader.OFFLINE_ITEMS_KEY)
        }
    }
    
    func isAvailableOffline(identifier: NSFileProviderItemIdentifier) -> Bool {
        let offlineItemsIdentifiers: [String] = self.getOfflineItemsIdentifiers()
        
        return offlineItemsIdentifiers.contains(where: {$0 == identifier.rawValue})
    }
}
