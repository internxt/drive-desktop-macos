//
//  FileProviderEnumerator.swift
//  SyncExtension
//
//  Created by Robert Garcia on 30/7/23.
//

import FileProvider
import InternxtSwiftCore


// Build anchor from this format: filesLasUpdatedAtDate;foldersLastUpdatedAtDate
let initialAnchor = "\(dateToAnchor(Date()));\(dateToAnchor(Date()))"
   
class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    let logger = syncExtensionLogger
    private let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    private let anchor = NSFileProviderSyncAnchor(initialAnchor.data(using: .utf8)!)
    private let user: DriveUser
    private let domain: NSFileProviderDomain
    private let workspace: [AvailableWorkspace]
    private let authManager: AuthManager
    init(user: DriveUser, enumeratedItemIdentifier: NSFileProviderItemIdentifier , domain: NSFileProviderDomain, workspace: [AvailableWorkspace], authManager: AuthManager = AuthManager()) {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        self.user = user
        self.domain = domain
        self.workspace = workspace
        self.authManager = authManager
        super.init()
    }

    private func runWithFreshToken(_ work: @escaping () -> Void) {
        guard (try? authManager.needRefreshToken().needsRefresh) == true else {
            work()
            return
        }

        Task {
            do {
                let refreshed = try await self.authManager.ensureFreshTokenIfNeeded()
                if refreshed {
                    self.logger.info("Auth tokens refreshed successfully before enumeration")
                }
            } catch {
                self.logger.error(["Cannot refresh tokens before enumeration, something went wrong", error])
                error.reportToSentry()
            }
            work()
        }
    }

    func invalidate() {
        // TODO: perform invalidation of server connection if necessary
    }
    
   


    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
     
        self.logger.info("🔵 Enumerating items for \(self.enumeratedItemIdentifier.rawValue)")
        
        if self.enumeratedItemIdentifier == .workingSet {
            observer.didEnumerate([])
            
            observer.finishEnumerating(upTo: nil)
            return
        }
        
        // List trash items
        if self.enumeratedItemIdentifier == .trashContainer {
            observer.didEnumerate([])
            observer.finishEnumerating(upTo: nil)
            return
        }
        
        
        let suggestedPageSize: Int = observer.suggestedPageSize ?? 50
        let isPersonalDrive = domain.identifier.rawValue ==  user.uuid
        let limit = suggestedPageSize > 50 ? 50 : suggestedPageSize

        runWithFreshToken {
            if isPersonalDrive {
                EnumerateFolderItemsUseCase(user: self.user, enumeratedItemIdentifier: self.enumeratedItemIdentifier, for: observer, from: page).run(limit: limit)
            } else {
                EnumerateFolderItemsWorkspaceUseCase(user: self.user, enumeratedItemIdentifier: self.enumeratedItemIdentifier, for: observer, from: page, workspace: self.workspace).run(limit: limit)
            }
        }
    }
    
    
    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        guard !isUpdateMandatory else {
            self.logger.warning("⚠️ Skipping enumerateChanges: mandatory update required.")
            observer.finishEnumeratingWithError(
                NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue, userInfo: [NSLocalizedDescriptionKey: "Application update required"])
            )
            return
        }

        let isPersonalDrive = domain.identifier.rawValue ==  user.uuid

        runWithFreshToken {
            if isPersonalDrive {
                GetRemoteChangesUseCase(observer: observer, anchor: anchor, user: self.user).run()
            } else {
                GetRemoteChangesUseCaseWorkspace(observer: observer, anchor: anchor, workspace: self.workspace).run()
            }
        }
    }
    
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler(anchor)
    }

  
}
