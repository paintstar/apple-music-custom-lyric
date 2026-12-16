import Foundation
import Testing
@testable import ShinAppServices

struct AppUpdateInstallerTests {
    @Test("SHA-256 流式校验支持正确通过，并在不匹配或缺失摘要时删除安装包")
    func sha256VerificationAndDeletion() throws {
        let root = try UpdateTestSupport.makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let tempRoot = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let archiveURL = root.appendingPathComponent("ShinApple-0.1.9-macOS-arm64.zip")
        let archiveBytes = Data("mock-zip-bytes".utf8)
        try archiveBytes.write(to: archiveURL)
        let actualHex = UpdateTestSupport.sha256Hex(archiveBytes)
        let wrongHex = UpdateTestSupport.sha256Hex(Data("other-bytes".utf8))

        let installer = AppUpdateInstaller(
            processRunner: MockAppUpdateProcessRunner(),
            temporaryRootDirectory: tempRoot,
            applicationsDirectoryURL: root.appendingPathComponent("Applications", isDirectory: true)
        )

        try installer.verifyArchiveSHA256(fileURL: archiveURL, expectedHex: actualHex)
        #expect(FileManager.default.fileExists(atPath: archiveURL.path))

        #expect(throws: AppUpdateError.checksumMismatch(expected: wrongHex, actual: actualHex)) {
            try installer.verifyArchiveSHA256(fileURL: archiveURL, expectedHex: wrongHex)
        }
        #expect(!FileManager.default.fileExists(atPath: archiveURL.path))

