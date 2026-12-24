//
//  ThumbnailDataSource.swift
//  SyncExtension
//

import Foundation

struct ThumbnailReference: Equatable, Sendable {
    let bucketId: String
    let bucketFile: String
}

enum CachedThumbnailMetadata: Equatable, Sendable {
    case available(ThumbnailReference)
    case missing
}

struct ThumbnailFolderPage: Sendable {
    let entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)]
    let nextCursor: String?
}

protocol ThumbnailDataSource: Sendable {
    func resolveFolderUuid(forFileUuid fileUuid: String) async throws -> String?
    func fetchFolderFilesPage(folderUuid: String, cursor: String?, limit: Int) async throws -> ThumbnailFolderPage
    /// Returns thumbnail bytes, `nil` when permanently unavailable on the server (e.g. 404/invalid blob),
    /// or throws on transient/auth/network errors.
    func downloadThumbnailData(bucketId: String, bucketFile: String) async throws -> Data?
}

struct ThumbnailLogger: Sendable {
    let info: @Sendable (String) -> Void
    let warning: @Sendable (String) -> Void
    let error: @Sendable (String) -> Void

    static let silent = ThumbnailLogger(
        info: { _ in },
        warning: { _ in },
        error: { _ in }
    )
}
