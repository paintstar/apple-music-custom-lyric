import Foundation
import ShinAppleKit
import ShinAppServices
import ShinLyricsEngine

/// 桌面悬浮歌词的同步帧计算与轻量按需边界唤醒调度器（与主歌词面板浏览状态、可见性与编辑挂起完全隔离）。
///
/// - 播放态无论是否为逐字歌词、是否开启逐字高亮或减少动态效果，均使用插值位置与
///   `scrollPresentation(..., scrollLookaheadMs: 0, advanceShortGapToNext: true)` 解析展示内容；
/// - 未运行 60/120Hz `TimelineView` 动画时（普通 LRC、关闭逐字、减少动态效果或逐字静止等待期），
///   挂起单个去重的 `Task.sleep`（`8...1_000ms`），逐字模式对 `< 3 秒` 短换气 `upcomingActiveStartMs`
///   提前 `150ms` 预唤醒，其余按 `nextTransitionMs` 精确切行；
/// - 维护当前曲目/文档/偏移身份下的最近有效播放位置，遇短暂 `isStale` 时原位冻结不回跳。
@MainActor
final class FloatingLyricsSyncDriver: ObservableObject {
    struct ScheduleIdentity: Equatable {
        let trackEpoch: Int
        let trackKey: String
        let documentId: UUID
        let userDelayMs: Int64
    }

    struct WakePlan: Equatable {
        let targetPlaybackMs: Int64
        let waitMs: Int64
        let isKaraokePreWake: Bool
    }

    struct AnimationCheckInput {
        let snapshot: PlaybackSnapshot
        let isPendingSeek: Bool
        let panel: LyricsPanelModel
        let coordinator: PlaybackLyricsCoordinator?
        let estimate: PlaybackEstimate
        let karaokeHighlightEnabled: Bool
        let reduceMotion: Bool
        let isScreenSleeping: Bool
        let clockReportedStale: Bool
    }

    struct FrameInput {
        let snapshot: PlaybackSnapshot
        let isPendingSeek: Bool
        let panel: LyricsPanelModel
        let coordinator: PlaybackLyricsCoordinator?
        let rawEstimate: PlaybackEstimate
        let preciseNowMs: Double
        let showsTranslations: Bool
        let showsPronunciations: Bool
        let karaokeHighlightEnabled: Bool
        let reduceMotion: Bool
        let isScreenSleeping: Bool
        let isAnimatingTimeline: Bool
        let clockReportedStale: Bool
    }

    struct FrameOutput {
        let presentation: FloatingLyricsPresentation
        let playbackMs: Int64?
        let shouldReportStale: Bool
        let shouldClearStale: Bool
    }

    private struct ScheduledWake {
        let identity: ScheduleIdentity
        let targetPlaybackMs: Int64
        let isKaraokePreWake: Bool
        let deadlineMonotonicMs: Int64
    }

    static let karaokePreWakeLeadMs: Int64 = 150
    static let minimumScheduleDelayMs: Int64 = 8
    static let maximumScheduleDelayMs: Int64 = 1_000
    private static let deduplicationToleranceMs: Int64 = 16

    @Published private(set) var boundaryWakeToken: UInt64 = 0
    @Published private(set) var isWaveSettled = false

    private let monotonicNowMs: @MainActor () -> Int64
    private let sleeper: @MainActor (Int64) async throws -> Void
    private var wakeTask: Task<Void, Never>?
    private var wakeGeneration: UInt64 = 0
    private var scheduledWake: ScheduledWake?
    private var settleGeneration: UInt64 = 0
    private var frozenIdentity: ScheduleIdentity?
    private var frozenPlaybackPositionMs: Int64?
    private weak var activeCursorGuard: FloatingKaraokeCursorGuard?
    private var activeDriverId: UUID?

    init(
        monotonicNowMs: @escaping @MainActor () -> Int64 = { AppModel.monotonicNowMs() },
        sleeper: @escaping @MainActor (Int64) async throws -> Void = { ms in
            try await Task.sleep(for: .milliseconds(ms))
        }
    ) {
        self.monotonicNowMs = monotonicNowMs
        self.sleeper = sleeper
    }

    var hasScheduledWake: Bool { wakeTask != nil }
    var scheduledTargetPlaybackMs: Int64? { scheduledWake?.targetPlaybackMs }

    func recordValidPlaybackMs(_ playbackMs: Int64, identity: ScheduleIdentity) {
        frozenIdentity = identity
        frozenPlaybackPositionMs = playbackMs
    }

