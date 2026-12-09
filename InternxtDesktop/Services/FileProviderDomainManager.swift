//
//  FileProviderDomainManager.swift
//  InternxtDesktop
//
//  Created by Robert Garcia on 1/9/23.
//

import Foundation
import FileProvider
import os.log
import InternxtSwiftCore


enum FileProviderDomainStatus {
    case Idle
    case Ready
    case FailedToInitialize
    case Initializing
}

enum FileProviderDomainScope: Equatable {
    case all
    case only([String])
}

struct RegisteredFileProviderDomain: Equatable {
    let identifier: String
    let displayName: String
    let isDisconnected: Bool
    let domain: NSFileProviderDomain

    static func == (lhs: RegisteredFileProviderDomain, rhs: RegisteredFileProviderDomain) -> Bool {
        lhs.identifier == rhs.identifier &&
        lhs.displayName == rhs.displayName &&
        lhs.isDisconnected == rhs.isDisconnected
    }
}

protocol FileProviderDomainControlling {
    func domains() async throws -> [RegisteredFileProviderDomain]
    func add(_ domain: NSFileProviderDomain) async throws
    func remove(_ domain: NSFileProviderDomain, mode: NSFileProviderManager.DomainRemovalMode) async throws -> URL?
    func remove(_ domain: NSFileProviderDomain) async throws
    func removeAllDomains() async throws
    func disconnect(_ domain: NSFileProviderDomain, reason: String, options: NSFileProviderManager.DisconnectionOptions) async throws
    func reconnect(_ domain: NSFileProviderDomain) async throws
    func signalErrorResolved(_ error: Error, for domain: NSFileProviderDomain) async throws
    func signalWorkingSetEnumerator(for domain: NSFileProviderDomain) async throws
    func makeManager(for domain: NSFileProviderDomain) -> NSFileProviderManager?
}

struct SystemFileProviderDomainController: FileProviderDomainControlling {
    func domains() async throws -> [RegisteredFileProviderDomain] {
        try await NSFileProviderManager.domains().map {
            RegisteredFileProviderDomain(
                identifier: $0.identifier.rawValue,
                displayName: $0.displayName,
                isDisconnected: $0.isDisconnected,
                domain: $0
            )
        }
    }

    func add(_ domain: NSFileProviderDomain) async throws {
        try await NSFileProviderManager.add(domain)
    }

    func remove(_ domain: NSFileProviderDomain, mode: NSFileProviderManager.DomainRemovalMode) async throws -> URL? {
        try await NSFileProviderManager.remove(domain, mode: mode)
    }

    func remove(_ domain: NSFileProviderDomain) async throws {
        try await NSFileProviderManager.remove(domain)
    }

    func removeAllDomains() async throws {
        try await NSFileProviderManager.removeAllDomains()
    }

    func disconnect(_ domain: NSFileProviderDomain, reason: String, options: NSFileProviderManager.DisconnectionOptions) async throws {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try await manager.disconnect(reason: reason, options: options)
    }

    func reconnect(_ domain: NSFileProviderDomain) async throws {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try await manager.reconnect()
    }

    func signalErrorResolved(_ error: Error, for domain: NSFileProviderDomain) async throws {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try await manager.signalErrorResolved(error)
    }

    func signalWorkingSetEnumerator(for domain: NSFileProviderDomain) async throws {
        guard let manager = NSFileProviderManager(for: domain) else { return }
        try await manager.signalEnumerator(for: .workingSet)
    }

    func makeManager(for domain: NSFileProviderDomain) -> NSFileProviderManager? {
        NSFileProviderManager(for: domain)
    }
}

class FileProviderDomainManager: ObservableObject {
    static let notAuthenticatedError = NSError(
        domain: NSFileProviderErrorDomain,
        code: NSFileProviderError.notAuthenticated.rawValue
    )
  
    static let defaultPostRemovalCooldownNanoseconds: UInt64 = 2_000_000_000

    let logger = LogService.shared.createLogger(subsystem: .InternxtDesktop, category: "DomainManager")
    lazy var manager: NSFileProviderManager? = nil
    var managerDomain: NSFileProviderDomain? = nil
    @Published var domainStatus: FileProviderDomainStatus = .Idle
    @Published var lastPreservedDataURL: URL? = nil
    private let controller: FileProviderDomainControlling
    private let postRemovalCooldownNanoseconds: UInt64
    private let uptimeNanoseconds: () -> UInt64
    private let sleep: (UInt64) async throws -> Void
    private var lastDomainRemovalUptimeNs: UInt64? = nil
    private var pendingDomainTransitionTask: Task<Void, Never>? = nil

    init(
        controller: FileProviderDomainControlling = SystemFileProviderDomainController(),
        postRemovalCooldownNanoseconds: UInt64 = FileProviderDomainManager.defaultPostRemovalCooldownNanoseconds,
        uptimeNanoseconds: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        sleep: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.controller = controller
        self.postRemovalCooldownNanoseconds = postRemovalCooldownNanoseconds
        self.uptimeNanoseconds = uptimeNanoseconds
        self.sleep = sleep
    }

