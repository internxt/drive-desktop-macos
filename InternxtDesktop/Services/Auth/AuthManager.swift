//
//  AuthManager.swift
//  InternxtDesktop
//
//  Created by Robert Garcia on 14/8/23.
//

import Foundation
import InternxtSwiftCore
import os.log
import ObjectivePGP

struct NeedsTokenRefreshResult {
    var needsRefresh: Bool
    var authTokenCreationDate: Date
    var authTokenDaysUntilExpiration: Int
}
actor TokenRefreshCoordinator {
    static let shared = TokenRefreshCoordinator()
    private var activeRefreshTask: Task<String, Error>?

    func refreshToken(
        using driveAPI: DriveAPI,
        config: ConfigLoader,
        deadlineSeconds: Int = AuthManager.defaultRefreshDeadlineSeconds
    ) async throws -> String {
        return try await refreshToken(config: config, deadlineSeconds: deadlineSeconds) { authToken in
            let response = try await driveAPI.refreshTokens(currentAuthToken: authToken)
            return response.newToken
        }
    }

    func refreshToken(
        config: ConfigLoader,
        deadlineSeconds: Int = AuthManager.defaultRefreshDeadlineSeconds,
        performRefresh: @escaping (String) async throws -> String
    ) async throws -> String {
        if let existingTask = activeRefreshTask {
            return try await existingTask.value
        }

        let task = Task<String, Error> {
            guard let authToken = config.getAuthToken() else {
                throw AuthError.AuthTokenNotInConfig
            }

            if let check = try? AuthManager.checkNeedsRefresh(authToken: authToken, deadlineSeconds: deadlineSeconds),
               !check.needsRefresh {
                return authToken
            }

            let newToken = try await performRefresh(authToken)
            try config.setAuthToken(authToken: newToken)
            return newToken
        }

        self.activeRefreshTask = task
        defer { self.activeRefreshTask = nil }

        return try await task.value
    }
}

class AuthManager: ObservableObject {
    let logger = Logger(subsystem: "com.internxt", category: "AuthManager")
    @Published public var isLoggedIn = false
    @Published public var user: DriveUser? = nil
    @Published public var availableWorkspaces: [AvailableWorkspace]? = []
    @Published public var workspaceCredentials: WorkspaceCredentialsResponse? = nil

    public private(set) var lastSignOutReason: SignOutReason? = nil
    public private(set) var lastSignedOutDomainIdentifiers: [String] = []

    // Temporary QA value (2 min) for fast token renewal testing; production is 14400 (4h)
    public static let defaultRefreshDeadlineSeconds = 120
    public let config: ConfigLoader
    public let cryptoUtils = CryptoUtils()
    private let REFRESH_TOKEN_DEADLINE_SECONDS = AuthManager.defaultRefreshDeadlineSeconds
    private let tokenRefreshCoordinator: TokenRefreshCoordinator
    init(
        config: ConfigLoader = ConfigLoader(),
        tokenRefreshCoordinator: TokenRefreshCoordinator = .shared
    ) {
        self.config = config
        self.tokenRefreshCoordinator = tokenRefreshCoordinator
        self.isLoggedIn = checkIsLoggedIn()
        self.user = config.getUser()
        self.availableWorkspaces = config.getWorkspaces()
        self.workspaceCredentials = config.getWorkspaceCredentials()
        self.lastSignOutReason = config.getLastSignOutReason()
    }
    
    public var mnemonic: String? {
        return config.getMnemonic()
    }
    
    public var workspaceMnemonic: String? {
        return config.getWorkspaceMnemonic()
    }
    
    func checkIsLoggedIn() -> Bool {
        guard config.getAuthToken() != nil else {
            return false
        }
        
        guard config.getMnemonic() != nil else {
            return false
        }
        

        
        return true
    }
    