    func frozenPlaybackMs(for identity: ScheduleIdentity) -> Int64? {
        frozenIdentity == identity ? frozenPlaybackPositionMs : nil
    }

    func clearFrozenPlaybackMs() {
        frozenIdentity = nil
        frozenPlaybackPositionMs = nil
    }

    /// 播放态静止等待期间按需挂起或去重复用单个边界唤醒任务。
    func scheduleBoundaryWakeIfNeeded(
        presentation: LyricsScrollPresentation?,
        currentClockMs: Int64?,
        identity: ScheduleIdentity,
        canPreWakeKaraoke: Bool,
        holdRemainingMs: Int64 = 0
    ) {
        guard let plan = Self.makeWakePlan(
            presentation: presentation, currentClockMs: currentClockMs,
            canPreWakeKaraoke: canPreWakeKaraoke, holdRemainingMs: holdRemainingMs
        ) else {
            cancelWakeTask()
            return
        }
        let deadlineMs = monotonicNowMs() + plan.waitMs
        if wakeTask != nil, let existing = scheduledWake,
           existing.identity == identity,
           existing.targetPlaybackMs == plan.targetPlaybackMs,
           existing.isKaraokePreWake == plan.isKaraokePreWake,
           abs(existing.deadlineMonotonicMs - deadlineMs) <= Self.deduplicationToleranceMs {
            return
        }
        cancelWakeTask()
        let generation = wakeGeneration
        scheduledWake = ScheduledWake(
            identity: identity, targetPlaybackMs: plan.targetPlaybackMs,
            isKaraokePreWake: plan.isKaraokePreWake, deadlineMonotonicMs: deadlineMs
        )
        let waitMs = plan.waitMs
        wakeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do { try await self.sleeper(waitMs) } catch { return }
            guard !Task.isCancelled, self.wakeGeneration == generation else { return }
            self.wakeTask = nil
            self.scheduledWake = nil
            self.settleGeneration &+= 1
            if self.isWaveSettled { self.isWaveSettled = false }
            self.boundaryWakeToken &+= 1
        }
    }

    func markWaveSettledAsync() {
        guard !isWaveSettled else { return }
        settleGeneration &+= 1
        let generation = settleGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.settleGeneration == generation, !self.isWaveSettled else { return }
            self.isWaveSettled = true
        }
    }

    func wakeImmediatelyAsync() {
        settleGeneration &+= 1
        let generation = settleGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.settleGeneration == generation else { return }
            if self.isWaveSettled { self.isWaveSettled = false }
            self.boundaryWakeToken &+= 1
        }
    }

    func clearWaveSettled() {
        settleGeneration &+= 1
        if isWaveSettled { isWaveSettled = false }
    }

    func cancelWakeTask() {
        wakeGeneration &+= 1
        wakeTask?.cancel()
        wakeTask = nil
        scheduledWake = nil
    }

    func setCursorDriverActive(
        _ cursorGuard: FloatingKaraokeCursorGuard,
        driverId: UUID,
        active: Bool,
        allowStaleFreeze: Bool = false
    ) {
        if let previousGuard = activeCursorGuard, let previousId = activeDriverId,
           previousGuard !== cursorGuard || previousId != driverId {
            previousGuard.setDriverActive(previousId, active: false, allowStaleFreeze: false)
            activeCursorGuard = nil
            activeDriverId = nil
        }
        cursorGuard.setDriverActive(driverId, active: active, allowStaleFreeze: allowStaleFreeze)
        if active {
            activeCursorGuard = cursorGuard
            activeDriverId = driverId
        } else if activeCursorGuard === cursorGuard, activeDriverId == driverId {
            activeCursorGuard = nil
            activeDriverId = nil
        }
    }

    func releaseCursorDriver(allowStaleFreeze: Bool = false) {
        if let cursorGuard = activeCursorGuard, let driverId = activeDriverId {
            cursorGuard.setDriverActive(driverId, active: false, allowStaleFreeze: allowStaleFreeze)
        }
        activeCursorGuard = nil
        activeDriverId = nil
    }

    func reset() {
        cancelWakeTask()
        clearFrozenPlaybackMs()
        clearWaveSettled()
        releaseCursorDriver()
    }

    isolated deinit {
        wakeTask?.cancel()
        releaseCursorDriver()
    }
}

@MainActor
extension FloatingLyricsSyncDriver {
    private struct ResolvedPositions {
        let queryPlaybackMs: Int64?
        let visualMs: Double?
        let isPlayingTrack: Bool
        let isReady: Bool
        let canAnimateKaraoke: Bool
        let identity: ScheduleIdentity?
    }

