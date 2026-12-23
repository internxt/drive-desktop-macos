//
//  ThumbnailErrorPolicy.swift
//  SyncExtension
//

import FileProvider
import Foundation
import InternxtSwiftCore

enum ThumbnailErrorPolicy {
    static func isPermanentMissing(_ error: Error) -> Bool {
        if let apiError = error as? APIClientError {
            return apiError.statusCode == 404
        }
        if let enriched = error as? EnrichedError {
            switch enriched.code {
            case .apiNotFound, .downloadInvalidBucket:
                return true
            default:
                return false
            }
        }
        return false
    }

    static func shouldRetryTransientDownload(_ error: Error) -> Bool {
        guard let enriched = error as? EnrichedError else {
            return false
        }
        switch enriched.code {
        case .downloadFileEmpty, .downloadNoMirrors, .downloadMissingShards:
            return true
        default:
            return false
        }
    }

    static func shouldPropagateColdLookupError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code != .cancelled
        }
        if let apiError = error as? APIClientError {
            return apiError.statusCode == 401 || apiError.statusCode == 429
        }
        if let enriched = error as? EnrichedError {
            switch enriched.code {
            case .apiUnauthorized, .networkNoConnection, .networkTimeout, .networkConnectionLost, .networkCannotConnect:
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func classifyFileProviderErrorCode(
        _ error: Error,
        isAuthError: (Error) -> Bool
    ) -> NSFileProviderError.Code {
        if let apiError = error as? APIClientError, apiError.statusCode == 401 {
            return .notAuthenticated
        }
        if let enriched = error as? EnrichedError, enriched.code == .apiUnauthorized {
            return .notAuthenticated
        }
        if isAuthError(error) {
            return .notAuthenticated
        }
        return .serverUnreachable
    }

    static func mapToFileProviderError(
        _ error: Error,
        isAuthError: (Error) -> Bool = { _ in false }
    ) -> NSError {
        let nsError = error as NSError
        if nsError.domain == NSFileProviderErrorDomain || nsError.domain == NSCocoaErrorDomain {
            return nsError
        }
        let code = classifyFileProviderErrorCode(error, isAuthError: isAuthError)
        return NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
    }
}
