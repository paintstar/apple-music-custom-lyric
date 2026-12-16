import Foundation
import os
import Testing
@testable import ShinAppServices

// MARK: - 离线 URLProtocol 拦截器

private enum MockHTTPAction: Sendable {
    case response(status: Int, headers: [String: String], bodyChunks: [Data])
    case redirect(to: URL, status: Int)
    case delayAndCancelCheck(chunks: [Data], delayNs: UInt64)
}

private final class UpdateMockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlerLock = OSAllocatedUnfairLock<(@Sendable (URLRequest) throws -> MockHTTPAction)?>(initialState: nil)
    private static let requestsLock = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])

    // swiftlint:disable:next static_over_final_class
    override class func canInit(with request: URLRequest) -> Bool { true }
    // swiftlint:disable:next static_over_final_class
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requestsLock.withLock { $0.append(request) }
        let handler = Self.handlerLock.withLock { $0 }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            try deliverAction(handler(request))
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private func deliverAction(_ action: MockHTTPAction) {
        switch action {
        case let .response(status, headers, bodyChunks):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in bodyChunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)

        case let .redirect(targetURL, status):
            let redirectResponse = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": targetURL.absoluteString]
            )!
            var nextRequest = URLRequest(url: targetURL)
            nextRequest.httpMethod = request.httpMethod
            nextRequest.httpShouldHandleCookies = false
            client?.urlProtocol(self, wasRedirectedTo: nextRequest, redirectResponse: redirectResponse)

        case let .delayAndCancelCheck(chunks, delayNs):
            let total = chunks.reduce(0) { $0 + $1.count }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "\(total)"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if let first = chunks.first {
                client?.urlProtocol(self, didLoad: first)
            }
            Thread.sleep(forTimeInterval: Double(delayNs) / 1_000_000_000.0)
            for chunk in chunks.dropFirst() {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    static func reset(handler: (@Sendable (URLRequest) throws -> MockHTTPAction)?) {
        requestsLock.withLock { $0.removeAll() }
        handlerLock.withLock { $0 = handler }
    }

    static func recordedRequests() -> [URLRequest] {
        requestsLock.withLock { $0 }
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UpdateMockURLProtocol.self]
        return config
    }
}

// MARK: - 网络客户端与解析安全测试

@Suite(.serialized)
struct AppUpdateClientTests {
    @Test("GitHub Releases 解析优先选择对应架构 zip 并识别无匹配架构资产")
    func fetchLatestReleaseParsesAndSelectsAsset() async throws {
        let sampleHex = UpdateTestSupport.sha256Hex(Data("archive".utf8))
        let jsonData = UpdateTestSupport.releaseJSON(tagName: "v0.1.9", digestHex: sampleHex)

        UpdateMockURLProtocol.reset { _ in
            .response(status: 200, headers: ["Content-Type": "application/json"], bodyChunks: [jsonData])
        }

        let client = GitHubReleaseUpdateClient(configuration: UpdateMockURLProtocol.makeConfiguration())
        let release = try await client.fetchLatestRelease(architecture: "arm64", userAgentVersion: "v0.1.8")

        #expect(release.version == AppSemanticVersion(major: 0, minor: 1, patch: 9))
        #expect(release.preferredAsset?.name == "ShinApple-0.1.9-macOS-arm64.zip")
        #expect(release.preferredAsset?.kind == .zip)
        #expect(release.preferredAsset?.sha256Hex == sampleHex)
        #expect(release.hasUnsupportedArchitectureAssets == false)

        let requests = UpdateMockURLProtocol.recordedRequests()
        #expect(requests.count == 1)
        #expect(requests.first?.url?.host == "api.github.com")
        #expect(requests.first?.url?.path == "/repos/paintstar/apple-music-custom-lyric/releases/latest")
        #expect(requests.first?.httpShouldHandleCookies == false)

        let x64Only = UpdateTestSupport.releaseJSON(tagName: "v0.1.9", digestHex: sampleHex, architectureOnlyX64: true)
        UpdateMockURLProtocol.reset { _ in
            .response(status: 200, headers: ["Content-Type": "application/json"], bodyChunks: [x64Only])
        }
        let unsupported = try await client.fetchLatestRelease(architecture: "arm64", userAgentVersion: "v0.1.8")
        #expect(unsupported.preferredAsset == nil)
        #expect(unsupported.hasUnsupportedArchitectureAssets == true)
    }

