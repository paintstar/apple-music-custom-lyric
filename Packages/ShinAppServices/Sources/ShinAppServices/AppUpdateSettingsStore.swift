import Foundation
import os

/// 应用自动更新设置与升级收据的线程安全本地存储。
public final class AppUpdateSettingsStore: @unchecked Sendable {
    private enum Keys {
        static let autoCheckOnLaunch = "com.shinapple.appUpdate.autoCheckOnLaunch"
        static let cleanupAfterInstall = "com.shinapple.appUpdate.cleanupAfterInstall"
        static let downloadDirectoryPath = "com.shinapple.appUpdate.downloadDirectoryPath"
        static let ignoredTagName = "com.shinapple.appUpdate.ignoredTagName"
        static let lastCheckedAt = "com.shinapple.appUpdate.lastCheckedAt"
        static let pendingReceipt = "com.shinapple.appUpdate.pendingReceipt"
    }

    private let lock = OSAllocatedUnfairLock()
    private let userDefaults: UserDefaults
    private let defaultDownloadsDirectoryProvider: @Sendable () -> URL?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        userDefaults: UserDefaults = .standard,
        defaultDownloadsDirectoryProvider: @escaping @Sendable () -> URL? = {
            FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        }
    ) {
        self.userDefaults = userDefaults
        self.defaultDownloadsDirectoryProvider = defaultDownloadsDirectoryProvider
    }

    public var autoCheckOnLaunch: Bool {
        get {
            lock.withLock {
                guard userDefaults.object(forKey: Keys.autoCheckOnLaunch) != nil else { return true }
                return userDefaults.bool(forKey: Keys.autoCheckOnLaunch)
            }
        }
        set {
            lock.withLock {
                userDefaults.set(newValue, forKey: Keys.autoCheckOnLaunch)
            }
        }
    }

    public var cleanupAfterInstall: Bool {
        get {
            lock.withLock {
                guard userDefaults.object(forKey: Keys.cleanupAfterInstall) != nil else { return true }
                return userDefaults.bool(forKey: Keys.cleanupAfterInstall)
            }
        }
        set {
            lock.withLock {
                userDefaults.set(newValue, forKey: Keys.cleanupAfterInstall)
            }
        }
    }

    public var downloadDirectoryPath: String? {
        get {
            lock.withLock {
                let raw = userDefaults.string(forKey: Keys.downloadDirectoryPath)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (raw?.isEmpty == false) ? raw : nil
            }
        }
        set {
            lock.withLock {
                let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let trimmed, !trimmed.isEmpty {
                    userDefaults.set(trimmed, forKey: Keys.downloadDirectoryPath)
                } else {
                    userDefaults.removeObject(forKey: Keys.downloadDirectoryPath)
                }
            }
        }
    }

    public var ignoredTagName: String? {
        get {
            lock.withLock {
                let raw = userDefaults.string(forKey: Keys.ignoredTagName)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return (raw?.isEmpty == false) ? raw : nil
            }
        }
        set {
            lock.withLock {
                let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let trimmed, !trimmed.isEmpty {
                    userDefaults.set(trimmed, forKey: Keys.ignoredTagName)
                } else {
                    userDefaults.removeObject(forKey: Keys.ignoredTagName)
                }
            }
        }
    }

    public var lastCheckedAt: Date? {
        get {
            lock.withLock {
                userDefaults.object(forKey: Keys.lastCheckedAt) as? Date
            }
        }
        set {
            lock.withLock {
                if let newValue {
                    userDefaults.set(newValue, forKey: Keys.lastCheckedAt)
                } else {
                    userDefaults.removeObject(forKey: Keys.lastCheckedAt)
                }
            }
        }
    }

    public var pendingReceipt: AppUpdateReceipt? {
        get {
            lock.withLock {
                guard let data = userDefaults.data(forKey: Keys.pendingReceipt) else { return nil }
                return try? decoder.decode(AppUpdateReceipt.self, from: data)
            }
        }
        set {
            lock.withLock {
                if let newValue, let data = try? encoder.encode(newValue) {
                    userDefaults.set(data, forKey: Keys.pendingReceipt)
                } else {
                    userDefaults.removeObject(forKey: Keys.pendingReceipt)
                }
            }
        }
    }

    /// 返回当前默认下载目录（不落盘创建，仅解析路径）。
    public func defaultDownloadDirectoryURL() -> URL? {
        defaultDownloadsDirectoryProvider()?.standardizedFileURL
    }

    /// 解析当前生效下载目录并确保其可创建、可写入。
    public func resolveDownloadDirectory() throws -> URL {
        let targetURL: URL
        if let customPath = downloadDirectoryPath {
            targetURL = URL(fileURLWithPath: customPath, isDirectory: true)
        } else if let defaultURL = defaultDownloadsDirectoryProvider() {
            targetURL = defaultURL
        } else {
            throw AppUpdateError.invalidDownloadDirectory("无法定位系统默认下载目录。")
        }
        return try ensureWritableDirectory(targetURL)
    }

    /// 设置自定义下载目录（传 `nil` 恢复默认）；写入前先完成目录合法性与写探针校验。
    public func setCustomDownloadDirectory(_ url: URL?) throws {
        guard let url else {
            downloadDirectoryPath = nil
            return
        }
        let verified = try ensureWritableDirectory(url)
        downloadDirectoryPath = verified.path
    }

    /// 验证目录不在 `.app` 包内部、存在或可创建，并通过写入探针测试。
    public func ensureWritableDirectory(_ url: URL) throws -> URL {
        guard url.isFileURL else {
            throw AppUpdateError.invalidDownloadDirectory("下载目录必须是本地文件夹路径。")
        }
        let standardized = url.standardizedFileURL
        let path = standardized.path
        guard !path.isEmpty,
              !path.contains("\0"),
              path.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw AppUpdateError.invalidDownloadDirectory("下载目录路径包含非法控制字符。")
        }

        if standardized.pathComponents.contains(where: { $0.lowercased().hasSuffix(".app") }) {
            throw AppUpdateError.invalidDownloadDirectory("下载目录不能位于应用程序包（.app）内部。")
        }

        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw AppUpdateError.invalidDownloadDirectory("所选路径不是文件夹：\(path)")
            }
        } else {
            do {
                try fileManager.createDirectory(at: standardized, withIntermediateDirectories: true)
            } catch {
                throw AppUpdateError.invalidDownloadDirectory("无法创建下载目录（\(path)）：\(error.localizedDescription)")
            }
        }

        let probeURL = standardized.appendingPathComponent(".shinapple-write-probe-\(UUID().uuidString)", isDirectory: false)
        do {
            try Data().write(to: probeURL, options: .atomic)
            try? fileManager.removeItem(at: probeURL)
        } catch {
            try? fileManager.removeItem(at: probeURL)
            throw AppUpdateError.invalidDownloadDirectory("下载目录没有写入权限（\(path)）：\(error.localizedDescription)")
        }

        return standardized
    }
}
