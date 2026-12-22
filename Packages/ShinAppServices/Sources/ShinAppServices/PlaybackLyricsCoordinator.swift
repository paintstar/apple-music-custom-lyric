import Foundation
import os
import ShinAppleData
import ShinAppleKit
import ShinLyricsEngine

// MARK: - 同步显示输出

/// 同步视图的「当前显示状态」。
/// 协调器只在当前组（或用户延迟）变化时重新产出本值；UI 不逐帧刷新，
/// 时间同步绝不触碰数据库。
public struct PlaybackLyricsDisplay: Equatable, Sendable {

    /// 显示内容：与引擎三态查询一一对应，外加「无可用歌词」。
    public enum Content: Equatable, Sendable {
        /// 尚无可用歌词：未关联、文档全部未打轴、或尚未装载。空态由面板状态机呈现。
        case idle
        /// 有歌词但当前无行：首组之前、未知/无效播放时间、已到结束边界。不猜测。
        case noCurrentLine
        /// 清屏边界：定时空白组生效中（区间被该组消耗，无可见行）。
        case cleared(startMs: Int64)
        /// 当前组：同一起点的行稳定 id，按文档来源顺序。
        case current(lineIds: [UUID])
    }

    public let content: Content
    /// 当前用户延迟（整数毫秒；正数 = 延后显示，本项目 UI 约定）。
    public let userDelayMs: Int64
    /// 稳定的等待边界，不包含逐帧进度；动画位置仍由展示时钟读取。
    public let waitingInterval: LyricsWaitingInterval?

    public init(content: Content, userDelayMs: Int64, waitingInterval: LyricsWaitingInterval? = nil) {
        self.content = content
        self.userDelayMs = userDelayMs
        self.waitingInterval = waitingInterval
    }

    /// 无同步内容的初始状态。
    public static let empty = PlaybackLyricsDisplay(content: .idle, userDelayMs: 0)

    /// 当前组行 id；其余内容为 nil。
    public var currentLineIds: [UUID]? {
        if case let .current(lineIds) = content { return lineIds }
        return nil
    }
}

/// 用户发出偏移命令时的保存目标，以及错误提示所属的界面生命周期。
public struct PlaybackLyricsDelayTarget: Sendable {
    public let binding: SongBinding
    public let documentRevision: Int
    private let validity: @Sendable () -> Bool

    fileprivate init(
        binding: SongBinding, documentRevision: Int,
        isValid: @escaping @Sendable () -> Bool
    ) {
        self.binding = binding
        self.documentRevision = documentRevision
        validity = isValid
    }

    /// 错误提示是否仍属于当前界面；切歌不会取消已经提交给原绑定的保存意图。
    public func isValid() -> Bool { validity() }
}

/// 用户延迟持久化写入器。生产实现事务内检查命令目标，只修改现有绑定的
/// delay 字段，不创建绑定；测试可注入计数/门控实现。
/// 时间同步路径绝不调用本写入器。
public typealias PlaybackLyricsDelayWriter = @Sendable (
    _ target: PlaybackLyricsDelayTarget, _ delayMs: Int64
) async throws -> Void

// MARK: - 协调器

/// 播放快照 → 歌词同步显示的协调器。
///
/// 关键保证：
/// - **权威时钟**：SDK 快照位置是唯一时间真值。本类型无任何计时器/插值，
///   每个快照按快照内位置整查一次索引；暂停冻结（同位置零通知）、seek 立即
///   重算、`refresh()` 重算都是该规则的推论，不存在「从旧时间累加」的路径。
/// - **组变化去抖**：每次整查后与上次通知值比较，只有显示状态变化才回调
///   `onDisplayChange`；同组内任意多个快照零通知，绝不逐帧刷新全量状态。
/// - **切歌不闪回**：曲目身份或 trackEpoch 变化立即丢弃旧索引并清零延迟；
///   关联结果按 (track, epoch) 双重校验应用——A 的慢查询返回时已切到 B 则丢弃。
/// - **同步零写库**：时间同步路径不写数据库；唯一写路径是用户显式 `setDelay`
///   的持久化任务（链式串行执行，await 返回的 Task 可确定性等待落盘完成）。
///
/// 线程模型：与 MockPlaybackController 相同——锁内完成状态变更，
/// 锁外同步分发通知；回调内再调用本类型方法不会死锁。
public final class PlaybackLyricsCoordinator: @unchecked Sendable {

