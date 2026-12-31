//
//  IssuesManager.swift
//  InternxtDesktop
//
//  Created by Patricio Tovar on 10/8/26.
//

import Foundation
import Combine
import RealmSwift


struct IssuesEvaluation {
    let issues: [Issue]
    let failedUploadKeys: Set<String>
    let newlyAddedFailedUploadCount: Int
}

class IssuesManager: ObservableObject {

    @Published private(set) var allIssues: [Issue] = []
    @Published private(set) var failedUploadCount: Int = 0

    var onNewFailedUploads: ((Int) -> Void)?

    var totalIssueCount: Int {
        allIssues.count
    }

   

    private let logger = LogService.shared.createLogger(subsystem: .InternxtDesktop, category: "IssuesManager")
    private var notificationToken: NotificationToken?
    private let activityLimit = 200


    private var dismissedAtByKey: [String: Date] = [:]
    private var knownFailedUploadKeys: Set<String> = []
    private var hasLoadedInitialIssues = false

   

    init() {}

    deinit {
        notificationToken?.invalidate()
    }


    func startObserving() {
        guard notificationToken == nil else { return }
        guard let realm = getRealm() else {
            logger.error("IssuesManager: cannot open Realm, issues will not be observed")
            return
        }

        let results = realm.objects(ActivityEntry.self)
        notificationToken = results.observe { [weak self] (changes: RealmCollectionChange) in
            switch changes {
            case .initial, .update:
                self?.rebuildIssues(realm: realm)
            case .error(let error):
                self?.logger.error("IssuesManager Realm observe error: \(error)")
            }
        }
        logger.info("IssuesManager started observing ActivityEntry changes")
    }


    func clearAll() {
        let applyUpdate = { [weak self] in
            guard let self else { return }
            for issue in self.allIssues {
                let key = issue.deduplicationKey
                if let existing = self.dismissedAtByKey[key] {
                    self.dismissedAtByKey[key] = max(existing, issue.date)
                } else {
                    self.dismissedAtByKey[key] = issue.date
                }
            }
            self.knownFailedUploadKeys = []
            self.allIssues = []
            self.failedUploadCount = 0
            self.logger.info("IssuesManager: all issues cleared by user (\(self.dismissedAtByKey.count) unique item(s) dismissed)")
        }
        if Thread.isMainThread {
            applyUpdate()
        } else {
            DispatchQueue.main.async(execute: applyUpdate)
        }
    }

 
    func issues(for category: IssueCategory) -> [Issue] {
        allIssues.filter { $0.category == category }
    }

    static func matchesResolution(failed: ActivityEntry, finished: ActivityEntry) -> Bool {
        guard finished.status == .finished,
              finished.kind == failed.kind,
              finished.createdAt >= failed.createdAt else {
            return false
        }

        if failed.kind == .backupUpload {
            return true
        }

        guard finished.filename == failed.filename else {
            return false
        }

        if let path = failed.relativePath, !path.isEmpty {
            return finished.relativePath == path
        }
        return true
    }

    static func evaluate(
        failedEntries: [ActivityEntry],
        dismissedAtByKey: [String: Date],
        knownFailedUploadKeys: Set<String>,
        hasLoadedInitialIssues: Bool,
        limit: Int = 200,
        isResolved: (ActivityEntry) -> Bool
    ) -> IssuesEvaluation {
        var built: [Issue] = []
        var seenKeys = Set<String>()

        for entry in failedEntries {
            guard let issue = Issue.fromActivityEntry(entry) else { continue }

            let deduplicationKey = issue.deduplicationKey

            // Since entries are sorted newest first, skip older retry attempts of the same file
            guard !seenKeys.contains(deduplicationKey) else { continue }

            if let dismissedAt = dismissedAtByKey[deduplicationKey], entry.createdAt <= dismissedAt {
                continue
            }

            if isResolved(entry) {
                continue
            }

            seenKeys.insert(deduplicationKey)
            built.append(issue)
            if built.count >= limit {
                break
            }
        }

        let failedUploadKeys = Set(built.filter { $0.operation == .upload }.map(\.deduplicationKey))
        let newlyAddedCount = hasLoadedInitialIssues
            ? failedUploadKeys.subtracting(knownFailedUploadKeys).count
            : 0

        return IssuesEvaluation(
            issues: built,
            failedUploadKeys: failedUploadKeys,
            newlyAddedFailedUploadCount: newlyAddedCount
        )
    }

    private func isResolved(_ entry: ActivityEntry, in realm: Realm) -> Bool {
        let candidates: Results<ActivityEntry>
        if entry.kind == .backupUpload {
            candidates = realm
                .objects(ActivityEntry.self)
                .filter(
                    "kind == %@ AND status == %@ AND createdAt >= %@",
                    ActivityEntryOperationKind.backupUpload.rawValue,
                    ActivityEntryStatus.finished.rawValue,
                    entry.createdAt
                )
        } else {
            candidates = realm
                .objects(ActivityEntry.self)
                .filter(
                    "kind == %@ AND filename == %@ AND status == %@ AND createdAt >= %@",
                    entry.kind.rawValue,
                    entry.filename,
                    ActivityEntryStatus.finished.rawValue,
                    entry.createdAt
                )
        }

        return candidates.contains { Self.matchesResolution(failed: entry, finished: $0) }
    }

    private func rebuildIssues(realm: Realm) {
        let entries = realm
            .objects(ActivityEntry.self)
            .filter("status == %@", ActivityEntryStatus.failed.rawValue)
            .sorted(byKeyPath: "createdAt", ascending: false)

        let evaluation = Self.evaluate(
            failedEntries: Array(entries),
            dismissedAtByKey: dismissedAtByKey,
            knownFailedUploadKeys: knownFailedUploadKeys,
            hasLoadedInitialIssues: hasLoadedInitialIssues,
            limit: activityLimit,
            isResolved: { self.isResolved($0, in: realm) }
        )

        hasLoadedInitialIssues = true
        knownFailedUploadKeys = evaluation.failedUploadKeys
        let newFailedUploadCount = evaluation.failedUploadKeys.count

        let applyUpdate = { [weak self] in
            guard let self else { return }
            self.allIssues = evaluation.issues
            self.failedUploadCount = newFailedUploadCount
            self.logger.info("IssuesManager rebuilt: \(evaluation.issues.count) unique issue(s), \(newFailedUploadCount) failed upload(s)")
            if evaluation.newlyAddedFailedUploadCount > 0 {
                self.onNewFailedUploads?(evaluation.newlyAddedFailedUploadCount)
            }
        }

        if Thread.isMainThread {
            applyUpdate()
        } else {
            DispatchQueue.main.async(execute: applyUpdate)
        }
    }

    private func getRealm() -> Realm? {
        do {
            return try Realm(configuration: Realm.Configuration(
                fileURL: ConfigLoader.realmURL,
                deleteRealmIfMigrationNeeded: true
            ))
        } catch {
            error.reportToSentry()
            return nil
        }
    }
}
