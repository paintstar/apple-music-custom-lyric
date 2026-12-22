import CoreGraphics
import Foundation
import ShinLyricsEngine

/// 单条逻辑歌词经 TextKit 折行后的物理行切片。
struct KaraokePhysicalLine {
    let glyphRange: NSRange
    let characterRange: NSRange
    let lineFragmentRect: CGRect
    let usedRect: CGRect
}

/// 词段在整句一维扫词轴上的时间与水平区间。
///
/// 扫词轴把同一句歌词的各物理折行按字形宽度首尾拼接成一条直线，
/// 跨折行时前沿从上一行行尾自然延续到下一行行首，不在折行处断裂。
struct KaraokeAxisWord: Equatable, Sendable {
    let startMs: Double
    let endMs: Double
    let axisStart: CGFloat
    let axisEnd: CGFloat
}

/// 整句连续扫词前沿轨迹（分段线性、全程连续且单调不减的纯函数，无 AppKit 依赖）。
///
/// - 首词从 `a₀ - f/2` 起扫（柔边整体位于首字左外，起唱瞬间不突亮）；
/// - 末词推进到 `bₙ + f/2` 止（柔边整体越过末字，句尾完整全亮）；
/// - 中间词在词内按平滑进度线性推进 `[aᵢ, bᵢ]`；
/// - 词间无时间空隙（`< minimumBridgeMs`）时，上一词尾部直接扫过两词之间的空格/标点；
///   有时间空隙时前沿停在上一词尾，并在下一词起唱前至多 `gapBridgeMs` 内平滑滑过空隙。
struct KaraokeSweepTrack: Equatable, Sendable {
    struct Knot: Equatable, Sendable {
        let timeMs: Double
        let axis: CGFloat
    }

    let knots: [Knot]

    init(words: [KaraokeAxisWord], featherWidth: CGFloat) {
        let half = max(0, featherWidth.isFinite ? featherWidth : 0) / 2
        var raw: [Knot] = []
        raw.reserveCapacity(words.count * 3)
        for (index, word) in words.enumerated() {
            let isFirst = index == 0
            let isLast = index == words.count - 1
            let startAxis = isFirst ? word.axisStart - half : word.axisStart
            var endAxis = isLast ? word.axisEnd + half : word.axisEnd
            var bridgeKnot: Knot?
            if !isLast {
                let next = words[index + 1]
                let gapMs = next.startMs - word.endMs
                if gapMs < KaraokeWaveEnvelope.minimumBridgeMs {
                    endAxis = max(endAxis, next.axisStart)
                } else {
                    let bridgeStart = max(word.endMs, next.startMs - KaraokeWaveEnvelope.gapBridgeMs)
                    bridgeKnot = Knot(timeMs: bridgeStart, axis: endAxis)
                }
            }
            raw.append(Knot(timeMs: word.startMs, axis: startAxis))
            raw.append(Knot(timeMs: word.endMs, axis: endAxis))
            if let bridgeKnot { raw.append(bridgeKnot) }
        }
        var sanitized: [Knot] = []
        sanitized.reserveCapacity(raw.count)
        for knot in raw where knot.timeMs.isFinite && knot.axis.isFinite {
            if let last = sanitized.last {
                // 时间与轴坐标同时强制单调不减：重叠或乱序时间戳绝不让前沿倒退。
                sanitized.append(Knot(timeMs: max(knot.timeMs, last.timeMs), axis: max(knot.axis, last.axis)))
            } else {
                sanitized.append(knot)
            }
        }
        knots = sanitized
    }

    /// 指定视觉时刻的前沿中心轴坐标；无词段时返回极小值（整句保持未唱）。
    func position(atVisualMs visualMs: Double) -> CGFloat {
        guard let first = knots.first, let last = knots.last else { return -.greatestFiniteMagnitude }
        guard visualMs.isFinite else { return first.axis }
        if visualMs < first.timeMs { return first.axis }
        if visualMs >= last.timeMs { return last.axis }
        // 二分定位最后一个 `timeMs <= visualMs` 的节点；同时刻重复节点取最后者（瞬时跨越零时长词）。
        var lower = 0
        var upper = knots.count - 1
        while lower < upper {
            let middle = (lower + upper + 1) / 2
            if knots[middle].timeMs <= visualMs { lower = middle } else { upper = middle - 1 }
        }
        let left = knots[lower]
        let right = knots[min(lower + 1, knots.count - 1)]
        let span = right.timeMs - left.timeMs
        guard span > 0 else { return right.axis }
        let fraction = CGFloat((visualMs - left.timeMs) / span)
        return left.axis + (right.axis - left.axis) * fraction
    }
}

