//
//  InternxtDesktopTests.swift
//  InternxtDesktopTests
//
//  Created by Patricio Tovar on 19/7/24.
//

import XCTest
import FileProvider
import InternxtSwiftCore
@testable import Internxt

final class InternxtDesktopTests: XCTestCase {
    private var suiteName: String!
    private var testDefaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "test.internxt.fix1.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDownWithError() throws {
        testDefaults.removePersistentDomain(forName: suiteName)
        testDefaults = nil
    }

    // MARK: - Helpers

    private func makeDriveUser(uuid: String, email: String = "user@internxt.com") throws -> DriveUser {
        let json = """
        {
            "email": "\(email)",
            "avatar": null,
            "bridgeUser": "bridge-\(uuid)",
            "bucket": "bucket-\(uuid)",
            "createdAt": "2026-01-01T00:00:00.000Z",
            "name": "Test",
            "lastname": "User",
            "root_folder_id": 123,
            "userId": "id-\(uuid)",
            "username": "testuser",
            "uuid": "\(uuid)"
        }
        """
        return try JSONDecoder().decode(DriveUser.self, from: Data(json.utf8))
    }

    private func makeWorkspace(workspaceId: String) throws -> AvailableWorkspace {
        let json = """
        {
            "workspaceUser": {
                "id": "wu-1",
                "memberId": "member-1",
                "key": "encrypted-key",
                "workspaceId": "\(workspaceId)",
                "rootFolderId": "root-ws-1",
                "spaceLimit": 1000,
                "driveUsage": 100,
                "backupsUsage": 0,
                "deactivated": false,
                "member": null,
                "createdAt": "2026-01-01T00:00:00.000Z",
                "updatedAt": "2026-01-01T00:00:00.000Z"
            },
            "workspace": {
                "id": "\(workspaceId)",
                "ownerId": "owner-1",
                "address": "Test Address",
                "name": "Test Workspace",
                "description": "",
                "avatar": null,
                "defaultTeamId": "team-1",
                "workspaceUserId": "wu-1",
                "setupCompleted": true,
                "rootFolderId": "root-ws-1",
                "numberOfSeats": 5,
                "phoneNumber": null,
                "createdAt": "2026-01-01T00:00:00.000Z",
                "updatedAt": "2026-01-01T00:00:00.000Z"
            }
        }
        """
        return try JSONDecoder().decode(AvailableWorkspace.self, from: Data(json.utf8))
    }

    // MARK: - AuthManager & ConfigLoader Session Preservation Tests

    func test_signOutSessionExpired_clearsSensitiveCredentialsAndPreservesUserMetadata() throws {
        let config = ConfigLoader(userDefaults: testDefaults)
        let user = try makeDriveUser(uuid: "user-uuid-1")
        let workspace = try makeWorkspace(workspaceId: "workspace-uuid-1")

        try config.setAuthToken(authToken: "jwt-token")
        try config.setMnemonic(mnemonic: "word1 word2 word3")
        try config.setPrivateKey(privateKey: "private-key")
        try config.setUser(user: user)
        try config.setAvailableWorkspaces(workspaces: [workspace])

        let authManager = AuthManager(config: config)
        XCTAssertTrue(authManager.isLoggedIn)

        try authManager.signOut(reason: .sessionExpired)

        XCTAssertFalse(authManager.isLoggedIn)
        XCTAssertEqual(authManager.lastSignOutReason, .sessionExpired)
        XCTAssertEqual(authManager.lastSignedOutDomainIdentifiers, ["user-uuid-1", "workspace-uuid-1"])
        XCTAssertTrue(config.isSessionExpired())
        XCTAssertEqual(config.getLastSignOutReason(), .sessionExpired)
        XCTAssertEqual(config.getLastUserUUID(), "user-uuid-1")

        // Sensitive credentials removed
        XCTAssertNil(config.getAuthToken())
        XCTAssertNil(config.getMnemonic())
        XCTAssertNil(config.getPrivateKey())
        XCTAssertNil(config.getWorkspaceCredentials())

        // Non-sensitive domain metadata preserved
        XCTAssertEqual(config.getUser()?.uuid, "user-uuid-1")
        XCTAssertEqual(config.getWorkspaces()?.first?.workspaceUser.workspaceId, "workspace-uuid-1")
    }

    func test_signOutUserInitiated_clearsUserMetadataAndLastUserUUID() throws {
        let config = ConfigLoader(userDefaults: testDefaults)
        let user = try makeDriveUser(uuid: "user-uuid-2")

        try config.setAuthToken(authToken: "jwt-token")
        try config.setMnemonic(mnemonic: "word1 word2 word3")
        try config.setUser(user: user)

        let authManager = AuthManager(config: config)
        try authManager.signOut(reason: .userInitiated)

        XCTAssertFalse(authManager.isLoggedIn)
        XCTAssertEqual(authManager.lastSignOutReason, .userInitiated)
        XCTAssertEqual(authManager.lastSignedOutDomainIdentifiers, ["user-uuid-2"])
        XCTAssertFalse(config.isSessionExpired())
        XCTAssertNil(config.getAuthToken())
        XCTAssertNil(config.getMnemonic())
        XCTAssertNil(config.getUser())
        XCTAssertNil(config.getLastUserUUID())
    }

    func test_completeSessionActivation_resetsExpiredFlagsAndRecordsUserUUID() throws {
        let config = ConfigLoader(userDefaults: testDefaults)
        let user = try makeDriveUser(uuid: "user-uuid-3")
        try config.setAuthToken(authToken: "jwt-token")
        try config.setMnemonic(mnemonic: "word1 word2 word3")
        try config.setUser(user: user)

        let authManager = AuthManager(config: config)
        try authManager.signOut(reason: .sessionExpired)
        XCTAssertTrue(config.isSessionExpired())

        authManager.completeSessionActivation(forUserUUID: user.uuid)

        XCTAssertFalse(config.isSessionExpired())
        XCTAssertNil(config.getLastSignOutReason())
        XCTAssertNil(authManager.lastSignOutReason)
        XCTAssertEqual(config.getLastUserUUID(), user.uuid)
        XCTAssertTrue(authManager.lastSignedOutDomainIdentifiers.isEmpty)
    }

    func test_signOutSessionExpired_preservesOfflineItems() throws {
        let config = ConfigLoader(userDefaults: testDefaults)
        let user = try makeDriveUser(uuid: "user-uuid-offline-1")
        try config.setAuthToken(authToken: "jwt-token")
        try config.setMnemonic(mnemonic: "word1 word2 word3")
        try config.setUser(user: user)
        testDefaults.set(["101", "file-uuid-1"], forKey: ConfigLoader.OFFLINE_ITEMS_KEY)

        let authManager = AuthManager(config: config)
        try authManager.signOut(reason: .sessionExpired)

        XCTAssertEqual(testDefaults.stringArray(forKey: ConfigLoader.OFFLINE_ITEMS_KEY), ["101", "file-uuid-1"])
    }

    func test_signOutUserInitiatedAndAccountSwitch_clearsOfflineItems() throws {
        for reason in [SignOutReason.userInitiated, SignOutReason.accountSwitch] {
            let config = ConfigLoader(userDefaults: testDefaults)
            let user = try makeDriveUser(uuid: "user-uuid-\(reason.rawValue)")
            try config.setAuthToken(authToken: "jwt-token")
            try config.setMnemonic(mnemonic: "word1 word2 word3")
            try config.setUser(user: user)
            testDefaults.set(["202", "file-uuid-2"], forKey: ConfigLoader.OFFLINE_ITEMS_KEY)

            let authManager = AuthManager(config: config)
            try authManager.signOut(reason: reason)

            XCTAssertNil(testDefaults.object(forKey: ConfigLoader.OFFLINE_ITEMS_KEY))
        }
    }

    func test_completeSessionActivation_clearsOfflineItemsOnlyWhenUserChanges() throws {
        let config = ConfigLoader(userDefaults: testDefaults)
        let user1 = try makeDriveUser(uuid: "user-uuid-a")
        try config.setAuthToken(authToken: "jwt-token")
        try config.setMnemonic(mnemonic: "word1 word2 word3")
        try config.setUser(user: user1)
        testDefaults.set(["303"], forKey: ConfigLoader.OFFLINE_ITEMS_KEY)

        let authManager = AuthManager(config: config)
        try authManager.signOut(reason: .sessionExpired)

        // Same account reconnect preserves offline items
        authManager.completeSessionActivation(forUserUUID: user1.uuid)
        XCTAssertEqual(testDefaults.stringArray(forKey: ConfigLoader.OFFLINE_ITEMS_KEY), ["303"])

        // Switching to a different account clears previous account's offline items
        authManager.completeSessionActivation(forUserUUID: "user-uuid-b")
        XCTAssertNil(testDefaults.object(forKey: ConfigLoader.OFFLINE_ITEMS_KEY))
    }

    // MARK: - FileProviderDomainManager Tests

    func test_disconnectDomains_usesTemporaryOptionAndNeverRemovesDomain() async {
        let fake = FakeFileProviderDomainController(initialDomains: [
            RegisteredFileProviderDomain(
                identifier: "user-uuid-1",
                displayName: "",
                isDisconnected: false,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("user-uuid-1"), displayName: "")
            )
        ])
        let manager = FileProviderDomainManager(controller: fake)

        await manager.disconnectDomains(scope: .only(["user-uuid-1"]), reason: "Session expired")

        XCTAssertEqual(fake.disconnectedCalls.count, 1)
        XCTAssertEqual(fake.disconnectedCalls.first?.identifier, "user-uuid-1")
        XCTAssertEqual(fake.disconnectedCalls.first?.options, [.temporary])
        XCTAssertTrue(fake.removedIdentifiers.isEmpty)
        XCTAssertEqual(fake.registeredDomains.count, 1)
        XCTAssertTrue(fake.registeredDomains[0].isDisconnected)
    }

    func test_disconnectDomains_withEmptyOnlyScope_isNoOpAndDoesNotDisconnectAnyDomain() async {
        let fake = FakeFileProviderDomainController(initialDomains: [
            RegisteredFileProviderDomain(
                identifier: "user-uuid-1",
                displayName: "",
                isDisconnected: false,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("user-uuid-1"), displayName: "")
            )
        ])
        let manager = FileProviderDomainManager(controller: fake)

        await manager.disconnectDomains(scope: .only([]), reason: "Session expired")

        XCTAssertTrue(fake.disconnectedCalls.isEmpty)
        XCTAssertTrue(fake.removedIdentifiers.isEmpty)
        XCTAssertFalse(fake.registeredDomains[0].isDisconnected)
    }

    func test_initFileProviderForUser_reconnectsExistingDisconnectedDomainWithoutAddingOrRemoving() async throws {
        let user = try makeDriveUser(uuid: "user-uuid-1")
        let fake = FakeFileProviderDomainController(initialDomains: [
            RegisteredFileProviderDomain(
                identifier: "user-uuid-1",
                displayName: "",
                isDisconnected: true,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("user-uuid-1"), displayName: "")
            )
        ])
        let manager = FileProviderDomainManager(controller: fake)

        try await manager.initFileProviderForUser(user: user)

        XCTAssertTrue(fake.addedIdentifiers.isEmpty)
        XCTAssertTrue(fake.removedIdentifiers.isEmpty)
        XCTAssertEqual(fake.reconnectedIdentifiers, ["user-uuid-1"])
        XCTAssertEqual(fake.resolvedErrorIdentifiers, ["user-uuid-1"])
        XCTAssertEqual(fake.signaledIdentifiers, ["user-uuid-1"])
        XCTAssertFalse(fake.registeredDomains[0].isDisconnected)
    }

    func test_initFileProviderForUser_addsDomainWhenMissingAndSignalsWorkingSet() async throws {
        let user = try makeDriveUser(uuid: "user-uuid-new")
        let fake = FakeFileProviderDomainController(initialDomains: [])
        let manager = FileProviderDomainManager(controller: fake)

        try await manager.initFileProviderForUser(user: user)

        XCTAssertEqual(fake.addedIdentifiers, ["user-uuid-new"])
        XCTAssertTrue(fake.reconnectedIdentifiers.isEmpty)
        XCTAssertEqual(fake.signaledIdentifiers, ["user-uuid-new"])
    }

    func test_exitDomain_removesOnlyMatchingIdentifiersAndRecordsPreservedURL() async {
        let preserved = URL(fileURLWithPath: "/tmp/preserved-test")
        let fake = FakeFileProviderDomainController(
            initialDomains: [
                RegisteredFileProviderDomain(
                    identifier: "user-uuid-1",
                    displayName: "",
                    isDisconnected: false,
                    domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("user-uuid-1"), displayName: "")
                ),
                RegisteredFileProviderDomain(
                    identifier: "other-domain",
                    displayName: "Other",
                    isDisconnected: false,
                    domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("other-domain"), displayName: "Other")
                )
            ],
            preservedURLToReturn: preserved
        )
        let manager = FileProviderDomainManager(controller: fake)

        await manager.exitDomain(scope: .only(["user-uuid-1"]))

        XCTAssertEqual(fake.removedIdentifiers, ["user-uuid-1"])
        XCTAssertEqual(fake.registeredDomains.map(\.identifier), ["other-domain"])

        let expectation = expectation(description: "lastPreservedDataURL updated on main queue")
        DispatchQueue.main.async {
            XCTAssertEqual(manager.lastPreservedDataURL, preserved)
            expectation.fulfill()
        }
        await fulfillment(of: [expectation], timeout: 1.0)
    }

    func test_exitDomain_withEmptyOnlyScope_isNoOpAndDoesNotRemoveAnyDomain() async {
        let fake = FakeFileProviderDomainController(initialDomains: [
            RegisteredFileProviderDomain(
                identifier: "user-uuid-1",
                displayName: "",
                isDisconnected: false,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("user-uuid-1"), displayName: "")
            )
        ])
        let manager = FileProviderDomainManager(controller: fake)

        await manager.exitDomain(scope: .only([]))

        XCTAssertTrue(fake.removedIdentifiers.isEmpty)
        XCTAssertEqual(fake.registeredDomains.map(\.identifier), ["user-uuid-1"])
    }

    func test_exitDomain_withAllScope_removesAllDomains() async {
        let fake = FakeFileProviderDomainController(initialDomains: [
            RegisteredFileProviderDomain(
                identifier: "user-uuid-1",
                displayName: "",
                isDisconnected: false,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("user-uuid-1"), displayName: "")
            ),
            RegisteredFileProviderDomain(
                identifier: "workspace-uuid-1",
                displayName: "for Business",
                isDisconnected: false,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("workspace-uuid-1"), displayName: "for Business")
            )
        ])
        let manager = FileProviderDomainManager(controller: fake)

        await manager.exitDomain(scope: .all)

        XCTAssertEqual(fake.removedIdentifiers, ["user-uuid-1", "workspace-uuid-1"])
        XCTAssertTrue(fake.registeredDomains.isEmpty)
    }

    func test_removeForeignDomains_removesPreviousUserDomainAndKeepsNewUserDomain() async {
        let fake = FakeFileProviderDomainController(initialDomains: [
            RegisteredFileProviderDomain(
                identifier: "old-user",
                displayName: "",
                isDisconnected: true,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("old-user"), displayName: "")
            ),
            RegisteredFileProviderDomain(
                identifier: "new-user",
                displayName: "",
                isDisconnected: false,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("new-user"), displayName: "")
            )
        ])
        let manager = FileProviderDomainManager(controller: fake)

        await manager.removeForeignDomains(keeping: ["new-user"])

        XCTAssertEqual(fake.removedIdentifiers, ["old-user"])
        XCTAssertEqual(fake.registeredDomains.map(\.identifier), ["new-user"])
    }

    func test_initFileProviderForUserWorkspace_reconnectsExistingWorkspaceDomain() async throws {
        let user = try makeDriveUser(uuid: "user-uuid-1")
        let workspace = try makeWorkspace(workspaceId: "ws-uuid-1")
        let fake = FakeFileProviderDomainController(initialDomains: [
            RegisteredFileProviderDomain(
                identifier: "ws-uuid-1",
                displayName: "for Business",
                isDisconnected: true,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("ws-uuid-1"), displayName: "for Business")
            )
        ])
        let manager = FileProviderDomainManager(controller: fake)

        try await manager.initFileProviderForUserWorkspace(user: user, workspaces: [workspace])

        XCTAssertTrue(fake.addedIdentifiers.isEmpty)
        XCTAssertEqual(fake.reconnectedIdentifiers, ["ws-uuid-1"])
        XCTAssertEqual(fake.resolvedErrorIdentifiers, ["ws-uuid-1"])
        XCTAssertEqual(fake.signaledIdentifiers, ["ws-uuid-1"])
    }

    func test_accountSwitch_waitsPostRemovalCooldownBetweenRemovingForeignDomainAndAddingNewDomain() async throws {
        let newUser = try makeDriveUser(uuid: "new-user")
        var events: [String] = []
        var sleepCalls: [UInt64] = []
        let fake = FakeFileProviderDomainController(
            initialDomains: [
                RegisteredFileProviderDomain(
                    identifier: "old-user",
                    displayName: "",
                    isDisconnected: true,
                    domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("old-user"), displayName: "")
                )
            ],
            onEvent: { events.append($0) }
        )
        let manager = FileProviderDomainManager(
            controller: fake,
            postRemovalCooldownNanoseconds: 2_000_000_000,
            uptimeNanoseconds: { 10_000_000_000 },
            sleep: { ns in
                sleepCalls.append(ns)
                events.append("sleep:\(ns)")
            }
        )

        await manager.removeForeignDomains(keeping: [newUser.uuid])
        try await manager.initFileProviderForUser(user: newUser)

        XCTAssertEqual(sleepCalls, [2_000_000_000])
        XCTAssertEqual(events, ["remove:old-user", "sleep:2000000000", "add:new-user"])
    }

    func test_initFileProviderForUser_skipsCooldownWhenAlreadyElapsedOrWhenReconnecting() async throws {
        let user = try makeDriveUser(uuid: "user-uuid-1")
        var currentTime: UInt64 = 10_000_000_000
        var sleepCalls: [UInt64] = []
        let fake = FakeFileProviderDomainController(initialDomains: [
            RegisteredFileProviderDomain(
                identifier: "old-user",
                displayName: "",
                isDisconnected: false,
                domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("old-user"), displayName: "")
            )
        ])
        let manager = FileProviderDomainManager(
            controller: fake,
            postRemovalCooldownNanoseconds: 2_000_000_000,
            uptimeNanoseconds: { currentTime },
            sleep: { sleepCalls.append($0) }
        )

        await manager.exitDomain(scope: .only(["old-user"]))
        // Simulate 3 seconds elapsed during normal manual logout -> login
        currentTime += 3_000_000_000
        try await manager.initFileProviderForUser(user: user)

        XCTAssertTrue(sleepCalls.isEmpty)
        XCTAssertEqual(fake.addedIdentifiers, ["user-uuid-1"])
    }

    func test_retryFileProviderInit_waitsPostRemovalCooldownBeforeReaddingDomain() async throws {
        let user = try makeDriveUser(uuid: "user-uuid-1")
        var events: [String] = []
        let fake = FakeFileProviderDomainController(
            initialDomains: [
                RegisteredFileProviderDomain(
                    identifier: "user-uuid-1",
                    displayName: "",
                    isDisconnected: false,
                    domain: NSFileProviderDomain(identifier: NSFileProviderDomainIdentifier("user-uuid-1"), displayName: "")
                )
            ],
            onEvent: { events.append($0) }
        )
        let manager = FileProviderDomainManager(
            controller: fake,
            postRemovalCooldownNanoseconds: 1_500_000_000,
            uptimeNanoseconds: { 5_000_000_000 },
            sleep: { ns in events.append("sleep:\(ns)") }
        )

        try await manager.retryFileProviderInit(user: user)

        XCTAssertEqual(events, ["removeAll", "sleep:1500000000", "add:user-uuid-1"])
    }

    // MARK: - TokenRefreshCoordinator Tests

    private func makeJWT(iatOffsetSeconds: Int, expOffsetSeconds: Int) -> String {
        let now = Int(Date().timeIntervalSince1970)
        let header = #"{"alg":"HS256","typ":"JWT"}"#
        let payload = #"{"iat":\#(now + iatOffsetSeconds),"exp":\#(now + expOffsetSeconds)}"#
        func base64URL(_ string: String) -> String {
            Data(string.utf8)
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return "\(base64URL(header)).\(base64URL(payload)).sig"
    }

    func test_tokenRefreshCoordinator_skipsNetworkWhenTokenIsFresh() async throws {
        let config = ConfigLoader(userDefaults: testDefaults)
        let freshToken = makeJWT(iatOffsetSeconds: -60, expOffsetSeconds: 7 * 86400)
        try config.setAuthToken(authToken: freshToken)

        let coordinator = TokenRefreshCoordinator()
        let counter = AsyncCallCounter()

        let returned = try await coordinator.refreshToken(config: config) { _ in
            await counter.increment()
            return self.makeJWT(iatOffsetSeconds: 0, expOffsetSeconds: 7 * 86400)
        }

        let callCount = await counter.value
        XCTAssertEqual(returned, freshToken)
        XCTAssertEqual(callCount, 0)
    }

    func test_tokenRefreshCoordinator_coalescesConcurrentInProcessRefreshes() async throws {
        let config = ConfigLoader(userDefaults: testDefaults)
        let staleToken = makeJWT(iatOffsetSeconds: -20_000, expOffsetSeconds: 6 * 86400)
        let rotatedToken = makeJWT(iatOffsetSeconds: 0, expOffsetSeconds: 7 * 86400)
        try config.setAuthToken(authToken: staleToken)

        let coordinator = TokenRefreshCoordinator()
        let counter = AsyncCallCounter()

        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await coordinator.refreshToken(config: config) { currentToken in
                        XCTAssertEqual(currentToken, staleToken)
                        await counter.increment()
                        try await Task.sleep(nanoseconds: 50_000_000)
                        return rotatedToken
                    }
                }
            }

            var tokens: [String] = []
            for try await token in group {
                tokens.append(token)
            }
            return tokens
        }

        let callCount = await counter.value
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(results.count, 5)
        XCTAssertTrue(results.allSatisfy { $0 == rotatedToken })
        XCTAssertEqual(config.getAuthToken(), rotatedToken)
    }

    func test_tokenRefreshCoordinator_clearsActiveTaskAfterFailureSoSubsequentCallRetries() async throws {
        struct TransientError: Error {}

        let config = ConfigLoader(userDefaults: testDefaults)
        let staleToken = makeJWT(iatOffsetSeconds: -20_000, expOffsetSeconds: 6 * 86400)
        let rotatedToken = makeJWT(iatOffsetSeconds: 0, expOffsetSeconds: 7 * 86400)
        try config.setAuthToken(authToken: staleToken)

        let coordinator = TokenRefreshCoordinator()
        let counter = AsyncCallCounter()

        do {
            _ = try await coordinator.refreshToken(config: config) { _ in
                await counter.increment()
                throw TransientError()
            }
            XCTFail("Expected initial refresh to throw")
        } catch is TransientError {
            // Expected
        }

        let recovered = try await coordinator.refreshToken(config: config) { _ in
            await counter.increment()
            return rotatedToken
        }

        let callCount = await counter.value
        XCTAssertEqual(callCount, 2)
        XCTAssertEqual(recovered, rotatedToken)
        XCTAssertEqual(config.getAuthToken(), rotatedToken)
    }

    func test_ensureFreshTokenIfNeeded_returnsFalseWithoutRefreshingWhenTokenIsFresh() async throws {
        let config = ConfigLoader(userDefaults: testDefaults)
        let freshToken = makeJWT(iatOffsetSeconds: -60, expOffsetSeconds: 7 * 86400)
        try config.setAuthToken(authToken: freshToken)

        let authManager = AuthManager(config: config, tokenRefreshCoordinator: TokenRefreshCoordinator())

        let didRefresh = try await authManager.ensureFreshTokenIfNeeded()
        XCTAssertFalse(didRefresh)
        XCTAssertEqual(config.getAuthToken(), freshToken)
    }

    // MARK: - Activity Expiry & Issues Tests

    private func makeActivityEntry(
        filename: String,
        kind: ActivityEntryOperationKind,
        status: ActivityEntryStatus,
        createdAt: Date,
        relativePath: String? = nil,
        errorMessage: String? = nil
    ) -> ActivityEntry {
        let entry = ActivityEntry(
            filename: filename,
            kind: kind,
            status: status,
            errorMessage: errorMessage,
            relativePath: relativePath
        )
        entry.createdAt = createdAt
        return entry
    }

    func test_activityManager_filterVisibleEntries_hidesExpiredFailedAndBackupSuccessMarkers() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let recentFailed = makeActivityEntry(filename: "recent-fail.txt", kind: .upload, status: .failed, createdAt: now.addingTimeInterval(-5))
        let expiredFailed = makeActivityEntry(filename: "expired-fail.txt", kind: .upload, status: .failed, createdAt: now.addingTimeInterval(-16))
        let finishedUpload = makeActivityEntry(filename: "old-ok.txt", kind: .upload, status: .finished, createdAt: now.addingTimeInterval(-60))
        let trashed = makeActivityEntry(filename: "old-trash.txt", kind: .trash, status: .finished, createdAt: now.addingTimeInterval(-120))
        let backupSuccessMarker = makeActivityEntry(filename: "My Mac", kind: .backupUpload, status: .finished, createdAt: now.addingTimeInterval(-2))

        let result = ActivityManager.filterVisibleEntries(
            [backupSuccessMarker, recentFailed, expiredFailed, finishedUpload, trashed],
            now: now,
            limit: 3
        )

        XCTAssertEqual(result.entries.map(\.filename), ["recent-fail.txt", "old-ok.txt", "old-trash.txt"])
        XCTAssertEqual(result.nextExpiration, recentFailed.createdAt.addingTimeInterval(15))
    }

    func test_issue_fromActivityEntry_generatesStableDeterministicUUID() {
        let entry = makeActivityEntry(filename: "photo.jpg", kind: .upload, status: .failed, createdAt: Date(), errorMessage: "timeout")
        let first = Issue.fromActivityEntry(entry)
        let second = Issue.fromActivityEntry(entry)
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.id, second?.id)
    }

    func test_issuesManager_tracksFailedUploads_signalsNewOnlyAfterInitial_andAutoResolvesStrictly() throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let driveUploadFail = makeActivityEntry(filename: "doc.txt", kind: .upload, status: .failed, createdAt: base, relativePath: "InternxtDrive/a/doc.txt", errorMessage: "network error")
        let downloadFail = makeActivityEntry(filename: "doc.txt", kind: .download, status: .failed, createdAt: base, errorMessage: "network error")
        let backupUploadFail = makeActivityEntry(filename: "backup-file.pdf", kind: .backupUpload, status: .failed, createdAt: base.addingTimeInterval(15), errorMessage: "storageFull")

        func evaluate(_ entries: [ActivityEntry], known: Set<String>, loaded: Bool) -> IssuesEvaluation {
            let failed = entries.filter { $0.status == .failed }.sorted { $0.createdAt > $1.createdAt }
            let finished = entries.filter { $0.status == .finished }
            return IssuesManager.evaluate(
                failedEntries: failed,
                dismissedAtByKey: [:],
                knownFailedUploadKeys: known,
                hasLoadedInitialIssues: loaded,
                isResolved: { entry in finished.contains { IssuesManager.matchesResolution(failed: entry, finished: $0) } }
            )
        }

        var entries: [ActivityEntry] = [driveUploadFail, downloadFail]
        let initial = evaluate(entries, known: [], loaded: false)
        XCTAssertEqual(initial.issues.count, 2)
        XCTAssertEqual(initial.failedUploadKeys.count, 1)
        XCTAssertEqual(initial.newlyAddedFailedUploadCount, 0)

        entries.append(makeActivityEntry(filename: "doc.txt", kind: .download, status: .finished, createdAt: base.addingTimeInterval(5)))
        let afterDownload = evaluate(entries, known: initial.failedUploadKeys, loaded: true)
        XCTAssertEqual(afterDownload.issues.count, 1)
        XCTAssertEqual(afterDownload.failedUploadKeys.count, 1)
        XCTAssertEqual(afterDownload.newlyAddedFailedUploadCount, 0)

        entries.append(makeActivityEntry(filename: "doc.txt", kind: .upload, status: .finished, createdAt: base.addingTimeInterval(10), relativePath: "InternxtDrive/b/doc.txt"))
        let afterOtherFolder = evaluate(entries, known: afterDownload.failedUploadKeys, loaded: true)
        XCTAssertEqual(afterOtherFolder.failedUploadKeys.count, 1)

        entries.append(backupUploadFail)
        let afterBackupFail = evaluate(entries, known: afterOtherFolder.failedUploadKeys, loaded: true)
        XCTAssertEqual(afterBackupFail.failedUploadKeys.count, 2)
        XCTAssertEqual(afterBackupFail.newlyAddedFailedUploadCount, 1)

        entries.append(makeActivityEntry(filename: "My Mac", kind: .backupUpload, status: .finished, createdAt: base.addingTimeInterval(20)))
        let afterBackupSuccess = evaluate(entries, known: afterBackupFail.failedUploadKeys, loaded: true)
        XCTAssertEqual(afterBackupSuccess.failedUploadKeys.count, 1)

        entries.append(makeActivityEntry(filename: "doc.txt", kind: .upload, status: .finished, createdAt: base.addingTimeInterval(25), relativePath: "InternxtDrive/a/doc.txt"))
        let afterDriveRetry = evaluate(entries, known: afterBackupSuccess.failedUploadKeys, loaded: true)
        XCTAssertEqual(afterDriveRetry.failedUploadKeys.count, 0)
        XCTAssertEqual(afterDriveRetry.issues.count, 0)

        // Dismissed failures stay hidden until a newer failure occurs for the same key
        let dismissedKey = try XCTUnwrap(Issue.fromActivityEntry(driveUploadFail)).deduplicationKey
        let olderRetry = makeActivityEntry(filename: "doc.txt", kind: .upload, status: .failed, createdAt: base.addingTimeInterval(30), relativePath: "InternxtDrive/a/doc.txt")
        let dismissedAt = [dismissedKey: olderRetry.createdAt]
        let hidden = IssuesManager.evaluate(failedEntries: [olderRetry], dismissedAtByKey: dismissedAt, knownFailedUploadKeys: [], hasLoadedInitialIssues: true, isResolved: { _ in false })
        XCTAssertTrue(hidden.issues.isEmpty)

        let newerRetry = makeActivityEntry(filename: "doc.txt", kind: .upload, status: .failed, createdAt: base.addingTimeInterval(40), relativePath: "InternxtDrive/a/doc.txt")
        let reappeared = IssuesManager.evaluate(failedEntries: [newerRetry], dismissedAtByKey: dismissedAt, knownFailedUploadKeys: [], hasLoadedInitialIssues: true, isResolved: { _ in false })
        XCTAssertEqual(reappeared.failedUploadKeys.count, 1)
        XCTAssertEqual(reappeared.newlyAddedFailedUploadCount, 1)
    }

    // MARK: - Widget Footer, Menu Bar Status & Notifications Tests

    @MainActor
    func test_notificationsManager_failedUploadNotification_enforces24HourCooldown() async {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var sentCounts: [Int] = []
        let limiter = FailedUploadNotificationLimiter(
            userDefaults: testDefaults,
            isAuthorized: { true },
            enqueue: { sentCounts.append($0) }
        )

        let zeroSent = await limiter.notifyIfAllowed(count: 0, now: t0)
        XCTAssertFalse(zeroSent)

        let firstSent = await limiter.notifyIfAllowed(count: 2, now: t0)
        XCTAssertTrue(firstSent)
        XCTAssertEqual(sentCounts, [2])

        let withinCooldown = await limiter.notifyIfAllowed(
            count: 3,
            now: t0.addingTimeInterval((24 * 60 * 60) - 1)
        )
        XCTAssertFalse(withinCooldown)
        XCTAssertEqual(sentCounts, [2])

        let afterCooldown = await limiter.notifyIfAllowed(
            count: 1,
            now: t0.addingTimeInterval(24 * 60 * 60)
        )
        XCTAssertTrue(afterCooldown)
        XCTAssertEqual(sentCounts, [2, 1])
    }

    func test_widgetSyncFooterState_priorityOrder() {
        XCTAssertEqual(WidgetSyncFooterState.resolve(isOnline: false, isSyncing: true, hasFailedUploads: true), .offline)
        XCTAssertEqual(WidgetSyncFooterState.resolve(isOnline: true, isSyncing: true, hasFailedUploads: true), .syncing)
        XCTAssertEqual(WidgetSyncFooterState.resolve(isOnline: true, isSyncing: false, hasFailedUploads: true), .failed)
        XCTAssertEqual(WidgetSyncFooterState.resolve(isOnline: true, isSyncing: false, hasFailedUploads: false), .hidden)
    }

    func test_menuBarStatus_alertAndDescription() {
        let normal = MenuBarStatus(vpnDropped: false, failedUploadCount: 0)
        XCTAssertFalse(normal.showsAlert)
        XCTAssertNil(normal.localizedDescription)

        let uploadsOnly = MenuBarStatus(vpnDropped: false, failedUploadCount: 3)
        XCTAssertTrue(uploadsOnly.showsAlert)
        XCTAssertNotNil(uploadsOnly.localizedDescription)

        let vpnOnly = MenuBarStatus(vpnDropped: true, failedUploadCount: 0)
        XCTAssertTrue(vpnOnly.showsAlert)
        XCTAssertNotNil(vpnOnly.localizedDescription)

        let both = MenuBarStatus(vpnDropped: true, failedUploadCount: 2)
        XCTAssertTrue(both.showsAlert)
        XCTAssertTrue(both.localizedDescription?.contains(" · ") == true)
    }
}

