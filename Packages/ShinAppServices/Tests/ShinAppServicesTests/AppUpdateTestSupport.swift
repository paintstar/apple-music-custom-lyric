import CryptoKit
import Foundation
import os
@testable import ShinAppServices

final class MockAppUpdateProcessRunner: AppUpdateProcessRunning, @unchecked Sendable {
    struct RecordedLaunch: Equatable, Sendable {
        let executablePath: String
        let arguments: [String]
    }

    private let lock = OSAllocatedUnfairLock()
    private var runHandler: (@Sendable (String, [String]) async throws -> AppUpdateProcessOutput)?
    private var detachedLaunches: [RecordedLaunch] = []
    private var runCalls: [RecordedLaunch] = []

    func setRunHandler(_ handler: @escaping @Sendable (String, [String]) async throws -> AppUpdateProcessOutput) {
        lock.withLock { runHandler = handler }
    }

    func run(executablePath: String, arguments: [String]) async throws -> AppUpdateProcessOutput {
        lock.withLock { runCalls.append(RecordedLaunch(executablePath: executablePath, arguments: arguments)) }
        let handler = lock.withLock { runHandler }
        if let handler {
            return try await handler(executablePath, arguments)
        }
        return AppUpdateProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
    }

    func launchDetached(executablePath: String, arguments: [String]) throws {
        lock.withLock {
            detachedLaunches.append(RecordedLaunch(executablePath: executablePath, arguments: arguments))
        }
    }

    func recordedLaunches() -> [RecordedLaunch] {
        lock.withLock { detachedLaunches }
    }

    func recordedRunCalls() -> [RecordedLaunch] {
        lock.withLock { runCalls }
    }
}

enum UpdateTestSupport {
    private static let downloadBase = "https://github.com/paintstar/apple-music-custom-lyric/releases/download/v0.1.9"

    static func assetDownloadURL(_ filename: String) -> URL {
        URL(string: "\(downloadBase)/\(filename)")!
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func makeTempRoot() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShinUpdateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeSettingsStore(root: URL, suiteName: String) throws -> AppUpdateSettingsStore {
        let defaults = UserDefaults(suiteName: suiteName)!
        let downloads = root.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        return AppUpdateSettingsStore(userDefaults: defaults, defaultDownloadsDirectoryProvider: { downloads })
    }

    static func createMockAppBundle(
        at appURL: URL,
        bundleID: String = "com.shinapple.app",
        shortVersion: String = "0.1.9",
        executableName: String = "ShinApple",
        createExecutable: Bool = true
    ) throws {
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleShortVersionString": shortVersion,
            "CFBundleVersion": "10",
            "CFBundleExecutable": executableName
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contentsURL.appendingPathComponent("Info.plist"))

        if createExecutable {
            let execURL = macOSURL.appendingPathComponent(executableName)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
        }
    }