    @Test("资产筛选拒绝路径穿越文件名，且在同架构 zip 缺摘要时降级选择带摘要 dmg")
    func assetSelectionRejectsTraversalAndPrefersDigestedAsset() async throws {
        let sampleHex = UpdateTestSupport.sha256Hex(Data("dmg-archive".utf8))
        let jsonData = UpdateTestSupport.customReleaseJSON(tagName: "v0.1.9", assets: [
            [
                "name": "../ShinApple-0.1.9-macOS-arm64.zip",
                "browser_download_url": UpdateTestSupport.assetDownloadURL("evil.zip").absoluteString,
                "size": 100,
                "digest": "sha256:\(sampleHex)"
            ],
            [
                "name": "ShinApple-0.1.9-macOS-arm64.zip",
                "browser_download_url": UpdateTestSupport.assetDownloadURL("ShinApple-0.1.9-macOS-arm64.zip").absoluteString,
                "size": 1024
            ],
            [
                "name": "ShinApple-0.1.9-macOS-arm64.dmg",
                "browser_download_url": UpdateTestSupport.assetDownloadURL("ShinApple-0.1.9-macOS-arm64.dmg").absoluteString,
                "size": 2048,
                "digest": "sha256:\(sampleHex)"
            ]
        ])

        UpdateMockURLProtocol.reset { _ in
            .response(status: 200, headers: ["Content-Type": "application/json"], bodyChunks: [jsonData])
        }

        let client = GitHubReleaseUpdateClient(configuration: UpdateMockURLProtocol.makeConfiguration())
        let release = try await client.fetchLatestRelease(architecture: "arm64", userAgentVersion: "v0.1.8")
        #expect(release.preferredAsset?.name == "ShinApple-0.1.9-macOS-arm64.dmg")
        #expect(release.preferredAsset?.sha256Hex == sampleHex)
        #expect(AppReleaseAsset.isSafeArchiveFileName("../evil.zip") == false)
        #expect(AppReleaseAsset.isSafeArchiveFileName(".hidden.zip") == false)
        #expect(AppReleaseAsset.isSafeArchiveFileName("sub/evil.dmg") == false)
    }

    @Test("超大 JSON 响应触发 2 MiB 上限拦截，且下载支持白名单 302 跳转并拦截恶意域名")
    func responseSizeLimitRedirectsAndUntrustedHostBlocking() async throws {
        let root = try UpdateTestSupport.makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let oversizedChunk = Data(repeating: 0x41, count: 2 * 1024 * 1024 + 128)
        UpdateMockURLProtocol.reset { _ in
            .response(status: 200, headers: ["Content-Type": "application/json"], bodyChunks: [oversizedChunk])
        }
        let client = GitHubReleaseUpdateClient(configuration: UpdateMockURLProtocol.makeConfiguration())
        await #expect(throws: AppUpdateError.self) {
            _ = try await client.fetchLatestRelease(architecture: "arm64", userAgentVersion: "v0.1.8")
        }

        let chunk1 = Data("ShinApple-Part-1-".utf8)
        let chunk2 = Data("ShinApple-Part-2".utf8)
        let fullData = chunk1 + chunk2
        let expectedHex = UpdateTestSupport.sha256Hex(fullData)

        let cdnURL = URL(string: "https://objects.githubusercontent.com/github-production-release-asset/app.zip")!
        let asset = AppReleaseAsset(
            name: "ShinApple-0.1.9-macOS-arm64.zip",
            kind: .zip,
            downloadURL: UpdateTestSupport.assetDownloadURL("ShinApple-0.1.9-macOS-arm64.zip"),
            sizeBytes: Int64(fullData.count),
            sha256Hex: expectedHex
        )

