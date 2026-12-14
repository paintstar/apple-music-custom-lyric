import Foundation
import ShinAppleData
import ShinAppleKit
import ShinAppServices

// Apple Music 自定义歌词同步宿主桥接：装配同步服务、提供单曲/文档/批量同步与保存后自动同步入口。

@MainActor
extension AppModel {
    /// 当前是否可将正在展示的本地歌词同步至 Apple Music 自定义歌词。
    var canSyncCurrentLyricsToAppleMusic: Bool {
        guard !isSwitchingStorage,
              !isTerminating,
              controller is any MusicLibraryBrowsing,
              !appleMusicLyricsSync.isBusy,
              let panel = lyricsPanel,
              panel.currentDocumentId != nil,
              !panel.isAutoScrollSuspended,
              let trackKey = currentTrackKey,
              panel.displayedTrackKey == trackKey,
              panel.displayedTrackEpoch == snapshot.trackEpoch,
              SongBinding.parsePersistentID(from: trackKey) != nil else {
            return false
        }
        return true
    }

    /// 当前是否允许从本地歌词库发起批量或单文档同步到「音乐」。
    var canBatchSyncLyricsToAppleMusic: Bool {
        !isSwitchingStorage
            && !isTerminating
            && lyricsStore != nil
            && (controller is any MusicLibraryBrowsing)
    }

    /// 随本地歌词库初始化或切换重新配置同步服务。
    func configureAppleMusicLyricsSync(store: GRDBLyricsStore?) {
        appleMusicLyricsSync.configure(
            store: store,
            writer: controller as? any MusicLibraryBrowsing
        )
    }

    /// 手动将当前播放/展示曲目的本地歌词写入 Apple Music 自定义歌词。
    func syncCurrentLyricsToAppleMusic() {
        guard canSyncCurrentLyricsToAppleMusic,
              let panel = lyricsPanel,
              let documentId = panel.currentDocumentId,
              let trackKey = panel.displayedTrackKey else {
            return
        }
        appleMusicLyricsSync.syncManually(
            documentId: documentId,
            preferredTrackKey: trackKey
        )
    }

    /// 手动将指定本地歌词文档同步到关联曲目（可选限定某一首曲目）。
    func syncDocumentToAppleMusic(documentId: UUID, preferredTrackKey: String? = nil) {
        guard !isSwitchingStorage, !isTerminating, !appleMusicLyricsSync.isBusy else { return }
        appleMusicLyricsSync.syncManually(
            documentId: documentId,
            preferredTrackKey: preferredTrackKey
        )
    }

    /// 打开全库批量同步到 Apple Music 自定义歌词弹窗。
    func openBatchAppleMusicLyricsSync() {
        guard canBatchSyncLyricsToAppleMusic else { return }
        appleMusicLyricsSync.openBatchSheet()
    }

    /// 保存或导入歌词成功后，按设置触发静默自动同步（默认关闭，绝不覆盖已有内容）。
    func triggerAutoSyncToAppleMusicIfEnabled(documentId: UUID, preferredTrackKey: String? = nil) {
        guard !isSwitchingStorage, !isTerminating else { return }
        appleMusicLyricsSync.triggerAutoSyncIfEnabled(
            documentId: documentId,
            preferredTrackKey: preferredTrackKey
        )
    }
}
