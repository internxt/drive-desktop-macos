//
//  FileProviderExtension+Thumbnailing.swift
//  SyncExtension
//

import FileProvider
import Foundation
import InternxtSwiftCore

enum DriveThumbnailLimits {
    static let maxThumbnailBytes = 5 * 1024 * 1024
}

private enum ThumbnailNetworking {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpCookieStorage = nil
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()
}

private struct DriveThumbnailDataSource: ThumbnailDataSource {
    let makeNetworkFacade: @Sendable () -> NetworkFacade
    let makeTemporaryURL: @Sendable (String, String?) -> URL
    let logWarning: @Sendable (String) -> Void

    func resolveFolderUuid(forFileUuid fileUuid: String) async throws -> String? {
        let driveAPI = APIFactory.DriveNew
        let fileMeta: GetFileMetaByIdResponseV2
        do {
            fileMeta = try await driveAPI.getFileMetaByUuidV2(uuid: fileUuid)
        } catch let apiError as APIClientError where apiError.statusCode == 404 {
            return nil
        }
        guard fileMeta.status == "EXISTS" else {
            return nil
        }
        if let folderUuid = fileMeta.folderUuid, !folderUuid.isEmpty {
            return folderUuid
        }
        if let folderId = fileMeta.folderId {
            do {
                return try await driveAPI.getFolderMetaById(id: String(folderId)).uuid
            } catch let apiError as APIClientError where apiError.statusCode == 404 {
                return nil
            }
        }
        return nil
    }

    func fetchFolderFilesPage(folderUuid: String, cursor: String?, limit: Int) async throws -> ThumbnailFolderPage {
        let driveAPI = APIFactory.DriveNew
        let response = try await driveAPI.getFolderFilesByCursor(
            folderUuid: folderUuid,
            cursor: cursor,
            limit: limit,
            order: "ASC",
            withThumbnails: true
        )

        let entries: [(fileUuid: String, metadata: CachedThumbnailMetadata)] = response.files.map { file in
            if let firstThumb = file.thumbnails?.first {
                return (
                    fileUuid: file.uuid,
                    metadata: .available(ThumbnailReference(
                        bucketId: firstThumb.bucketId,
                        bucketFile: firstThumb.bucketFile
                    ))
                )
            }
            return (fileUuid: file.uuid, metadata: .missing)
        }

        return ThumbnailFolderPage(entries: entries, nextCursor: response.nextCursor)
    }

    func downloadThumbnailData(bucketId: String, bucketFile: String) async throws -> Data? {
        let encryptedURL = makeTemporaryURL("thumb_enc", "enc")
        let decryptedURL = makeTemporaryURL("thumb_plain", "jpg")
        var resolvedOutputURL: URL?
        defer {
            try? FileManager.default.removeItem(at: encryptedURL)
            try? FileManager.default.removeItem(at: decryptedURL)
            if let resolvedOutputURL,
               resolvedOutputURL != encryptedURL,
               resolvedOutputURL != decryptedURL {
                try? FileManager.default.removeItem(at: resolvedOutputURL)
            }
        }

        let networkFacade = makeNetworkFacade()
        do {
            let outputURL = try await networkFacade.downloadFile(
                bucketId: bucketId,
                fileId: bucketFile,
                encryptedFileDestination: encryptedURL,
                destinationURL: decryptedURL,
                progressHandler: { _ in },
                debug: false
            )
            resolvedOutputURL = outputURL
            if let fileSize = try outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               fileSize > DriveThumbnailLimits.maxThumbnailBytes {
                logWarning("⚠️ Skipping oversized thumbnail (\(fileSize) bytes > \(DriveThumbnailLimits.maxThumbnailBytes) bytes limit)")
                return nil
            }
            return try Data(contentsOf: outputURL)
        } catch {
            if ThumbnailErrorPolicy.isPermanentMissing(error) {
                logWarning("⚠️ Treating thumbnail \(bucketId)/\(bucketFile) as unavailable: \(error.getErrorDescription())")
                return nil
            }
            throw error
        }
    }
}

extension FileProviderExtension: NSFileProviderThumbnailing {
    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (NSFileProviderItemIdentifier, Data?, Error?) -> Void,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        if isWorkspaceDomain() || isUpdateMandatory {
            let progress = Progress(totalUnitCount: Int64(max(itemIdentifiers.count, 1)))
            for identifier in itemIdentifiers {
                perThumbnailCompletionHandler(identifier, nil, nil)
            }
            progress.completedUnitCount = progress.totalUnitCount
            completionHandler(nil)
            return progress
        }

        let mnemonic = self.mnemonic
        let tmpURL = self.tmpURL
        let authManager = self.authManager
        let dataSource = DriveThumbnailDataSource(
            makeNetworkFacade: {
                NetworkFacade(
                    mnemonic: mnemonic,
                    networkAPI: APIFactory.Network,
                    urlSession: ThumbnailNetworking.session,
                    reduceBandwidth: false
                )
            },
            makeTemporaryURL: { purpose, ext in
                FileProviderExtension.makeTemporaryURL(in: tmpURL, purpose: purpose, ext: ext)
            },
            logWarning: { syncExtensionLogger.warning($0) }
        )

        let thumbnailLogger = ThumbnailLogger(
            info: { syncExtensionLogger.info($0) },
            warning: { syncExtensionLogger.warning($0) },
            error: { syncExtensionLogger.error($0) }
        )

        return FetchThumbnailsUseCase(
            itemIdentifiers: itemIdentifiers,
            userUuid: user.uuid,
            dataSource: dataSource,
            ensureFreshToken: {
                let checkResult: NeedsTokenRefreshResult
                do {
                    checkResult = try authManager.needRefreshToken()
                } catch {
                    syncExtensionLogger.error("❌ Failed checking auth token before thumbnail fetch: \(error.getErrorDescription())")
                    throw error
                }
                guard checkResult.needsRefresh else {
                    return
                }
                do {
                    _ = try await authManager.ensureFreshTokenIfNeeded()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    syncExtensionLogger.error("❌ Failed refreshing auth token before thumbnail fetch: \(error.getErrorDescription())")
                    throw error
                }
            },
            isAuthError: { error in
                error is AuthError || error is JWTDecoder.DecodeErrors
            },
            logger: thumbnailLogger,
            describeError: { $0.getErrorDescription() },
            perThumbnailCompletionHandler: perThumbnailCompletionHandler,
            completionHandler: completionHandler
        ).run()
    }
}
