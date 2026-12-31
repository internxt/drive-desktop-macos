//
//  NotificationsManager.swift
//  InternxtDesktop
//
//  Created by Patricio Tovar on 10/10/25.
//

import Foundation
import UserNotifications
import AppKit

final class FailedUploadNotificationLimiter {
    static let cooldown: TimeInterval = 24 * 60 * 60
    static let lastSentKey = "NotificationsManager.lastFailedUploadNotificationDate"

    private let userDefaults: UserDefaults
    private let isAuthorized: () async -> Bool
    private let enqueue: (Int) -> Void

    init(
        userDefaults: UserDefaults = .standard,
        isAuthorized: @escaping () async -> Bool,
        enqueue: @escaping (Int) -> Void
    ) {
        self.userDefaults = userDefaults
        self.isAuthorized = isAuthorized
        self.enqueue = enqueue
    }

    @MainActor
    @discardableResult
    func notifyIfAllowed(count: Int, now: Date = Date()) async -> Bool {
        let initialLastSent = userDefaults.object(forKey: Self.lastSentKey) as? Date
        guard Self.shouldSend(count: count, lastSentAt: initialLastSent, now: now) else {
            return false
        }

        guard await isAuthorized() else {
            return false
        }

      
        let latestLastSent = userDefaults.object(forKey: Self.lastSentKey) as? Date
        guard Self.shouldSend(count: count, lastSentAt: latestLastSent, now: now) else {
            return false
        }

        userDefaults.set(now, forKey: Self.lastSentKey)
        enqueue(count)
        return true
    }

    static func shouldSend(
        count: Int,
        lastSentAt: Date?,
        now: Date,
        cooldown: TimeInterval = FailedUploadNotificationLimiter.cooldown
    ) -> Bool {
        guard count > 0 else { return false }
        guard let lastSentAt else { return true }
        return now.timeIntervalSince(lastSentAt) >= cooldown
    }
}

class NotificationsManager: NSObject, ObservableObject {
    
    static let shared = NotificationsManager()
    static let openIssuesAction = "open-issues"
    var onOpenIssues: (() -> Void)?

    private lazy var failedUploadLimiter = FailedUploadNotificationLimiter(
        isAuthorized: {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            return settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        },
        enqueue: { [weak self] count in
            self?.sendFailedUploadsNotification(count: count)
        }
    )
    
    private override init() {
        super.init()
        setupNotificationDelegate()
        setupNotificationCategories()
    }
    
    
    private func setupNotificationDelegate() {
        UNUserNotificationCenter.current().delegate = self
    }
    
    private func setupNotificationCategories() {
        let openAction = UNNotificationAction(
            identifier: "OPEN_ACTION",
            title: "Open",
            options: .foreground
        )
        
        let dismissAction = UNNotificationAction(
            identifier: "DISMISS_ACTION",
            title: "Dismiss",
            options: .destructive
        )
        
        let category = UNNotificationCategory(
            identifier: "GENERAL_NOTIFICATION",
            actions: [openAction, dismissAction],
            intentIdentifiers: [],
            options: []
        )
        
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }
    
    
    func getNotifications() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        
        if settings.authorizationStatus == .notDetermined {
            await requestPermission()
        }
        
        do {
            let notifications = try await APIFactory.GatewayAPI.getNotifications(debug: true)
            
            
            for (_, notification) in notifications.enumerated() {
                sendNotificationWithActions(
                    title: "New Notification",
                    body: notification.message,
                    urlString: notification.link,
                    delay: 1
                )
            }
            
        } catch {
            appLogger.error("❌ Error get notifications: \(error)")
        }
    }
    
    
    private func requestPermission() async {
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            if granted {
                appLogger.info("✅ Permissions allowed")
            } else {
                appLogger.info("⚠️ Permissions not allowed")
            }
        } catch {
            appLogger.info("❌ Error getting permissions: \(error.localizedDescription)")
        }
    }
    

    @MainActor
    @discardableResult
    func notifyFailedUploadsIfAllowed(count: Int) async -> Bool {
        await failedUploadLimiter.notifyIfAllowed(count: count)
    }

    private func sendFailedUploadsNotification(count: Int) {
        let title = NSLocalizedString("NOTIFICATION_UPLOAD_FAILED_TITLE", comment: "")
        let body: String
        if count == 1 {
            body = NSLocalizedString("NOTIFICATION_UPLOAD_FAILED_BODY_ONE", comment: "")
        } else {
            body = String(
                format: NSLocalizedString("NOTIFICATION_UPLOAD_FAILED_BODY_MANY", comment: ""),
                count
            )
        }
        sendNotificationWithActions(
            title: title,
            body: body,
            delay: 1,
            userInfo: ["action": Self.openIssuesAction]
        )
    }

    private func sendNotificationWithActions(
        title: String,
        subtitle: String = "",
        body: String,
        urlString: String? = nil,
        delay: TimeInterval = 1,
        userInfo: [String: Any] = [:]
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.subtitle = subtitle
        content.body = body
        content.sound = .default
        content.badge = 1
        content.categoryIdentifier = "GENERAL_NOTIFICATION"
        
        var finalUserInfo = userInfo
        if let urlString = urlString {
            finalUserInfo["url"] = urlString
        }
        content.userInfo = finalUserInfo
        
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: trigger
        )
        
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                appLogger.info("❌ Error sending notification: \(error.localizedDescription)")
            } else {
                appLogger.info("✅ Notication sent: \(title)")
            }
        }
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension NotificationsManager: UNUserNotificationCenterDelegate {
    
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        
        appLogger.info("🔑 Action Identifier: \(response.actionIdentifier)")
        appLogger.info("📦 UserInfo: \(userInfo)")
        
        switch response.actionIdentifier {
        case "OPEN_ACTION", UNNotificationDefaultActionIdentifier:
            if userInfo["action"] as? String == Self.openIssuesAction {
                DispatchQueue.main.async { [weak self] in
                    NSApp.activate(ignoringOtherApps: true)
                    self?.onOpenIssues?()
                }
                break
            }

            if let urlString = userInfo["url"] as? String {
                appLogger.info("🔗 URL: \(urlString)")
                if let url = URL(string: urlString) {
                    let success = NSWorkspace.shared.open(url)
                    appLogger.info(success ? "✅ URL open successfully" : "❌ error to open url")
                } else {
                    appLogger.info("❌ URL wrong: \(urlString)")
                }
            }
            
            NSApp.activate(ignoringOtherApps: true)
            
        case "DISMISS_ACTION":
            appLogger.info("❌ Notification dismissed")
            
        default:
            break
        }
        
        completionHandler()
    }
    
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }
}
