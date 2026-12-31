//
//  ActivityManager.swift
//  InternxtDesktop
//
//  Created by Robert Garcia on 14/9/23.
//

import Foundation
import RealmSwift


enum RealmError: Error {
    case URLNotFound
}

class ActivityManager: ObservableObject {
    static let failedEntryDisplayDuration: TimeInterval = 15

    private let activityActionsLimit = 50
    private let realmConfiguration: Realm.Configuration?
    private var notificationToken: NotificationToken?
    private var failedExpirationWorkItem: DispatchWorkItem?
    @Published var activityEntries: [ActivityEntry] = []
    private var realm: Realm? = nil
    @Published var isSyncing: Bool = false

    init(realmConfiguration: Realm.Configuration? = nil) {
        self.realmConfiguration = realmConfiguration
    }

    deinit {
        failedExpirationWorkItem?.cancel()
        notificationToken?.invalidate()
    }

    private func getRealm() -> Realm? {
        do {
            let configuration = realmConfiguration ?? Realm.Configuration(
                fileURL: ConfigLoader.realmURL,
                deleteRealmIfMigrationNeeded: true
            )
            return try Realm(configuration: configuration)
            
        } catch {
            error.reportToSentry()
            return nil
        }
        
    }
    
    func clean() throws {
        failedExpirationWorkItem?.cancel()
        failedExpirationWorkItem = nil
        activityEntries = []
        guard let realm = getRealm() else { return }
        try realm.write {
            realm.delete(realm.objects(ActivityEntry.self))
        }
    }
    

    func cleanStaleInProgressEntries() {
        guard let realm = getRealm() else { return }
        do {
            let stale = realm.objects(ActivityEntry.self)
                .filter("status == %@", ActivityEntryStatus.inProgress.rawValue)
            guard !stale.isEmpty else { return }
            try realm.write {
                realm.delete(stale)
            }
        } catch {
            error.reportToSentry()
        }
    }
    
    func saveActivityEntry(entry: ActivityEntry) {
        saveActivityEntries(entries: [entry])
    }
    
    func saveActivityEntries(entries: [ActivityEntry]) {
        do {
            guard let realm = getRealm() else { return }
            try realm.write {
                for entry in entries {
                    realm.add(entry, update: .modified)
                }
            }
        } catch {
            error.reportToSentry()
        }
    }
    
    func updateActivityEntryStatus(
        id: ObjectId,
        filename: String,
        kind: ActivityEntryOperationKind,
        status: ActivityEntryStatus,
        errorMessage: String? = nil,
        relativePath: String? = nil
    ) {
        guard let realm = getRealm() else { return }
        if let existing = realm.object(ofType: ActivityEntry.self, forPrimaryKey: id) {
            do {
                try realm.write {
                    existing.filename = filename
                    if status == .failed && existing.status != .failed {
                        existing.createdAt = Date()
                    }
                    existing.status = status
                    if let msg = errorMessage { existing.errorMessage = msg }
                    if let path = relativePath { existing.relativePath = path }
                }
            } catch {
                error.reportToSentry()
            }
        } else {
            saveActivityEntry(entry: ActivityEntry(_id: id, filename: filename, kind: kind, status: status, errorMessage: errorMessage, relativePath: relativePath))
        }
    }

    static func filterVisibleEntries<S: Sequence>(
        _ entries: S,
        now: Date = Date(),
        limit: Int = 50,
        failedDisplayDuration: TimeInterval = failedEntryDisplayDuration
    ) -> (entries: [ActivityEntry], nextExpiration: Date?) where S.Element == ActivityEntry {
        var visible: [ActivityEntry] = []
        var nextExpiration: Date?

        for entry in entries {
            if entry.kind == .backupUpload && entry.status == .finished {
                continue
            }

            if entry.status == .failed {
                let expiresAt = entry.createdAt.addingTimeInterval(failedDisplayDuration)
                guard now < expiresAt else {
                    continue
                }
                if let current = nextExpiration {
                    nextExpiration = min(current, expiresAt)
                } else {
                    nextExpiration = expiresAt
                }
            }

            visible.append(entry)
            if visible.count >= limit {
                break
            }
        }

        return (visible, nextExpiration)
    }

    func updateActivityEntries(now: Date = Date()) {
        guard let realm = getRealm() else {
            return
        }
        let sortedEntries = realm.objects(ActivityEntry.self).sorted(byKeyPath: "createdAt", ascending: false)

        let hasInProgress = realm.objects(ActivityEntry.self)
            .filter("status == %@", ActivityEntryStatus.inProgress.rawValue)
            .first != nil

        let filtered = Self.filterVisibleEntries(
            sortedEntries,
            now: now,
            limit: activityActionsLimit,
            failedDisplayDuration: Self.failedEntryDisplayDuration
        )
        
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activityEntries = filtered.entries
            self.isSyncing = hasInProgress
            self.scheduleFailedExpirationRefresh(nextExpiration: filtered.nextExpiration)
        }
        
    }

    private func scheduleFailedExpirationRefresh(nextExpiration: Date?) {
        failedExpirationWorkItem?.cancel()
        failedExpirationWorkItem = nil

        guard let nextExpiration else { return }
        let delay = max(nextExpiration.timeIntervalSinceNow, 0.05)
        let workItem = DispatchWorkItem { [weak self] in
            self?.updateActivityEntries()
        }
        failedExpirationWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    func observeLatestActivityEntries() -> Void {
        if self.notificationToken == nil {
            guard let realm = getRealm() else {
                return
            }
            let result = realm.objects(ActivityEntry.self)
            self.notificationToken = result.observe{[weak self] (changes: RealmCollectionChange) in
                switch changes {
                    case .initial:
                        self?.updateActivityEntries()
                    case .update:
                        self?.updateActivityEntries()
                    case .error:
                        return
                    }
            }
        }
    }

}





class ActivityEntry: Object {
    @Persisted(primaryKey: true) var _id: ObjectId
    @Persisted var filename: String
    @Persisted var createdAt: Date
    @Persisted var kind: ActivityEntryOperationKind
    @Persisted var status: ActivityEntryStatus
    @Persisted var errorMessage: String?
    @Persisted var relativePath: String?

    convenience init(
        _id: ObjectId? = nil,
        filename: String,
        kind: ActivityEntryOperationKind,
        status: ActivityEntryStatus,
        errorMessage: String? = nil,
        relativePath: String? = nil
    ) {
        self.init()
        self._id = _id ?? ObjectId.generate()
        self.filename = filename
        self.createdAt = Date()
        self.kind = kind
        self.status = status
        self.errorMessage = errorMessage
        self.relativePath = relativePath
    }
}

extension ActivityEntry: Identifiable {
    var id: String {
        return _id.stringValue
    }
}

enum ActivityEntryOperationKind: String, PersistableEnum {
    case trash
    case delete
    case download
    case upload
    case move
    case backupDownload
    case backupUpload
}

enum ActivityEntryStatus: String, PersistableEnum {
    case failed
    case finished
    case inProgress
}
