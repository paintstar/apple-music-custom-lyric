import CryptoKit
import Foundation
import Testing
@testable import ShinAppServices

struct AppUpdateModelsAndSettingsTests {
    @Test("语义版本解析支持 v 前缀、两段/三段版本号与预发布标签比较")
    func semanticVersionParsingAndComparison() throws {
        let v1 = try #require(AppSemanticVersion(parsing: "  v0.1.8  "))
        let v2 = try #require(AppSemanticVersion(parsing: "0.1.9"))
        let v3 = try #require(AppSemanticVersion(parsing: "V1.2"))
        let beta1 = try #require(AppSemanticVersion(parsing: "1.2.3-beta.1"))
        let beta2 = try #require(AppSemanticVersion(parsing: "1.2.3-beta.2"))
        let alpha1 = try #require(AppSemanticVersion(parsing: "1.2.3-alpha.1"))
        let stable = try #require(AppSemanticVersion(parsing: "1.2.3"))

        #expect(v1.displayString == "v0.1.8")
        #expect(v3.displayString == "v1.2.0")
        #expect(v1 < v2)
        #expect(v2 < v3)
        #expect(alpha1 < beta1)
        #expect(beta1 < beta2)
        #expect(beta2 < stable)

        let invalidInputs = ["", "   ", "1", "1.2.3.4", "1.2.3-", "v1.2.x", "1.2.3-"]
        for raw in invalidInputs {
            #expect(AppSemanticVersion(parsing: raw) == nil)
        }
    }

