import Foundation

/// 应用语义化版本号（支持 `v0.1.8`、`0.1.9`、`1.2.3-beta.1` 等格式）。
public struct AppSemanticVersion: Comparable, Sendable, Equatable, Codable, Hashable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int = 0, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        if let prerelease, !prerelease.isEmpty {
            self.prerelease = prerelease
        } else {
            self.prerelease = nil
        }
    }

    /// 从版本字符串解析语义化版本（至少包含 2 段整数，可选第 3 段和 `-prerelease` 后缀）。
    public init?(parsing raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        // 剥离可选 `+build` 元数据，保留核心版本与预发布段。
        let withoutBuild: String
        if let plusIndex = trimmed.firstIndex(of: "+") {
            let buildPart = trimmed[trimmed.index(after: plusIndex)...]
            guard !buildPart.isEmpty else { return nil }
            withoutBuild = String(trimmed[..<plusIndex])
        } else {
            withoutBuild = trimmed
        }

        let corePart: String
        let prereleasePart: String?
        if let dashIndex = withoutBuild.firstIndex(of: "-") {
            corePart = String(withoutBuild[..<dashIndex])
            let suffix = String(withoutBuild[withoutBuild.index(after: dashIndex)...])
            guard Self.isValidPrerelease(suffix) else { return nil }
            prereleasePart = suffix
        } else {
            corePart = withoutBuild
            prereleasePart = nil
        }

        let rawSegments = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard rawSegments.count == 2 || rawSegments.count == 3 else { return nil }

        var parsedNumbers: [Int] = []
        parsedNumbers.reserveCapacity(3)
        for segment in rawSegments {
            guard !segment.isEmpty, segment.allSatisfy(\.isASCII), segment.allSatisfy(\.isNumber),
                  let value = Int(segment), value >= 0 else {
                return nil
            }
            parsedNumbers.append(value)
        }

        self.major = parsedNumbers[0]
        self.minor = parsedNumbers[1]
        self.patch = parsedNumbers.count == 3 ? parsedNumbers[2] : 0
        self.prerelease = prereleasePart
    }

    public var displayString: String {
        "v\(major).\(minor).\(patch)"
    }

    public var fullTagString: String {
        if let prerelease, !prerelease.isEmpty {
            return "\(displayString)-\(prerelease)"
        }
        return displayString
    }

    public static func < (lhs: AppSemanticVersion, rhs: AppSemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (nil, .some):
            return false
        case (.some, nil):
            return true
        case let (.some(leftPre), .some(rightPre)):
            return comparePrerelease(leftPre, rightPre) < 0
        }
    }

    private static func isValidPrerelease(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        for part in parts {
            guard !part.isEmpty else { return false }
            let valid = part.allSatisfy { ch in
                ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")
            }
            if !valid { return false }
        }
        return true
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Int {
        let leftParts = lhs.split(separator: ".", omittingEmptySubsequences: false)
        let rightParts = rhs.split(separator: ".", omittingEmptySubsequences: false)
        let count = min(leftParts.count, rightParts.count)

        for idx in 0..<count {
            let leftPart = String(leftParts[idx])
            let rightPart = String(rightParts[idx])
            if leftPart == rightPart { continue }

            let leftNum = Int(leftPart)
            let rightNum = Int(rightPart)
            switch (leftNum, rightNum) {
            case let (.some(lVal), .some(rVal)):
                return lVal < rVal ? -1 : 1
            case (.some, nil):
                return -1
            case (nil, .some):
                return 1
            case (nil, nil):
                return leftPart < rightPart ? -1 : 1
            }
        }
        if leftParts.count == rightParts.count { return 0 }
        return leftParts.count < rightParts.count ? -1 : 1
    }
}

/// 当前正在运行的应用包元信息。
public struct AppBundleInfo: Equatable, Sendable {
    public let shortVersion: String
    public let buildVersion: String
    public let bundleIdentifier: String
    public let bundleURL: URL
    public let architecture: String

    public init(
        shortVersion: String,
        buildVersion: String,
        bundleIdentifier: String,
        bundleURL: URL,
        architecture: String = AppBundleInfo.currentArchitecture()
    ) {
        self.shortVersion = shortVersion
        self.buildVersion = buildVersion
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
        self.architecture = architecture
    }