        UpdateMockURLProtocol.reset { request in
            if request.url?.host == "github.com" {
                return .redirect(to: cdnURL, status: 302)
            }
            return .response(status: 200, headers: ["Content-Length": "\(fullData.count)"], bodyChunks: [chunk1, chunk2])
        }

        let progressSnapshots = OSAllocatedUnfairLock<[AppUpdateDownloadProgress]>(initialState: [])
        let destURL = root.appendingPathComponent(asset.name)
        let savedURL = try await client.downloadAsset(asset, to: destURL) { progress in
            progressSnapshots.withLock { $0.append(progress) }
        }
        #expect(savedURL == destURL.standardizedFileURL)
        #expect(try Data(contentsOf: savedURL) == fullData)
        let snapshots = progressSnapshots.withLock { $0 }
        #expect(snapshots.last?.bytesWritten == Int64(fullData.count))
        #expect(snapshots.last?.fractionCompleted == 1.0)

        let evilURL = URL(string: "https://evil.example.com/malware.zip")!
        UpdateMockURLProtocol.reset { _ in .redirect(to: evilURL, status: 302) }
        await #expect(throws: AppUpdateError.disallowedRedirectHost("evil.example.com")) {
            _ = try await client.downloadAsset(asset, to: root.appendingPathComponent("blocked.zip")) { _ in }
        }

        let insecureURL = URL(string: "http://objects.githubusercontent.com/app.zip")!
        UpdateMockURLProtocol.reset { _ in .redirect(to: insecureURL, status: 302) }
        await #expect(throws: AppUpdateError.insecureURL(insecureURL.absoluteString)) {
            _ = try await client.downloadAsset(asset, to: root.appendingPathComponent("insecure.zip")) { _ in }
        }
    }

    @Test("预取消与运行中取消均立即返回 downloadCancelled 且不残留临时文件")
    func downloadCancellationRaceCleansPartFiles() async throws {
        let root = try UpdateTestSupport.makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("zip-content".utf8)
        let asset = AppReleaseAsset(
            name: "ShinApple-0.1.9-macOS-arm64.zip",
            kind: .zip,
            downloadURL: UpdateTestSupport.assetDownloadURL("ShinApple-0.1.9-macOS-arm64.zip"),
            sizeBytes: Int64(payload.count),
            sha256Hex: UpdateTestSupport.sha256Hex(payload)
        )

        UpdateMockURLProtocol.reset { _ in
            .delayAndCancelCheck(chunks: [Data("12345".utf8), Data("67890".utf8)], delayNs: 350_000_000)
        }

        let client = GitHubReleaseUpdateClient(configuration: UpdateMockURLProtocol.makeConfiguration())
        let destURL = root.appendingPathComponent(asset.name)
        let activeDownload = Task { try await client.downloadAsset(asset, to: destURL) { _ in } }
        try await Task.sleep(nanoseconds: 50_000_000)
        activeDownload.cancel()
        await #expect(throws: AppUpdateError.downloadCancelled) {
            _ = try await activeDownload.value
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

        UpdateMockURLProtocol.reset { _ in
            .response(status: 200, headers: [:], bodyChunks: [payload])
        }
        let preCancelled = Task { () -> URL in
            try await Task.sleep(nanoseconds: 20_000_000)
            return try await client.downloadAsset(asset, to: destURL) { _ in }
        }
        preCancelled.cancel()
        await #expect(throws: (any Error).self) {
            _ = try await preCancelled.value
        }
        #expect(UpdateMockURLProtocol.recordedRequests().isEmpty)
    }

    @Test("Service 正确推进下载与校验阶段回调，并拒绝路径穿越文件名")
    func serviceStageNotificationsAndTraversalGuard() async throws {
        let root = try UpdateTestSupport.makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data("zip-content".utf8)
        let asset = AppReleaseAsset(
            name: "ShinApple-0.1.9-macOS-arm64.zip",
            kind: .zip,
            downloadURL: UpdateTestSupport.assetDownloadURL("ShinApple-0.1.9-macOS-arm64.zip"),
            sizeBytes: Int64(payload.count),
            sha256Hex: UpdateTestSupport.sha256Hex(payload)
        )
        UpdateMockURLProtocol.reset { _ in
            .response(status: 200, headers: ["Content-Length": "\(payload.count)"], bodyChunks: [payload])
        }
        let client = GitHubReleaseUpdateClient(configuration: UpdateMockURLProtocol.makeConfiguration())

        let suiteName = "com.shinapple.stagetests.\(UUID().uuidString)"
        let settings = try UpdateTestSupport.makeSettingsStore(root: root, suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let runner = MockAppUpdateProcessRunner()
        runner.setRunHandler { executable, args in
            if executable == "/usr/bin/ditto", let destPath = args.last {
                let appURL = URL(fileURLWithPath: destPath, isDirectory: true)
                    .appendingPathComponent("ShinApple.app", isDirectory: true)
                try UpdateTestSupport.createMockAppBundle(at: appURL, shortVersion: "0.1.9")
            }
            return AppUpdateProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
        }

        let service = AppUpdateService(
            settingsStore: settings,
            networkClient: client,
            installer: AppUpdateInstaller(
                processRunner: runner,
                temporaryRootDirectory: root.appendingPathComponent("tmp", isDirectory: true),
                applicationsDirectoryURL: root.appendingPathComponent("Applications", isDirectory: true)
            ),
            bundleInfoProvider: {
                AppBundleInfo(
                    shortVersion: "0.1.8", buildVersion: "8", bundleIdentifier: "com.shinapple.app",
                    bundleURL: root.appendingPathComponent("Applications/ShinApple.app", isDirectory: true), architecture: "arm64"
                )
            }
        )

        let release = AppReleaseInfo(
            tagName: "v0.1.9", version: AppSemanticVersion(major: 0, minor: 1, patch: 9), title: "ShinApple v0.1.9",
            notes: "", publishedAt: nil, htmlURL: GitHubReleaseUpdateClient.releasesPageURL,
            preferredAsset: asset, hasUnsupportedArchitectureAssets: false
        )
        let stages = OSAllocatedUnfairLock<[AppUpdatePrepareStage]>(initialState: [])
        _ = try await service.downloadAndPrepareUpdate(release, onStageChange: { stage in
            stages.withLock { $0.append(stage) }
        })
        #expect(stages.withLock { $0.last == .verifyingAndPreparing })

        let traversalAsset = AppReleaseAsset(
            name: "../evil.zip", kind: .zip, downloadURL: asset.downloadURL, sizeBytes: 10, sha256Hex: asset.sha256Hex
        )
        let badRelease = AppReleaseInfo(
            tagName: "v0.1.9", version: release.version, title: release.title, notes: "", publishedAt: nil,
            htmlURL: release.htmlURL, preferredAsset: traversalAsset, hasUnsupportedArchitectureAssets: false
        )
        await #expect(throws: AppUpdateError.invalidReleasePayload("安装包文件名包含不安全字符：../evil.zip")) {
            _ = try await service.downloadAndPrepareUpdate(badRelease)
        }
    }

    @Test("OfflineMockUpdateClient 绝不触网并默认返回当前已是最新版")
    func offlineMockUpdateClientReturnsUpToDate() async throws {
        let root = try UpdateTestSupport.makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "com.shinapple.offlinetests.\(UUID().uuidString)"
        let settings = try UpdateTestSupport.makeSettingsStore(root: root, suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let service = AppUpdateService(
            settingsStore: settings,
            networkClient: OfflineMockUpdateClient(),
            installer: AppUpdateInstaller(
                processRunner: MockAppUpdateProcessRunner(),
                temporaryRootDirectory: root.appendingPathComponent("tmp", isDirectory: true),
                applicationsDirectoryURL: root.appendingPathComponent("Applications", isDirectory: true)
            ),
            bundleInfoProvider: {
                AppBundleInfo(
                    shortVersion: "0.1.8", buildVersion: "8", bundleIdentifier: "com.shinapple.app",
                    bundleURL: root.appendingPathComponent("Applications/ShinApple.app", isDirectory: true), architecture: "arm64"
                )
            }
        )
        let outcome = try await service.checkForUpdates()
        if case let .upToDate(current, _) = outcome {
            #expect(current == AppSemanticVersion(major: 0, minor: 1, patch: 8))
        } else {
            Issue.record("OfflineMockUpdateClient 默认应返回 upToDate")
        }
    }
}

