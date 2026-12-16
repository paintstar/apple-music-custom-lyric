import CryptoKit
import Foundation

extension AppUpdateInstaller {
    private static let archiveCleanupRegexPattern =
        #"^ShinApple-([0-9]+\.[0-9]+(?:\.[0-9]+)?)-macOS-(?:arm64|x86_64|universal)\.(?:zip|dmg)$"#

    /// 评估当前运行包所在路径与卷权限，决定替换或装入目标位置。
    public func resolveInstallTarget(
        runningBundleURL: URL,
        downloadDirectoryURL: URL?
    ) -> AppUpdateInstallTarget {
        let runningURL = runningBundleURL.standardizedFileURL
        let fileManager = FileManager.default
        let volumeReadOnly = (try? runningURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) ?? false
        let runningParentWritable = fileManager.isWritableFile(atPath: runningURL.deletingLastPathComponent().path)
        let applicationsWritable = fileManager.isWritableFile(atPath: applicationsDirectoryURL.path)

        return AppUpdateInstallPolicy.resolveTarget(
            runningBundleURL: runningURL,
            downloadsDirectoryURL: downloadDirectoryURL,
            systemDownloadsDirectoryURL: systemDownloadsDirectoryURL,
            applicationsDirectoryURL: applicationsDirectoryURL,
            appName: "ShinApple.app",
            isRunningVolumeReadOnly: volumeReadOnly,
            isRunningParentWritable: runningParentWritable,
            isApplicationsWritable: applicationsWritable
        )
    }

    /// 流式计算文件 SHA-256 十六进制摘要（64 KiB 分块）。
    public static func sha256Hex(ofFileAt fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// 校验安装包 SHA-256；缺失或不一致时立即删除文件并抛错。
    public func verifyArchiveSHA256(fileURL: URL, expectedHex: String?) throws {
        guard let normalizedExpected = AppReleaseAsset.validateSHA256Hex(expectedHex) else {
            try? FileManager.default.removeItem(at: fileURL)
            throw AppUpdateError.missingSHA256Digest
        }
        let actualHex = try Self.sha256Hex(ofFileAt: fileURL)
        guard actualHex == normalizedExpected else {
            try? FileManager.default.removeItem(at: fileURL)
            throw AppUpdateError.checksumMismatch(expected: normalizedExpected, actual: actualHex)
        }
    }

    /// 新版本启动后核对升级收据、清理过期暂存目录，并按开关把旧版安装包移入废纸篓、清理过期收据与残余 `.part` 文件。
    public func performPostUpdateCleanupIfNeeded(
        currentVersion: AppSemanticVersion,
        updatedFromArgument: String? = nil,
        settingsStore: AppUpdateSettingsStore,
        now: Date = Date()
    ) -> AppUpdateStartupCleanupReport? {
        let removedStaging = cleanupStaleStagingDirectories()
        let receipt = settingsStore.pendingReceipt

        let receiptCompleted: Bool
        if let receipt, let targetVer = AppSemanticVersion(parsing: receipt.targetVersion) {
            receiptCompleted = currentVersion >= targetVer
        } else {
            receiptCompleted = false
        }

        if let receipt, !receiptCompleted {
            let age = now.timeIntervalSince(receipt.createdAt)
            let matchesPrevious = AppSemanticVersion(parsing: receipt.previousVersion) == currentVersion
            let hadStaleStaging = removedStaging > 0
            if age > 3600 || (updatedFromArgument == nil && matchesPrevious && (age > 60 || !hadStaleStaging)) {
                settingsStore.pendingReceipt = nil
            }
        }

        guard receiptCompleted || updatedFromArgument != nil else {
            guard removedStaging > 0 else { return nil }
            return AppUpdateStartupCleanupReport(
                previousVersion: nil,
                updatedToVersion: nil,
                removedStaleArchiveCount: 0,
                removedStaleStagingCount: removedStaging
            )
        }

        var removedArchives = 0
        if let receipt, receiptCompleted {
            settingsStore.pendingReceipt = nil
            if let ignoredTag = settingsStore.ignoredTagName,
               let ignoredVer = AppSemanticVersion(parsing: ignoredTag),
               currentVersion >= ignoredVer {
                settingsStore.ignoredTagName = nil
            }
            if receipt.shouldCleanupArchives && settingsStore.cleanupAfterInstall {
                removedArchives = cleanupArchivesForReceipt(receipt, currentVersion: currentVersion)
            }
        }

        return AppUpdateStartupCleanupReport(
            previousVersion: updatedFromArgument ?? receipt?.previousVersion,
            updatedToVersion: currentVersion.displayString,
            removedStaleArchiveCount: removedArchives,
            removedStaleStagingCount: removedStaging
        )
    }

    // MARK: - 盘面结构与包体安全校验

    func parseMountPoint(fromPlistString rawPlist: String) throws -> String {
        guard let data = rawPlist.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            throw AppUpdateError.extractionFailed("无法解析 DMG 挂载信息。")
        }
        for entity in entities {
            if let mountPoint = entity["mount-point"] as? String, !mountPoint.isEmpty {
                return mountPoint
            }
        }
        throw AppUpdateError.extractionFailed("DMG 已挂载但未找到有效挂载路径。")
    }