    public static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "universal"
        #endif
    }

    public static func current(
        bundle: Bundle = .main,
        architecture: String = currentArchitecture()
    ) -> AppBundleInfo {
        let shortVersion = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let buildVersion = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleIdentifier = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)

        return AppBundleInfo(
            shortVersion: (shortVersion?.isEmpty == false) ? shortVersion! : "0.0.0",
            buildVersion: (buildVersion?.isEmpty == false) ? buildVersion! : "0",
            bundleIdentifier: (bundleIdentifier?.isEmpty == false) ? bundleIdentifier! : "com.shinapple.app",
            bundleURL: bundle.bundleURL,
            architecture: architecture
        )
    }

    public var semanticVersion: AppSemanticVersion? {
        AppSemanticVersion(parsing: shortVersion)
    }

    public var displayVersion: String {
        if let parsed = semanticVersion {
            return parsed.displayString
        }
        let trimmed = shortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return "v\(trimmed.dropFirst())"
        }
        return "v\(trimmed)"
    }

    public var fullDisplayVersion: String {
        let trimmedBuild = buildVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBuild.isEmpty else { return displayVersion }
        return "\(displayVersion) (\(trimmedBuild))"
    }
}

/// 发行版安装包格式。
public enum AppReleaseArchiveKind: String, Sendable, Equatable, Codable {
    case zip
    case dmg
}

/// 单个可下载的发行版安装包资产。
public struct AppReleaseAsset: Equatable, Sendable, Codable {
    public let name: String
    public let kind: AppReleaseArchiveKind
    public let downloadURL: URL
    public let sizeBytes: Int64
    public let sha256Hex: String?

    public init(
        name: String,
        kind: AppReleaseArchiveKind,
        downloadURL: URL,
        sizeBytes: Int64,
        sha256Hex: String?
    ) {
        self.name = name
        self.kind = kind
        self.downloadURL = downloadURL
        self.sizeBytes = max(0, sizeBytes)
        self.sha256Hex = Self.validateSHA256Hex(sha256Hex)
    }

    /// 校验发行版安装包文件名不包含路径穿越、隐藏前缀或控制字符，且后缀为 `.zip` 或 `.dmg`。
    public static func isSafeArchiveFileName(_ name: String) -> Bool {
        guard !name.isEmpty,
              !name.hasPrefix("."),
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains(".."),
              !name.contains("\0"),
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        let lower = name.lowercased()
        return lower.hasSuffix(".zip") || lower.hasSuffix(".dmg")
    }

    /// 解析 GitHub Release 资产 `digest` 字段（严格要求 `sha256:<64位hex>`）。
    public static func parseGitHubDigest(_ digest: String?) -> String? {
        guard let digest else { return nil }
        let trimmed = digest.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "sha256:"
        guard trimmed.count == prefix.count + 64,
              trimmed.prefix(prefix.count).lowercased() == prefix else {
            return nil
        }
        let hexPart = String(trimmed.dropFirst(prefix.count))
        return validateSHA256Hex(hexPart)
    }

    /// 校验并规范化为 64 位小写十六进制 SHA-256 字符串；无效返回 nil。
    public static func validateSHA256Hex(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized: String
        if trimmed.lowercased().hasPrefix("sha256:") {
            normalized = String(trimmed.dropFirst("sha256:".count))
        } else {
            normalized = trimmed
        }
        guard normalized.count == 64 else { return nil }
        let isValidHex = normalized.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
                (scalar.value >= 65 && scalar.value <= 70) ||
                (scalar.value >= 97 && scalar.value <= 102)
        }
        return isValidHex ? normalized.lowercased() : nil
    }
}

/// 从 GitHub Releases 获取到的版本元信息。
public struct AppReleaseInfo: Equatable, Sendable {
    public let tagName: String
    public let version: AppSemanticVersion
    public let title: String
    public let notes: String
    public let publishedAt: Date?
    public let htmlURL: URL
    public let preferredAsset: AppReleaseAsset?
    public let hasUnsupportedArchitectureAssets: Bool

    public init(
        tagName: String,
        version: AppSemanticVersion,
        title: String,
        notes: String,
        publishedAt: Date?,
        htmlURL: URL,
        preferredAsset: AppReleaseAsset?,
        hasUnsupportedArchitectureAssets: Bool
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.notes = notes
        self.publishedAt = publishedAt
        self.htmlURL = htmlURL
        self.preferredAsset = preferredAsset
        self.hasUnsupportedArchitectureAssets = hasUnsupportedArchitectureAssets
    }
}