    /// 已装载的歌词：只保留索引即可（延迟重建走 withUserDelayMs，不重读文档）。
    private struct Load {
        let index: LyricsTimelineIndex
    }

    private struct State {
        /// 已见快照的曲目键（命名空间化）；nil = 尚无曲目。
        var trackKey: String?
        /// 已见快照的生命周期编号；nil = 尚未见过任何快照。
        var epoch: Int?
        /// 最近一次权威快照（重算的唯一时间来源）。
        var lastSnapshot: PlaybackSnapshot?
        /// 当前用户延迟（正数 = 延后）；曲目切换时清零，装载关联时按绑定恢复。
        var userDelayMs: Int64 = 0
        var load: Load?
        /// 装载时的可靠绑定与文档版本；不随偏移调整变化。
        var delayBinding: SongBinding?
        var documentRevision: Int?
        /// 本地偏移命令及最新保存完成时推进；关联查询用它识别旧偏移样本。
        var delaySequence: UInt64 = 0
        var delayPersistencePending = false
        /// 换曲、换文档或关联变化后，原命令的错误提示不再属于当前界面。
        var lyricsGeneration: UInt64 = 0
        var lastNotified = PlaybackLyricsDisplay.empty
        /// 延迟持久化任务链尾部；新写入等它完成后再执行，保证按调用序落盘。
        var persistTask: Task<Void, Never>?
    }

    private struct MutationOutcome {
        var display = PlaybackLyricsDisplay.empty
        var changed = false
        static let unchanged = MutationOutcome()
    }

    private let onDisplayChange: @Sendable (PlaybackLyricsDisplay) -> Void
    private let onDelayPersistError: @Sendable (Error, PlaybackLyricsDelayTarget) -> Void
    private let delayWriter: PlaybackLyricsDelayWriter
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Parameters:
    ///   - onDisplayChange: 显示状态变化回调（仅变化时调用；调用线程 = 触发线程，
    ///     宿主自行桥接主线程）。
    ///   - onDelayPersistError: 延迟持久化失败回调（原始错误与命令目标）；宿主异步
    ///     呈现前须再次检查目标有效性，防止旧错误覆盖新歌曲状态。
    ///   - delayWriter: 延迟持久化写入器；生产用 `standardDelayWriter(store:)`。
    public init(
        onDisplayChange: @escaping @Sendable (PlaybackLyricsDisplay) -> Void,
        onDelayPersistError: @escaping @Sendable (Error, PlaybackLyricsDelayTarget) -> Void = { _, _ in },
        delayWriter: @escaping PlaybackLyricsDelayWriter = { _, _ in }
    ) {
        self.onDisplayChange = onDisplayChange
        self.onDelayPersistError = onDelayPersistError
        self.delayWriter = delayWriter
    }

    /// 生产装配：事务内重验命令捕获的绑定与文档版本，仅更新偏移。
    /// 关联已变化或不存在时明确报告冲突，不覆盖新关联或恢复已解除的绑定。
    public static func standardDelayWriter(store: GRDBLyricsStore) -> PlaybackLyricsDelayWriter {
        { target, delayMs in
            try await store.updateBindingDelay(
                delayMs, expectedBinding: target.binding,
                documentRevision: target.documentRevision
            )
        }
    }

    // MARK: - 输入