private actor AsyncCallCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

// MARK: - Test Double

private final class FakeFileProviderDomainController: FileProviderDomainControlling {
    struct DisconnectCall {
        let identifier: String
        let reason: String
        let options: NSFileProviderManager.DisconnectionOptions
    }

    var registeredDomains: [RegisteredFileProviderDomain]
    var preservedURLToReturn: URL?
    var onEvent: ((String) -> Void)?
    var addedIdentifiers: [String] = []
    var removedIdentifiers: [String] = []
    var disconnectedCalls: [DisconnectCall] = []
    var reconnectedIdentifiers: [String] = []
    var resolvedErrorIdentifiers: [String] = []
    var signaledIdentifiers: [String] = []

    init(
        initialDomains: [RegisteredFileProviderDomain],
        preservedURLToReturn: URL? = nil,
        onEvent: ((String) -> Void)? = nil
    ) {
        self.registeredDomains = initialDomains
        self.preservedURLToReturn = preservedURLToReturn
        self.onEvent = onEvent
    }

    func domains() async throws -> [RegisteredFileProviderDomain] {
        registeredDomains
    }

    func add(_ domain: NSFileProviderDomain) async throws {
        let id = domain.identifier.rawValue
        onEvent?("add:\(id)")
        addedIdentifiers.append(id)
        registeredDomains.append(
            RegisteredFileProviderDomain(
                identifier: id,
                displayName: domain.displayName,
                isDisconnected: false,
                domain: domain
            )
        )
    }

