//
//  VPNService.swift
//  InternxtDesktop
//
//  Created by Xavier Abad Gomez on 23/11/2026.
//

import AppKit
import Combine
import InternxtSwiftCore
import NetworkExtension
import SwiftUI

extension VPNZone {
    var nameKey: String { "VPN_REGION_\(rawValue)" }

    var flag: String {
        switch self {
        case .france: return "🇫🇷"
        case .germany: return "🇩🇪"
        case .poland: return "🇵🇱"
        case .canada: return "🇨🇦"
        case .unitedKingdom: return "🇬🇧"
        }
    }
}

struct VPNRegion: Identifiable, Equatable {
    let location: VPNZone
    let isAvailable: Bool

    var id: String { location.rawValue }
}

enum PublicAddressLookup: Equatable {
    case loading
    case unavailable
    case found(PublicAddress)
}

enum VPNError: Equatable {
    case extensionNotApproved
    case sessionExpired
    case zoneNotPermitted
    case proxyUnreachable
    case connectionLost
    case unknown
}

enum VPNDropWarning: Equatable {
    case none
    case unseen
    case seen
}

enum VPNViewState: Equatable {
    case checkingAvailability
    case disconnected
    case needsApproval
    case connecting(VPNZone)
    case connected(VPNZone, since: Date, publicAddress: PublicAddressLookup)
    case reconnecting(VPNZone)
    case disconnecting
    case failed(VPNError)
}

enum VPNApprovalGuide {
    case networkExtensions
    case privacyAndSecurity

    static var current: VPNApprovalGuide {
        if #available(macOS 15, *) {
            return .networkExtensions
        }
        return .privacyAndSecurity
    }

    var settingsURL: URL {
        switch self {
        case .networkExtensions:
            return URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences?extensionPointIdentifier=com.apple.system_extension.network_extension.extension-point")!
        case .privacyAndSecurity:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security")!
        }
    }
}

@MainActor
final class VPNService: ObservableObject {
    private static let logger = LogService.shared.createLogger(subsystem: .VPN, category: "VPNService")
    private static let preferredRegionKey = "VPNService.lastRegion"
    private static let freeZones: Set<VPNZone> = [.france]

    private enum Goal {
        case off
        case on(VPNSession, Step)
    }

    private enum Step: Equatable {
        case preparing
        case awaitingApproval
        case awaitingStop
        case starting
        case up(since: Date)
    }

    @Published var viewState: VPNViewState
    @Published var regions: [VPNRegion]
    @Published var selectedRegion: VPNZone
    @Published var isFreePlan: Bool
    @Published private(set) var dropWarning = VPNDropWarning.none

    private let tunnel: VPNTunnel
    private let connectTimeout: Duration
    private let authToken: () -> String?
    private let configuration: () -> VPNConfiguration
    private let now: () -> Date
    private let defaults: UserDefaults
    private let vpnEntitlement: AnyPublisher<Bool, Never>
    private let fetchZones: () async throws -> [VPNZone]
    private let fetchPublicAddress: () async throws -> PublicAddress

    private var goal = Goal.off
    private var zones: Set<VPNZone>? = VPNService.freeZones
    private var hasVPNPlan = false
    private var failure: VPNError?
    private var connectDeadline: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var tokenObserver: Task<Void, Never>?
    private var entitlementObserver: Task<Void, Never>?
    private var publicAddress = PublicAddressLookup.loading
    private var publicAddressRequest: Task<Void, Never>?
    private var dropExplanation: Task<Void, Never>?