    /// 输入一个权威播放快照（App 从 PlaybackController 订阅转发）。
    /// 曲目键（trackRef/目录身份 → trackKey）或 trackEpoch 变化时立即丢弃
    /// 旧歌词并清零延迟，等待新关联结果。
    public func update(snapshot: PlaybackSnapshot) {
        let outcome = state.withLock { s -> MutationOutcome in
            if snapshot.trackKey != s.trackKey || snapshot.trackEpoch != s.epoch {
                s.trackKey = snapshot.trackKey
                s.epoch = snapshot.trackEpoch
                s.load = nil
                s.userDelayMs = 0
                s.delayBinding = nil
                s.documentRevision = nil
                s.delayPersistencePending = false
                s.lyricsGeneration &+= 1
            }
            s.lastSnapshot = snapshot
            return Self.recompute(&s)
        }
        notify(outcome)
    }

    /// 应用宿主经 `LyricsAssociationService` 查得的关联结果。
    ///
    /// 过期结果（trackKey 或 epoch 与当前快照不一致）被丢弃，绝不覆盖新曲目。
    /// `document == nil` 或文档没有任何打轴行 → 无同步内容（idle）。
    /// 宿主须提供与本文档和曲目匹配的 binding，才允许偏移持久化。
    public func applyLyrics(
        trackKey: String?,
        trackEpoch: Int,
        document: LyricDocument?,
        userDelayMs: Int64,
        binding: SongBinding? = nil,
        expectedDelaySequence: UInt64? = nil
    ) {
        let outcome: MutationOutcome = state.withLock { s in
            guard trackKey == s.trackKey, trackEpoch == s.epoch else { return .unchanged }
            var delayBinding: SongBinding?
            var documentRevision: Int?
            if let document, document.lines.contains(where: { $0.startMs != nil }) {
                if var binding, binding.trackKey == trackKey, binding.lyricDocumentId == document.id {
                    // 偏移命令互相采用最后写胜出，不能把自身前一次写入当作换绑。
                    binding.userDelayMs = 0
                    delayBinding = binding
                    documentRevision = document.revision
                }
                let sameTarget = delayBinding != nil && s.delayBinding == delayBinding
                    && s.documentRevision == documentRevision
                let queryIsStale = expectedDelaySequence.map { $0 != s.delaySequence } ?? false
                let effectiveDelay = sameTarget && (queryIsStale || s.delayPersistencePending)
                    ? s.userDelayMs : userDelayMs
                s.userDelayMs = effectiveDelay
                s.load = Load(index: LyricsTimelineIndex(document: document, userDelayMs: effectiveDelay))
            } else {
                s.userDelayMs = 0
                s.load = nil
            }
            if s.delayBinding != delayBinding || s.documentRevision != documentRevision {
                s.lyricsGeneration &+= 1
                s.delayPersistencePending = false
            }
            s.delayBinding = delayBinding
            s.documentRevision = documentRevision
            return Self.recompute(&s)
        }
        notify(outcome)
    }