    func initializeCurrentUser() async throws {

        
        guard let authToken = config.getAuthToken() else {
            throw AuthError.AuthTokenNotInConfig
        }
        let refreshUserResponse = try await APIFactory.DriveNew.refreshUser(currentAuthToken: authToken)
        try config.setAuthToken(authToken: refreshUserResponse.newToken)
        try config.setUser(user: refreshUserResponse.user)
        let workspaces =  try await APIFactory.DriveNew.getAvailableWorkspaces()
        try config.setAvailableWorkspaces(workspaces: workspaces.availableWorkspaces)
        if !workspaces.availableWorkspaces.isEmpty{
            let credentials = try await APIFactory.DriveNew.getCredentialsWorkspaces(workspaceId: workspaces.availableWorkspaces[0].workspaceUser.workspaceId)
                try config.setWorkspaceCredentials(credentials: credentials)
            saveWorkspaceMnemonic(key: workspaces.availableWorkspaces[0].workspaceUser.key)
            await MainActor.run { self.workspaceCredentials = credentials }
        }
        await MainActor.run {
            self.user = refreshUserResponse.user
            self.availableWorkspaces = workspaces.availableWorkspaces
        }
        
       
        
    }
    
    func initializeWorkspace()  async throws  -> [AvailableWorkspace] {
        let workspaces =  try await APIFactory.DriveNew.getAvailableWorkspaces()
        try config.setAvailableWorkspaces(workspaces: workspaces.availableWorkspaces)
        if !workspaces.availableWorkspaces.isEmpty{
            let credentials = try await APIFactory.DriveNew.getCredentialsWorkspaces(workspaceId: workspaces.availableWorkspaces[0].workspaceUser.workspaceId)
                try config.setWorkspaceCredentials(credentials: credentials)
            saveWorkspaceMnemonic(key: workspaces.availableWorkspaces[0].workspaceUser.key)
            await MainActor.run { 
                self.workspaceCredentials = credentials
                self.availableWorkspaces = workspaces.availableWorkspaces
            }
        }
        return workspaces.availableWorkspaces
    }
        
    func removeWorkspaceUserInfo() throws {
        try config.removeWorkspaces()
        try config.removeWorkspaceCredentials()
        try config.removeWorkspaceMnemonicInfo()
    }
    
    func refreshTokens() async throws {
        _ = try await tokenRefreshCoordinator.refreshToken(
            using: APIFactory.DriveNew,
            config: config,
            deadlineSeconds: REFRESH_TOKEN_DEADLINE_SECONDS
        )
    }

    @discardableResult
    func ensureFreshTokenIfNeeded() async throws -> Bool {
        let checkResult = try needRefreshToken()
        guard checkResult.needsRefresh else {
            return false
        }
        try await refreshTokens()
        return true
    }
    
    func storeAuthDetails(plainMnemonic: String, authToken: String,privateKey: String) throws {
        
        try config.setAuthToken(authToken: authToken)
        try config.setMnemonic(mnemonic: plainMnemonic)
        try config.setPrivateKey(privateKey: privateKey)
        isLoggedIn = true
        self.logger.info("Auth details stored correctly, user is logged in")
    }
    
    func completeSessionActivation(forUserUUID userUUID: String) {
        if let previousUserUUID = config.getLastUserUUID(), previousUserUUID != userUUID {
            config.clearOfflineItems()
        }
        config.setLastUserUUID(userUUID)
        config.setSessionExpired(false)
        config.clearLastSignOutReason()
        lastSignOutReason = nil
        lastSignedOutDomainIdentifiers = []
    }