/// 安装包准备阶段回调，用于在下载完成后及时切换到校验与解包态。
public enum AppUpdatePrepareStage: Equatable, Sendable {
    case downloading(AppUpdateDownloadProgress)
    case verifyingAndPreparing
}

/// 版本检查结果。
public enum AppUpdateCheckOutcome: Equatable, Sendable {
    case upToDate(current: AppSemanticVersion, checkedAt: Date)
    case updateAvailable(AppReleaseInfo)
}

/// 安装包下载进度快照。
public struct AppUpdateDownloadProgress: Equatable, Sendable {
    public let bytesWritten: Int64
    public let totalBytes: Int64?
    public let fractionCompleted: Double?

    public init(bytesWritten: Int64, totalBytes: Int64?) {
        self.bytesWritten = max(0, bytesWritten)
        if let totalBytes, totalBytes > 0 {
            self.totalBytes = totalBytes
            self.fractionCompleted = min(1.0, max(0.0, Double(self.bytesWritten) / Double(totalBytes)))
        } else {
            self.totalBytes = nil
            self.fractionCompleted = nil
        }
    }
}

/// 已完成下载、校验、解包并验签待安装的更新包信息。
public struct AppUpdatePreparedPackage: Equatable, Sendable {
    public let release: AppReleaseInfo
    public let archiveURL: URL
    public let stagingDirectoryURL: URL
    public let verifiedAppURL: URL
    public let verifiedShortVersion: String
    public let verifiedBundleIdentifier: String
    public let installTarget: AppUpdateInstallTarget

    public init(
        release: AppReleaseInfo,
        archiveURL: URL,
        stagingDirectoryURL: URL,
        verifiedAppURL: URL,
        verifiedShortVersion: String,
        verifiedBundleIdentifier: String,
        installTarget: AppUpdateInstallTarget
    ) {
        self.release = release
        self.archiveURL = archiveURL
        self.stagingDirectoryURL = stagingDirectoryURL
        self.verifiedAppURL = verifiedAppURL
        self.verifiedShortVersion = verifiedShortVersion
        self.verifiedBundleIdentifier = verifiedBundleIdentifier
        self.installTarget = installTarget
    }
}

/// 更新重启前写入本地偏好的收据，用于新版本启动后核对结果并清理旧安装包。
public struct AppUpdateReceipt: Codable, Equatable, Sendable {
    public let previousVersion: String
    public let targetVersion: String
    public let installedAppPath: String
    public let archivePath: String
    public let downloadDirectoryPath: String
    public let shouldCleanupArchives: Bool
    public let createdAt: Date

    public init(
        previousVersion: String,
        targetVersion: String,
        installedAppPath: String,
        archivePath: String,
        downloadDirectoryPath: String,
        shouldCleanupArchives: Bool,
        createdAt: Date = Date()
    ) {
        self.previousVersion = previousVersion
        self.targetVersion = targetVersion
        self.installedAppPath = installedAppPath
        self.archivePath = archivePath
        self.downloadDirectoryPath = downloadDirectoryPath
        self.shouldCleanupArchives = shouldCleanupArchives
        self.createdAt = createdAt
    }
}

/// 解包并验签通过的候选应用包结果。
public struct AppUpdateExtractedBundle: Equatable, Sendable {
    public let stagingDirectoryURL: URL
    public let verifiedAppURL: URL
    public let verifiedShortVersion: String
    public let verifiedBundleIdentifier: String

    public init(
        stagingDirectoryURL: URL,
        verifiedAppURL: URL,
        verifiedShortVersion: String,
        verifiedBundleIdentifier: String
    ) {
        self.stagingDirectoryURL = stagingDirectoryURL
        self.verifiedAppURL = verifiedAppURL
        self.verifiedShortVersion = verifiedShortVersion
        self.verifiedBundleIdentifier = verifiedBundleIdentifier
    }
}

/// 启动后清理报告，用于界面向用户反馈升级完成与清理结果。
public struct AppUpdateStartupCleanupReport: Equatable, Sendable {
    public let previousVersion: String?
    public let updatedToVersion: String?
    public let removedStaleArchiveCount: Int
    public let removedStaleStagingCount: Int

    public init(
        previousVersion: String?,
        updatedToVersion: String?,
        removedStaleArchiveCount: Int,
        removedStaleStagingCount: Int
    ) {
        self.previousVersion = previousVersion
        self.updatedToVersion = updatedToVersion
        self.removedStaleArchiveCount = removedStaleArchiveCount
        self.removedStaleStagingCount = removedStaleStagingCount
    }
}