    /// 调整用户延迟（正数 = 延后显示）。立即重建索引并按最近快照重算
    /// （`withUserDelayMs` 只换算查询坐标，绝不烘焙进行时间）；
    /// 持久化经链式串行任务异步执行，按调用顺序落盘。
    ///
    /// 持久化规则：
    /// - **最后写胜出（last-write-wins）**：连续多次调整按调用序串行落盘，
    ///   最后一次调整的值是最终持久值；中间值不参与合并；
    /// - **无自动重试**：写入失败只经 `onDelayPersistError` 上报一次，
    ///   绝不自动循环重试；用户下一次调整即一次全新的写入尝试。
    /// - Returns: 持久化任务（等待即包含此前排队的全部写入）；测试可 await。
    @discardableResult
    public func setDelay(_ newDelayMs: Int64) -> Task<Void, Never> {
        let (task, outcome) = state.withLock { s -> (Task<Void, Never>, MutationOutcome) in
            s.userDelayMs = newDelayMs
            if let load = s.load {
                s.load = Load(index: load.index.withUserDelayMs(newDelayMs))
            }
            s.delaySequence &+= 1
            let capturedDelaySequence = s.delaySequence
            let capturedGeneration = s.lyricsGeneration
            let target = s.delayBinding.flatMap { binding in
                s.documentRevision.map { revision in
                    PlaybackLyricsDelayTarget(
                        binding: binding, documentRevision: revision,
                        isValid: { [weak self] in
                            self?.state.withLock { $0.lyricsGeneration == capturedGeneration } ?? false
                        }
                    )
                }
            }
            let writer = delayWriter
            let reportError = onDelayPersistError
            let previous = s.persistTask
            s.delayPersistencePending = target != nil
            let persist = Task<Void, Never> { [weak self] in
                await previous?.value
                guard let target else { return }
                do {
                    try await writer(target, newDelayMs)
                } catch {
                    if target.isValid() { reportError(error, target) }
                }
                self?.state.withLock { current in
                    guard current.lyricsGeneration == capturedGeneration,
                          current.delaySequence == capturedDelaySequence else { return }
                    current.delayPersistencePending = false
                    current.delaySequence &+= 1
                }
            }
            s.persistTask = persist
            return (persist, Self.recompute(&s))
        }
        notify(outcome)
        return task
    }

    /// 前台恢复等外部触发的重算入口：按最近一次权威快照重新整查。
    /// 本类型从不用计时器累加，重算即从真实位置重新出发；显示未变化时零通知。
    public func refresh() {
        let outcome = state.withLock { s in Self.recompute(&s) }
        notify(outcome)
    }

    // MARK: - 查询

    /// 当前显示状态（初始化/重建面板时拉取一次；此后以 onDisplayChange 推送为准）。
    public func currentDisplay() -> PlaybackLyricsDisplay {
        state.withLock { $0.lastNotified }
    }

    /// 关联查询启动前捕获，应用时传回；避免迟到的数据库偏移覆盖本地命令。
    public func currentDelaySequence() -> UInt64 {
        state.withLock { $0.delaySequence }
    }

    /// 重新装载关联前等待已经提交的保存链；只延后歌词查询，不阻塞播放快照。
    public func waitForPendingDelayWrites() async {
        let pending = state.withLock { $0.persistTask }
        await pending?.value
    }

    /// 点击歌词行 → 应请求的播放位置：引擎按偏移公式反算 effectiveStartMs，
    /// 并按 [0, durationMs]（时长已知时）裁剪，负值裁到 0。
    /// 无歌词 / 未知行 id / 未打轴行 → nil（调用方不发起跳转）。
    public func seekPositionMs(forLineId id: UUID) -> Int64? {
        state.withLock { s -> Int64? in
            guard let load = s.load else { return nil }
            return load.index.seekPositionMs(forLineId: id, durationMs: s.lastSnapshot?.durationMs)
        }
    }

    /// 查询单句或 AB 句段在当前偏移下的生效播放区间 `[startMs, endMs)`。
    /// 按当前已装载索引与最近快照时长实时计算，不写入数据库；
    /// 无歌词、任一行未打轴/未知、顺序倒置、或末句缺少已知时长边界时返回 nil。
    public func playbackSegment(
        fromLineId startLineId: UUID,
        toLineId endLineId: UUID
    ) -> LyricsPlaybackSegment? {
        state.withLock { s -> LyricsPlaybackSegment? in
            guard let load = s.load else { return nil }
            return load.index.playbackSegment(
                fromLineId: startLineId,
                toLineId: endLineId,
                durationMs: s.lastSnapshot?.durationMs
            )
        }
    }

    /// 按传入插值播放位置只读查询应展示的行与等待区间（供悬浮歌词窗等展示层复用）。
    /// 直接复用锁内已装载的 `load.index`（零新建索引、零读库），不改变协调器通知状态；
    /// 无已装载索引时返回 `.empty`。
    public func display(
        atPlaybackMs playbackMs: Int64?,
        durationMs: Int64?
    ) -> PlaybackLyricsDisplay {
        state.withLock { s in
            guard let load = s.load else { return .empty }
            return Self.makeDisplay(
                index: load.index,
                userDelayMs: s.userDelayMs,
                playbackMs: playbackMs,
                durationMs: durationMs
            )
        }
    }

