//
//  ConfigLoader.swift
//  InternxtDesktop
//
//  Created by Robert Garcia on 4/8/23.
//

import Foundation
import Security
import InternxtSwiftCore
import CryptoKit

public struct JSONConfig: Codable {
    public let DRIVE_API_URL: String
    public let NETWORK_API_URL: String
    public let DRIVE_NEW_API_URL: String
    public let PHOTOS_API_URL: String
    public let MAGIC_IV_HEX: String
    public let MAGIC_SALT_HEX: String
    public let CRYPTO_SECRET2: String
    public let SENTRY_DSN: String
    public let NOTIFICATIONS_URL: String
    public let RUDDERSTACK_WRITE_KEY: String
    public let RUDDERSTACK_DATA_PLANE_URL: String
    public let LEGACY_AUTH_TOKEN: String?
    public let AUTH_TOKEN: String?
    public let GATEWAY_API_URL: String
    public let HEADER_KEY_GATEWAY: String
    public let MAIL_API_URL: String
    public let MAIL_SERVER_PUBLIC_KEY: String?
    public let VPN_API_URL: String?
    public let VPN_PROXY_URL: String?
    public let VPN_IP_API_URL: String?
}

struct VPNConfiguration: Equatable {
    let proxyHost: String
    let proxyPort: UInt16
    let apiURL: URL
    let ipAPIURL: URL

    init(proxyHost: String, proxyPort: UInt16, apiURL: URL, ipAPIURL: URL) {
        self.proxyHost = proxyHost
        self.proxyPort = proxyPort
        self.apiURL = apiURL
        self.ipAPIURL = ipAPIURL
    }

    init(proxyURL: String?, apiURL: String?, ipAPIURL: String?) throws {
        guard let proxyURL, !proxyURL.isEmpty else {
            throw VPNConfigurationError.missing("VPN_PROXY_URL")
        }
        guard let url = URL(string: proxyURL), url.scheme != nil,
              let host = url.host, !host.isEmpty,
              let port = url.port.flatMap(UInt16.init(exactly:)), port > 0 else {
            throw VPNConfigurationError.invalid("VPN_PROXY_URL")
        }
        self.init(
            proxyHost: host,
            proxyPort: port,
            apiURL: try Self.serviceURL(apiURL, key: "VPN_API_URL"),
            ipAPIURL: try Self.serviceURL(ipAPIURL, key: "VPN_IP_API_URL")
        )
    }

    private static func serviceURL(_ value: String?, key: String) throws -> URL {
        guard let value, !value.isEmpty else {
            throw VPNConfigurationError.missing(key)
        }
        guard let url = URL(string: value), url.scheme != nil, url.host?.isEmpty == false else {
            throw VPNConfigurationError.invalid(key)
        }
        return url
    }
}

enum VPNConfigurationError: LocalizedError, Equatable {
    case missing(String)
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .missing(let key): return "Missing \(key) in env.json, required while the VPN is enabled"
        case .invalid(let key): return "Invalid \(key) in env.json"
        }
    }
}

enum ConfigLoaderError: Error {
    case ConfigFileDoesntExists
    case CannotSaveAuthToken
    case CannotRetrieveAuthToken
    case CannotSaveMnemonic
    case CannotRemoveKey
    case CannotSaveUser
    case CannotRemoveUser
    case CannotSaveOnboardingIsCompleted
    case CannotHideBackupBanner
    case CannotSaveWorkspaces
    case CannotSaveWorkspacesCredentials
    case CannotSavePrivateKey
    case CannotSaveMailBridgePassword
    case CannotSaveWorkspaceMnemonic
    case MnemonicNotFound
    case MalformedMnemonic(BIP39Error)
}

extension ConfigLoaderError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .MnemonicNotFound:
            return "This device has no mnemonic stored — sign in again"
        case .MalformedMnemonic(let reason):
            return "The stored mnemonic is not usable: \(reason.localizedDescription)"
        default:
            return "\(self)"
        }
    }
}