    init(
        viewState: VPNViewState = .disconnected,
        regions: [VPNRegion] = VPNZone.allCases.map { VPNRegion(location: $0, isAvailable: $0 == .france) },
        selectedRegion: VPNZone = .france,
        isFreePlan: Bool = true,
        tunnel: VPNTunnel = SystemVPNTunnel(),
        connectTimeout: Duration = .seconds(30),
        authToken: @escaping () -> String? = { ConfigLoader().getAuthToken() },
        configuration: @escaping () -> VPNConfiguration = { ConfigLoader().getVPNConfiguration() },
        now: @escaping () -> Date = Date.init,
        defaults: UserDefaults = .standard,
        vpnEntitlement: AnyPublisher<Bool, Never> = FeaturesService.shared.$vpnEnabled.eraseToAnyPublisher(),
        fetchZones: @escaping () async throws -> [VPNZone] = { try await APIFactory.VPN.getUser().zones },
        fetchPublicAddress: @escaping () async throws -> PublicAddress = {
            try await PublicAddressAPI(baseURL: ConfigLoader().getVPNConfiguration().ipAPIURL).getPublicAddress()
        }
    ) {
        self.viewState = viewState
        self.regions = regions
        self.selectedRegion = selectedRegion
        self.isFreePlan = isFreePlan
        self.tunnel = tunnel
        self.connectTimeout = connectTimeout
        self.authToken = authToken
        self.configuration = configuration
        self.now = now
        self.defaults = defaults
        self.vpnEntitlement = vpnEntitlement
        self.fetchZones = fetchZones
        self.fetchPublicAddress = fetchPublicAddress

        tunnel.onStatusChange = { [weak self] status in self?.tunnelChanged(to: status) }
        tunnel.onFailure = { [weak self] failure in self?.extensionFailed(failure) }
        tunnel.onRegionSwitched = { [weak self] in self?.regionSwitched() }
    }

    deinit {
        tokenObserver?.cancel()
        entitlementObserver?.cancel()
        connectDeadline?.cancel()
        publicAddressRequest?.cancel()
        dropExplanation?.cancel()
    }

    func start() {
        guard entitlementObserver == nil else { return }
        zones = nil
        render()
        observeTokenRefresh()
        observeEntitlement()
        Task { [weak self] in
            await self?.tunnel.load()
        }
    }

    func select(_ region: VPNRegion) {
        guard region.isAvailable else {
            URLDictionary.UPGRADE_PLAN.open()
            return
        }
        defaults.set(region.location.rawValue, forKey: Self.preferredRegionKey)
        selectedRegion = region.location
        if case .on(var session, let step) = goal, session.location != region.location {
            session.location = region.location
            goal = .on(session, step)
            tunnel.update(session)
            if case .up = step {
                publicAddressRequest?.cancel()
                publicAddress = .loading
            }
        }
        render()
    }

    func openApprovalSettings() {
        NSWorkspace.shared.open(VPNApprovalGuide.current.settingsURL)
    }

    func connect() {
        guard viewState.acceptsConnect else { return }

        guard let token = authToken(), !token.isEmpty else {
            Self.logger.error("Cannot connect the VPN without a session token")
            turnOff(failing: .sessionExpired)
            return
        }
        let proxy = configuration()
        let session = VPNSession(proxyHost: proxy.proxyHost, proxyPort: proxy.proxyPort, location: selectedRegion, token: token)
        Self.logger.info("Connecting the VPN to \(session.location.rawValue)")
        dropExplanation?.cancel()
        dropWarning = .none
        failure = nil
        goal = .on(session, .preparing)
        render()
        guard preparation == nil else { return }
        preparation = Task { [weak self] in
            await self?.prepareWhileWanted()
            self?.preparation = nil
        }
    }

    func disconnect() {
        guard viewState.acceptsDisconnect else { return }
        Self.logger.info("Disconnecting the VPN")
        dropWarning = .none
        turnOff()
    }

    func retry() {
        guard case .failed = viewState else { return }
        connect()
    }

    func reset() {
        dropWarning = .none
        turnOff()
        defaults.removeObject(forKey: Self.preferredRegionKey)
        hasVPNPlan = false
        apply(Self.freeZones)
    }

    func markDropSeen() {
        guard dropWarning == .unseen else { return }
        dropWarning = .seen
    }

    func acknowledgeDrop() {
        dropWarning = .none
    }

    func shutdown() {
        goal = .off
        tunnel.stop()
    }

    private func prepareWhileWanted() async {
        while case .on(let session, .preparing) = goal {
            do {
                try await tunnel.prepare(session, onNeedsApproval: { [weak self] in
                    guard let self, case .on(let current, .preparing) = self.goal else { return }
                    self.goal = .on(current, .awaitingApproval)
                    self.render()
                })
            } catch is CancellationError {
                continue
            } catch {
                guard case .on = goal else { return }
                Self.logger.error("Could not prepare the VPN: \(error)")
                turnOff(failing: Self.viewError(for: error))
                return
            }
            tunnelPrepared()
            return
        }
    }

