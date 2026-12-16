import Foundation

/// 基于运行路径与权限评估得到的安装策略目标。
public enum AppUpdateInstallTarget: Equatable, Sendable {
    case replaceRunningApp(destinationURL: URL, cleanupOldAppAtURL: URL?)
    case installToApplications(destinationURL: URL, cleanupOldAppAtURL: URL?)
    case developmentBuild(runningURL: URL, applicationsDestinationURL: URL, applicationsWritable: Bool)
    case readOnlyDestination(reason: String, fallbackFolder: URL)
}

/// 纯函数安装目标决策策略：保护开发构建与只读卷，并在从下载目录运行时引导迁入应用程序目录。
public enum AppUpdateInstallPolicy {
    public static func resolveTarget(
        runningBundleURL: URL,
        downloadsDirectoryURL: URL?,
        systemDownloadsDirectoryURL: URL? = nil,
        applicationsDirectoryURL: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
        appName: String = "ShinApple.app",
        isRunningVolumeReadOnly: Bool,
        isRunningParentWritable: Bool,
        isApplicationsWritable: Bool
    ) -> AppUpdateInstallTarget {
        let runningURL = runningBundleURL.standardizedFileURL
        let runningPath = runningURL.path
        let applicationsDir = applicationsDirectoryURL.standardizedFileURL
        let applicationsDest = applicationsDir.appendingPathComponent(appName, isDirectory: true)

        if isDevelopmentBuildPath(runningPath) {
            return .developmentBuild(
                runningURL: runningURL,
                applicationsDestinationURL: applicationsDest,
                applicationsWritable: isApplicationsWritable
            )
        }

        if isRunningVolumeReadOnly {
            if isApplicationsWritable {
                return .installToApplications(
                    destinationURL: applicationsDest,
                    cleanupOldAppAtURL: nil
                )
            }
            return .readOnlyDestination(
                reason: "当前运行在只读磁盘映像中，且「应用程序」目录不可写入。",
                fallbackFolder: downloadsDirectoryURL?.standardizedFileURL ?? applicationsDir
            )
        }

        let runningInDownloads = isInsideDirectory(runningURL, directory: downloadsDirectoryURL) ||
            isInsideDirectory(runningURL, directory: systemDownloadsDirectoryURL)
        if runningInDownloads && isApplicationsWritable {
            return .installToApplications(
                destinationURL: applicationsDest,
                cleanupOldAppAtURL: runningURL
            )
        }

        if isRunningParentWritable {
            return .replaceRunningApp(
                destinationURL: runningURL,
                cleanupOldAppAtURL: nil
            )
        }

        return .readOnlyDestination(
            reason: "当前应用所在目录不可写入，无法自动替换。",
            fallbackFolder: downloadsDirectoryURL?.standardizedFileURL ?? runningURL.deletingLastPathComponent()
        )
    }

    public static func isDevelopmentBuildPath(_ path: String) -> Bool {
        path.contains("/.build/") ||
            path.hasSuffix("/.build") ||
            path.contains("/DerivedData/") ||
            path.hasSuffix("/DerivedData")
    }

    private static func isInsideDirectory(_ itemURL: URL, directory: URL?) -> Bool {
        guard let directory else { return false }
        let normalizedDir = directory.standardizedFileURL.resolvingSymlinksInPath().path
        let normalizedItem = itemURL.standardizedFileURL.resolvingSymlinksInPath().path
        if normalizedDir == "/" {
            return normalizedItem.hasPrefix("/")
        }
        return normalizedItem.hasPrefix(normalizedDir + "/")
    }
}
