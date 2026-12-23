import Foundation

/// 槽位粘性状态机的纯值状态：避免高频重叠时主句与伴唱来回跳位、换边瞬移或已退场背景句复活。
struct FloatingLyricsSlotState: Equatable {
    let activeLineIds: [UUID]
    let mainLineIds: [UUID]
    let cornerLineId: UUID?
    let mode: FloatingLyricsOverlapMode
    /// 本次活跃期内曾占主舞台、被新主句取代的背景和声 ID（防残尾复活回主舞台或中途闪进角落）。
    let retiredBgIds: Set<UUID>

    init(
        activeLineIds: [UUID],
        mainLineIds: [UUID],
        cornerLineId: UUID?,
        mode: FloatingLyricsOverlapMode,
        retiredBgIds: Set<UUID> = []
    ) {
        self.activeLineIds = activeLineIds
        self.mainLineIds = mainLineIds
        self.cornerLineId = cornerLineId
        self.mode = mode
        self.retiredBgIds = retiredBgIds
    }

    static let empty = FloatingLyricsSlotState(activeLineIds: [], mainLineIds: [], cornerLineId: nil, mode: .cornerCompanion)
}

/// 视图层持有的非 `@Published` 槽位记忆宿主（类比 `FloatingKaraokeCursorGuard`，不在 `body` 触发二次重绘）。
/// 支持切歌/换文档、显式 seek 及外部拖动进度条/AB 回跳同步复位。
@MainActor
final class FloatingLyricsSlotMemory {
    private(set) var state: FloatingLyricsSlotState = .empty
    private var lastIdentity = ""
    private var lastPlaybackMs: Int64?

    func reset() {
        state = .empty
        lastIdentity = ""
        lastPlaybackMs = nil
    }

    @discardableResult
    func step(
        lines: [FloatingLyricsPresentation.Line],
        mode: FloatingLyricsOverlapMode,
        identity: String = "",
        playbackMs: Int64? = nil,
        isSeeking: Bool = false
    ) -> FloatingLyricsSlotState {
        let jumped: Bool
        if let prev = lastPlaybackMs, let curr = playbackMs {
            jumped = curr < prev - 500 || curr > prev + 4_000
        } else {
            jumped = false
        }
        if isSeeking || identity != lastIdentity || jumped {
            state = .empty
            lastPlaybackMs = nil
        }
        lastIdentity = identity
        if let playbackMs { lastPlaybackMs = playbackMs }
        let next = FloatingLyricsLayoutPolicy.stepSlotState(previous: state, lines: lines, mode: mode)
        state = next
        return next
    }
}

// MARK: - 槽位粘性状态转换纯函数

extension FloatingLyricsLayoutPolicy {
    /// 槽位粘性状态转换纯函数：60/120Hz 幂等、角落原地唱完不弹回居中、主舞台不中途踢进角落。
    nonisolated static func stepSlotState(
        previous: FloatingLyricsSlotState,
        lines: [FloatingLyricsPresentation.Line],
        mode: FloatingLyricsOverlapMode
    ) -> FloatingLyricsSlotState {
        let activeIds = lines.map(\.id)
        guard !lines.isEmpty else {
            return FloatingLyricsSlotState(activeLineIds: [], mainLineIds: [], cornerLineId: nil, mode: mode)
        }
        if activeIds == previous.activeLineIds && mode == previous.mode { return previous }
        if mode == .singleLine {
            return FloatingLyricsSlotState(
                activeLineIds: activeIds, mainLineIds: [selectFocusLine(from: lines).id], cornerLineId: nil, mode: mode
            )
        }
        if mode == .compactMultiLine {
            return FloatingLyricsSlotState(activeLineIds: activeIds, mainLineIds: activeIds, cornerLineId: nil, mode: mode)
        }
        return stepStickySlots(
            previous: previous.mode == mode ? previous : .empty,
            lines: lines, activeIds: activeIds, mode: mode
        )
    }

    nonisolated static func bestBackgroundId(
        in candidates: [FloatingLyricsPresentation.Line],
        matching mains: [FloatingLyricsPresentation.Line]
    ) -> UUID? {
        guard !candidates.isEmpty else { return nil }
        let mainIds = Set(mains.map(\.id))
        let parentMatched = candidates.filter { $0.parentLineId.map(mainIds.contains) == true }
        if !parentMatched.isEmpty { return latestLine(in: parentMatched)?.id }
        let mainStart = mains.compactMap(\.startMs).min()
        let synced = candidates.filter { line in
            guard let ms = mainStart, let cs = line.startMs else { return true }
            return cs >= ms
        }
        return latestLine(in: synced.isEmpty ? candidates : synced)?.id
    }

    nonisolated private static func latestLine(in pool: [FloatingLyricsPresentation.Line]) -> FloatingLyricsPresentation.Line? {
        pool.compactMap(\.startMs).max().flatMap { maxMs in pool.last { $0.startMs == maxMs } } ?? pool.last
    }