    func locateSingleAppBundle(in directoryURL: URL) throws -> URL {
        let entries = try FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        let filtered = entries.filter { $0.lastPathComponent != "__MACOSX" }
        let apps = filtered.filter { $0.pathExtension.lowercased() == "app" }
        guard apps.count == 1 else {
            throw AppUpdateError.invalidAppBundle("解包目录应包含唯一 .app 包（实际发现 \(apps.count) 个）。")
        }

        let appURL = apps[0]
        let resourceValues = try appURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard resourceValues.isSymbolicLink != true, resourceValues.isDirectory == true else {
            throw AppUpdateError.invalidAppBundle("安装包内的 .app 必须是真实目录，禁止符号链接。")
        }
        return appURL
    }

    func validateAppBundle(
        appURL: URL,
        expectedVersion: AppSemanticVersion,
        expectedBundleIdentifier: String
    ) throws -> (shortVersion: String, bundleIdentifier: String) {
        let info = try loadInfoPlist(from: appURL)
        guard let bundleID = info["CFBundleIdentifier"] as? String,
              bundleID == expectedBundleIdentifier else {
            let actual = (info["CFBundleIdentifier"] as? String) ?? "未知"
            throw AppUpdateError.invalidAppBundle("Bundle ID 不匹配（预期 \(expectedBundleIdentifier)，实际 \(actual)）。")
        }

        guard let shortVersion = info["CFBundleShortVersionString"] as? String,
              let parsedVersion = AppSemanticVersion(parsing: shortVersion),
              versionsMatch(parsedVersion, expected: expectedVersion) else {
            let actual = (info["CFBundleShortVersionString"] as? String) ?? "未知"
            throw AppUpdateError.invalidAppBundle("版本号不匹配（预期 \(expectedVersion.displayString)，实际 \(actual)）。")
        }

        try validateExecutableInsideBundle(appURL: appURL, info: info)
        return (shortVersion, bundleID)
    }