    static func releaseJSON(tagName: String, digestHex: String, architectureOnlyX64: Bool = false) -> Data {
        let assets: [[String: Any]]
        if architectureOnlyX64 {
            assets = [[
                "name": "ShinApple-0.1.9-macOS-x86_64.zip",
                "browser_download_url": "\(downloadBase)/ShinApple-0.1.9-macOS-x86_64.zip",
                "size": 1024,
                "digest": "sha256:\(digestHex)"
            ]]
        } else {
            assets = [
                [
                    "name": "ShinApple-0.1.9-macOS-arm64.zip.sha256",
                    "browser_download_url": "\(downloadBase)/ShinApple-0.1.9-macOS-arm64.zip.sha256",
                    "size": 96
                ],
                [
                    "name": "ShinApple-0.1.9-macOS-universal.dmg",
                    "browser_download_url": "\(downloadBase)/ShinApple-0.1.9-macOS-universal.dmg",
                    "size": 2048,
                    "digest": "sha256:\(digestHex)"
                ],
                [
                    "name": "ShinApple-0.1.9-macOS-arm64.zip",
                    "browser_download_url": "\(downloadBase)/ShinApple-0.1.9-macOS-arm64.zip",
                    "size": 1024,
                    "digest": "sha256:\(digestHex)"
                ]
            ]
        }

        let payload: [String: Any] = [
            "tag_name": tagName,
            "name": "ShinApple \(tagName)",
            "body": "修复若干问题并优化体验",
            "draft": false,
            "published_at": "2026-12-01T10:30:00Z",
            "html_url": "https://github.com/paintstar/apple-music-custom-lyric/releases/tag/\(tagName)",
            "assets": assets
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    static func customReleaseJSON(tagName: String, assets: [[String: Any]]) -> Data {
        let payload: [String: Any] = [
            "tag_name": tagName,
            "name": "ShinApple \(tagName)",
            "body": "更新说明",
            "draft": false,
            "published_at": "2026-12-01T10:30:00Z",
            "html_url": "https://github.com/paintstar/apple-music-custom-lyric/releases/tag/\(tagName)",
            "assets": assets
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    static func apiRateLimitJSON(
        message: String = "API rate limit exceeded for 203.0.113.42. (Authenticated requests get a higher rate limit.)"
    ) -> Data {
        let payload: [String: Any] = [
            "message": message,
            "documentation_url": "https://api.github.com"
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    static func expandedAssetsHTML(tagName: String, digestHex: String, architectureOnlyX64: Bool = false) -> Data {
        let dlPrefix = "/paintstar/apple-music-custom-lyric/releases/download/\(tagName)"
        let archivePrefix = "/paintstar/apple-music-custom-lyric/archive/refs/tags"
        if architectureOnlyX64 {
            let html = """
            <ul class="Box-body p-0">
              <li class="Box-row">
                <a href="\(dlPrefix)/ShinApple-0.1.9-macOS-x86_64.zip" rel="nofollow">ShinApple-0.1.9-macOS-x86_64.zip</a>
                <span>sha256:\(digestHex)</span>
                <span>8.44 MB</span>
              </li>
            </ul>
            """
            return Data(html.utf8)
        }

        let html = """
        <div>
          <ul class="Box-body p-0">
            <li class="Box-row">
              <a href="\(dlPrefix)/..%2FShinApple-0.1.9-macOS-arm64.zip" rel="nofollow">evil</a>
              <span>sha256:\(digestHex)</span>
              <span>1.00 MB</span>
            </li>
            <li class="Box-row">
              <a href="\(dlPrefix)/ShinApple-0.1.9-macOS-arm64.zip.sha256" rel="nofollow">checksum</a>
              <span>96 Bytes</span>
            </li>
            <li class="Box-row">
              <a href="\(dlPrefix)/ShinApple-0.1.9-macOS-universal.dmg" rel="nofollow">universal</a>
              <span>sha256:\(digestHex)</span>
              <span>11.2 MB</span>
            </li>
            <li class="Box-row">
              <a href="\(dlPrefix)/ShinApple-0.1.9-macOS-arm64.zip" rel="nofollow">
                <span class="Truncate-text text-bold">ShinApple-0.1.9-macOS-arm64.zip</span>
              </a>
              <div>
                <span>sha256:\(digestHex.uppercased())</span>
                <span style="white-space: nowrap;">7.45 MB</span>
                <relative-time datetime="2026-12-01T10:30:00Z">Dec 1, 2026</relative-time>
              </div>
            </li>
            <li class="Box-row">
              <a href="\(archivePrefix)/\(tagName).zip" rel="nofollow">Source code (zip)</a>
            </li>
          </ul>
        </div>
        """
        return Data(html.utf8)
    }

    static func releasesAtomXML(tagName: String) -> Data {
        let tagURL = "https://github.com/paintstar/apple-music-custom-lyric/releases/tag"
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Release notes from apple-music-custom-lyric</title>
          <updated>2026-12-01T10:30:00Z</updated>
          <entry>
            <id>tag:github.com,2008:Repository/100001/\(tagName)</id>
            <updated>2026-12-01T10:30:00Z</updated>
            <link rel="alternate" type="text/html" href="\(tagURL)/\(tagName)"/>
            <title>ShinApple \(tagName) 正式版</title>
            <content type="html">&lt;h2&gt;更新重点&lt;/h2&gt;
        &lt;ul&gt;
          &lt;li&gt;新增 &lt;code&gt;github.com&lt;/code&gt; 无感回退&lt;/li&gt;
          &lt;li&gt;优化限流提示 &amp;amp; 校验稳定性&lt;/li&gt;
        &lt;/ul&gt;
        &lt;p&gt;支持离线校验。&lt;br/&gt;欢迎升级体验！&lt;/p&gt;</content>
          </entry>
          <entry>
            <id>tag:github.com,2008:Repository/100001/v0.1.8</id>
            <updated>2026-11-15T08:00:00Z</updated>
            <link rel="alternate" type="text/html" href="\(tagURL)/v0.1.8"/>
            <title>ShinApple v0.1.8</title>
            <content type="html">&lt;p&gt;旧版说明&lt;/p&gt;</content>
          </entry>
        </feed>
        """
        return Data(xml.utf8)
    }
}