    nonisolated private static func stepStickySlots(
        previous: FloatingLyricsSlotState,
        lines: [FloatingLyricsPresentation.Line],
        activeIds: [UUID],
        mode: FloatingLyricsOverlapMode
    ) -> FloatingLyricsSlotState {
        let idSet = Set(activeIds)
        let priorMainIds = Set(previous.mainLineIds)
        var retiredBgs = previous.retiredBgIds.intersection(idSet)
        let stickyCorner = previous.cornerLineId.flatMap { idSet.contains($0) ? $0 : nil }
        let nonCorner = lines.filter { $0.id != stickyCorner }
        guard !nonCorner.isEmpty else {
            return FloatingLyricsSlotState(
                activeLineIds: activeIds, mainLineIds: [], cornerLineId: stickyCorner,
                mode: mode, retiredBgIds: retiredBgs
            )
        }

        let primaries = nonCorner.filter { !isVisualBackground($0) }
        let eligibleBgs = nonCorner.filter {
            isVisualBackground($0) && !priorMainIds.contains($0.id) && !retiredBgs.contains($0.id)
        }

        let nextMainIds: [UUID]
        let nextCornerId: UUID?
        if let simultaneous = simultaneousPrimaryIndices(in: nonCorner) {
            let mains = simultaneous.map { nonCorner[$0] }
            nextMainIds = mains.map(\.id)
            nextCornerId = stickyCorner ?? bestBackgroundId(in: eligibleBgs, matching: mains)
        } else if primaries.count == 1 {
            nextMainIds = [primaries[0].id]
            nextCornerId = stickyCorner ?? bestBackgroundId(in: eligibleBgs, matching: primaries)
        } else if primaries.count >= 2 {
            (nextMainIds, nextCornerId) = resolveMultiPrimary(
                priorMainIds: priorMainIds, stickyCorner: stickyCorner,
                primaries: primaries, eligibleBgs: eligibleBgs
            )
        } else {
            let activeBgs = nonCorner.filter { !retiredBgs.contains($0.id) }
            nextMainIds = activeBgs.isEmpty ? [] : [selectFocusLine(from: activeBgs).id]
            nextCornerId = stickyCorner
        }

        let nextMainSet = Set(nextMainIds)
        for line in nonCorner where isVisualBackground(line) && priorMainIds.contains(line.id) && !nextMainSet.contains(line.id) {
            retiredBgs.insert(line.id)
        }
        return FloatingLyricsSlotState(
            activeLineIds: activeIds, mainLineIds: nextMainIds, cornerLineId: nextCornerId,
            mode: mode, retiredBgIds: retiredBgs
        )
    }

    nonisolated private static func resolveMultiPrimary(
        priorMainIds: Set<UUID>,
        stickyCorner: UUID?,
        primaries: [FloatingLyricsPresentation.Line],
        eligibleBgs: [FloatingLyricsPresentation.Line]
    ) -> ([UUID], UUID?) {
        // 1. 上一帧已在主舞台的同起主句组（单句或同起双/多主句）遇严格嵌套插话：整组留主舞台，插话进角落。
        let stickyMains = primaries.filter { priorMainIds.contains($0.id) }
        if !stickyMains.isEmpty {
            let stickyStarts = stickyMains.compactMap(\.startMs)
            let stickyEnds = stickyMains.compactMap(\.endMs)
            if stickyStarts.count == stickyMains.count, let groupStart = stickyStarts.first,
               stickyStarts.allSatisfy({ $0 == groupStart }),
               stickyEnds.count == stickyMains.count, let groupMaxEnd = stickyEnds.max() {
                let others = primaries.filter { !priorMainIds.contains($0.id) }
                if !others.isEmpty, others.allSatisfy({ isStrictlyNested($0, inside: (groupStart, groupMaxEnd)) }) {
                    let corner = stickyCorner ?? latestLine(in: others)?.id
                        ?? bestBackgroundId(in: eligibleBgs, matching: stickyMains)
                    return (stickyMains.map(\.id), corner)
                }
            }
        }

        // 2. 包络检测（不限 priorMainIds 为空）：连续切句同帧入场时识别 OuterMain(s) + NestedInsert(s)。
        if let minStart = primaries.compactMap(\.startMs).min() {
            let earliest = primaries.filter { $0.startMs == minStart }
            let others = primaries.filter { $0.startMs != minStart }
            let earliestEnds = earliest.compactMap(\.endMs)
            if !earliest.isEmpty, !others.isEmpty, earliestEnds.count == earliest.count,
               let outerMaxEnd = earliestEnds.max(),
               others.allSatisfy({ isStrictlyNested($0, inside: (minStart, outerMaxEnd)) }) {
                return (earliest.map(\.id), stickyCorner ?? latestLine(in: others)?.id)
            }
        }

        // 3. 新主句接棒：若存在共享最大 startMs 的同起主句组，整组保留避免副主唱延迟跳位。
        let nextMains: [FloatingLyricsPresentation.Line]
        if let maxStart = primaries.compactMap(\.startMs).max() {
            nextMains = primaries.filter { $0.startMs == maxStart }
        } else {
            nextMains = [selectFocusLine(from: primaries)]
        }
        return (nextMains.map(\.id), stickyCorner ?? bestBackgroundId(in: eligibleBgs, matching: nextMains))
    }

    nonisolated private static func isStrictlyNested(
        _ candidate: FloatingLyricsPresentation.Line,
        inside outer: (startMs: Int64, endMs: Int64)
    ) -> Bool {
        guard let cs = candidate.startMs, let ce = candidate.endMs else { return false }
        return cs > outer.startMs && ce <= outer.endMs
    }
}