    func signOut(reason: SignOutReason) throws {
        let currentUserUUID = config.getUser()?.uuid ?? user?.uuid ?? config.getLastUserUUID()
        let currentWorkspaceIds = (config.getWorkspaces() ?? availableWorkspaces ?? []).map { $0.workspaceUser.workspaceId }
        var domainIds: [String] = []
        if let currentUserUUID {
            domainIds.append(currentUserUUID)
        }
        domainIds.append(contentsOf: currentWorkspaceIds)
        lastSignedOutDomainIdentifiers = domainIds

        try config.removeAuthToken()
        config.removeLegacyAuthToken()
        try config.removeMnemonic()
        try config.removeWorkspaceCredentials()
        try config.removeWorkspaceMnemonicInfo()
        try? config.removeMailBridgePassword()

        switch reason {
        case .sessionExpired:
            if let currentUserUUID {
                config.setLastUserUUID(currentUserUUID)
            }
            config.setLastSignOutReason(.sessionExpired)
            config.setSessionExpired(true)
            lastSignOutReason = .sessionExpired
            workspaceCredentials = nil
            user = nil
            isLoggedIn = false
            self.logger.info("Session expired: cleared sensitive credentials while preserving user metadata and offline items")

        case .userInitiated, .accountSwitch:
            try config.removeWorkspaces()
            try config.removeUser()
            config.clearLastUserUUID()
            config.clearOfflineItems()
            config.setSessionExpired(false)
            config.setLastSignOutReason(reason)
            lastSignOutReason = reason
            user = nil
            availableWorkspaces = []
            workspaceCredentials = nil
            isLoggedIn = false
            self.logger.info("Auth details removed correctly (\(reason.rawValue)), user is logged out")
        }
    }
    
    func handleSignInDeeplink(url: URL) throws -> Bool {
        guard url.scheme == "internxt" else {
            self.logger.info("Invalid scheme")
            return false
        }
        
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            self.logger.info("Invalid URL")
            return false
        }
        
        guard let action = components.host, action == "login-success" else {
            self.logger.info("Unknown URL, not handling")
            return false
        }
        
        guard let base64Mnemonic = components.queryItems?.first(where: { $0.name == "mnemonic" })?.value else {
            self.logger.info("Mnemonic not found")
            return false
        }
        
        
        
        guard let base64Token = components.queryItems?.first(where: { $0.name == "newToken" })?.value else {
            self.logger.info("Token not found")
            return false
        }
        
        guard let decodedToken = Data(base64Encoded: base64Token.data(using: .utf8)!) else {
            self.logger.info("Cannot decode token")
            return false
        }
        
        
        guard let decodedMnemonic = Data(base64Encoded: base64Mnemonic.data(using: .utf8)!) else {
            self.logger.info("Cannot decode mnemonic")
            return false
        }
        
        guard let base64PrivateKey = components.queryItems?.first(where: { $0.name == "privateKey" })?.value else {
            self.logger.info("privateKey not found")
            return false
        }
        guard let decodedprivateKey = Data(base64Encoded: base64PrivateKey.data(using: .utf8)!) else {
            self.logger.info("Cannot decode privateKey")
            return false
        }
        
        let plainMnemonic = String(data: decodedMnemonic, encoding: .utf8)!
        let validMnemonic = cryptoUtils.validate(mnemonic: plainMnemonic)
        let plainBase64PrivateKey = String(data: decodedprivateKey, encoding: .utf8)!
        
        if validMnemonic == false {
            self.logger.info("The decoded mnemonic is not valid")
            return false
        }
        try self.storeAuthDetails(
            plainMnemonic: plainMnemonic,
            authToken: config.get().AUTH_TOKEN ?? String(data: decodedToken, encoding: .utf8)!, privateKey: plainBase64PrivateKey
        )
        
