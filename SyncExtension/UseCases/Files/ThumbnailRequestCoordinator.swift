//
//  ThumbnailRequestCoordinator.swift
//  SyncExtension
//

import FileProvider
import Foundation

final class ThumbnailRequestCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var isFinished = false
    private var cancelRequested = false
    private var activePerItemCallbacks = 0
    private var pendingCompletionError: Error?
    private var hasPendingCompletion = false
    private let perThumbnailCompletionHandler: (NSFileProviderItemIdentifier, Data?, Error?) -> Void
    private let completionHandler: (Error?) -> Void

    init(
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) {
        self.perThumbnailCompletionHandler = perThumbnailCompletionHandler
        self.completionHandler = completionHandler
    }

    func deliver(identifier: NSFileProviderItemIdentifier, data: Data?, error: Error?) {
        let shouldDeliver = lock.withLock { () -> Bool in
            guard !isFinished, !cancelRequested else { return false }
            activePerItemCallbacks += 1
            return true
        }
        guard shouldDeliver else { return }

        perThumbnailCompletionHandler(identifier, data, error)

        let completionToInvoke: (shouldCall: Bool, error: Error?) = lock.withLock {
            activePerItemCallbacks -= 1
            guard activePerItemCallbacks == 0, hasPendingCompletion, !isFinished else {
                return (false, nil)
            }
            isFinished = true
            let error = pendingCompletionError
            pendingCompletionError = nil
            hasPendingCompletion = false
            return (true, error)
        }
        if completionToInvoke.shouldCall {
            completionHandler(completionToInvoke.error)
        }
    }

    func finish(with error: Error?, isCancellation: Bool = false) {
        let completionToInvoke: (shouldCall: Bool, error: Error?) = lock.withLock {
            guard !isFinished else { return (false, nil) }
            if isCancellation {
                cancelRequested = true
                pendingCompletionError = error
                hasPendingCompletion = true
            } else if !hasPendingCompletion {
                pendingCompletionError = error
                hasPendingCompletion = true
            }

            guard activePerItemCallbacks == 0 else {
                return (false, nil)
            }
            isFinished = true
            let resolvedError = pendingCompletionError
            pendingCompletionError = nil
            hasPendingCompletion = false
            return (true, resolvedError)
        }
        if completionToInvoke.shouldCall {
            completionHandler(completionToInvoke.error)
        }
    }
}
