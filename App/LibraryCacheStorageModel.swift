import AppKit
import Foundation
import ShinAppleKit
import ShinMusicScript

/// 资料库与播放缓存的透明位置管理、清空本地缓存与手动清理空闲托管播放清单。
@MainActor
final class LibraryCacheStorageModel: ObservableObject {
    @Published private(set) var directory: URL?
    @Published private(set) var usesCustomLocation: Bool
    @Published private(set) var isMock: Bool
    @Published private(set) var isSwitchingLocation = false
    @Published private(set) var isClearingLocalCache = false
    @Published private(set) var isCleaningManagedPlaylists = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var managedPlaylistCleanupMessage: String?

    private let defaults: UserDefaults
    private var diskCache: MusicLibraryDiskCache?
    private weak var playbackController: MusicScriptPlaybackController?
    private weak var libraryService: (any MusicLibraryBrowsing)?
    private weak var browser: MusicLibraryBrowserModel?

    init(
        resolved: MusicLibraryCacheLocation.ResolvedLocation,
        diskCache: MusicLibraryDiskCache?,
        controller: PlaybackController,
        browser: MusicLibraryBrowserModel?,
        defaults: UserDefaults = .standard
    ) {
        self.directory = resolved.directory
        self.usesCustomLocation = resolved.usesCustomLocation
        self.isMock = resolved.isMock
        self.statusMessage = resolved.errorMessage
        self.diskCache = diskCache
        self.playbackController = controller as? MusicScriptPlaybackController
        self.libraryService = controller as? MusicLibraryBrowsing
        self.browser = browser
        self.defaults = defaults
    }

    func attach(browser: MusicLibraryBrowserModel) {
        self.browser = browser
    }

    /// 切换缓存目录（`nil` 表示恢复默认目录），并原子迁移 `library-cache.json` 与 `playback-contexts.json`。
    func switchDirectory(to target: URL?) async {
        guard !isMock else {
            statusMessage = "模拟模式使用一次性临时目录，不支持更改缓存位置。"
            return
        }
        guard !isSwitchingLocation, !isClearingLocalCache else { return }
        isSwitchingLocation = true
        defer { isSwitchingLocation = false }

        let resolvedTarget: URL
        let isDefaultTarget: Bool
        do {
            (resolvedTarget, isDefaultTarget) = try resolveUsableTarget(target)
        } catch {
            statusMessage = "无法使用所选缓存目录：\(error.localizedDescription)"
            return
        }

        if resolvedTarget.path == directory?.path {
            MusicLibraryCacheLocation.storeOverride(isDefaultTarget ? nil : resolvedTarget, defaults: defaults)
            usesCustomLocation = !isDefaultTarget
            statusMessage = "已在当前缓存位置：\(resolvedTarget.path)"
            return
        }

        guard await migrateCacheFiles(to: resolvedTarget) else { return }

        MusicLibraryCacheLocation.storeOverride(isDefaultTarget ? nil : resolvedTarget, defaults: defaults)
        directory = resolvedTarget
        usesCustomLocation = !isDefaultTarget
        statusMessage = isDefaultTarget
            ? "已恢复默认缓存位置并迁移已有缓存文件。"
            : "已切换缓存位置并迁移已有缓存文件。"
    }

    private func resolveUsableTarget(_ target: URL?) throws -> (url: URL, isDefault: Bool) {
        let resolved: URL
        let isDefault: Bool
        if let target {
            resolved = target.standardizedFileURL
            isDefault = false
        } else {
            resolved = try MusicLibraryCacheLocation.defaultRealDirectory().standardizedFileURL
            isDefault = true
        }
        try MusicLibraryCacheLocation.ensureUsableDirectory(resolved)
        return (resolved, isDefault)
    }

    private func migrateCacheFiles(to resolvedTarget: URL) async -> Bool {
        let previousDirectory = directory
        let existingCache = diskCache
        var createdCache: MusicLibraryDiskCache?
        do {
            if let existingCache {
                try await existingCache.relocate(to: resolvedTarget)
            } else {
                createdCache = MusicLibraryDiskCache(directory: resolvedTarget)
            }
        } catch {
            statusMessage = "迁移资料库缓存失败，已继续使用原位置：\(error.localizedDescription)"
            return false
        }

        do {
            if let playbackController {
                try await playbackController.relocatePlaybackContextStorage(to: resolvedTarget)
            }
        } catch {
            if let existingCache, let previousDirectory {
                try? await existingCache.relocate(to: previousDirectory)
            }
            statusMessage = "迁移播放清单索引失败，已继续使用原位置：\(error.localizedDescription)"
            return false
        }

        if let createdCache {
            diskCache = createdCache
            browser?.updateDiskCache(createdCache)
        }
        return true
    }

    /// 清空本机 `library-cache.json` 并触发浏览器重新同步资料库。
    func clearLocalCache() async {
        guard !isClearingLocalCache, !isSwitchingLocation else { return }
        guard directory != nil, let diskCache else { return }
        isClearingLocalCache = true
        defer { isClearingLocalCache = false }

        do {
            try await diskCache.clearSnapshot()
        } catch {
            statusMessage = "清空本地资料库缓存失败：\(error.localizedDescription)"
            return
        }
        browser?.clearLocalCacheAndReload()
        statusMessage = "已清空本地资料库缓存并重新同步。"
    }

    /// 手动清理「音乐」App 中空闲的应用托管播放清单，跳过正在播放的上下文。
    func clearIdleManagedPlaylists() async {
        guard !isMock else {
            managedPlaylistCleanupMessage = "模拟模式未在「音乐」App 创建托管播放清单。"
            return
        }
        guard !isCleaningManagedPlaylists else { return }
        guard let libraryService else {
            managedPlaylistCleanupMessage = "当前播放源不支持清理缓存播放清单。"
            return
        }
        isCleaningManagedPlaylists = true
        defer { isCleaningManagedPlaylists = false }

        do {
            let summary = try await libraryService.clearManagedPlaybackPlaylists()
            managedPlaylistCleanupMessage = Self.cleanupMessage(for: summary)
            if summary.removedCount > 0 {
                browser?.refreshPlaylists()
            }
        } catch is CancellationError {
            return
        } catch {
            managedPlaylistCleanupMessage = MusicLibraryBrowserModel.message(for: error)
        }
    }

    /// 在访达中打开当前缓存目录。
    func revealInFinder() {
        guard let directory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    private static func cleanupMessage(for summary: MusicManagedPlaylistCleanupSummary) -> String {
        switch (summary.removedCount, summary.skippedPlayingCount) {
        case (let removed, let skipped) where removed > 0 && skipped > 0:
            return "已清理 \(removed) 个空闲缓存播放清单，保留 \(skipped) 个正在播放的清单。"
        case (let removed, _) where removed > 0:
            return "已清理 \(removed) 个空闲缓存播放清单。"
        case (_, let skipped) where skipped > 0:
            return "当前有 \(skipped) 个缓存播放清单正在播放，已保留；没有其他空闲清单需要清理。"
        default:
            return "当前没有需要清理的空闲缓存播放清单。"
        }
    }
}