    private struct ScheduleContext {
        let input: FrameInput
        let coordinator: PlaybackLyricsCoordinator
        let positions: ResolvedPositions
        let display: PlaybackLyricsDisplay
        let scrollPresentation: LyricsScrollPresentation?
        let progressesByLine: [UUID: [LyricsWordProgress]]
        let driverId: UUID
    }

    static func isReadyForCurrentTrack(panel: LyricsPanelModel, snapshot: PlaybackSnapshot) -> Bool {
        guard case .ready = panel.state,
              panel.displayedTrackKey == snapshot.trackKey,
              panel.displayedTrackEpoch == snapshot.trackEpoch else { return false }
        return true
    }

    static func smoothClockContext(
        snapshot: PlaybackSnapshot, coordinator: PlaybackLyricsCoordinator, documentId: UUID, isPlaying: Bool
    ) -> KaraokeSmoothClock.Context {
        KaraokeSmoothClock.Context(
            isPlaying: isPlaying, trackEpoch: snapshot.trackEpoch, trackKey: snapshot.trackKey ?? "",
            documentId: documentId, userDelayMs: coordinator.currentDisplay().userDelayMs
        )
    }

    /// 纯函数计算下一次精确边界唤醒计划（无副作用，便于回归测试验证边界时刻与钳位逻辑）。
    static func makeWakePlan(
        presentation: LyricsScrollPresentation?, currentClockMs: Int64?,
        canPreWakeKaraoke: Bool, holdRemainingMs: Int64 = 0
    ) -> WakePlan? {
        guard let presentation, let currentClockMs else { return nil }
        let target: (ms: Int64, isPreWake: Bool)?
        if canPreWakeKaraoke,
           let upcomingStartMs = presentation.upcomingActiveStartMs,
           upcomingStartMs - currentClockMs > karaokePreWakeLeadMs {
            target = (upcomingStartMs - karaokePreWakeLeadMs, true)
        } else if let nextTransitionMs = presentation.nextTransitionMs {
            target = (nextTransitionMs, false)
        } else {
            target = nil
        }
        guard let target else { return nil }
        let rawWaitMs = (target.ms - currentClockMs) + max(0, holdRemainingMs)
        let clampedWaitMs = min(max(rawWaitMs, minimumScheduleDelayMs), maximumScheduleDelayMs)
        return WakePlan(targetPlaybackMs: target.ms, waitMs: clampedWaitMs, isKaraokePreWake: target.isPreWake)
    }

    static func resolvedEstimate(rawEstimate: PlaybackEstimate, snapshotPositionMs: Int64?) -> PlaybackEstimate {
        if rawEstimate.positionMs != nil || rawEstimate.isStale { return rawEstimate }
        return snapshotPositionMs.map { PlaybackEstimate(positionMs: $0, isExtrapolated: false, isStale: false) } ?? .none
    }

    func shouldAnimate(_ input: AnimationCheckInput) -> Bool {
        let effectiveEstimate = Self.resolvedEstimate(
            rawEstimate: input.estimate, snapshotPositionMs: input.snapshot.positionMs
        )
        guard input.karaokeHighlightEnabled, input.snapshot.status == .playing, input.snapshot.positionMs != nil,
              !input.clockReportedStale, !isWaveSettled, !input.isPendingSeek, !input.isScreenSleeping,
              !input.reduceMotion, Self.isReadyForCurrentTrack(panel: input.panel, snapshot: input.snapshot),
              let coordinator = input.coordinator, coordinator.hasAnyWordSpans(),
              let documentId = input.panel.currentDocumentId,
              !effectiveEstimate.isStale, let positionMs = effectiveEstimate.positionMs else { return false }
        let context = Self.smoothClockContext(
            snapshot: input.snapshot, coordinator: coordinator, documentId: documentId, isPlaying: true
        )
        let visualMs = input.panel.karaokeCursorGuard.previewVisualPositionMs(
            forEstimateMs: positionMs, context: context
        )
        return FloatingKaraokeCursorGuard.needsWaveFrames(
            coordinator: coordinator, playbackMs: Int64(visualMs.rounded()),
            visualPositionMs: visualMs, durationMs: input.snapshot.durationMs
        )
    }