        try archiveBytes.write(to: archiveURL)
        #expect(throws: AppUpdateError.missingSHA256Digest) {
            try installer.verifyArchiveSHA256(fileURL: archiveURL, expectedHex: nil)
        }
        #expect(!FileManager.default.fileExists(atPath: archiveURL.path))
    }

    @Test("解包校验拦截符号链接伪装 .app、CFBundleExecutable 越界与 codesign 失败")
    func extractBlocksSymlinkAppsExecutableTraversalAndBadSignature() async throws {
        let root = try UpdateTestSupport.makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let tempRoot = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let archiveURL = root.appendingPathComponent("ShinApple-0.1.9-macOS-arm64.zip")
        try Data("zip".utf8).write(to: archiveURL)

        let externalApp = root.appendingPathComponent("ExternalReal.app", isDirectory: true)
        try UpdateTestSupport.createMockAppBundle(at: externalApp, shortVersion: "0.1.9")

        let runner = MockAppUpdateProcessRunner()
        let installer = AppUpdateInstaller(
            processRunner: runner,
            temporaryRootDirectory: tempRoot,
            applicationsDirectoryURL: root.appendingPathComponent("Applications", isDirectory: true)
        )

        // 1. 符号链接伪装的 .app 包必须拦截
        runner.setRunHandler { executable, args in
            if executable == "/usr/bin/ditto", let destPath = args.last {
                let symlinkApp = URL(fileURLWithPath: destPath, isDirectory: true)
                    .appendingPathComponent("ShinApple.app", isDirectory: false)
                try FileManager.default.createSymbolicLink(at: symlinkApp, withDestinationURL: externalApp)
            }
            return AppUpdateProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
        }
        await #expect(throws: AppUpdateError.invalidAppBundle("安装包内的 .app 必须是真实目录，禁止符号链接。")) {
            _ = try await installer.extractAndVerify(
                archiveURL: archiveURL,
                kind: .zip,
                expectedVersion: AppSemanticVersion(major: 0, minor: 1, patch: 9),
                expectedBundleIdentifier: "com.shinapple.app"
            )
        }

        // 2. CFBundleExecutable 路径穿越必须拦截
        runner.setRunHandler { executable, args in
            if executable == "/usr/bin/ditto", let destPath = args.last {
                let appURL = URL(fileURLWithPath: destPath, isDirectory: true)
                    .appendingPathComponent("ShinApple.app", isDirectory: true)
                try UpdateTestSupport.createMockAppBundle(
                    at: appURL,
                    shortVersion: "0.1.9",
                    executableName: "../../MacOS/ShinApple",
                    createExecutable: false
                )
            }
            return AppUpdateProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
        }
        await #expect(throws: AppUpdateError.invalidAppBundle("Info.plist 中 CFBundleExecutable 缺失或包含非法路径字符。")) {
            _ = try await installer.extractAndVerify(
                archiveURL: archiveURL,
                kind: .zip,
                expectedVersion: AppSemanticVersion(major: 0, minor: 1, patch: 9),
                expectedBundleIdentifier: "com.shinapple.app"
            )
        }

        // 3. codesign 失败并自动清空暂存目录
        runner.setRunHandler { executable, args in
            if executable == "/usr/bin/ditto", let destPath = args.last {
                let appURL = URL(fileURLWithPath: destPath, isDirectory: true)
                    .appendingPathComponent("ShinApple.app", isDirectory: true)
                try UpdateTestSupport.createMockAppBundle(at: appURL, shortVersion: "0.1.9")
                return AppUpdateProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
            }
            if executable == "/usr/bin/codesign" {
                return AppUpdateProcessOutput(terminationStatus: 1, stdout: "", stderr: "invalid signature")
            }
            return AppUpdateProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
        }
        await #expect(throws: AppUpdateError.codeSignatureInvalid("invalid signature")) {
            _ = try await installer.extractAndVerify(
                archiveURL: archiveURL,
                kind: .zip,
                expectedVersion: AppSemanticVersion(major: 0, minor: 1, patch: 9),
                expectedBundleIdentifier: "com.shinapple.app"
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: tempRoot.path).isEmpty)
    }

    @Test("启动安装脚本前验证盘面存在性，保护开发构建并传递脱敏参数")
    func launchDetachedInstallerChecksDiskExistenceAndArguments() async throws {
        let root = try UpdateTestSupport.makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "com.shinapple.launchtests.\(UUID().uuidString)"
        let settings = try UpdateTestSupport.makeSettingsStore(root: root, suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let downloadsDir = try settings.resolveDownloadDirectory()
        let tempRoot = root.appendingPathComponent("tmp", isDirectory: true)
        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)

        let targetApp = appsDir.appendingPathComponent("ShinApple.app", isDirectory: true)
        let archiveV19 = downloadsDir.appendingPathComponent("ShinApple-0.1.9-macOS-arm64.zip")
        try Data("fixture".utf8).write(to: archiveV19)

        let runner = makeDittoAppRunner()
        let installer = AppUpdateInstaller(
            processRunner: runner,
            temporaryRootDirectory: tempRoot,
            applicationsDirectoryURL: appsDir
        )
        let extracted = try await installer.extractAndVerify(
            archiveURL: archiveV19,
            kind: .zip,
            expectedVersion: AppSemanticVersion(major: 0, minor: 1, patch: 9),
            expectedBundleIdentifier: "com.shinapple.app"
        )
        let release = makeReleaseInfo()

        let devTarget = AppUpdateInstallTarget.developmentBuild(
            runningURL: URL(fileURLWithPath: "/tmp/.build/debug/ShinApple.app", isDirectory: true),
            applicationsDestinationURL: targetApp,
            applicationsWritable: true
        )
        let devPackage = makePreparedPackage(release: release, archiveURL: archiveV19, extracted: extracted, target: devTarget)
        #expect(throws: AppUpdateError.developmentBuildBlocked("/tmp/.build/debug/ShinApple.app")) {
            try installer.launchDetachedInstaller(
                preparedPackage: devPackage,
                currentVersion: "v0.1.8",
                currentPID: 12_345,
                settingsStore: settings,
                downloadDirectoryURL: downloadsDir
            )
        }

        let validPackage = makePreparedPackage(
            release: release,
            archiveURL: archiveV19,
            extracted: extracted,
            target: .replaceRunningApp(destinationURL: targetApp, cleanupOldAppAtURL: nil)
        )
        try installer.launchDetachedInstaller(
            preparedPackage: validPackage,
            currentVersion: "v0.1.8",
            currentPID: 12_345,
            settingsStore: settings,
            downloadDirectoryURL: downloadsDir
        )

        let launches = runner.recordedLaunches()
        #expect(launches.count == 1)
        #expect(launches[0].executablePath == "/bin/zsh")
        #expect(launches[0].arguments.count == 9)
        #expect(launches[0].arguments[2] == "shinapple-updater")
        #expect(launches[0].arguments[3] == "12345")
        #expect(settings.pendingReceipt?.targetVersion == "v0.1.9")

        settings.pendingReceipt = nil
        try FileManager.default.removeItem(at: extracted.verifiedAppURL)
        #expect(throws: AppUpdateError.invalidAppBundle("待替换应用包在磁盘上已不存在，请重新下载更新。")) {
            try installer.launchDetachedInstaller(
                preparedPackage: validPackage,
                currentVersion: "v0.1.8",
                currentPID: 12_345,
                settingsStore: settings,
                downloadDirectoryURL: downloadsDir
            )
        }
        #expect(settings.pendingReceipt == nil)
    }

    private func makeDittoAppRunner() -> MockAppUpdateProcessRunner {
        let runner = MockAppUpdateProcessRunner()
        runner.setRunHandler { executable, args in
            if executable == "/usr/bin/ditto", let destPath = args.last {
                let appURL = URL(fileURLWithPath: destPath, isDirectory: true)
                    .appendingPathComponent("ShinApple.app", isDirectory: true)
                try UpdateTestSupport.createMockAppBundle(at: appURL, shortVersion: "0.1.9")
            }
            return AppUpdateProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
        }
        return runner
    }

    @Test("启动后清理过期收据、.part 残余与旧版本安装包，同时保留数据库与新版包")
    func postUpdateCleanupAndStaleReceiptExpiration() throws {
        let root = try UpdateTestSupport.makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let suiteName = "com.shinapple.cleanuptests.\(UUID().uuidString)"
        let settings = try UpdateTestSupport.makeSettingsStore(root: root, suiteName: suiteName)
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let downloadsDir = try settings.resolveDownloadDirectory()
        let tempRoot = root.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let archiveV19 = downloadsDir.appendingPathComponent("ShinApple-0.1.9-macOS-arm64.zip")
        let archiveV18 = downloadsDir.appendingPathComponent("ShinApple-0.1.8-macOS-arm64.zip")
        let archiveV20 = downloadsDir.appendingPathComponent("ShinApple-0.2.0-macOS-arm64.zip")
        let stalePart = downloadsDir.appendingPathComponent(".ShinApple-0.1.9-macOS-arm64.zip.tmp.part")
        let dbFile = downloadsDir.appendingPathComponent("lyrics.sqlite")
        let unrelatedZip = downloadsDir.appendingPathComponent("ShinApple-backup-notes.zip")
        for url in [archiveV19, archiveV18, archiveV20, stalePart, dbFile, unrelatedZip] {
            try Data("fixture".utf8).write(to: url)
        }

        let staleStaging = tempRoot.appendingPathComponent("shinapple-update-stale-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: staleStaging, withIntermediateDirectories: true)

        let installer = AppUpdateInstaller(
            processRunner: MockAppUpdateProcessRunner(),
            temporaryRootDirectory: tempRoot,
            applicationsDirectoryURL: root.appendingPathComponent("Applications", isDirectory: true)
        )

        // 1. 旧版本重启（替换中途失败）且收据已过期 -> 清理过期 pendingReceipt
        let now = Date()
        settings.pendingReceipt = AppUpdateReceipt(
            previousVersion: "v0.1.8",
            targetVersion: "v0.1.9",
            installedAppPath: "/Applications/ShinApple.app",
            archivePath: archiveV19.path,
            downloadDirectoryPath: downloadsDir.path,
            shouldCleanupArchives: true,
            createdAt: now.addingTimeInterval(-3700)
        )
        let staleReport = installer.performPostUpdateCleanupIfNeeded(
            currentVersion: AppSemanticVersion(major: 0, minor: 1, patch: 8),
            updatedFromArgument: nil,
            settingsStore: settings,
            now: now
        )
        #expect(staleReport?.removedStaleStagingCount == 1)
        #expect(settings.pendingReceipt == nil)

        // 2. 升级至 v0.1.9 成功启动 -> 清理旧安装包、暂存目录与 .ShinApple-*.part，保留新版与数据库
        let staleStaging2 = tempRoot.appendingPathComponent("shinapple-update-stale-dir-2", isDirectory: true)
        try FileManager.default.createDirectory(at: staleStaging2, withIntermediateDirectories: true)
        settings.ignoredTagName = "v0.1.9"
        settings.pendingReceipt = AppUpdateReceipt(
            previousVersion: "v0.1.8",
            targetVersion: "v0.1.9",
            installedAppPath: "/Applications/ShinApple.app",
            archivePath: archiveV19.path,
            downloadDirectoryPath: downloadsDir.path,
            shouldCleanupArchives: true,
            createdAt: now
        )
        let report = installer.performPostUpdateCleanupIfNeeded(
            currentVersion: AppSemanticVersion(major: 0, minor: 1, patch: 9),
            updatedFromArgument: "v0.1.8",
            settingsStore: settings,
            now: now
        )

        #expect(report?.previousVersion == "v0.1.8")
        #expect(report?.updatedToVersion == "v0.1.9")
        #expect(report?.removedStaleArchiveCount == 2)
        #expect(report?.removedStaleStagingCount == 1)
        #expect(settings.pendingReceipt == nil)
        #expect(settings.ignoredTagName == nil)

        #expect(!FileManager.default.fileExists(atPath: archiveV19.path))
        #expect(!FileManager.default.fileExists(atPath: archiveV18.path))
        #expect(!FileManager.default.fileExists(atPath: stalePart.path))
        #expect(FileManager.default.fileExists(atPath: archiveV20.path))
        #expect(FileManager.default.fileExists(atPath: dbFile.path))
        #expect(FileManager.default.fileExists(atPath: unrelatedZip.path))
    }

    private func makeReleaseInfo() -> AppReleaseInfo {
        AppReleaseInfo(
            tagName: "v0.1.9",
            version: AppSemanticVersion(major: 0, minor: 1, patch: 9),
            title: "ShinApple v0.1.9",
            notes: "",
            publishedAt: nil,
            htmlURL: GitHubReleaseUpdateClient.releasesPageURL,
            preferredAsset: nil,
            hasUnsupportedArchitectureAssets: false
        )
    }

    private func makePreparedPackage(
        release: AppReleaseInfo,
        archiveURL: URL,
        extracted: AppUpdateExtractedBundle,
        target: AppUpdateInstallTarget
    ) -> AppUpdatePreparedPackage {
        AppUpdatePreparedPackage(
            release: release,
            archiveURL: archiveURL,
            stagingDirectoryURL: extracted.stagingDirectoryURL,
            verifiedAppURL: extracted.verifiedAppURL,
            verifiedShortVersion: extracted.verifiedShortVersion,
            verifiedBundleIdentifier: extracted.verifiedBundleIdentifier,
            installTarget: target
        )
    }
}
