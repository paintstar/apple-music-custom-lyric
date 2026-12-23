import Foundation
import ShinMusicScript

/// 资料库与播放缓存目录解析与偏好管理；所有缓存文件仅存本机，不上传。
/// - 真实模式默认：`~/Library/Application Support/ShinApple/LibraryCache`；
/// - 自定义目录保存于本机 `UserDefaults`；不可用时不静默回退，返回明确中文原因供设置页恢复；
/// - Mock 模式：使用系统临时目录下的独立目录，与真实缓存完全隔离。
enum MusicLibraryCacheLocation {

    struct ResolvedLocation: Equatable, Sendable {
        let directory: URL?
        let usesCustomLocation: Bool
        let isMock: Bool
        let errorMessage: String?
    }

    enum LocationError: Error, LocalizedError, Sendable {
        case directoryUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .directoryUnavailable(let detail):
                return detail
            }
        }
    }

    static let overrideDefaultsKey = "libraryCache.directoryOverride"
    static let libraryCacheFileName = "library-cache.json"
    static let playbackContextsFileName = MusicPlaybackContextStore.contextsFileName

    /// 真实模式默认缓存目录：`~/Library/Application Support/ShinApple/LibraryCache`。
    static func defaultRealDirectory() throws -> URL {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return appSupport
            .appendingPathComponent("ShinApple", isDirectory: true)
            .appendingPathComponent("LibraryCache", isDirectory: true)
            .standardizedFileURL
    }

    /// 读取已保存的自定义缓存目录；未设置或为空返回 `nil`。
    static func storedOverrideDirectory(defaults: UserDefaults = .standard) -> URL? {
        guard let path = defaults.string(forKey: overrideDefaultsKey), !path.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    /// 持久化或清除自定义缓存目录偏好。
    static func storeOverride(_ directory: URL?, defaults: UserDefaults = .standard) {
        if let directory {
            defaults.set(directory.standardizedFileURL.path, forKey: overrideDefaultsKey)
        } else {
            defaults.removeObject(forKey: overrideDefaultsKey)
        }
    }

    /// 校验目录可用：确保可创建目录并完成临时写入探测后删除；失败抛出清晰中文错误，不静默换路径。
    static func ensureUsableDirectory(_ directory: URL) throws {
        guard directory.isFileURL else {
            throw LocationError.directoryUnavailable("缓存路径不是有效的本地文件夹。")
        }
        let normalized = directory.standardizedFileURL
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: normalized.path, isDirectory: &isDirectory),
           !isDirectory.boolValue {
            throw LocationError.directoryUnavailable("所选路径不是文件夹：\(normalized.path)")
        }
        do {
            try FileManager.default.createDirectory(at: normalized, withIntermediateDirectories: true)
        } catch {
            throw LocationError.directoryUnavailable(
                "缓存目录不可用：\(normalized.path)（\(error.localizedDescription)）"
            )
        }
        let probe = normalized.appendingPathComponent(".shin-cache-write-probe-\(UUID().uuidString)")
        do {
            try "probe".write(to: probe, atomically: true, encoding: .utf8)
            try FileManager.default.removeItem(at: probe)
        } catch {
            throw LocationError.directoryUnavailable(
                "缓存目录不可写：\(normalized.path)（\(error.localizedDescription)）"
            )
        }
    }

    /// 解析启动时的缓存目录。Mock 使用隔离临时目录；真实模式尊重自定义目录且不静默回退。
    static func resolveStartupDirectory(
        isMock: Bool,
        defaults: UserDefaults = .standard
    ) -> ResolvedLocation {
        if isMock {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShinAppleMockCache-\(UUID().uuidString)", isDirectory: true)
                .standardizedFileURL
            do {
                try ensureUsableDirectory(directory)
                return ResolvedLocation(
                    directory: directory,
                    usesCustomLocation: false,
                    isMock: true,
                    errorMessage: nil
                )
            } catch {
                return ResolvedLocation(
                    directory: nil,
                    usesCustomLocation: false,
                    isMock: true,
                    errorMessage: "临时缓存目录不可用：\(error.localizedDescription)"
                )
            }
        }
        let override = storedOverrideDirectory(defaults: defaults)
        do {
            let target = try (override ?? defaultRealDirectory()).standardizedFileURL
            try ensureUsableDirectory(target)
            return ResolvedLocation(
                directory: target,
                usesCustomLocation: override != nil,
                isMock: false,
                errorMessage: nil
            )
        } catch {
            return ResolvedLocation(
                directory: nil,
                usesCustomLocation: override != nil,
                isMock: false,
                errorMessage: "资料库与播放缓存目录不可用：\(error.localizedDescription)"
            )
        }
    }
}