    func remove(_ domain: NSFileProviderDomain, mode: NSFileProviderManager.DomainRemovalMode) async throws -> URL? {
        let id = domain.identifier.rawValue
        onEvent?("remove:\(id)")
        removedIdentifiers.append(id)
        registeredDomains.removeAll { $0.identifier == id }
        return preservedURLToReturn
    }

    func remove(_ domain: NSFileProviderDomain) async throws {
        let id = domain.identifier.rawValue
        onEvent?("remove:\(id)")
        removedIdentifiers.append(id)
        registeredDomains.removeAll { $0.identifier == id }
    }

    func removeAllDomains() async throws {
        onEvent?("removeAll")
        removedIdentifiers.append(contentsOf: registeredDomains.map(\.identifier))
        registeredDomains.removeAll()
    }

    func disconnect(_ domain: NSFileProviderDomain, reason: String, options: NSFileProviderManager.DisconnectionOptions) async throws {
        let id = domain.identifier.rawValue
        disconnectedCalls.append(DisconnectCall(identifier: id, reason: reason, options: options))
        if let index = registeredDomains.firstIndex(where: { $0.identifier == id }) {
            let existing = registeredDomains[index]
            registeredDomains[index] = RegisteredFileProviderDomain(
                identifier: existing.identifier,
                displayName: existing.displayName,
                isDisconnected: true,
                domain: existing.domain
            )
        }
    }

    func reconnect(_ domain: NSFileProviderDomain) async throws {
        let id = domain.identifier.rawValue
        reconnectedIdentifiers.append(id)
        if let index = registeredDomains.firstIndex(where: { $0.identifier == id }) {
            let existing = registeredDomains[index]
            registeredDomains[index] = RegisteredFileProviderDomain(
                identifier: existing.identifier,
                displayName: existing.displayName,
                isDisconnected: false,
                domain: existing.domain
            )
        }
    }

    func signalErrorResolved(_ error: Error, for domain: NSFileProviderDomain) async throws {
        resolvedErrorIdentifiers.append(domain.identifier.rawValue)
    }

    func signalWorkingSetEnumerator(for domain: NSFileProviderDomain) async throws {
        signaledIdentifiers.append(domain.identifier.rawValue)
    }

    func makeManager(for domain: NSFileProviderDomain) -> NSFileProviderManager? {
        nil
    }
}