    private func tunnelPrepared() {
        guard case .on(let current, let step) = goal, step == .preparing || step == .awaitingApproval else { return }
        if tunnel.status == .disconnected {
            start(current)
        } else {
            goal = .on(current, .awaitingStop)
            startConnectDeadline()
            tunnel.stop()
            render()
        }
    }

    private func start(_ session: VPNSession) {
        do {
            try tunnel.start(session)
            goal = .on(session, .starting)
            startConnectDeadline()
            render()
        } catch {
            Self.logger.error("Could not start the VPN: \(error)")
            turnOff(failing: .proxyUnreachable)
        }
    }

    private func tunnelChanged(to status: VPNTunnelStatus) {
        switch goal {
        case .off:
            if status.isActive, status != .disconnecting {
                Self.logger.info("Stopping a VPN tunnel the app did not ask for")
                tunnel.stop()
            }
        case .on(let session, .awaitingStop):
            if status == .disconnected {
                start(session)
                return
            }
        case .on(let session, .starting):
            if status == .connected {
                connectDeadline?.cancel()
                goal = .on(session, .up(since: now()))
                Self.logger.info("VPN connected to \(session.location.rawValue)")
                handOverRefreshedToken()
                lookUpPublicAddress()
            } else if status == .disconnected {
                Self.logger.error("The VPN stopped before connecting")
                turnOff(failing: .proxyUnreachable)
                return
            }
        case .on(_, .up):
            if status == .connected {
                lookUpPublicAddress()
            } else if status == .disconnected {
                Self.logger.info("The VPN stopped without the app asking")
                goal = .off
                explainDrop()
            }
        case .on(_, .preparing), .on(_, .awaitingApproval):
            break
        }
        render()
    }

    private func extensionFailed(_ failure: VPNTunnelFailure) {
        guard case .on = goal else { return }
        Self.logger.error("VPN extension reported a failure: \(failure.rawValue)")
        let wasUp = isUp
        turnOff(failing: Self.viewError(for: failure))
        if wasUp {
            dropWarning = .unseen
        }
        if failure == .zoneNotAllowed {
            Task { [weak self] in
                await self?.loadZones()
            }
        }
    }

    private func observeEntitlement() {
        entitlementObserver = Task { [weak self, vpnEntitlement] in
            for await hasPlan in vpnEntitlement.values {
                guard let self else { return }
                self.hasVPNPlan = hasPlan
                await self.loadZones()
            }
        }
    }

    private func loadZones() async {
        guard hasVPNPlan else {
            apply(Self.freeZones)
            return
        }
        do {
            let fetched = try await fetchZones()
            guard hasVPNPlan else { return }
            apply(Set(fetched))
        } catch {
            guard hasVPNPlan else { return }
            Self.logger.error("Could not load the VPN regions: \(error)")
            apply(zones ?? Self.freeZones)
        }
    }

    private func apply(_ planZones: Set<VPNZone>) {
        let available = planZones.union(Self.freeZones)
        zones = available
        regions = VPNZone.allCases.map { VPNRegion(location: $0, isAvailable: available.contains($0)) }
        isFreePlan = !hasVPNPlan
        let preferred = defaults.string(forKey: Self.preferredRegionKey).flatMap(VPNZone.init(rawValue:))
        selectedRegion = preferred.flatMap { available.contains($0) ? $0 : nil } ?? .france
        if case .on(let session, _) = goal, !available.contains(session.location) {
            Self.logger.error("The VPN region \(session.location.rawValue) is no longer in the plan")
            let wasUp = isUp
            turnOff(failing: .zoneNotPermitted)
            if wasUp {
                dropWarning = .unseen
            }
            return
        }
        render()
    }

    private func regionSwitched() {
        guard case .on(_, .up) = goal else { return }
        lookUpPublicAddress()
        render()
    }