public let INTERNXT_GROUP_NAME = "JR4S3SY396.group.internxt.desktop"
public let NOTIFICATION_UNAUTHORIZED = "com.internxt.drive.unauthorized"
public let NOTIFICATION_UPDATE_REQUIRED = "com.internxt.drive.updateRequired"
public let NOTIFICATION_UPDATE_REQUIRED_CLEARED = "com.internxt.drive.updateRequiredCleared"
public let UPDATE_MANDATORY_KEY = "isUpdateMandatory"
public let SIGN_OUT_REASON_USER_INFO_KEY = "signOutReason"

public enum SignOutReason: String, Equatable {
    case userInitiated
    case sessionExpired
    case accountSwitch
}


public var isUpdateMandatory: Bool {
    return UserDefaults(suiteName: INTERNXT_GROUP_NAME)?.bool(forKey: UPDATE_MANDATORY_KEY) == true
}

public var loadedConfig: JSONConfig? = nil

public struct ConfigLoader {
    public static let AUTH_TOKEN_KEY = "AuthToken"
    public static let LEGACY_TOKEN_KEY = "LegacyAuthToken"
    public static let MNEMONIC_TOKEN_KEY = "Mnemonic"
    public static let MAIL_BRIDGE_PASSWORD_KEY = "MailBridgePassword"
    public static let LAST_SIGN_OUT_REASON_KEY = "LastSignOutReason"
    public static let LAST_USER_UUID_KEY = "LastUserUUID"
    public static let SESSION_EXPIRED_KEY = "IsSessionExpired"
    public static let OFFLINE_ITEMS_KEY = "offlineItems"

