import Foundation
import os

/// GitHub Releases 更新检查与安装包下载抽象协议。
public protocol AppUpdateNetworkFetching: Sendable {
    func fetchLatestRelease(architecture: String, userAgentVersion: String) async throws -> AppReleaseInfo
    func downloadAsset(
        _ asset: AppReleaseAsset,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (AppUpdateDownloadProgress) -> Void
    ) async throws -> URL
}

/// 唯一允许发起更新 HTTP(S) 请求的 GitHub Releases 客户端。
public final class GitHubReleaseUpdateClient: AppUpdateNetworkFetching, @unchecked Sendable {
    public static let apiHost = "api.github.com"
    public static let githubHost = "github.com"
    public static let latestReleasePath = "/repos/paintstar/apple-music-custom-lyric/releases/latest"
    public static let webLatestReleasePath = "/paintstar/apple-music-custom-lyric/releases/latest"
    public static let webReleaseTagPathPrefix = "/paintstar/apple-music-custom-lyric/releases/tag/"
    public static let webExpandedAssetsPathPrefix = "/paintstar/apple-music-custom-lyric/releases/expanded_assets/"
    public static let webAssetDownloadPathPrefix = "/paintstar/apple-music-custom-lyric/releases/download/"
    public static let webReleasesAtomPath = "/paintstar/apple-music-custom-lyric/releases.atom"
    public static let releasesPageURL = URL(string: "https://github.com/paintstar/apple-music-custom-lyric/releases")!
    public static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com"
    ]

    private let session: URLSession
    private let delegate: UpdateSessionDelegate

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        requestTimeout: TimeInterval = 20
    ) {
        let effectiveConfig = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        effectiveConfig.httpCookieStorage = nil
        effectiveConfig.httpCookieAcceptPolicy = .never
        effectiveConfig.httpShouldSetCookies = false
        effectiveConfig.urlCredentialStorage = nil
        effectiveConfig.urlCache = nil
        effectiveConfig.timeoutIntervalForRequest = requestTimeout

        let sessionDelegate = UpdateSessionDelegate()
        self.delegate = sessionDelegate
        self.session = URLSession(configuration: effectiveConfig, delegate: sessionDelegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func fetchLatestRelease(architecture: String, userAgentVersion: String) async throws -> AppReleaseInfo {
        let url = try Self.makeHTTPSURL(host: Self.apiHost, percentEncodedPath: Self.latestReleasePath, allowedHosts: [Self.apiHost])
        let uaVersion = userAgentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeVersion = uaVersion.isEmpty ? "1.0" : uaVersion
        let userAgentHeader = "ShinApple/\(safeVersion) (https://github.com/paintstar/apple-music-custom-lyric)"

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(userAgentHeader, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await performDataRequest(request, allowedHosts: [Self.apiHost])
        if (200...299).contains(response.statusCode) {
            return try Self.parseReleasePayload(data, architecture: architecture)
        }
        if response.statusCode == 403 || response.statusCode == 429 {
            let primaryRateLimit = AppUpdateError.detectRateLimit(response: response, data: data)
            do {
                return try await fetchLatestReleaseViaGitHubWeb(architecture: architecture, safeUserAgent: userAgentHeader)
            } catch is CancellationError {
                throw CancellationError()
            } catch let fallbackError as AppUpdateError {
                throw AppUpdateError.mergeFallbackFailure(fallbackError: fallbackError, primaryRateLimit: primaryRateLimit)
            }
        }
        throw AppUpdateError.non2xxError(response: response, data: data)
    }

    private func fetchLatestReleaseViaGitHubWeb(architecture: String, safeUserAgent: String) async throws -> AppReleaseInfo {
        let resolvedTag = try await resolveLatestWebTag(safeUserAgent: safeUserAgent)
        let encodedTag = Self.percentEncodePathSegment(resolvedTag.tagName)
        let assetsURL = try Self.makeGitHubWebURL(percentEncodedPath: Self.webExpandedAssetsPathPrefix + encodedTag)
        let (assetsData, assetsResponse) = try await performGitHubWebRequest(url: assetsURL, method: "GET", userAgent: safeUserAgent)
        guard (200...299).contains(assetsResponse.statusCode) else {
            throw AppUpdateError.non2xxError(response: assetsResponse, data: assetsData)
        }
        let selection = try Self.parseExpandedAssetsHTML(assetsData, version: resolvedTag.version, architecture: architecture)

        try Task.checkCancellation()
        let atomMeta = await fetchOptionalAtomMetadata(matchingTag: resolvedTag.tagName, safeUserAgent: safeUserAgent)
        if Task.isCancelled {
            throw AppUpdateError.downloadCancelled
        }

        let rawTitle = atomMeta?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (rawTitle?.isEmpty == false) ? rawTitle! : "ShinApple \(resolvedTag.tagName)"
        return AppReleaseInfo(
            tagName: resolvedTag.tagName,
            version: resolvedTag.version,
            title: resolvedTitle,
            notes: atomMeta?.notes ?? "",
            publishedAt: atomMeta?.publishedAt,
            htmlURL: resolvedTag.htmlURL,
            preferredAsset: selection.preferred,
            hasUnsupportedArchitectureAssets: selection.hasUnsupportedArchitectureAssets
        )
    }

    private func resolveLatestWebTag(safeUserAgent: String) async throws -> ResolvedWebReleaseTag {
        let latestURL = try Self.makeGitHubWebURL(percentEncodedPath: Self.webLatestReleasePath)
        let (headData, headResponse) = try await performGitHubWebRequest(url: latestURL, method: "HEAD", userAgent: safeUserAgent)
        if (200...299).contains(headResponse.statusCode),
           let headPath = headResponse.url?.path,
           headPath.hasPrefix(Self.webReleaseTagPathPrefix) {
            return try Self.extractWebReleaseTag(from: headResponse.url)
        }
        guard (200...399).contains(headResponse.statusCode) || headResponse.statusCode == 405 else {
            throw AppUpdateError.non2xxError(response: headResponse, data: headData)
        }

        let (getData, getResponse) = try await performGitHubWebRequest(url: latestURL, method: "GET", userAgent: safeUserAgent)
        guard (200...299).contains(getResponse.statusCode) else {
            throw AppUpdateError.non2xxError(response: getResponse, data: getData)
        }
        return try Self.extractWebReleaseTag(from: getResponse.url)
    }

    private func fetchOptionalAtomMetadata(matchingTag tagName: String, safeUserAgent: String) async -> WebAtomReleaseMetadata? {
        guard let atomURL = try? Self.makeGitHubWebURL(percentEncodedPath: Self.webReleasesAtomPath),
              let (atomData, atomResponse) = try? await performGitHubWebRequest(
                  url: atomURL,
                  method: "GET",
                  accept: "application/atom+xml, application/xml;q=0.9, */*;q=0.8",
                  userAgent: safeUserAgent
              ),
              (200...299).contains(atomResponse.statusCode) else {
            return nil
        }
        return Self.parseReleasesAtomEntry(atomData, matchingTag: tagName)
    }

    private func performGitHubWebRequest(
        url: URL,
        method: String,
        accept: String = "text/html",
        userAgent: String
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return try await performDataRequest(request, allowedHosts: [Self.githubHost])
    }

    public func downloadAsset(
        _ asset: AppReleaseAsset,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (AppUpdateDownloadProgress) -> Void
    ) async throws -> URL {
        guard AppReleaseAsset.isSafeArchiveFileName(asset.name) else {
            throw AppUpdateError.invalidReleasePayload("安装包文件名包含不安全字符：\(asset.name)")
        }
        try Self.validateURL(asset.downloadURL, allowedHosts: Self.allowedDownloadHosts)
        let standardizedDestination = destinationURL.standardizedFileURL
        let parentDir = standardizedDestination.deletingLastPathComponent()
        let partName = ".\(standardizedDestination.lastPathComponent).\(UUID().uuidString).part"
        let partURL = parentDir.appendingPathComponent(partName, isDirectory: false)

        var request = URLRequest(url: asset.downloadURL)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false

        return try await performDownload(
            request,
            destinationURL: standardizedDestination,
            partURL: partURL,
            allowedHosts: Self.allowedDownloadHosts,
            onProgress: onProgress
        )
    }

    // MARK: - 请求执行

    private struct TaskCancelState {
        var task: URLSessionTask?
        var cancelled = false
    }

    private func performDataRequest(
        _ request: URLRequest,
        allowedHosts: Set<String>
    ) async throws -> (Data, HTTPURLResponse) {
        let cancelState = OSAllocatedUnfairLock(initialState: TaskCancelState())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                let taskID = task.taskIdentifier
                delegate.registerDataTask(taskID: taskID, allowedHosts: allowedHosts, continuation: continuation)
                let allowedToStart = cancelState.withLock { state -> Bool in
                    if state.cancelled || Task.isCancelled {
                        state.cancelled = true
                        return false
                    }
                    state.task = task
                    return true
                }
                guard allowedToStart else {
                    if let removed = delegate.cancelUnstartedDataTask(taskID: taskID) {
                        removed.resume(throwing: AppUpdateError.downloadCancelled)
                    }
                    task.cancel()
                    return
                }
                task.resume()
            }
        } onCancel: {
            let taskToCancel = cancelState.withLock { state -> URLSessionTask? in
                state.cancelled = true
                return state.task
            }
            taskToCancel?.cancel()
        }
    }

    private func performDownload(
        _ request: URLRequest,
        destinationURL: URL,
        partURL: URL,
        allowedHosts: Set<String>,
        onProgress: @escaping @Sendable (AppUpdateDownloadProgress) -> Void
    ) async throws -> URL {
        let cancelState = OSAllocatedUnfairLock(initialState: TaskCancelState())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request)
                let taskID = task.taskIdentifier
                delegate.registerDownloadTask(
                    taskID: taskID,
                    state: UpdateSessionDelegate.DownloadTaskState(
                        allowedHosts: allowedHosts,
                        destinationURL: destinationURL,
                        partURL: partURL,
                        onProgress: onProgress,
                        continuation: continuation
                    )
                )
                let allowedToStart = cancelState.withLock { state -> Bool in
                    if state.cancelled || Task.isCancelled {
                        state.cancelled = true
                        return false
                    }
                    state.task = task
                    return true
                }
                guard allowedToStart else {
                    if let removed = delegate.cancelUnstartedDownloadTask(taskID: taskID) {
                        removed.resume(throwing: AppUpdateError.downloadCancelled)
                    }
                    task.cancel()
                    return
                }
                task.resume()
            }
        } onCancel: {
            let taskToCancel = cancelState.withLock { state -> URLSessionTask? in
                state.cancelled = true
                return state.task
            }
            taskToCancel?.cancel()
        }
    }

    // MARK: - URL 与载荷解析校验

    static func validateURL(_ url: URL?, allowedHosts: Set<String>, isRedirect: Bool = false) throws {
        guard let url else { throw AppUpdateError.insecureURL("空链接") }
        guard url.scheme?.lowercased() == "https",
              url.user == nil && url.password == nil,
              let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            throw AppUpdateError.insecureURL(url.absoluteString)
        }
        guard allowedHosts.contains(host.lowercased()) else {
            throw isRedirect ? AppUpdateError.disallowedRedirectHost(host) : AppUpdateError.insecureURL(url.absoluteString)
        }
    }
}