        return true
    }
    
    
    public static func checkNeedsRefresh(authToken: String, deadlineSeconds: Int = AuthManager.defaultRefreshDeadlineSeconds) throws -> NeedsTokenRefreshResult {
        let decodedAuthToken = try JWTDecoder.decode(jwtToken: authToken)
        
        let authTokenExpirationTimestamp: Int
        if let expInt = decodedAuthToken["exp"] as? Int {
            authTokenExpirationTimestamp = expInt
        } else if let expNum = decodedAuthToken["exp"] as? NSNumber {
            authTokenExpirationTimestamp = expNum.intValue
        } else {
            throw AuthError.InvalidTokenExp
        }
        
        let authTokenCreationTimestamp: Int
        if let iatInt = decodedAuthToken["iat"] as? Int {
            authTokenCreationTimestamp = iatInt
        } else if let iatNum = decodedAuthToken["iat"] as? NSNumber {
            authTokenCreationTimestamp = iatNum.intValue
        } else {
            throw AuthError.InvalidTokenIat
        }
        
        let authTokenExpirationDate = Date(timeIntervalSince1970: TimeInterval(authTokenExpirationTimestamp))
        let authTokenCreationDate = Date(timeIntervalSince1970: TimeInterval(authTokenCreationTimestamp))

        let currentTimestamp = Int(Date().timeIntervalSince1970)
        let secondsUntilExpiration = authTokenExpirationTimestamp - currentTimestamp
        let elapsedTime = currentTimestamp - authTokenCreationTimestamp
        
        let needsRefresh = elapsedTime >= deadlineSeconds || secondsUntilExpiration <= deadlineSeconds
        
        let daysUntilAuthTokenExpires = Date().daysUntil(authTokenExpirationDate) ?? 1
        
        return NeedsTokenRefreshResult(
            needsRefresh: needsRefresh,
            authTokenCreationDate: authTokenCreationDate,
            authTokenDaysUntilExpiration: daysUntilAuthTokenExpires
        )
    }

    func needRefreshToken() throws -> NeedsTokenRefreshResult {
        guard let authToken = config.getAuthToken() else {
            throw AuthError.AuthTokenNotInConfig
        }

        return try Self.checkNeedsRefresh(authToken: authToken, deadlineSeconds: REFRESH_TOKEN_DEADLINE_SECONDS)
    }
    
    private func saveWorkspaceMnemonic(key: String){
        do {
            guard let privateKey = config.getPrivateKey() else {
                self.logger.info("Cannot get privateKey")
                return
            }
            let mnemonic =  try decryptMessageWithPrivateKey(encryptedMessageBase64: key, privateKeyBase64: privateKey)
            
            let validMnemonicWorkspace = cryptoUtils.validate(mnemonic: mnemonic)
            if !validMnemonicWorkspace {
                self.logger.error("The decoded Workspace mnemonic is not valid")
                return
            }
            try config.setWorkspaceMnemonic(workspaceMnemonic: mnemonic)
        }catch {
            self.logger.error("Failed to decrypt message: \(error.localizedDescription)")
            
        }
        
    }
    
    func decryptMessageWithPrivateKey(
        encryptedMessageBase64: String,
        privateKeyBase64: String
    ) throws -> String {
       
        guard let privateKeyData = Data(base64Encoded: privateKeyBase64) else {
            throw DecryptionError.invalidPrivateKey
        }
        
        let privateKeys = try ObjectivePGP.readKeys(from: privateKeyData)
 
        
        guard privateKeys.count > 0 else {
        
            throw DecryptionError.invalidEncryptedMessage
        }

        guard let encryptedMessageData = Data(base64Encoded: encryptedMessageBase64) else {
            throw DecryptionError.invalidEncryptedMessage
        }

        let decryptedData = try ObjectivePGP.decrypt(encryptedMessageData, andVerifySignature: false, using: privateKeys)

        guard let decryptedMessage = String(data: decryptedData, encoding: .utf8) else {
            throw DecryptionError.invalidDecryptedData
        }
        return decryptedMessage
    }
    
    func logoutUser() async {
         
        do {
            try await _ = APIFactory.DriveNew.logout()
        } catch {
            self.logger.error("Error during logout: \(error.localizedDescription)")
        }
        
    }
}


class AuthManagerForPreview: AuthManager {}


enum DecryptionError: Error {
    case invalidPrivateKey
    case invalidEncryptedMessage
    case invalidDecryptedData
}