extension AppUpdateClientTests {
    @Test("api.github.com 触发 403/429 限流时自动回退 github.com 解析版本、SHA-256 资产与 Atom 说明")
    func fallbackToGitHubWebOnAPIRateLimit() async throws {
        let sampleHex = UpdateTestSupport.sha256Hex(Data("web-fallback-archive".utf8))
        let tagRedirectURL = URL(string: "https://github.com/paintstar/apple-music-custom-lyric/releases/tag/v0.1.9")!
        let assetsHTML = UpdateTestSupport.expandedAssetsHTML(tagName: "v0.1.9", digestHex: sampleHex)
        let atomXML = UpdateTestSupport.releasesAtomXML(tagName: "v0.1.9")

        UpdateMockURLProtocol.reset { request in
            let host = request.url?.host
            let path = request.url?.path
            if host == "api.github.com" {
                return .response(
                    status: 403,
                    headers: ["X-RateLimit-Remaining": "0", "Content-Type": "application/json"],
                    bodyChunks: [UpdateTestSupport.apiRateLimitJSON()]
                )
            }
            if host == "github.com", path == "/paintstar/apple-music-custom-lyric/releases/latest" {
                return .redirect(to: tagRedirectURL, status: 302)
            }
            if host == "github.com", path == "/paintstar/apple-music-custom-lyric/releases/tag/v0.1.9" {
                return .response(status: 200, headers: ["Content-Type": "text/html"], bodyChunks: [])
            }
            if host == "github.com", path == "/paintstar/apple-music-custom-lyric/releases/expanded_assets/v0.1.9" {
                return .response(status: 200, headers: ["Content-Type": "text/html"], bodyChunks: [assetsHTML])
            }
            if host == "github.com", path == "/paintstar/apple-music-custom-lyric/releases.atom" {
                return .response(status: 200, headers: ["Content-Type": "application/atom+xml"], bodyChunks: [atomXML])
            }
            return .response(status: 404, headers: [:], bodyChunks: [])
        }

        let client = GitHubReleaseUpdateClient(configuration: UpdateMockURLProtocol.makeConfiguration())
        let release = try await client.fetchLatestRelease(architecture: "arm64", userAgentVersion: "v0.1.8")

        #expect(release.tagName == "v0.1.9")
        #expect(release.version == AppSemanticVersion(major: 0, minor: 1, patch: 9))
        #expect(release.title == "ShinApple v0.1.9 正式版")
        #expect(release.htmlURL == tagRedirectURL)
        #expect(release.publishedAt != nil)
        #expect(release.preferredAsset?.name == "ShinApple-0.1.9-macOS-arm64.zip")
        #expect(release.preferredAsset?.kind == .zip)
        #expect(release.preferredAsset?.sha256Hex == sampleHex)
        #expect(release.preferredAsset?.sizeBytes == Int64((7.45 * 1_048_576).rounded()))
        #expect(release.hasUnsupportedArchitectureAssets == false)
        #expect(release.notes.contains("- 新增 github.com 无感回退"))
        #expect(release.notes.contains("优化限流提示 & 校验稳定性"))
        #expect(!release.notes.contains("<li>"))
        #expect(UpdateMockURLProtocol.recordedRequests().allSatisfy { $0.httpShouldHandleCookies == false })

        // 验证 HEAD 405 自动重试 GET，且 releases.atom 异常时不阻断更新结果
        UpdateMockURLProtocol.reset { request in
            if request.url?.host == "api.github.com" {
                return .response(status: 429, headers: ["Retry-After": "60"], bodyChunks: [])
            }
            if request.url?.path == "/paintstar/apple-music-custom-lyric/releases/latest" {
                return request.httpMethod == "HEAD"
                    ? .response(status: 405, headers: [:], bodyChunks: [])
                    : .redirect(to: tagRedirectURL, status: 302)
            }
            if request.url?.path == "/paintstar/apple-music-custom-lyric/releases/tag/v0.1.9" {
                return .response(status: 200, headers: [:], bodyChunks: [])
            }
            if request.url?.path == "/paintstar/apple-music-custom-lyric/releases/expanded_assets/v0.1.9" {
                let x64HTML = UpdateTestSupport.expandedAssetsHTML(tagName: "v0.1.9", digestHex: sampleHex, architectureOnlyX64: true)
                return .response(status: 200, headers: [:], bodyChunks: [x64HTML])
            }
            return .response(status: 500, headers: [:], bodyChunks: [])
        }
        let degraded = try await client.fetchLatestRelease(architecture: "arm64", userAgentVersion: "v0.1.8")
        #expect(degraded.title == "ShinApple v0.1.9")
        #expect(degraded.notes.isEmpty)
        #expect(degraded.preferredAsset == nil)
        #expect(degraded.hasUnsupportedArchitectureAssets == true)
    }