    func resolveFrame(_ input: FrameInput, driverId: UUID) -> FrameOutput {
        let cursorGuard = input.panel.karaokeCursorGuard
        guard let coordinator = input.coordinator else {
            setCursorDriverActive(cursorGuard, driverId: driverId, active: false)
            cancelWakeTask()
            clearFrozenPlaybackMs()
            let presentation = FloatingLyricsPresentation.resolve(
                snapshot: input.snapshot, panel: input.panel, display: .empty,
                showsTranslations: input.showsTranslations, showsPronunciations: input.showsPronunciations
            )
            return FrameOutput(
                presentation: presentation, playbackMs: input.snapshot.positionMs,
                shouldReportStale: false, shouldClearStale: input.clockReportedStale
            )
        }

        let isPlayingSnapshot = input.snapshot.status == .playing
        let shouldReportStale = isPlayingSnapshot && input.rawEstimate.isStale && !input.clockReportedStale
        let shouldClearStale = (!isPlayingSnapshot || !input.rawEstimate.isStale) && input.clockReportedStale
        let positions = resolvePositions(input: input, coordinator: coordinator, driverId: driverId)
        let (display, scrollPresentation): (PlaybackLyricsDisplay, LyricsScrollPresentation?) = positions.isReady
            ? FloatingKaraokeCursorGuard.synchronizedDisplay(
                coordinator: coordinator, atPlaybackMs: positions.queryPlaybackMs, durationMs: input.snapshot.durationMs
            )
            : (coordinator.currentDisplay(), nil)
        let progressesByLine = input.karaokeHighlightEnabled
            ? FloatingKaraokeCursorGuard.wordProgresses(
                coordinator: coordinator, lineIds: display.currentLineIds, playbackMs: positions.queryPlaybackMs
            )
            : [:]

        updateDriverAndSchedule(ScheduleContext(
            input: input, coordinator: coordinator, positions: positions,
            display: display, scrollPresentation: scrollPresentation,
            progressesByLine: progressesByLine, driverId: driverId
        ))

        let presentation = FloatingLyricsPresentation.resolve(
            snapshot: input.snapshot, panel: input.panel, display: display,
            showsTranslations: input.showsTranslations, showsPronunciations: input.showsPronunciations,
            playbackPositionMs: positions.queryPlaybackMs, wordProgressesByLine: progressesByLine,
            visualPositionMs: positions.visualMs
        )
        return FrameOutput(
            presentation: presentation, playbackMs: positions.queryPlaybackMs ?? input.snapshot.positionMs,
            shouldReportStale: shouldReportStale, shouldClearStale: shouldClearStale
        )
    }

    private func resolvePositions(
        input: FrameInput, coordinator: PlaybackLyricsCoordinator, driverId: UUID
    ) -> ResolvedPositions {
        let cursorGuard = input.panel.karaokeCursorGuard
        let snapshot = input.snapshot
        let isReady = Self.isReadyForCurrentTrack(panel: input.panel, snapshot: snapshot)
        let isPlayingTrack = snapshot.status == .playing && !input.isPendingSeek && isReady
        let hasWordSpans = isReady && coordinator.hasAnyWordSpans()
        let canAnimateKaraoke = input.karaokeHighlightEnabled && hasWordSpans && !input.reduceMotion
        let identity = input.panel.currentDocumentId.map {
            ScheduleIdentity(
                trackEpoch: snapshot.trackEpoch, trackKey: snapshot.trackKey ?? "",
                documentId: $0, userDelayMs: coordinator.currentDisplay().userDelayMs
            )
        }

        if isPlayingTrack, canAnimateKaraoke, !input.isScreenSleeping, let documentId = input.panel.currentDocumentId {
            return resolveAnimatedKaraokePositions(
                input: input, coordinator: coordinator, documentId: documentId, identity: identity
            )
        }

        setCursorDriverActive(cursorGuard, driverId: driverId, active: false)
        if isPlayingTrack {
            let queryPlaybackMs: Int64?
            if input.rawEstimate.isStale {
                queryPlaybackMs = identity.flatMap { frozenPlaybackMs(for: $0) }
                    ?? input.rawEstimate.positionMs ?? snapshot.positionMs
            } else {
                queryPlaybackMs = input.rawEstimate.positionMs ?? snapshot.positionMs
                if let queryPlaybackMs, let identity { recordValidPlaybackMs(queryPlaybackMs, identity: identity) }
            }
            let visualMs = (input.karaokeHighlightEnabled && hasWordSpans) ? queryPlaybackMs.map(Double.init) : nil
            return ResolvedPositions(
                queryPlaybackMs: queryPlaybackMs, visualMs: visualMs,
                isPlayingTrack: true, isReady: isReady, canAnimateKaraoke: canAnimateKaraoke, identity: identity
            )
        }

        clearFrozenPlaybackMs()
        let queryPlaybackMs = snapshot.positionMs
        let visualMs = (input.karaokeHighlightEnabled && hasWordSpans) ? queryPlaybackMs.map(Double.init) : nil
        return ResolvedPositions(
            queryPlaybackMs: queryPlaybackMs, visualMs: visualMs,
            isPlayingTrack: false, isReady: isReady, canAnimateKaraoke: canAnimateKaraoke, identity: identity
        )
    }