    func verifyPreparedBundleExistsOnDisk(appURL: URL, expectedBundleIdentifier: String) throws {
        let fileManager = FileManager.default
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: appURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw AppUpdateError.invalidAppBundle("待替换应用包在磁盘上已不存在，请重新下载更新。")
        }
        let resourceValues = try? appURL.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard resourceValues?.isSymbolicLink != true else {
            throw AppUpdateError.invalidAppBundle("待替换应用包不能是符号链接。")
        }
        let info = try loadInfoPlist(from: appURL)
        guard let bundleID = info["CFBundleIdentifier"] as? String, bundleID == expectedBundleIdentifier else {
            throw AppUpdateError.invalidAppBundle("待替换应用包 Bundle ID 核对失效。")
        }
        try validateExecutableInsideBundle(appURL: appURL, info: info)
    }

    private func loadInfoPlist(from appURL: URL) throws -> [String: Any] {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard let data = try? Data(contentsOf: plistURL),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw AppUpdateError.invalidAppBundle("缺少或无法读取 Contents/Info.plist。")
        }
        return info
    }

    private func validateExecutableInsideBundle(appURL: URL, info: [String: Any]) throws {
        guard let executableName = info["CFBundleExecutable"] as? String,
              Self.isSafeExecutableName(executableName) else {
            throw AppUpdateError.invalidAppBundle("Info.plist 中 CFBundleExecutable 缺失或包含非法路径字符。")
        }
        let resolvedAppRoot = appURL.standardizedFileURL.resolvingSymlinksInPath()
        let macOSDir = resolvedAppRoot.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let candidateExec = macOSDir.appendingPathComponent(executableName, isDirectory: false)
        let resolvedExec = candidateExec.standardizedFileURL.resolvingSymlinksInPath()

        guard resolvedExec.path.hasPrefix(resolvedAppRoot.path + "/") else {
            throw AppUpdateError.invalidAppBundle("应用主可执行文件越界指向应用包外部：\(executableName)")
        }
        guard FileManager.default.isExecutableFile(atPath: resolvedExec.path) else {
            throw AppUpdateError.invalidAppBundle("应用可执行文件缺失或不可执行：\(executableName)")
        }
    }

    private func versionsMatch(_ actual: AppSemanticVersion, expected: AppSemanticVersion) -> Bool {
        if actual == expected { return true }
        if expected.prerelease != nil && actual.prerelease == nil {
            return actual.major == expected.major && actual.minor == expected.minor && actual.patch == expected.patch
        }
        return false
    }

    // MARK: - 暂存目录与旧安装包清理

    private func cleanupStaleStagingDirectories() -> Int {
        let fileManager = FileManager.default
        guard let items = try? fileManager.contentsOfDirectory(
            at: temporaryRootDirectory,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return 0
        }
        var removed = 0
        for item in items where item.lastPathComponent.hasPrefix("shinapple-update-") {
            if (try? fileManager.removeItem(at: item)) != nil {
                removed += 1
            }
        }
        return removed
    }

    private func cleanupArchivesForReceipt(_ receipt: AppUpdateReceipt, currentVersion: AppSemanticVersion) -> Int {
        let fileManager = FileManager.default
        var trashedPaths = Set<String>()
        var removedCount = 0

        let receiptArchiveURL = URL(fileURLWithPath: receipt.archivePath, isDirectory: false).standardizedFileURL
        let ext = receiptArchiveURL.pathExtension.lowercased()
        if ext == "zip" || ext == "dmg", fileManager.fileExists(atPath: receiptArchiveURL.path) {
            if (try? fileManager.trashItem(at: receiptArchiveURL, resultingItemURL: nil)) != nil {
                trashedPaths.insert(receiptArchiveURL.path)
                removedCount += 1
            }
        }

        let downloadDirURL = URL(fileURLWithPath: receipt.downloadDirectoryPath, isDirectory: true).standardizedFileURL
        guard let regex = try? NSRegularExpression(pattern: Self.archiveCleanupRegexPattern),
              let entries = try? fileManager.contentsOfDirectory(
                  at: downloadDirURL,
                  includingPropertiesForKeys: [.isRegularFileKey],
                  options: []
              ) else {
            return removedCount
        }

        for itemURL in entries {
            let standardizedItem = itemURL.standardizedFileURL
            let name = standardizedItem.lastPathComponent
            if name.hasPrefix(".ShinApple-") && name.hasSuffix(".part") {
                try? fileManager.removeItem(at: standardizedItem)
                continue
            }
            guard !name.hasPrefix("."), !trashedPaths.contains(standardizedItem.path) else { continue }
            let nsRange = NSRange(name.startIndex..<name.endIndex, in: name)
            guard let match = regex.firstMatch(in: name, range: nsRange),
                  let versionRange = Range(match.range(at: 1), in: name),
                  let archiveVersion = AppSemanticVersion(parsing: String(name[versionRange])),
                  archiveVersion <= currentVersion else {
                continue
            }
            if (try? fileManager.trashItem(at: standardizedItem, resultingItemURL: nil)) != nil {
                trashedPaths.insert(standardizedItem.path)
                removedCount += 1
            }
        }

        return removedCount
    }

    // MARK: - 参数与路径安全校验

    static func isSafeVersionToken(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
                (scalar.value >= 65 && scalar.value <= 90) ||
                (scalar.value >= 97 && scalar.value <= 122) ||
                scalar == "." || scalar == "_" || scalar == "-"
        }
    }

    static func isSafeExecutableName(_ value: String) -> Bool {
        guard !value.isEmpty,
              !value.hasPrefix("."),
              !value.contains("/"),
              !value.contains("\\"),
              !value.contains(".."),
              !value.contains("\0"),
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        return true
    }

    static func validateAppBundlePath(_ url: URL, label: String) throws {
        let path = url.standardizedFileURL.path
        try validateSafeAbsolutePath(path, label: label)
        guard url.pathExtension.lowercased() == "app" else {
            throw AppUpdateError.installerLaunchFailed("\(label)必须是 .app 包：\(path)")
        }
        guard !AppUpdateInstallPolicy.isDevelopmentBuildPath(path) else {
            throw AppUpdateError.developmentBuildBlocked(path)
        }
    }

    static func validateStagingPath(_ url: URL) throws {
        let path = url.standardizedFileURL.path
        try validateSafeAbsolutePath(path, label: "暂存目录")
        guard url.lastPathComponent.hasPrefix("shinapple-update-") else {
            throw AppUpdateError.installerLaunchFailed("暂存目录命名异常：\(path)")
        }
    }

    private static func validateSafeAbsolutePath(_ path: String, label: String) throws {
        guard path.hasPrefix("/"),
              !path.contains("\0"),
              path.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw AppUpdateError.installerLaunchFailed("\(label)路径不合法。")
        }
    }
}