    @Test("api.github.com 与 github.com 均返回 403 限流时抛出友好中文限流提示")
    func bothEndpointsRateLimitedThrowsFriendlyChineseError() async throws {
        let resetEpoch = Int(Date().timeIntervalSince1970) + 1800
        let expectedReset = Date(timeIntervalSince1970: TimeInterval(resetEpoch))

        UpdateMockURLProtocol.reset { _ in
            .response(
                status: 403,
                headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "\(resetEpoch)"],
                bodyChunks: [UpdateTestSupport.apiRateLimitJSON()]
            )
        }
        let client = GitHubReleaseUpdateClient(configuration: UpdateMockURLProtocol.makeConfiguration())
        do {
            _ = try await client.fetchLatestRelease(architecture: "arm64", userAgentVersion: "v0.1.8")
            Issue.record("预期抛出 AppUpdateError.rateLimited")
        } catch let error as AppUpdateError {
            #expect(error == .rateLimited(resetAt: expectedReset))
            let desc = try #require(error.errorDescription)
            #expect(desc.contains("当前网络出口 IP 触发 GitHub 匿名请求限流（预计 "))
            #expect(desc.contains("恢复），请稍后重试或点击「GitHub 发布页」手动查看。"))
            #expect(!desc.lowercased().contains("forbidden"))
        }

        UpdateMockURLProtocol.reset { _ in
            .response(status: 403, headers: ["X-RateLimit-Remaining": "0"], bodyChunks: [])
        }
        await #expect(throws: AppUpdateError.rateLimited(resetAt: nil)) {
            _ = try await client.fetchLatestRelease(architecture: "arm64", userAgentVersion: "v0.1.8")
        }
        let noResetText = AppUpdateError.rateLimited(resetAt: nil).errorDescription
        #expect(noResetText == "当前网络出口 IP 触发 GitHub 匿名请求限流，请稍后重试或点击「GitHub 发布页」手动查看。")

        // 非限流 403（无任何限流头或正文特征）保留原有 httpStatusError
        UpdateMockURLProtocol.reset { _ in .response(status: 403, headers: [:], bodyChunks: [Data("access denied".utf8)]) }
        let msg403 = HTTPURLResponse.localizedString(forStatusCode: 403)
        await #expect(throws: AppUpdateError.httpStatusError(statusCode: 403, message: msg403)) {
            _ = try await client.fetchLatestRelease(architecture: "arm64", userAgentVersion: "v0.1.8")
        }
    }
}