    public func initFileProviderForUser(user: DriveUser) async throws {
        await pendingDomainTransitionTask?.value

        do {
            self.updateStatus(newStatus: .Initializing)
            let identifier = NSFileProviderDomainIdentifier(rawValue: user.uuid)
            let existingDomains = (try? await controller.domains()) ?? []
            let activeDomain: NSFileProviderDomain

            if let existing = existingDomains.first(where: { $0.identifier == user.uuid }) {
                activeDomain = existing.domain
                self.logger.info("✅ Domain \(identifier.rawValue) already exists, reusing it (disconnected: \(existing.isDisconnected))")
                if existing.isDisconnected {
                    try await controller.reconnect(activeDomain)
                    self.logger.info("🔗 Reconnected FileProvider domain \(identifier.rawValue)")
                }
                do {
                    try await controller.signalErrorResolved(Self.notAuthenticatedError, for: activeDomain)
                } catch {
                    self.logger.warning("⚠️ Failed to signal notAuthenticated resolved for \(identifier.rawValue): \(error.localizedDescription)")
                }
            } else {
                try await waitForPostRemovalCooldownIfNeeded()
                let domain = NSFileProviderDomain(identifier: identifier, displayName: "")
                self.logger.info("➕ Domain \(identifier.rawValue) not found, adding it")
                try await controller.add(domain)
                activeDomain = domain
            }

            self.manager = controller.makeManager(for: activeDomain)
            self.managerDomain = activeDomain
            do {
                try await controller.signalWorkingSetEnumerator(for: activeDomain)
            } catch {
                self.logger.warning("⚠️ Failed to signal working set enumerator for \(identifier.rawValue): \(error.localizedDescription)")
            }
            self.logger.info("📦 FileProvider domain is ready with identifier \(identifier.rawValue)")
            self.updateStatus(newStatus: .Ready)
            return
        } catch {
            self.updateStatus(newStatus: .FailedToInitialize)
            throw error
        }
    }

    public func retryFileProviderInit(user: DriveUser) async throws {
        try await controller.removeAllDomains()
        lastDomainRemovalUptimeNs = uptimeNanoseconds()
        try await self.initFileProviderForUser(user: user)
    }

    public func scheduleDisconnectDomains(
        scope: FileProviderDomainScope,
        reason: String = "Session expired. Sign in to Internxt Drive to resume syncing."
    ) {
        let previousTask = pendingDomainTransitionTask
        pendingDomainTransitionTask = Task {
            await previousTask?.value
            await self.disconnectDomainsInternal(scope: scope, reason: reason)
        }
    }

    public func disconnectDomains(
        scope: FileProviderDomainScope,
        reason: String = "Session expired. Sign in to Internxt Drive to resume syncing."
    ) async {
        await pendingDomainTransitionTask?.value
        await disconnectDomainsInternal(scope: scope, reason: reason)
    }

    private func disconnectDomainsInternal(scope: FileProviderDomainScope, reason: String) async {
        if case .only(let identifiers) = scope, identifiers.isEmpty {
            self.logger.info("ℹ️ Skipping FileProvider domain disconnect: no target domain identifiers")
            self.manager = nil
            self.managerDomain = nil
            self.updateStatus(newStatus: .Idle)
            return
        }

        self.logger.info("🔌 Disconnecting FileProvider domain(s) while preserving local offline cache")
        do {
            let activeDomains = try await controller.domains()
            let targets = filterDomains(activeDomains, scope: scope)
            for domain in targets {
                guard !domain.isDisconnected else {
                    self.logger.info("ℹ️ Domain '\(domain.identifier)' is already disconnected")
                    continue
                }
                do {
                    try await controller.disconnect(domain.domain, reason: reason, options: [.temporary])
                    self.logger.info("🔌 Disconnected domain '\(domain.identifier)' (cache preserved)")
                } catch {
                    self.logger.error("❌ Failed to disconnect domain '\(domain.identifier)': \(error.localizedDescription)")
                }
            }
        } catch {
            self.logger.error("❌ Failed to enumerate domains during disconnect: \(error.localizedDescription)")
        }
        self.manager = nil
        self.managerDomain = nil
        self.updateStatus(newStatus: .Idle)
    }

    public func scheduleExitDomain(scope: FileProviderDomainScope) {
        let previousTask = pendingDomainTransitionTask
        pendingDomainTransitionTask = Task {
            await previousTask?.value
            await self.exitDomainInternal(scope: scope)
        }
    }

    public func exitDomain(scope: FileProviderDomainScope) async {
        await pendingDomainTransitionTask?.value
        await exitDomainInternal(scope: scope)
    }

    public func removeForeignDomains(keeping validIdentifiers: Set<String>) async {
        await pendingDomainTransitionTask?.value
        do {
            let activeDomains = try await controller.domains()
            let foreignDomains = activeDomains.filter { !validIdentifiers.contains($0.identifier) }
            guard !foreignDomains.isEmpty else { return }

            self.logger.info("🧹 Removing \(foreignDomains.count) foreign FileProvider domain(s) after account/workspace change")
            for domain in foreignDomains {
                await removeDomainPreservingDirtyData(domain)
            }
        } catch {
            self.logger.error("❌ Failed to enumerate domains while removing foreign domains: \(error.localizedDescription)")
        }
    }

