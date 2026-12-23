import AppKit
import ShinAppleData
import SwiftUI

/// 设置页「本地数据」分类内容：保存位置切换、资料库与播放缓存位置、本地歌词资源管理与备份导出引导。
struct SettingsDataSectionView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var isResourceManagementPresented: Bool
    /// 待确认切换的目标目录（NSOpenPanel 结果；nil = 无待确认操作）。
    @State private var pendingSwitchDirectory: URL?
    @State private var isRestoreDefaultConfirmVisible = false
    @State private var pendingAICacheStore: GRDBLyricsStore?
    @State private var isClearingAICache = false
    @State private var aiCacheMessage: String?

    private static let storageSwitchExplanation =
        "目标位置没有歌词库时会复制当前资料。已有歌词库时会直接打开该库，两个库各自保留。"
        + "切换立即生效，原位置的数据保留。打开的导入和编辑窗口会关闭，未保存的内容将丢失。"

    var body: some View {
        let usesCustomLocation = !model.isMock && LyricsDatabase.storedOverrideDirectory() != nil
        SettingsSectionCard(title: "本地数据") {
            VStack(alignment: .leading, spacing: 12) {
                SettingsDataItemRow("保存位置", symbol: "folder") {
                    storageLocationDetails(usesCustomLocation: usesCustomLocation)
                } actions: {
                    if !model.isMock {
                        storageLocationControls(usesCustomLocation: usesCustomLocation)
                    }
                }
                Divider()
                SettingsLibraryCacheRow(cacheStorage: model.libraryCacheStorage)
                Divider()
                SettingsDataItemRow("本地歌词资源", symbol: "tray.full") {
                    Text("查看或清理本机保存的歌词与译文。")
                } actions: {
                    Button("管理资源…") { isResourceManagementPresented = true }
                        .disabled(model.library == nil || model.isSwitchingStorage)
                }
                Divider()
                SettingsDataItemRow("AI 缓存", symbol: "externaldrive") {
                    Text("当前歌词库的 AI 生成结果最多保留 7 天。")
                    if let aiCacheMessage {
                        Text(aiCacheMessage)
                    }
                } actions: {
                    Button(isClearingAICache ? "正在清空…" : "清空 AI 缓存…") {
                        pendingAICacheStore = model.lyricsStore
                    }
                    .disabled(model.lyricsStore == nil || model.isSwitchingStorage || isClearingAICache)
                }
                Divider()
                SettingsDataItemRow("备份与导出", symbol: "archivebox") {
                    Text("导入或导出完整 JSON 备份，也可导出 LRC 歌词。")
                } actions: {
                    Button("打开学习歌曲") {
                        NotificationCenter.default.post(name: .shinSelectLibraryPage, object: nil)
                    }
                }
            }
            Text("学习资料与备份都保存在本机。卸载 App 后，数据文件仍保留。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
        .alert("切换保存位置", isPresented: Binding(
            get: { pendingSwitchDirectory != nil },
            set: { if !$0 { pendingSwitchDirectory = nil } }
        )) {
            Button("切换", role: .destructive) {
                let target = pendingSwitchDirectory
                pendingSwitchDirectory = nil
                guard let target else { return }
                Task { await model.switchLyricsStorage(to: target) }
            }
            Button("取消", role: .cancel) {
                pendingSwitchDirectory = nil
            }
        } message: {
            Text(Self.storageSwitchExplanation)
        }
        .alert("恢复默认位置", isPresented: $isRestoreDefaultConfirmVisible) {
            Button("恢复", role: .destructive) {
                Task { await model.switchLyricsStorage(to: nil) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(Self.storageSwitchExplanation)
        }
        .alert("清空 AI 缓存", isPresented: Binding(
            get: { pendingAICacheStore != nil },
            set: { if !$0 { pendingAICacheStore = nil } }
        ), presenting: pendingAICacheStore) { store in
            Button("清空", role: .destructive) {
                Task { await clearAICache(in: store) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("清除当前歌词库中可复用的 AI 结果。已保存的注音、译文和笔记会保留。")
        }
        .onChange(of: model.lyricsStore.map(ObjectIdentifier.init)) { _, _ in
            pendingAICacheStore = nil
            aiCacheMessage = nil
        }
    }

    private func clearAICache(in store: GRDBLyricsStore) async {
        guard model.lyricsStore === store, !model.isSwitchingStorage, !isClearingAICache else { return }
        isClearingAICache = true
        aiCacheMessage = nil
        defer { isClearingAICache = false }

        let message: String
        do {
            try await store.clearAIStudyCache()
            message = "已清空当前歌词库的 AI 缓存。"
        } catch {
            message = "暂时无法清空 AI 缓存，请重试。"
        }
        guard model.lyricsStore === store else { return }
        aiCacheMessage = message
    }

    private func storageLocationControls(usesCustomLocation: Bool) -> some View {
        HStack(spacing: 8) {
            Button("更改位置…", action: chooseStorageDirectory)
                .help("选择要使用的歌词库文件夹")
            if usesCustomLocation {
                Button("恢复默认位置") { isRestoreDefaultConfirmVisible = true }
            }
        }
        .disabled(model.isSwitchingStorage || isClearingAICache || model.library?.isDeletingResources == true)
    }

    @ViewBuilder
    private func storageLocationDetails(usesCustomLocation: Bool) -> some View {
        if let directory = model.lyricsDatabaseDirectory {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.isMock ? "模拟模式 · 临时目录" : usesCustomLocation ? "自定义位置" : "默认位置")
                Text((directory.path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .help(directory.path)
                    .contextMenu {
                        Button("复制完整路径") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(directory.path, forType: .string)
                        }
                    }
            }
        } else {
            Text(model.lyricsDatabaseNote)
                .textSelection(.enabled)
        }
        if !model.isMock {
            if model.isSwitchingStorage {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在切换保存位置……")
                }
            }
            if let message = model.storageSwitchMessage {
                Text(message)
                    .textSelection(.enabled)
            }
        }
    }

    /// 打开系统目录选择面板（AppKit NSOpenPanel；项目允许局部增强）。
    private func chooseStorageDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择歌词数据库的保存文件夹"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pendingSwitchDirectory = url
    }
}

/// 资料库与播放缓存位置行：与「保存位置」一致的透明路径展示、迁移与清空控制。
private struct SettingsLibraryCacheRow: View {
    @ObservedObject var cacheStorage: LibraryCacheStorageModel
    @State private var pendingCacheDirectory: URL?
    @State private var isRestoreDefaultConfirmVisible = false
    @State private var isClearCacheConfirmVisible = false

    private static let fileNote =
        "此目录保存 library-cache.json（资料库歌单与曲目增量缓存）与 playback-contexts.json（播放清单复用索引），"
        + "重启后自动保留，仅存本机不上传。"

    var body: some View {
        SettingsDataItemRow("资料库与播放缓存", symbol: "folder.badge.gearshape") {
            cacheDetails
        } actions: {
            cacheControls
        }
        .alert("切换缓存位置", isPresented: Binding(
            get: { pendingCacheDirectory != nil },
            set: { if !$0 { pendingCacheDirectory = nil } }
        )) {
            Button("切换", role: .destructive) {
                let target = pendingCacheDirectory
                pendingCacheDirectory = nil
                guard let target else { return }
                Task { await cacheStorage.switchDirectory(to: target) }
            }
            Button("取消", role: .cancel) { pendingCacheDirectory = nil }
        } message: {
            Text("切换后会将已有的 library-cache.json 与 playback-contexts.json 迁移至所选文件夹，不会影响本地歌词库与生词本。")
        }
        .alert("恢复默认缓存位置", isPresented: $isRestoreDefaultConfirmVisible) {
            Button("恢复", role: .destructive) {
                Task { await cacheStorage.switchDirectory(to: nil) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("恢复默认后会将已有缓存文件迁移回默认缓存目录，不会影响本地歌词库与生词本。")
        }
        .alert("清空本地资料库缓存", isPresented: $isClearCacheConfirmVisible) {
            Button("清空", role: .destructive) {
                Task { await cacheStorage.clearLocalCache() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清空本机资料库缓存文件（library-cache.json）并重新从「音乐」App 同步，不影响本地歌词库、译文、笔记与生词本。")
        }
    }

    private var cacheControls: some View {
        HStack(spacing: 8) {
            if !cacheStorage.isMock {
                Button("更改位置…", action: chooseCacheDirectory)
                    .help("选择资料库与播放缓存的保存文件夹")
            }
            if cacheStorage.directory != nil {
                Button("在访达中显示") { cacheStorage.revealInFinder() }
            }
            if !cacheStorage.isMock, cacheStorage.usesCustomLocation {
                Button("恢复默认位置") { isRestoreDefaultConfirmVisible = true }
            }
            Button(cacheStorage.isClearingLocalCache ? "正在清空…" : "清空缓存") {
                isClearCacheConfirmVisible = true
            }
            .disabled(cacheStorage.directory == nil)
        }
        .disabled(cacheStorage.isSwitchingLocation || cacheStorage.isClearingLocalCache)
    }

    @ViewBuilder
    private var cacheDetails: some View {
        if let directory = cacheStorage.directory {
            VStack(alignment: .leading, spacing: 3) {
                Text(
                    cacheStorage.isMock
                        ? "模拟模式 · 临时目录"
                        : cacheStorage.usesCustomLocation ? "自定义位置" : "默认位置"
                )
                Text((directory.path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .help(directory.path)
                    .contextMenu {
                        Button("复制完整路径") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(directory.path, forType: .string)
                        }
                    }
            }
        } else {
            Text(cacheStorage.statusMessage ?? "当前缓存目录不可用，请更改位置或恢复默认位置。")
                .textSelection(.enabled)
        }
        if cacheStorage.isSwitchingLocation {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在切换缓存位置……")
            }
        }
        if cacheStorage.isClearingLocalCache {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在清空本地资料库缓存……")
            }
        }
        if cacheStorage.directory != nil, let message = cacheStorage.statusMessage {
            Text(message)
                .textSelection(.enabled)
        }
        Text(Self.fileNote)
    }

    private func chooseCacheDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择资料库与播放缓存的保存文件夹"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pendingCacheDirectory = url
    }
}

private struct SettingsDataItemRow<Details: View, Actions: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let details: () -> Details
    @ViewBuilder let actions: () -> Actions

    init(
        _ title: String,
        symbol: String,
        @ViewBuilder details: @escaping () -> Details,
        @ViewBuilder actions: @escaping () -> Actions
    ) {
        self.title = title
        self.symbol = symbol
        self.details = details
        self.actions = actions
    }

    var body: some View {
        let heading = Text(title).font(.callout.weight(.semibold))
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .padding(.top, 3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        heading
                        Spacer(minLength: 0)
                        actions().fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        heading
                        actions()
                    }
                }
                details()
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