    private func lookUpPublicAddress() {
        publicAddressRequest?.cancel()
        publicAddress = .loading
        publicAddressRequest = Task { [weak self, fetchPublicAddress] in
            let found: PublicAddressLookup
            do {
                found = .found(try await fetchPublicAddress())
            } catch {
                guard !Task.isCancelled else { return }
                Self.logger.error("Could not look up the VPN public address: \(error)")
                found = .unavailable
            }
            guard !Task.isCancelled, let self, case .on(_, .up) = self.goal else { return }
            self.publicAddress = found
            self.render()
        }
    }

    private var isUp: Bool {
        if case .on(_, .up) = goal { return true }
        return false
    }

    private func explainDrop() {
        dropExplanation?.cancel()
        dropExplanation = Task { [weak self, tunnel] in
            let error = await tunnel.lastDisconnectError()
            guard !Task.isCancelled, let self, case .off = self.goal else { return }
            self.dropped(because: error)
        }
    }

    private func dropped(because error: Error?) {
        guard let error else {
            Self.logger.info("The VPN was turned off outside the app")
            return
        }
        let reason = error as NSError
        Self.logger.error("The VPN dropped: \(reason.domain) \(reason.code) \(reason.localizedDescription)")
        guard !(reason.domain == NEVPNConnectionErrorDomain && reason.code == NEVPNConnectionError.overslept.rawValue) else { return }
        failure = .connectionLost
        dropWarning = .unseen
        render()
    }

    private func turnOff(failing error: VPNError? = nil) {
        connectDeadline?.cancel()
        publicAddressRequest?.cancel()
        dropExplanation?.cancel()
        goal = .off
        failure = error
        tunnel.stop()
        render()
    }

    private func startConnectDeadline() {
        connectDeadline?.cancel()
        connectDeadline = Task { [weak self, connectTimeout] in
            try? await Task.sleep(for: connectTimeout)
            guard !Task.isCancelled else { return }
            self?.connectionTimedOut()
        }
    }

    private func connectionTimedOut() {
        guard case .on(_, let step) = goal, step == .awaitingStop || step == .starting else { return }
        Self.logger.error("VPN connection timed out")
        turnOff(failing: .proxyUnreachable)
    }

    private func render() {
        switch goal {
        case .off:
            if tunnel.status.isActive {
                viewState = .disconnecting
            } else if let failure {
                viewState = .failed(failure)
            } else if zones == nil {
                viewState = .checkingAvailability
            } else {
                viewState = .disconnected
            }
        case .on(_, .awaitingApproval):
            viewState = .needsApproval
        case .on(let session, .up(let since)):
            switch tunnel.status {
            case .reconnecting: viewState = .reconnecting(session.location)
            case .disconnecting: viewState = .disconnecting
            default: viewState = .connected(session.location, since: since, publicAddress: publicAddress)
            }
        case .on(let session, _):
            viewState = .connecting(session.location)
        }
    }

    private func observeTokenRefresh() {
        tokenObserver = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .authTokenDidChange) {
                self?.handOverRefreshedToken()
            }
        }
    }

    private func handOverRefreshedToken() {
        guard case .on(let session, let step) = goal, let token = authToken(), !token.isEmpty, token != session.token else { return }
        var refreshed = session
        refreshed.token = token
        goal = .on(refreshed, step)
        tunnel.update(refreshed)
        Self.logger.info("Refreshed token handed to the VPN extension")
    }

    private static func viewError(for failure: VPNTunnelFailure) -> VPNError {
        switch failure {
        case .sessionExpired: return .sessionExpired
        case .zoneNotAllowed: return .zoneNotPermitted
        case .proxyUnreachable: return .proxyUnreachable
        }
    }

    private static func viewError(for error: Error) -> VPNError {
        switch error {
        case VPNTunnelError.notApproved: return .extensionNotApproved
        default: return .unknown
        }
    }
}

private extension VPNViewState {
    var acceptsConnect: Bool {
        switch self {
        case .disconnected, .failed: return true
        default: return false
        }
    }

    var acceptsDisconnect: Bool {
        switch self {
        case .connected, .connecting, .needsApproval, .reconnecting: return true
        default: return false
        }
    }
}
