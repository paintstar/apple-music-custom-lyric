// domain/music：播放控制器契约。
// 项目契约，非 SDK 方法清单。实现方（MockPlaybackController、
// ShinMusicScript 的 MusicScriptPlaybackController）负责把各自的
// 官方能力映射到这些方法；接口形态与任何 SDK 的同名方法无关。

/// 订阅句柄：必须可取消；取消后不再收到任何通知。
/// 界面挂载/卸载、切歌、关闭页面都必须清理句柄。
public protocol PlaybackSubscriptionHandle: AnyObject, Sendable {
    func cancel()
}

/// 原声例句播放结果。替换已有队列须先由用户确认。
public enum VocabularyPlaybackResult: Equatable, Sendable {
    case played
    case queueProtected
    case targetNotReady
}

/// 播放控制器契约。
///
/// - `snapshot()` 是同步读取的权威状态。
/// - `subscribe` 返回可取消句柄；重复订阅互不影响；`dispose()` 后全部失效。
/// - 所有命令（play/pause/…）只表示“请求”，不得立即冒充 SDK 已成功；
///   结果以随后的快照通知为准。
/// - 目录身份队列（`setQueue`）保留用于 Mock；脚本适配器不把目录 ID
///   当作本机 persistent ID，明确返回不支持。真实点播使用 `playTrackRef`。
/// - 继承 Sendable：实现方须保证跨隔离访问安全
///   （现有两实现均为 @unchecked Sendable，串行使用约定见各自类型注释）；
///   UI 层在 @MainActor 上通过非隔离异步方法调用接收方时不需要跨隔离发送。
public protocol PlaybackController: AnyObject, Sendable {
    /// 当前播放快照。
    func snapshot() -> PlaybackSnapshot

    /// 订阅快照变化。返回可取消句柄。
    @discardableResult
    func subscribe(_ handler: @escaping @Sendable (PlaybackSnapshot) -> Void) -> PlaybackSubscriptionHandle

    /// 设置播放队列并从 `startAt` 对应项目开始装载（nil 表示从头开始）。
    /// 项目契约，非 SDK 方法清单。
    func setQueue(_ items: [CatalogIdentity], startAt: CatalogIdentity?) async throws

    func play() async throws
    func pause() async throws
    func stop() async throws

    /// 跳转到指定位置（整数毫秒）。越界值由实现裁剪到合法时长范围。
    func seek(positionMs: Int64) async throws

    /// 跳转只对指定曲目有效。曲目生命周期已变化时取消命令。
    func seek(positionMs: Int64, expected: PlaybackSnapshot) async throws

    func next() async throws
    func previous() async throws

    /// 释放全部监听与内部任务；调用后控制器不再发出任何通知。
    func dispose()

    /// 退出清理：真实适配器先停止 Music 播放，只删除重新验证属于本应用且未修改的临时清单。
    /// 可以在 dispose() 后调用；失败保留本机记录，以便下次重试。
    func cleanupManagedPlaylistsOnQuit() async throws

    /// 通过项目内 trackRef 点播歌曲：
    /// （`music-script:persistent:<persistentID>`）在音乐库定位曲目并从其
    /// 开始播放。这是「从学习列表点播」的预留能力；默认实现如实抛
    /// trackUnavailable（不具备该能力的适配器不假装成功）。
    /// 命令发出不冒充成功，结果以随后的快照为准。
    func playTrackRef(_ trackRef: String) async throws

    /// 播放已定位的例句。实现须在操作前确认曲目，避免用旧快照替当前队列做决定。
    func playVocabularyExample(
        trackKey: String, positionMs: Int64?
    ) async throws -> VocabularyPlaybackResult

    /// 用户已确认中断快照所示的播放上下文。上下文变化时返回 `.queueProtected`。
    func playVocabularyExample(
        trackKey: String, positionMs: Int64?, replacingQueueFor expected: PlaybackSnapshot
    ) async throws -> VocabularyPlaybackResult

    /// 捕获当前播放上下文作为例句返程书签；未处于有效播放/暂停态或无可靠来源时返回 nil。
    func captureVocabularyReturnContext() async throws -> VocabularyPlaybackReturnContext?

    /// 依据返程书签恢复原队列、曲目、进度与播放选项；来源或曲目已不可用时返回 false。
    func restoreVocabularyReturnContext(_ context: VocabularyPlaybackReturnContext) async throws -> Bool

    /// 固定正在等待返程恢复的托管播放清单 ID，防止中途被清理任务移除；传 nil 解除固定。
    func setPinnedManagedPlaylistID(_ playlistID: String?)
}

/// 可选能力的默认实现，供未提供对应功能的适配器使用。
public extension PlaybackController {
    /// 同步检查后委托给旧实现；若实现会排队，须在执行时重新验证曲目。
    func seek(positionMs: Int64, expected: PlaybackSnapshot) async throws {
        try Task.checkCancellation()
        let current = snapshot()
        guard let trackKey = expected.trackKey, current.trackKey == trackKey,
              current.sessionEpoch == expected.sessionEpoch, current.trackEpoch == expected.trackEpoch else {
            throw CancellationError()
        }
        try await seek(positionMs: positionMs)
    }

    func stop() async throws {
        throw PlaybackError.unknown("playback:commandUnsupported:stop")
    }

    /// 无 Music 临时清单的适配器无需操作官方播放器。
    func cleanupManagedPlaylistsOnQuit() async throws {}

    func playTrackRef(_ trackRef: String) async throws {
        throw PlaybackError.trackUnavailable
    }

    func playVocabularyExample(
        trackKey: String, positionMs: Int64?
    ) async throws -> VocabularyPlaybackResult {
        throw PlaybackError.trackUnavailable
    }

    func playVocabularyExample(
        trackKey: String, positionMs: Int64?, replacingQueueFor expected: PlaybackSnapshot
    ) async throws -> VocabularyPlaybackResult {
        .queueProtected
    }

    func captureVocabularyReturnContext() async throws -> VocabularyPlaybackReturnContext? {
        nil
    }

    func restoreVocabularyReturnContext(_ context: VocabularyPlaybackReturnContext) async throws -> Bool {
        false
    }

    func setPinnedManagedPlaylistID(_ playlistID: String?) {}
}