    @Test("AppBundleInfo 格式化显示版本并支持 SHA-256 摘要校验与规范化")
    func bundleInfoAndDigestValidation() {
        let info = AppBundleInfo(
            shortVersion: "0.1.8",
            buildVersion: "9",
            bundleIdentifier: "com.shinapple.app",
            bundleURL: URL(fileURLWithPath: "/Applications/ShinApple.app", isDirectory: true),
            architecture: "arm64"
        )
        #expect(info.displayVersion == "v0.1.8")
        #expect(info.fullDisplayVersion == "v0.1.8 (9)")

        let digestHex = SHA256.hash(data: Data("shinapple-fixture".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        #expect(AppReleaseAsset.parseGitHubDigest("sha256:\(digestHex.uppercased())") == digestHex)
        #expect(AppReleaseAsset.parseGitHubDigest(digestHex) == nil)
        #expect(AppReleaseAsset.parseGitHubDigest("sha256:\(String(repeating: "f", count: 63))") == nil)
        #expect(AppReleaseAsset.parseGitHubDigest("md5:\(digestHex)") == nil)
    }

    @Test("安装目标策略保护开发构建与只读卷，并处理下载目录迁入应用程序")
    func installPolicyResolution() {
        let downloadsDir = URL(fileURLWithPath: "/Users/testuser/Downloads", isDirectory: true)
        let customDownloadsDir = URL(fileURLWithPath: "/Users/testuser/CustomUpdates", isDirectory: true)
        let appsDir = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let expectedAppsDest = appsDir.appendingPathComponent("ShinApple.app", isDirectory: true)

        // 1. 开发构建目录（.build / DerivedData）必须被严格保护
        let buildTarget = AppUpdateInstallPolicy.resolveTarget(
            runningBundleURL: URL(fileURLWithPath: "/tmp/repo/.build/debug/ShinApple.app", isDirectory: true),
            downloadsDirectoryURL: downloadsDir,
            applicationsDirectoryURL: appsDir,
            isRunningVolumeReadOnly: false,
            isRunningParentWritable: true,
            isApplicationsWritable: true
        )
        #expect(buildTarget == .developmentBuild(
            runningURL: URL(fileURLWithPath: "/tmp/repo/.build/debug/ShinApple.app", isDirectory: true),
            applicationsDestinationURL: expectedAppsDest,
            applicationsWritable: true
        ))

        let derivedPath = "/Users/testuser/Library/Developer/Xcode/DerivedData/ShinApple/ShinApple.app"
        let derivedTarget = AppUpdateInstallPolicy.resolveTarget(
            runningBundleURL: URL(fileURLWithPath: derivedPath, isDirectory: true),
            downloadsDirectoryURL: downloadsDir,
            applicationsDirectoryURL: appsDir,
            isRunningVolumeReadOnly: false,
            isRunningParentWritable: true,
            isApplicationsWritable: true
        )
        if case .developmentBuild = derivedTarget {
            #expect(Bool(true))
        } else {
            Issue.record("DerivedData 路径未识别为开发构建")
        }

        // 2. 只读 DMG 挂载卷：/Applications 可写时迁入 /Applications，不可写时提示只读
        let dmgInstall = AppUpdateInstallPolicy.resolveTarget(
            runningBundleURL: URL(fileURLWithPath: "/Volumes/ShinApple/ShinApple.app", isDirectory: true),
            downloadsDirectoryURL: downloadsDir,
            applicationsDirectoryURL: appsDir,
            isRunningVolumeReadOnly: true,
            isRunningParentWritable: false,
            isApplicationsWritable: true
        )
        #expect(dmgInstall == .installToApplications(destinationURL: expectedAppsDest, cleanupOldAppAtURL: nil))

        let dmgReadOnly = AppUpdateInstallPolicy.resolveTarget(
            runningBundleURL: URL(fileURLWithPath: "/Volumes/ShinApple/ShinApple.app", isDirectory: true),
            downloadsDirectoryURL: downloadsDir,
            applicationsDirectoryURL: appsDir,
            isRunningVolumeReadOnly: true,
            isRunningParentWritable: false,
            isApplicationsWritable: false
        )
        if case .readOnlyDestination(_, let fallback) = dmgReadOnly {
            #expect(fallback == downloadsDir)
        } else {
            Issue.record("只读卷且 /Applications 不可写时应返回 readOnlyDestination")
        }

        // 3. 在下载目录（含自定义下载目录或 ~/Downloads）运行且 /Applications 可写 -> 迁入并记录清理旧副本
        let fromDownloadsApp = customDownloadsDir.appendingPathComponent("ShinApple.app", isDirectory: true)
        let fromDownloadsTarget = AppUpdateInstallPolicy.resolveTarget(
            runningBundleURL: fromDownloadsApp,
            downloadsDirectoryURL: customDownloadsDir,
            systemDownloadsDirectoryURL: downloadsDir,
            applicationsDirectoryURL: appsDir,
            isRunningVolumeReadOnly: false,
            isRunningParentWritable: true,
            isApplicationsWritable: true
        )
        #expect(fromDownloadsTarget == .installToApplications(
            destinationURL: expectedAppsDest,
            cleanupOldAppAtURL: fromDownloadsApp
        ))

        // 4. 在 /Applications 原地运行且可写 -> 原地替换
        let replaceTarget = AppUpdateInstallPolicy.resolveTarget(
            runningBundleURL: expectedAppsDest,
            downloadsDirectoryURL: downloadsDir,
            applicationsDirectoryURL: appsDir,
            isRunningVolumeReadOnly: false,
            isRunningParentWritable: true,
            isApplicationsWritable: true
        )
        #expect(replaceTarget == .replaceRunningApp(destinationURL: expectedAppsDest, cleanupOldAppAtURL: nil))
    }

    @Test("设置存储支持隔离 UserDefaults、下载目录写探针校验、拒绝 .app 内部目录与收据往返")
    func settingsStoreAndDownloadDirectoryValidation() throws {
        let suiteName = "com.shinapple.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShinUpdateSettingsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let defaultDownloads = root.appendingPathComponent("DefaultDownloads", isDirectory: true)
        let customDownloads = root.appendingPathComponent("CustomDownloads/Nested", isDirectory: true)
        let store = AppUpdateSettingsStore(
            userDefaults: defaults,
            defaultDownloadsDirectoryProvider: { defaultDownloads }
        )

        #expect(store.autoCheckOnLaunch == true)
        #expect(store.cleanupAfterInstall == true)
        #expect(store.downloadDirectoryPath == nil)
        #expect(try store.resolveDownloadDirectory() == defaultDownloads.standardizedFileURL)

        // 设置尚未创建但可写的自定义目录 -> 自动创建并写探针通过
        try store.setCustomDownloadDirectory(customDownloads)
        #expect(store.downloadDirectoryPath == customDownloads.standardizedFileURL.path)
        #expect(try store.resolveDownloadDirectory() == customDownloads.standardizedFileURL)

        // 拒绝 .app 包内部路径
        let insideApp = root.appendingPathComponent("ShinApple.app/Contents/Resources", isDirectory: true)
        #expect(throws: AppUpdateError.self) {
            try store.setCustomDownloadDirectory(insideApp)
        }

        // 拒绝普通文件作为下载目录
        let plainFile = root.appendingPathComponent("not-a-dir.txt", isDirectory: false)
        try Data("hello".utf8).write(to: plainFile)
        #expect(throws: AppUpdateError.self) {
            try store.setCustomDownloadDirectory(plainFile)
        }

        // 收据读写与恢复默认下载目录
        let receipt = AppUpdateReceipt(
            previousVersion: "v0.1.8",
            targetVersion: "v0.1.9",
            installedAppPath: "/Applications/ShinApple.app",
            archivePath: customDownloads.appendingPathComponent("ShinApple-0.1.9-macOS-arm64.zip").path,
            downloadDirectoryPath: customDownloads.path,
            shouldCleanupArchives: true
        )
        store.pendingReceipt = receipt
        #expect(store.pendingReceipt == receipt)

        try store.setCustomDownloadDirectory(nil)
        #expect(store.downloadDirectoryPath == nil)
    }
}