    static let shared: ConfigLoader = ConfigLoader()
    
    
    // We hardcode this value, so no other team can sign with our teamID, this corresponds to our Apps Groups
    static let realmURL: URL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: INTERNXT_GROUP_NAME)!.appendingPathComponent("internxt_desktop.realm")
    private let SUITE_NAME = INTERNXT_GROUP_NAME
    private let injectedDefaults: UserDefaults?

    private var sharedDefaults: UserDefaults? {
        injectedDefaults ?? UserDefaults(suiteName: SUITE_NAME)
    }

    public init(userDefaults: UserDefaults? = nil) {
        self.injectedDefaults = userDefaults
    }
    
    static var isDevMode: Bool {
        #if DEBUG
            return true
        #else
            return false
        #endif
    }
    
    static var isReleaseMode: Bool {
        !ConfigLoader.isDevMode
    }

   
    
    public static func build() -> ConfigLoader {
        return ConfigLoader()
    }
    
    public func load() -> Void {
        
        do {
            guard let filePath: String = Bundle.main.path(forResource: "env.local", ofType: "json") else {
                fatalError("Env file was not found, unable to run the app")
            }
            
            let fileUrl = URL(fileURLWithPath: filePath)
            let data = try Data(contentsOf: fileUrl)
            
            let decodedData = try JSONDecoder().decode(JSONConfig.self, from: data)
            loadedConfig = decodedData
        } catch {
            print(error)
            fatalError(error.localizedDescription)
        }
        
    }
    
    
    public func getAuthToken() -> String? {
        return self.getFromUserDefaults(key: ConfigLoader.AUTH_TOKEN_KEY)
    }
    
    public func getReduceBandwidth() -> Bool {
        return UserDefaults(suiteName: SUITE_NAME)?.bool(forKey: "INTERNXT_REDUCE_BANDWIDTH") ?? false
    }
    
    public func getMnemonic() -> String? {
        return self.getFromUserDefaults(key: ConfigLoader.MNEMONIC_TOKEN_KEY)
    }

    public func getValidMnemonic() throws -> String {
        guard let mnemonic = getMnemonic()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !mnemonic.isEmpty else {
            throw ConfigLoaderError.MnemonicNotFound
        }

        do {
            _ = try CryptoUtils().mnemonicToEntropy(mnemonic)
        } catch let reason as BIP39Error {
            throw ConfigLoaderError.MalformedMnemonic(reason)
        }

        return mnemonic
    }

    public func getNetworkAuth() -> String? {
        guard let user = getUser() else {
            return nil
        }
        var hasher = SHA256()
        
        hasher.update(data: user.userId.data(using: .utf8)!)
        
        let digest = hasher.finalize()
        var result = [UInt8]()
        digest.withUnsafeBytes {bytes in
            result.append(contentsOf: bytes)
        }
        
        let userAndPass = "\(user.bridgeUser):\(CryptoUtils().bytesToHexString(result))"
        return userAndPass.data(using: .utf8)?.base64EncodedString()
    }
    

    public func getNetworkAuthWorkspace() -> String? {
        
        guard let credentials = getWorkspaceCredentials() else {
            return nil
        }
        var hasher = SHA256()
        
        hasher.update(data: credentials.credentials.networkPass.data(using: .utf8)!)
        
        let digest = hasher.finalize()
        var result = [UInt8]()
        digest.withUnsafeBytes {bytes in
            result.append(contentsOf: bytes)
        }
        let userAndPass = "\(credentials.credentials.networkUser):\(CryptoUtils().bytesToHexString(result))"
        return userAndPass.data(using: .utf8)?.base64EncodedString()
    }
    public func getUser() -> DriveUser? {
        let userStr = self.getFromUserDefaults(key: "DriveUser")
        guard let userData = userStr?.data(using: .utf8) else {
            return nil
        }
        do {
            let jsonData = try JSONDecoder().decode(DriveUser.self, from: userData)
            return jsonData
        } catch {
            print(error)
            return nil
        }
        
        
        
    }
    

    
    public func removeLegacyAuthToken() -> Void  {
        _ = self.removeFromUserDefaults(key: ConfigLoader.LEGACY_TOKEN_KEY)
        //keep to remove value
    }
    
    public func setMnemonic(mnemonic: String) throws -> Void {
        let saved = self.saveToUserDefaults(key: ConfigLoader.MNEMONIC_TOKEN_KEY, value: mnemonic)
        
        if saved == false {
            throw ConfigLoaderError.CannotSaveMnemonic
        }
    }
    
    public func removeMnemonic() throws -> Void  {
        let removed = self.removeFromUserDefaults(key: ConfigLoader.MNEMONIC_TOKEN_KEY)
        
        if removed == false {
            throw ConfigLoaderError.CannotRemoveKey
        }
    }
    
    public func getMailBridgePassword() -> String? {
        return self.getFromUserDefaults(key: ConfigLoader.MAIL_BRIDGE_PASSWORD_KEY)
    }

    public func setMailBridgePassword(password: String) throws -> Void {
        let saved = self.saveToUserDefaults(key: ConfigLoader.MAIL_BRIDGE_PASSWORD_KEY, value: password)

        if saved == false {
            throw ConfigLoaderError.CannotSaveMailBridgePassword
        }
    }

    public func removeMailBridgePassword() throws -> Void {
        let removed = self.removeFromUserDefaults(key: ConfigLoader.MAIL_BRIDGE_PASSWORD_KEY)

        if removed == false {
            throw ConfigLoaderError.CannotRemoveKey
        }
    }

    public func setAuthToken(authToken: String) throws -> Void {
        let saved = self.saveToUserDefaults(key: ConfigLoader.AUTH_TOKEN_KEY, value: authToken)
        
        if saved == false {
            throw ConfigLoaderError.CannotSaveAuthToken
        }

        NotificationCenter.default.post(name: .authTokenDidChange, object: nil)
    }
    
    public func removeAuthToken() throws -> Void  {
        let removed = self.removeFromUserDefaults(key: ConfigLoader.AUTH_TOKEN_KEY)
        
        if removed == false {
            throw ConfigLoaderError.CannotRemoveKey
        }
    }
    
    public func setUser(user: DriveUser) throws -> Void {
        let jsonData = try JSONEncoder().encode(user)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw ConfigLoaderError.CannotSaveUser
        }
        
        let saved = self.saveToUserDefaults(key: "DriveUser", value: jsonString)
        
        if saved == false {
            throw ConfigLoaderError.CannotSaveUser
        }
    }
    
    public func completeOnboarding() throws -> Void {
        let saved = self.saveToUserDefaults(key: "OnboardingIsCompleted", value: "1")
        
        if saved == false {
            throw ConfigLoaderError.CannotSaveOnboardingIsCompleted
        }
    }

    public func shouldDisplayBackupsBanner(shouldDisplay: Bool) throws -> Void {
        let show = self.saveToUserDefaults(key: "ShowBackupBanner", value: shouldDisplay ? "1" : "0")

        if !show {
            throw ConfigLoaderError.CannotHideBackupBanner
        }
    }

    public func onboardingIsCompleted() -> Bool {
        let completed = self.getFromUserDefaults(key: "OnboardingIsCompleted")

        return completed == "1"
    }

    public func shouldShowBackupsBanner() -> Bool {
        let shouldShow = self.getFromUserDefaults(key: "ShowBackupBanner") == "1"

        return shouldShow
    }

    public func removeUser() throws -> Void  {
        let removed = self.removeFromUserDefaults(key: "DriveUser")
        
        if removed == false {
            throw ConfigLoaderError.CannotRemoveKey
        }
    }
    
    public func get() -> JSONConfig {
        if(loadedConfig == nil) {
            self.load()
        }
        return loadedConfig!
    }

    func getVPNConfiguration() -> VPNConfiguration {
        do {
            let config = get()
            return try VPNConfiguration(proxyURL: config.VPN_PROXY_URL, apiURL: config.VPN_API_URL, ipAPIURL: config.VPN_IP_API_URL)
        } catch {
            fatalError(error.localizedDescription)
        }
    }
    
    func saveToUserDefaults(key: String, value: String) -> Bool {
        
        guard let defaults = sharedDefaults else {
            return false
        }
        
        defaults.set(value, forKey: key)
        return true
    }
    
    func removeFromUserDefaults(key: String) -> Bool {
        
        guard let defaults = sharedDefaults else {
            return false
        }
        
        defaults.removeObject(forKey: key)
        return true
    }
    
    func getFromUserDefaults(key: String) -> String? {
        guard let defaults = sharedDefaults else {
            return nil
        }
        
        return defaults.string(forKey: key)
    }

    public func setLastSignOutReason(_ reason: SignOutReason) {
        sharedDefaults?.set(reason.rawValue, forKey: ConfigLoader.LAST_SIGN_OUT_REASON_KEY)
    }

    public func getLastSignOutReason() -> SignOutReason? {
        guard let rawValue = sharedDefaults?.string(forKey: ConfigLoader.LAST_SIGN_OUT_REASON_KEY) else {
            return nil
        }
        return SignOutReason(rawValue: rawValue)
    }

    public func clearLastSignOutReason() {
        sharedDefaults?.removeObject(forKey: ConfigLoader.LAST_SIGN_OUT_REASON_KEY)
    }

    public func setLastUserUUID(_ uuid: String) {
        sharedDefaults?.set(uuid, forKey: ConfigLoader.LAST_USER_UUID_KEY)
    }

    public func getLastUserUUID() -> String? {
        sharedDefaults?.string(forKey: ConfigLoader.LAST_USER_UUID_KEY)
    }

    public func clearLastUserUUID() {
        sharedDefaults?.removeObject(forKey: ConfigLoader.LAST_USER_UUID_KEY)
    }

    public func setSessionExpired(_ expired: Bool) {
        sharedDefaults?.set(expired, forKey: ConfigLoader.SESSION_EXPIRED_KEY)
    }

    public func isSessionExpired() -> Bool {
        sharedDefaults?.bool(forKey: ConfigLoader.SESSION_EXPIRED_KEY) == true
    }
    
    public func getDeviceName() -> String? {
        return Host.current().localizedName
    }
    
    public func setAvailableWorkspaces(workspaces: [AvailableWorkspace]) throws -> Void {
        let jsonData = try JSONEncoder().encode(workspaces)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw ConfigLoaderError.CannotSaveWorkspaces
        }
        
        let saved = self.saveToUserDefaults(key: "AvailableWorkspaces", value: jsonString)
        
        if saved == false {
            throw ConfigLoaderError.CannotSaveWorkspaces
        }
    }
    
    public func getWorkspaces() -> [AvailableWorkspace]? {
        let workspaces = self.getFromUserDefaults(key: "AvailableWorkspaces")
        guard let workspacesData = workspaces?.data(using: .utf8) else {
            return nil
        }
        do {
            let jsonData = try JSONDecoder().decode([AvailableWorkspace].self, from: workspacesData)
            return jsonData
        } catch {
            print(error)
            return nil
        }
    }
    
    public func removeWorkspaces() throws -> Void  {
        let removed = self.removeFromUserDefaults(key: "AvailableWorkspaces")
        
        if removed == false {
            throw ConfigLoaderError.CannotRemoveKey
        }
    }
    
    public func setWorkspaceCredentials(credentials: WorkspaceCredentialsResponse) throws -> Void {
        let jsonData = try JSONEncoder().encode(credentials)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw ConfigLoaderError.CannotSaveWorkspacesCredentials
        }
        
        let saved = self.saveToUserDefaults(key: "WorkspaceCredentials", value: jsonString)
        
        if saved == false {
            throw ConfigLoaderError.CannotSaveWorkspacesCredentials
        }
    }
    
    public func getWorkspaceCredentials() -> WorkspaceCredentialsResponse? {
        let workspaces = self.getFromUserDefaults(key: "WorkspaceCredentials")
        guard let workspacesData = workspaces?.data(using: .utf8) else {
            return nil
        }
        do {
            let jsonData = try JSONDecoder().decode(WorkspaceCredentialsResponse.self, from: workspacesData)
            return jsonData
        } catch {
            print(error)
            return nil
        }
    }
    
    public func removeWorkspaceCredentials() throws -> Void  {
        let removed = self.removeFromUserDefaults(key: "WorkspaceCredentials")
        
        if removed == false {
            throw ConfigLoaderError.CannotRemoveKey
        }
    }
    
    public func setPrivateKey(privateKey: String) throws -> Void {
        let saved = self.saveToUserDefaults(key: "PrivateKey", value: privateKey)
        
        if saved == false {
            throw ConfigLoaderError.CannotSavePrivateKey
        }
    }
    
    public func getPrivateKey() -> String? {
        return self.getFromUserDefaults(key: "PrivateKey")
    }
    
    
    public func setWorkspaceMnemonic(workspaceMnemonic: String) throws -> Void {
        let saved = self.saveToUserDefaults(key: "WorkspaceMnemonic", value: workspaceMnemonic)
        
        if saved == false {
            throw ConfigLoaderError.CannotSaveWorkspaceMnemonic
        }
    }
    
    public func getWorkspaceMnemonic() -> String? {
        return self.getFromUserDefaults(key: "WorkspaceMnemonic")
    }
    
    public func removeWorkspaceMnemonicInfo() throws -> Void{
        let removedKey = self.removeFromUserDefaults(key: "PrivateKey")
        let removedMnemonic = self.removeFromUserDefaults(key: "WorkspaceMnemonic")

        if removedKey == false || removedMnemonic == false {
            throw ConfigLoaderError.CannotRemoveKey
        }
    }

 

    private let kMaxFileSizeBytes    = "MaxFileSizeBytes"
    private let kMaxFileSizeFetchedAt = "MaxFileSizeFetchedAt"
    private let fileSizeCacheTTL: TimeInterval = 5 * 60  // 5 minutes

 
    public func getMaxFileSizeBytes() -> Int64 {
        let stored = UserDefaults(suiteName: SUITE_NAME)?
            .object(forKey: kMaxFileSizeBytes) as? Int64 ?? 0
        return stored > 0 ? stored : Int64.max
    }

 
    public func setMaxFileSizeBytes(_ bytes: Int64) {
        let defaults = UserDefaults(suiteName: SUITE_NAME)
        defaults?.set(bytes, forKey: kMaxFileSizeBytes)
        defaults?.set(Date().timeIntervalSince1970, forKey: kMaxFileSizeFetchedAt)
    }

   
    public func fileSizeLimitNeedsRefresh() -> Bool {
        guard let fetchedAt = UserDefaults(suiteName: SUITE_NAME)?
            .object(forKey: kMaxFileSizeFetchedAt) as? TimeInterval else {
            return true
        }
        return Date().timeIntervalSince1970 - fetchedAt > fileSizeCacheTTL
    }

  
    public func clearMaxFileSize() {
        let defaults = UserDefaults(suiteName: SUITE_NAME)
        defaults?.removeObject(forKey: kMaxFileSizeBytes)
        defaults?.removeObject(forKey: kMaxFileSizeFetchedAt)
    }

    public func clearOfflineItems() {
        sharedDefaults?.removeObject(forKey: ConfigLoader.OFFLINE_ITEMS_KEY)
    }
}