    private func resolveAnimatedKaraokePositions(
        input: FrameInput, coordinator: PlaybackLyricsCoordinator, documentId: UUID, identity: ScheduleIdentity?
    ) -> ResolvedPositions {
        let cursorGuard = input.panel.karaokeCursorGuard
        let snapshot = input.snapshot
        let effectiveEstimate = Self.resolvedEstimate(
            rawEstimate: input.rawEstimate, snapshotPositionMs: snapshot.positionMs
        )
        let context = Self.smoothClockContext(
            snapshot: snapshot, coordinator: coordinator, documentId: documentId, isPlaying: true
        )
        let visualMs: Double?
        if input.rawEstimate.isStale,
           cursorGuard.lastValidVisualPositionMs == nil,
           let identity,
           let frozenMs = frozenPlaybackMs(for: identity) {
            visualMs = Double(frozenMs)
        } else {
            visualMs = cursorGuard.step(
                estimate: effectiveEstimate, preciseNowMonotonicMs: input.preciseNowMs,
                context: context, allowStaleFreeze: true
            )
        }
        let queryPlaybackMs = visualMs.map { Int64($0.rounded()) } ?? snapshot.positionMs
        if !input.rawEstimate.isStale, let queryPlaybackMs, let identity {
            recordValidPlaybackMs(queryPlaybackMs, identity: identity)
        }
        return ResolvedPositions(
            queryPlaybackMs: queryPlaybackMs, visualMs: visualMs,
            isPlayingTrack: true, isReady: true, canAnimateKaraoke: true, identity: identity
        )
    }

    private func updateDriverAndSchedule(_ ctx: ScheduleContext) {
        let cursorGuard = ctx.input.panel.karaokeCursorGuard
        if ctx.positions.isPlayingTrack, !ctx.input.rawEstimate.isStale, !ctx.input.isScreenSleeping,
           let identity = ctx.positions.identity {
            if ctx.positions.canAnimateKaraoke, let visualMs = ctx.positions.visualMs {
                let needsMoreFrames = FloatingKaraokeCursorGuard.needsWaveFrames(
                    coordinator: ctx.coordinator, display: ctx.display,
                    progressesByLine: ctx.progressesByLine, visualPositionMs: visualMs,
                    durationMs: ctx.input.snapshot.durationMs
                )
                if needsMoreFrames {
                    setCursorDriverActive(cursorGuard, driverId: ctx.driverId, active: true)
                    cancelWakeTask()
                    if !ctx.input.isAnimatingTimeline, !ctx.input.clockReportedStale { wakeImmediatelyAsync() }
                } else {
                    setCursorDriverActive(cursorGuard, driverId: ctx.driverId, active: false, allowStaleFreeze: false)
                    scheduleBoundaryWakeIfNeeded(
                        presentation: ctx.scrollPresentation, currentClockMs: ctx.positions.queryPlaybackMs,
                        identity: identity, canPreWakeKaraoke: true,
                        holdRemainingMs: ctx.input.rawEstimate.outputLatencyHoldMs
                    )
                    if ctx.input.isAnimatingTimeline { markWaveSettledAsync() }
                }
            } else {
                setCursorDriverActive(cursorGuard, driverId: ctx.driverId, active: false, allowStaleFreeze: false)
                scheduleBoundaryWakeIfNeeded(
                    presentation: ctx.scrollPresentation, currentClockMs: ctx.positions.queryPlaybackMs,
                    identity: identity, canPreWakeKaraoke: false,
                    holdRemainingMs: ctx.input.rawEstimate.outputLatencyHoldMs
                )
            }
        } else if ctx.positions.isPlayingTrack, ctx.input.rawEstimate.isStale {
            setCursorDriverActive(
                cursorGuard, driverId: ctx.driverId, active: false, allowStaleFreeze: ctx.positions.canAnimateKaraoke
            )
            cancelWakeTask()
        } else {
            setCursorDriverActive(cursorGuard, driverId: ctx.driverId, active: false, allowStaleFreeze: false)
            cancelWakeTask()
        }
    }
}