/// Apple Music 风格逐字动效包络（纯时间函数，无内部状态，主歌词面板与桌面悬浮歌词共用）。
///
/// - **连续扫词**：见 `KaraokeSweepTrack`，整行一条连续移动的 smoothstep 柔边；
/// - **上浮并保持**：每个词随演唱以 ease-out 平滑上浮约 `0.06em`，唱完后保持，直到整句离开活跃集合才整体回落；
/// - **普通词不缩放、不发光**；
/// - **强调长音**：仅词时长 `>= emphasisMinimumDurationMs` 的拖腔词在演唱期间逐字符错峰轻微放大并带柔和白光，
///   唱完后平滑回落；
/// - **整句回落**：离开活跃集合后以 `releaseFactor` 在 `releaseDurationMs` 内把上浮、已唱色与光晕一并收回。
enum KaraokeWaveEnvelope {
    /// 上浮高度占字号比例（约 0.06em，Apple Music 已唱音节的轻微上浮量）；背景和声乘 `backgroundLiftScale`。
    static let liftRatio: CGFloat = 0.06
    static let backgroundLiftScale: CGFloat = 0.6
    /// 上浮相对词起点的提前量（毫秒）：略早于前沿抵达起步，视觉上与扫词同步而不滞后。
    static let liftLeadMs: Double = 50
    /// 上浮最短爬升时长（毫秒）：极短音节或零时长标点也以柔和曲线升起，不瞬间跳位。
    static let minimumLiftRampMs: Double = 240

    /// 扫词柔边宽度占字号比例（约 0.55em）与最小宽度（点）。
    static let featherRatio: CGFloat = 0.55
    static let minimumFeatherWidth: CGFloat = 8
    /// 柔边渐变停靠点数量：多停靠点近似 smoothstep，避免两点线性渐变的生硬边缘。
    static let featherStopCount = 9
    /// 词间时间空隙内前沿滑过空格/标点的最长时长（毫秒）。
    static let gapBridgeMs: Double = 120
    /// 词间空隙短于该值（毫秒）时并入上一词尾部扫过，避免出现极短的停顿再跳跃。
    static let minimumBridgeMs: Double = 40

    /// 强调长音阈值（毫秒）：yrc 普通逐字音节通常为 150–600ms，`>= 1s` 才视为明显拖腔，
    /// 只有这类音节才做逐字符放大与光晕，避免整句逐字跳动。
    static let emphasisMinimumDurationMs: Double = 1_000
    /// 强调音节峰值放大增量（峰值 `1.07x`）；背景和声乘 `backgroundEmphasisScale`。
    static let emphasisMaxScaleDelta: CGFloat = 0.07
    static let backgroundEmphasisScale: CGFloat = 0.6
    /// 强调强度起势时长上限（毫秒，同时不超过词时长的 40%）。
    static let emphasisRiseMs: Double = 320
    /// 强调音节唱完后放大与光晕的回落时长（毫秒）。
    static let emphasisReleaseMs: Double = 450
    /// 强调音节逐字符错峰跨度（以字符为单位的 smoothstep 过渡宽度）。
    static let emphasisCharacterSpread: Double = 1.5
    /// 强调光晕峰值强度。
    static let emphasisMaxGlow: CGFloat = 0.85

    /// 整句离开活跃集合后的回落时长（毫秒）。
    static let releaseDurationMs: Double = 450

    /// 帧驱动前瞻窗口（毫秒）：大于 400ms 采样间隔 + 提前量，确保句内长空隙后不错过下一词起扫。
    static let defaultUpcomingHorizonMs: Double = 600
    /// 光晕可见阈值：低于此值跳过阴影设置以节省开销。
    static let minimumVisibleGlow: CGFloat = 0.01
    /// 扫词前沿透明层四周最小外扩（点）。
    static let minimumTransparencyLayerPadding: CGFloat = 6

    // MARK: - 基础曲线

    /// 标准三次 smoothstep（`[0, 1] -> [0, 1]`，两端导数为 0）。
    static func smoothstep(_ value: Double) -> Double {
        let clamped = min(max(value, 0), 1)
        return clamped * clamped * (3 - 2 * clamped)
    }