// MARK: - URLSession 代理

private final class UpdateSessionDelegate: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    struct DataTaskState {
        let allowedHosts: Set<String>
        var buffer = Data()
        let continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>
    }

    struct DownloadTaskState {
        let allowedHosts: Set<String>
        let destinationURL: URL
        let partURL: URL
        let onProgress: @Sendable (AppUpdateDownloadProgress) -> Void
        let continuation: CheckedContinuation<URL, Error>
        var movedResult: Result<URL, Error>?
    }

    private struct CompletedTaskRecord {
        let dataState: DataTaskState?
        let downloadState: DownloadTaskState?
        let redirectError: AppUpdateError?
    }

    private static let maxJSONPayloadBytes = 2 * 1024 * 1024

    private let lock = OSAllocatedUnfairLock()
    private var dataTasks: [Int: DataTaskState] = [:]
    private var downloadTasks: [Int: DownloadTaskState] = [:]
    private var redirectErrors: [Int: AppUpdateError] = [:]

    func registerDataTask(taskID: Int, allowedHosts: Set<String>, continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
        lock.withLock { dataTasks[taskID] = DataTaskState(allowedHosts: allowedHosts, continuation: continuation) }
    }

    func cancelUnstartedDataTask(taskID: Int) -> CheckedContinuation<(Data, HTTPURLResponse), Error>? {
        lock.withLock { dataTasks.removeValue(forKey: taskID)?.continuation }
    }

    func registerDownloadTask(taskID: Int, state: DownloadTaskState) {
        lock.withLock { downloadTasks[taskID] = state }
    }

    func cancelUnstartedDownloadTask(taskID: Int) -> CheckedContinuation<URL, Error>? {
        lock.withLock { downloadTasks.removeValue(forKey: taskID)?.continuation }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let allowedHosts = lock.withLock { () -> Set<String> in
            let id = task.taskIdentifier
            return dataTasks[id]?.allowedHosts ?? downloadTasks[id]?.allowedHosts ?? []
        }

        do {
            try GitHubReleaseUpdateClient.validateURL(request.url, allowedHosts: allowedHosts, isRedirect: true)
            var sanitizedRequest = request
            sanitizedRequest.httpShouldHandleCookies = false
            completionHandler(sanitizedRequest)
        } catch let error as AppUpdateError {
            lock.withLock { redirectErrors[task.taskIdentifier] = error }
            task.cancel()
            completionHandler(nil)
        } catch {
            lock.withLock { redirectErrors[task.taskIdentifier] = .insecureURL(request.url?.absoluteString ?? "") }
            task.cancel()
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceededLimit = lock.withLock { () -> Bool in
            let taskID = dataTask.taskIdentifier
            guard let currentCount = dataTasks[taskID]?.buffer.count else { return false }
            if currentCount + data.count > Self.maxJSONPayloadBytes {
                redirectErrors[taskID] = .networkFailed("更新信息响应体超过 2 MiB 安全上限。")
                return true
            }
            dataTasks[taskID]?.buffer.append(data)
            return false
        }
        if exceededLimit {
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let callback = lock.withLock { downloadTasks[downloadTask.taskIdentifier]?.onProgress }
        guard let callback else { return }
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        callback(AppUpdateDownloadProgress(bytesWritten: totalBytesWritten, totalBytes: total))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let snapshot = lock.withLock({ downloadTasks[downloadTask.taskIdentifier] }) else { return }
        let result: Result<URL, Error>
        if let httpResponse = downloadTask.response as? HTTPURLResponse, !(200...299).contains(httpResponse.statusCode) {
            let message = HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            result = .failure(AppUpdateError.httpStatusError(statusCode: httpResponse.statusCode, message: message))
        } else {
            result = moveDownloadedFile(from: location, partURL: snapshot.partURL, destinationURL: snapshot.destinationURL)
        }
        lock.withLock { downloadTasks[downloadTask.taskIdentifier]?.movedResult = result }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskID = task.taskIdentifier
        let record = lock.withLock {
            CompletedTaskRecord(
                dataState: dataTasks.removeValue(forKey: taskID),
                downloadState: downloadTasks.removeValue(forKey: taskID),
                redirectError: redirectErrors.removeValue(forKey: taskID)
            )
        }
        if let dataState = record.dataState {
            completeDataTask(dataState, response: task.response, error: error, redirectError: record.redirectError)
        } else if let downloadState = record.downloadState {
            completeDownloadTask(downloadState, error: error, redirectError: record.redirectError)
        }
    }

    private func completeDataTask(
        _ state: DataTaskState,
        response: URLResponse?,
        error: Error?,
        redirectError: AppUpdateError?
    ) {
        if let redirectError {
            state.continuation.resume(throwing: redirectError)
        } else if let error {
            if (error as? URLError)?.code == .cancelled {
                state.continuation.resume(throwing: AppUpdateError.downloadCancelled)
            } else {
                state.continuation.resume(throwing: AppUpdateError.networkFailed(error.localizedDescription))
            }
        } else if let httpResponse = response as? HTTPURLResponse {
            state.continuation.resume(returning: (state.buffer, httpResponse))
        } else {
            state.continuation.resume(throwing: AppUpdateError.networkFailed("未收到有效的 HTTP 响应。"))
        }
    }

    private func completeDownloadTask(
        _ state: DownloadTaskState,
        error: Error?,
        redirectError: AppUpdateError?
    ) {
        try? FileManager.default.removeItem(at: state.partURL)
        if let redirectError {
            state.continuation.resume(throwing: redirectError)
        } else if let error {
            if (error as? URLError)?.code == .cancelled {
                state.continuation.resume(throwing: AppUpdateError.downloadCancelled)
            } else {
                state.continuation.resume(throwing: AppUpdateError.downloadFailed(error.localizedDescription))
            }
        } else if let movedResult = state.movedResult {
            state.continuation.resume(with: movedResult)
        } else {
            state.continuation.resume(throwing: AppUpdateError.downloadFailed("下载结束但未生成安装包文件。"))
        }
    }

    private func moveDownloadedFile(from location: URL, partURL: URL, destinationURL: URL) -> Result<URL, Error> {
        let fileManager = FileManager.default
        do {
            try? fileManager.removeItem(at: partURL)
            try fileManager.moveItem(at: location, to: partURL)
            if fileManager.fileExists(atPath: destinationURL.path) {
                _ = try fileManager.replaceItemAt(destinationURL, withItemAt: partURL)
            } else {
                // 若目标为悬空符号链接，fileExists 为 false 但 moveItem 会报已存在，先清理再移动。
                if (try? fileManager.attributesOfItem(atPath: destinationURL.path)) != nil {
                    try fileManager.removeItem(at: destinationURL)
                }
                try fileManager.moveItem(at: partURL, to: destinationURL)
            }
            return .success(destinationURL)
        } catch {
            try? fileManager.removeItem(at: partURL)
            return .failure(AppUpdateError.downloadFailed(error.localizedDescription))
        }
    }
}