    /// 按传入播放位置只读查询主歌词面板的前瞻呈现状态（直接复用已装载索引，零新建索引/零读库）。
    /// 不改变协调器通知状态；无已装载索引时返回 nil。
    public func scrollPresentation(
        atPlaybackMs playbackMs: Int64?,
        durationMs: Int64?,
        scrollLookaheadMs: Int64 = LyricsTimelineIndex.defaultScrollLookaheadMs,
        advanceShortGapToNext: Bool = true
    ) -> LyricsScrollPresentation? {
        state.withLock { s in
            s.load?.index.scrollPresentation(
                playbackMs: playbackMs,
                durationMs: durationMs,
                scrollLookaheadMs: scrollLookaheadMs,
                advanceShortGapToNext: advanceShortGapToNext
            )
        }
    }

    /// 按传入播放位置只读查询指定行的逐字进度（直接复用已装载索引，零新建索引/零读库）。
    /// 无已装载索引、行不存在、无逐字时间片、`playbackMs` 为 nil 或负数时返回 nil。
    public func wordProgresses(
        forLineId id: UUID,
        atPlaybackMs playbackMs: Int64?
    ) -> [LyricsWordProgress]? {
        state.withLock { s in
            s.load?.index.wordProgresses(forLineId: id, playbackMs: playbackMs)
        }
    }

    /// 当前已装载歌词是否包含任意逐字时间片；无已装载索引返回 false。
    public func hasAnyWordSpans() -> Bool {
        state.withLock { $0.load?.index.hasAnyWordSpans ?? false }
    }

    /// 指定行是否包含逐字时间片；无已装载索引或行不存在返回 false。
    public func hasWordSpans(forLineId id: UUID) -> Bool {
        state.withLock { $0.load?.index.hasWordSpans(forLineId: id) ?? false }
    }

    // MARK: - 内部（recompute 为静态纯函数：要求调用方持有锁）

    /// 整查索引并与上次通知比较；只有显示状态变化才标记 changed（组变化去抖）。
    private static func recompute(_ s: inout State) -> MutationOutcome {
        let display: PlaybackLyricsDisplay
        if let load = s.load {
            display = makeDisplay(
                index: load.index,
                userDelayMs: s.userDelayMs,
                playbackMs: s.lastSnapshot?.positionMs,
                durationMs: s.lastSnapshot?.durationMs
            )
        } else {
            display = PlaybackLyricsDisplay(
                content: .idle, userDelayMs: s.userDelayMs, waitingInterval: nil
            )
        }
        guard display != s.lastNotified else { return .unchanged }
        s.lastNotified = display
        return MutationOutcome(display: display, changed: true)
    }

    private static func makeDisplay(
        index: LyricsTimelineIndex,
        userDelayMs: Int64,
        playbackMs: Int64?,
        durationMs: Int64?
    ) -> PlaybackLyricsDisplay {
        let waitingInterval = index.waitingInterval(
            playbackMs: playbackMs,
            durationMs: durationMs
        )
        let content: PlaybackLyricsDisplay.Content
        switch index.query(playbackMs: playbackMs, durationMs: durationMs) {
        case .noCurrentLine:
            content = .noCurrentLine
        case let .cleared(boundary):
            content = .cleared(startMs: boundary.startMs)
        case let .current(lines):
            content = .current(lineIds: lines.map(\.id))
        }
        return PlaybackLyricsDisplay(
            content: content,
            userDelayMs: userDelayMs,
            waitingInterval: waitingInterval
        )
    }

    private func notify(_ outcome: MutationOutcome) {
        guard outcome.changed else { return }
        onDisplayChange(outcome.display)
    }
}