    private func exitDomainInternal(scope: FileProviderDomainScope) async {
        if case .only(let identifiers) = scope, identifiers.isEmpty {
            self.logger.info("ℹ️ Skipping FileProvider domain cleanup: no target domain identifiers")
            self.manager = nil
            self.managerDomain = nil
            self.updateStatus(newStatus: .Idle)
            return
        }

        self.logger.info("🧹 Cleaning up FileProvider domain")
        do {
            let activeDomains = try await controller.domains()
            let targets = filterDomains(activeDomains, scope: scope)
            for domain in targets {
                await removeDomainPreservingDirtyData(domain)
            }
        } catch {
            self.logger.error("❌ Failed to enumerate domains during exitDomain: \(error)")
        }
        self.manager = nil
        self.managerDomain = nil
        self.updateStatus(newStatus: .Idle)
    }

    private func removeDomainPreservingDirtyData(_ domain: RegisteredFileProviderDomain) async {
        do {
            let preservedURL = try await controller.remove(domain.domain, mode: .preserveDirtyUserData)
            lastDomainRemovalUptimeNs = uptimeNanoseconds()
            if let preservedURL {
                self.logger.warning("📁 Domain '\(domain.identifier)' removed — unsynced files preserved at: \(preservedURL.path)")
                DispatchQueue.main.async {
                    self.lastPreservedDataURL = preservedURL
                }
            } else {
                self.logger.info("📁 Domain '\(domain.identifier)' removed cleanly (no unsynced files to preserve)")
            }
        } catch {
            self.logger.error("❌ Failed to remove domain '\(domain.identifier)' with preserveDirtyUserData: \(error.localizedDescription)")
            try? await controller.remove(domain.domain)
            lastDomainRemovalUptimeNs = uptimeNanoseconds()
        }
    }

    private func waitForPostRemovalCooldownIfNeeded() async throws {
        guard postRemovalCooldownNanoseconds > 0, let removalTime = lastDomainRemovalUptimeNs else {
            return
        }
        let current = uptimeNanoseconds()
        let elapsed = current >= removalTime ? (current - removalTime) : 0
        if elapsed < postRemovalCooldownNanoseconds {
            let remaining = postRemovalCooldownNanoseconds - elapsed
            let remainingSeconds = Double(remaining) / 1_000_000_000
            self.logger.info("⏳ Waiting \(String(format: "%.2f", remainingSeconds))s for Finder/fileproviderd to finish domain removal cleanup before adding new domain")
            try await sleep(remaining)
        }
        lastDomainRemovalUptimeNs = nil
    }

    private func filterDomains(
        _ domains: [RegisteredFileProviderDomain],
        scope: FileProviderDomainScope
    ) -> [RegisteredFileProviderDomain] {
        switch scope {
        case .all:
            return domains
        case .only(let identifiers):
            guard !identifiers.isEmpty else {
                return []
            }
            let allowed = Set(identifiers)
            return domains.filter { allowed.contains($0.identifier) }
        }
    }

    private func updateStatus(newStatus: FileProviderDomainStatus) {
        DispatchQueue.main.async {
            self.domainStatus = newStatus
        }
    }

    public func initFileProviderForUserWorkspace(user: DriveUser, workspaces: [AvailableWorkspace]) async throws {
        await pendingDomainTransitionTask?.value

        guard !workspaces.isEmpty else {
            return
        }

        let workspaceId = workspaces[0].workspaceUser.workspaceId
        let existingDomains = (try? await controller.domains()) ?? []
        let activeDomain: NSFileProviderDomain

        if let existing = existingDomains.first(where: { $0.identifier == workspaceId }) {
            activeDomain = existing.domain
            self.logger.info("✅ Workspace domain \(workspaceId) already exists, reusing it (disconnected: \(existing.isDisconnected))")
            if existing.isDisconnected {
                try await controller.reconnect(activeDomain)
                self.logger.info("🔗 Reconnected workspace FileProvider domain \(workspaceId)")
            }
            try? await controller.signalErrorResolved(Self.notAuthenticatedError, for: activeDomain)
        } else {
            try await waitForPostRemovalCooldownIfNeeded()
            let identifier = NSFileProviderDomainIdentifier(rawValue: workspaceId)
            let domain = NSFileProviderDomain(identifier: identifier, displayName: "for Business")
            try await controller.add(domain)
            activeDomain = domain
        }

        try? await controller.signalWorkingSetEnumerator(for: activeDomain)
        self.logger.info("📦 FileProvider domain workspace is ready with identifier \(workspaceId)")
    }

    func removeSpecificDomain(workspaceId: String) async throws {
        let domains = try await controller.domains()

        if let domainToRemove = domains.first(where: { $0.identifier == workspaceId }) {
            try await controller.remove(domainToRemove.domain)
            lastDomainRemovalUptimeNs = uptimeNanoseconds()
            self.logger.info("✅ Domain Deleted: \(workspaceId)")
        } else {
            self.logger.info("⚠️ Domain not found: \(workspaceId)")
        }
    }
}