    /// 三次 ease-out（起步快、收尾柔和，末端导数为 0）。
    static func easeOutCubic(_ value: Double) -> Double {
        let clamped = min(max(value, 0), 1)
        let inverse = 1 - clamped
        return 1 - inverse * inverse * inverse
    }

    // MARK: - 扫词

    /// 自适应柔边宽度（点）。
    static func featherWidth(fontSize: CGFloat) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        return max(minimumFeatherWidth, safeFont * featherRatio)
    }

    /// 柔边渐变停靠点（位置与不透明度，左侧 1 → 右侧 0，按 smoothstep 取样）。
    static func featherStops() -> [(location: CGFloat, alpha: CGFloat)] {
        let count = max(2, featherStopCount)
        return (0..<count).map { index in
            let location = Double(index) / Double(count - 1)
            return (CGFloat(location), CGFloat(1 - smoothstep(location)))
        }
    }

    /// 亚毫秒连续扫词进度（零时长标点为 `visualMs >= start ? 1 : 0`）。
    static func smoothProgress(for word: LyricsWordProgress, atVisualMs visualMs: Double) -> Double {
        guard visualMs.isFinite else { return min(max(word.progress, 0), 1) }
        let start = Double(word.effectiveStartMs)
        let end = Double(word.effectiveEndMs)
        guard end > start else { return visualMs >= start ? 1.0 : 0.0 }
        return min(max((visualMs - start) / max(1.0, end - start), 0.0), 1.0)
    }

    /// 无连续视觉时钟时，由词段离散进度反推等效视觉时刻（暂停定格等场景沿用同一渲染路径）。
    static func equivalentVisualMs(for words: [LyricsWordProgress]) -> Double {
        guard let current = words.last(where: { $0.progress > 0 }) else {
            let earliest = words.map { Double($0.effectiveStartMs) }.min() ?? 0
            return earliest - 60_000
        }
        let start = Double(current.effectiveStartMs)
        let end = Double(current.effectiveEndMs)
        return start + max(0, end - start) * min(max(current.progress, 0), 1)
    }

    // MARK: - 上浮

    /// 上浮最大幅度（点）。
    static func liftAmplitude(fontSize: CGFloat, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        return safeFont * liftRatio * (isBackground ? backgroundLiftScale : 1.0)
    }

    /// 单词上浮归一化进度（`0...1`，唱完后保持 `1`）。
    static func liftProgress(for word: LyricsWordProgress, atVisualMs visualMs: Double) -> Double {
        guard visualMs.isFinite else { return word.progress > 0 ? 1 : 0 }
        let start = Double(word.effectiveStartMs)
        let end = Double(word.effectiveEndMs)
        let rampStart = start - liftLeadMs
        let rampDuration = max(minimumLiftRampMs, max(0, end - start) + liftLeadMs)
        return easeOutCubic((visualMs - rampStart) / rampDuration)
    }

    /// 单词垂直位移（点；flipped 坐标系中向上为负）。
    static func liftY(
        for word: LyricsWordProgress,
        atVisualMs visualMs: Double,
        fontSize: CGFloat,
        isBackground: Bool
    ) -> CGFloat {
        -liftAmplitude(fontSize: fontSize, isBackground: isBackground) * CGFloat(liftProgress(for: word, atVisualMs: visualMs))
    }

    // MARK: - 强调长音

    static func isEmphasized(_ word: LyricsWordProgress) -> Bool {
        Double(word.effectiveEndMs - word.effectiveStartMs) >= emphasisMinimumDurationMs
    }

    /// 强调强度（`0...1`）：普通词恒为 `0`；强调词起唱后柔和起势、演唱期保持、唱完后平滑回落至 `0`。
    static func emphasisIntensity(for word: LyricsWordProgress, atVisualMs visualMs: Double) -> CGFloat {
        guard isEmphasized(word), visualMs.isFinite else { return 0 }
        let start = Double(word.effectiveStartMs)
        let end = Double(word.effectiveEndMs)
        guard visualMs > start else { return 0 }
        let riseMs = max(1, min(emphasisRiseMs, (end - start) * 0.4))
        if visualMs <= end {
            return CGFloat(smoothstep((visualMs - start) / riseMs))
        }
        return CGFloat(1 - smoothstep((visualMs - end) / emphasisReleaseMs))
    }

    /// 强调词内第 `index` 个字符（共 `count` 个）的错峰权重：前沿经过该字符时平滑升至 `1` 并保持。
    static func emphasisCharacterWeight(index: Int, count: Int, progress: Double) -> CGFloat {
        let safeCount = max(1, count)
        let clamped = min(max(progress, 0), 1)
        let phase = (clamped * Double(safeCount) - Double(index) + 0.5) / emphasisCharacterSpread
        return CGFloat(smoothstep(phase))
    }

    /// 强调字符缩放倍率（普通词与强度为 `0` 时严格为 `1`）。
    static func emphasisScale(intensity: CGFloat, weight: CGFloat, isBackground: Bool) -> CGFloat {
        let delta = emphasisMaxScaleDelta * (isBackground ? backgroundEmphasisScale : 1.0)
        return 1 + delta * min(max(intensity, 0), 1) * min(max(weight, 0), 1)
    }

    /// 强调光晕强度（普通词恒为 `0`）。
    static func emphasisGlow(intensity: CGFloat, isBackground: Bool) -> CGFloat {
        emphasisMaxGlow * min(max(intensity, 0), 1) * (isBackground ? backgroundEmphasisScale : 1.0)
    }

    /// 光晕模糊半径（点），随字号与强度联动并设上限，控制阴影光栅化开销。
    static func glowBlur(fontSize: CGFloat, glow: CGFloat, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let base = max(5, min(11, safeFont * 0.32))
        let clampedGlow = min(max(glow, 0), 1)
        return base * (0.7 + 0.3 * clampedGlow) * (isBackground ? 0.75 : 1.0)
    }

    /// 上浮、强调放大与光晕在单侧所需的最大绘制外扩（点）。
    static func maximumMotionExtent(fontSize: CGFloat, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let lift = liftAmplitude(fontSize: safeFont, isBackground: isBackground)
        let scale = safeFont * emphasisMaxScaleDelta * 0.5
        let glow = glowBlur(fontSize: safeFont, glow: 1, isBackground: isBackground) * 1.5
        return ceil(lift + scale + glow + 2)
    }

    // MARK: - 整句回落

    /// 整句回落系数：`1` 为完全附着（保持上浮与已唱色），随时间 ease-out 收敛到 `0`。
    static func releaseFactor(elapsedMs: Double) -> CGFloat {
        guard elapsedMs.isFinite else { return 0 }
        return CGFloat(1 - easeOutCubic(elapsedMs / releaseDurationMs))
    }

    // MARK: - 帧驱动

    /// 单词仍可能产生视觉变化的时间窗口 `[start, end)`。
    static func animationWindow(for word: LyricsWordProgress) -> (start: Double, end: Double) {
        let start = Double(word.effectiveStartMs)
        let end = Double(word.effectiveEndMs)
        let windowStart = start - max(liftLeadMs, gapBridgeMs)
        let liftEnd = start - liftLeadMs + max(minimumLiftRampMs, max(0, end - start) + liftLeadMs)
        let emphasisEnd = isEmphasized(word) ? end + emphasisReleaseMs : end
        return (windowStart, max(liftEnd, emphasisEnd, end))
    }

    /// 句中是否仍有词处于扫词、上浮爬升或强调起落窗口内（全部静止时返回 `false`）。
    static func isAnimating(wordProgresses: [LyricsWordProgress], atVisualMs visualMs: Double) -> Bool {
        guard visualMs.isFinite else { return false }
        return wordProgresses.contains { word in
            let window = animationWindow(for: word)
            return visualMs >= window.start && visualMs < window.end
        }
    }

    /// 是否仍需保持高刷帧驱动：存在活跃动效，或前瞻窗口内即将起扫下一词。
    /// 全部词唱完、上浮到位且强调回落后立即返回 `false`，以便停帧省电。
    static func needsFrameDriver(
        wordProgresses: [LyricsWordProgress],
        atVisualMs visualMs: Double,
        upcomingHorizonMs: Double = defaultUpcomingHorizonMs
    ) -> Bool {
        guard visualMs.isFinite else { return false }
        let horizon = max(0, upcomingHorizonMs)
        return wordProgresses.contains { word in
            let window = animationWindow(for: word)
            return visualMs >= window.start - horizon && visualMs < window.end
        }
    }
}
