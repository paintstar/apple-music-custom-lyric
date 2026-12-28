import CoreGraphics
import Foundation
import ShinLyricsEngine

/// 单个逻辑词的时间、字数、语种与停顿语境指标（纯值类型，无 AppKit 依赖）。
struct KaraokeWordMetrics: Equatable, Sendable {
    let startMs: Double
    let endMs: Double
    /// 去除首尾空白与尾随标点后的核心字符数。
    let coreCharacterCount: Int
    /// 是否包含汉字、平假名、片假名、韩文音节或兼容表意文字。
    let containsCJK: Bool
    /// 是否为本句最后一个逻辑词，或距离下一逻辑词起唱时间 `>= phraseEndingPauseGapMs`。
    let isPhraseEnding: Bool

    var durationMs: Double { max(0, endMs - startMs) }
}

/// 上浮与强调包络计算的字号、主/伴唱与屏幕像素密度样式参数（纯值类型，无 AppKit 依赖）。
struct KaraokeLiftStyle: Equatable, Sendable {
    let fontSize: CGFloat
    let isBackground: Bool
    let backingScaleFactor: CGFloat

    init(fontSize: CGFloat, isBackground: Bool, backingScaleFactor: CGFloat = 2.0) {
        self.fontSize = fontSize
        self.isBackground = isBackground
        self.backingScaleFactor = backingScaleFactor
    }
}

/// 强调长音单字或逐字母波浪在指定视觉时刻的实时包络采样。
struct KaraokeEmphasisSample: Equatable, Sendable {
    /// 垂直位移（点，flipped 坐标系向上为负；临界阻尼基底叠加温和宽波，回舒后精准锁死在整设备像素稳态线、永不落回 `0`）。
    let liftY: CGFloat
    /// 归一化单峰呼吸脉冲（`0...1`，驱动长音宽拱、极克制微膨胀与洁净白光）。
    let pulse: CGFloat
    /// 缩放倍率（未强调或回舒完毕时为 `1`，满强度峰值约 `1.016x`）。
    let scale: CGFloat
    /// 柔白光晕强度（`0...emphasisMaxGlow`）。
    let glow: CGFloat
}

/// Apple Music 风格逐词歌词动画包络与曲线内核（纯时间/空间函数，无内部状态，主歌词面板与桌面悬浮歌词共用）。
///
/// - **Apple Music 同频临界阻尼缓浮**：起唱前绝对静止（`liftLeadMs = 0`），音头抵达后以零初速按 `920...1200ms`
///   （`k = 4.5`）缓缓单调浮升至按 `backingScaleFactor` 对齐整设备像素的稳态线（1x 屏主唱 `-2.00px`），
///   靠岸后精准锁死静止、永不回落；
/// - **超长拖音逐字母温和波浪与柔光**：仅真正长拖腔（句中 `>= 1400ms` / 句尾 `>= 1150ms`）展开 `920...1350ms`
///   宽缓呼吸波（`+0.012em` 轻柔拱顶）与极克制光学微膨（`1.016x`）、微幅水平防挤（`0.008em`）及洁净白光，
///   收敛 1x 屏回落与笔画微抖；
/// - **词级单通道柔边扫光**：自适应词宽收窄的五次平滑柔边，单次绘制零双倍边缘发胖，未唱前零渗漏、唱完瞬间纯白；
/// - **分离式整句退场**：离场前半程（`release >= 0.55`）上浮高度纹丝不动绝不下坠，后半程随淡暗悄然归零。
enum KaraokeWaveEnvelope {
    // MARK: - 浮升、临界阻尼弹簧、长音与柔边常量

    /// 已唱词上浮靠岸后的稳态基准比例（`0.070em`，并按 `backingScaleFactor` 对齐整设备像素）。
    static let sustainedLiftRatio: CGFloat = 0.070
    /// 普通词无回落波峰增量（`0`），保证 100% 严格单调上浮永不回落。
    static let normalCrestLiftRatio: CGFloat = 0
    /// 超长拖音满强度轻柔拱顶增量（`0.012em`，30pt 约 `+0.36pt`，收敛回落感并融回稳态线绝不落回 `0`）。
    static let emphasisCrestLiftRatio: CGFloat = 0.012
    static let liftRatio: CGFloat = sustainedLiftRatio
    static let backgroundLiftScale: CGFloat = 0.65

    /// 严禁未唱先动：起浮严格与音头/扫光抵达时刻同步。
    static let liftLeadMs: Double = 0
    static let letterRiseLeadMs: Double = 0

    /// 归一化临界阻尼形状参数（`k = 4.5`，`omega = k / (settleMs / 1000)`，与 Apple Music 同频缓浮且零初速）。
    static let wholeWordSpringShape: Double = 4.5
    static let floatSpringOmega: Double = wholeWordSpringShape
    /// 普通词自适应缓浮靠岸时长区间（毫秒）：短词 920ms 缓缓靠岸锁死静止，长普通词最长 1200ms。
    static let wholeWordMinSettleMs: Double = 920
    static let wholeWordMaxSettleMs: Double = 1_200
    static let wholeWordSettleMs: Double = wholeWordMinSettleMs
    static let wholeWordMinRiseMs: Double = wholeWordMinSettleMs
    static let wholeWordMaxRiseMs: Double = wholeWordMaxSettleMs
    static let wholeWordCrestTailMs: Double = 0

    /// 超长拖音逐字母基底缓浮靠岸时长（与普通词同频）与宽缓呼吸波时长范围（毫秒）。
    static let letterFloatSettleMs: Double = 820
    static let letterFloatOmega: Double = wholeWordSpringShape / (letterFloatSettleMs / 1_000.0)
    static let letterWaveMinDurationMs: Double = 920
    static let letterWaveMaxDurationMs: Double = 1_350
    static let letterMinRiseMs: Double = letterFloatSettleMs
    static let letterMaxRiseMs: Double = letterWaveMaxDurationMs
    static let letterPulseTailMs: Double = 300

    static let phraseEndingPauseGapMs: Double = 300
    static let syllableMergeMaxGapMs: Double = 250
    /// 句中与句尾超长拖音触发阈值（毫秒）：收紧至 1400ms / 1150ms，杜绝普通慢词误拆。
    static let emphasisMinimumDurationMs: Double = 1_400
    static let phraseEndingEmphasisMinimumDurationMs: Double = 1_150
    static let emphasisMaxNonCJKCharacterCount: Int = 12
    static let emphasisMinMsPerNonCJKCharacter: Double = 110
    static let emphasisMinMsPerMultiCJKCharacter: Double = 220
    static let emphasisFullStrengthDurationMs: Double = 1_800

    /// 超长拖音极克制光学微膨增量（`1.016x`）、防笔画抖动的水平微张（`0.008em`）与洁净白光参数。
    static let emphasisMaxScaleDelta: CGFloat = 0.016
    static let backgroundEmphasisScale: CGFloat = 0.6
    static let emphasisBreathingSpread: CGFloat = 0.90
    static let emphasisMaxHorizontalShiftRatio: CGFloat = 0.008
    static let emphasisMaxGlow: CGFloat = 0.68
    static let glowShadowAlphaFactor: CGFloat = 0.38

    static let featherRatio: CGFloat = 0.72
    static let minimumFeatherWidth: CGFloat = 12
    static let maximumFeatherWidth: CGFloat = 36
    static let featherStopCount = 13
    static let gapBridgeMs: Double = 120
    static let minimumBridgeMs: Double = 40

    static let releaseDurationMs: Double = 520
    static let liftReleaseHoldThreshold: CGFloat = 0.55
    static let defaultUpcomingHorizonMs: Double = 600
    static let minimumVisibleGlow: CGFloat = 0.01
    static let minimumTransparencyLayerPadding: CGFloat = 8

    // MARK: - 光滑基础曲线与临界阻尼弹簧

    /// 五次平滑曲线 `u³(10 - 15u + 6u²)`（两端一阶、二阶导数均为 `0`）。
    static func quinticSmoothstep(_ value: Double) -> Double {
        let u = min(max(value, 0), 1)
        return u * u * u * (10 - 15 * u + 6 * u * u)
    }

    /// 标准三次 smoothstep（`[0, 1] -> [0, 1]`，两端一阶导数为 `0`）。
    static func smoothstep(_ value: Double) -> Double {
        let u = min(max(value, 0), 1)
        return u * u * (3 - 2 * u)
    }

    /// 三次 ease-out（兼容辅助曲线）。
    static func easeOutCubic(_ value: Double) -> Double {
        let u = min(max(value, 0), 1)
        let inverse = 1 - u
        return 1 - inverse * inverse * inverse
    }

    /// 归一化临界阻尼弹簧响应 `1 - (1 + ωt)e^{-ωt}`：
    /// `elapsedMs == 0` 时值为 `0` 且一阶导数为 `0`（严格零初速），`elapsedMs >= settleMs` 时精准锁死靠岸 `1.0`，
    /// 全程严格单调递增、无回弹无截断跳变。
    static func criticallyDampedFloat(
        _ elapsedMs: Double,
        omega: Double = floatSpringOmega,
        settleMs: Double = wholeWordSettleMs
    ) -> Double {
        guard elapsedMs.isFinite, elapsedMs > 0 else { return 0 }
        let safeSettle = max(1, settleMs.isFinite ? settleMs : wholeWordSettleMs)
        guard elapsedMs < safeSettle else { return 1 }
        let t = elapsedMs / 1_000.0
        let raw = 1.0 - (1.0 + omega * t) * exp(-omega * t)
        let maxT = safeSettle / 1_000.0
        let maxRaw = 1.0 - (1.0 + omega * maxT) * exp(-omega * maxT)
        return min(max(raw / max(maxRaw, 1e-6), 0), 1)
    }

    /// 计算普通词自适应缓浮临界阻尼靠岸时长（`clamp(durationMs * 1.35, 920...1200)`）。
    static func wholeWordSettleDuration(forDurationMs durationMs: Double) -> Double {
        let safeDuration = max(0, durationMs.isFinite ? durationMs : 0)
        return min(wholeWordMaxSettleMs, max(wholeWordMinSettleMs, safeDuration * 1.35))
    }

    /// `[0, 1]` 归一化临界阻尼缓浮便捷入口（向后兼容，严格零初速且单调）。
    static func organicFloatCurve(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        guard value < 1 else { return 1 }
        let settle = wholeWordMinSettleMs
        return criticallyDampedFloat(value * settle, omega: wholeWordSpringShape / (settle / 1_000.0), settleMs: settle)
    }

    /// 彻底无平顶的光滑单峰呼吸钟形波：`sin²(π · u^0.84)`，两端值与一阶导数均为 `0`，约 `u ≈ 0.44` 达峰 `1.0`。
    static func smoothCrestBell(_ value: Double) -> Double {
        guard value.isFinite, value > 0, value < 1 else { return 0 }
        let sine = sin(.pi * pow(value, 0.84))
        return sine * sine
    }

    // MARK: - 扫词、词级柔边与等效进度

    /// 按字号计算基准柔边宽度（点，限制在 `[minimumFeatherWidth, maximumFeatherWidth]`）。
    static func featherWidth(fontSize: CGFloat) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        return min(maximumFeatherWidth, max(minimumFeatherWidth, safeFont * featherRatio))
    }

    /// 按字号与逻辑词实测宽度自适应收窄词级柔边，避免短词整体发糊。
    static func wordFeatherWidth(fontSize: CGFloat, wordWidth: CGFloat) -> CGFloat {
        let base = featherWidth(fontSize: fontSize)
        guard wordWidth.isFinite, wordWidth > 0 else { return base }
        return min(base, max(minimumFeatherWidth, wordWidth * 0.85))
    }

    /// 柔边渐变停靠点（左侧 1 → 右侧 0，按五次平滑曲线采样）。
    static func featherStops() -> [(location: CGFloat, alpha: CGFloat)] {
        let count = max(2, featherStopCount)
        return (0..<count).map { index in
            let location = Double(index) / Double(count - 1)
            return (CGFloat(location), CGFloat(1 - quinticSmoothstep(location)))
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
}

// MARK: - 像素对齐整词浮升、超长拖音宽波浪、空间守卫与分离式退场

extension KaraokeWaveEnvelope {
    /// 已唱词上浮靠岸后的整设备像素稳态高度（点；1x 屏主唱精准对齐 `-2.00px`，2x 屏精准对齐整物理像素）。
    static func sustainedLiftAmplitude(
        fontSize: CGFloat,
        isBackground: Bool,
        backingScaleFactor: CGFloat = 2.0
    ) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let scale = max(1, backingScaleFactor.isFinite ? backingScaleFactor : 2.0)
        let raw = safeFont * sustainedLiftRatio * (isBackground ? backgroundLiftScale : 1.0)
        let snapped = (raw * scale).rounded() / scale
        if !isBackground {
            let minimumMainLift = (max(1.5, 2.0 / scale) * scale).rounded() / scale
            return max(snapped, minimumMainLift)
        }
        return max(1.0 / scale, snapped)
    }

    /// 额外波峰增量（普通词 `0`；超长拖音满强度 `0.012em`，30pt 约 `+0.36pt` 轻柔呼吸拱顶）。
    static func crestLiftAmplitude(fontSize: CGFloat, emphasized: Bool, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let ratio = emphasized ? emphasisCrestLiftRatio : normalCrestLiftRatio
        return safeFont * ratio * (isBackground ? backgroundLiftScale : 1.0)
    }

    /// 满强度最大总上浮幅度（点）。
    static func peakLiftAmplitude(
        fontSize: CGFloat,
        emphasized: Bool,
        isBackground: Bool,
        backingScaleFactor: CGFloat = 2.0
    ) -> CGFloat {
        sustainedLiftAmplitude(fontSize: fontSize, isBackground: isBackground, backingScaleFactor: backingScaleFactor)
            + crestLiftAmplitude(fontSize: fontSize, emphasized: emphasized, isBackground: isBackground)
    }

    /// 稳态上浮幅度（点，兼容接口）。
    static func liftAmplitude(fontSize: CGFloat, isBackground: Bool, backingScaleFactor: CGFloat = 2.0) -> CGFloat {
        sustainedLiftAmplitude(fontSize: fontSize, isBackground: isBackground, backingScaleFactor: backingScaleFactor)
    }

    /// 普通词整词自适应临界阻尼缓浮位移（点；flipped 坐标系向上为负；起唱前严格 `0`，到顶锁死绝不回落）。
    static func wholeWordLiftY(
        startMs: Double,
        endMs: Double,
        atVisualMs visualMs: Double,
        style: KaraokeLiftStyle
    ) -> CGFloat {
        guard visualMs.isFinite, visualMs > startMs else { return 0 }
        let settle = wholeWordSettleDuration(forDurationMs: max(0, endMs - startMs))
        let omega = wholeWordSpringShape / (settle / 1_000.0)
        let lift = sustainedLiftAmplitude(
            fontSize: style.fontSize, isBackground: style.isBackground, backingScaleFactor: style.backingScaleFactor
        ) * CGFloat(criticallyDampedFloat(visualMs - startMs, omega: omega, settleMs: settle))
        return -lift
    }

    /// 普通词整词临界阻尼单调上浮位移（便捷兼容接口，默认 `backingScaleFactor = 2.0`）。
    static func wholeWordLiftY(
        startMs: Double,
        endMs: Double,
        atVisualMs visualMs: Double,
        fontSize: CGFloat,
        isBackground: Bool
    ) -> CGFloat {
        wholeWordLiftY(
            startMs: startMs, endMs: endMs, atVisualMs: visualMs,
            style: KaraokeLiftStyle(fontSize: fontSize, isBackground: isBackground)
        )
    }

    /// 普通逻辑词整词临界阻尼单调上浮位移（支持传入 `backingScaleFactor`，5 参数合规）。
    static func wholeWordLiftY(
        for metrics: KaraokeWordMetrics,
        atVisualMs visualMs: Double,
        fontSize: CGFloat,
        isBackground: Bool,
        backingScaleFactor: CGFloat = 2.0
    ) -> CGFloat {
        wholeWordLiftY(
            startMs: metrics.startMs, endMs: metrics.endMs, atVisualMs: visualMs,
            style: KaraokeLiftStyle(
                fontSize: fontSize, isBackground: isBackground, backingScaleFactor: backingScaleFactor
            )
        )
    }

    /// 单词段等效垂直位移（便捷兼容接口；无文本语境时按整词紧凑临界阻尼曲线计算）。
    static func liftY(
        for word: LyricsWordProgress,
        atVisualMs visualMs: Double,
        fontSize: CGFloat,
        isBackground: Bool
    ) -> CGFloat {
        guard visualMs.isFinite else {
            return word.progress > 0 ? -sustainedLiftAmplitude(fontSize: fontSize, isBackground: isBackground) : 0
        }
        return wholeWordLiftY(
            startMs: Double(word.effectiveStartMs), endMs: Double(word.effectiveEndMs),
            atVisualMs: visualMs, fontSize: fontSize, isBackground: isBackground
        )
    }

    /// 判断逻辑词是否达到超长拖音或句尾显著延音强调条件（句中 `>= 1400ms` / 句尾 `>= 1150ms`）。
    static func isEmphasized(_ metrics: KaraokeWordMetrics) -> Bool {
        guard metrics.coreCharacterCount > 0 else { return false }
        let threshold = metrics.isPhraseEnding ? phraseEndingEmphasisMinimumDurationMs : emphasisMinimumDurationMs
        guard metrics.durationMs >= threshold else { return false }
        if !metrics.containsCJK && metrics.coreCharacterCount > 1 {
            guard metrics.coreCharacterCount <= emphasisMaxNonCJKCharacterCount else { return false }
            return metrics.durationMs / Double(metrics.coreCharacterCount) >= emphasisMinMsPerNonCJKCharacter
        }
        if metrics.containsCJK && metrics.coreCharacterCount > 1 {
            return metrics.durationMs / Double(metrics.coreCharacterCount) >= emphasisMinMsPerMultiCJKCharacter
        }
        return true
    }

    /// 无文本语境下的单词段强调判定（按默认句中阈值）。
    static func isEmphasized(_ word: LyricsWordProgress) -> Bool {
        Double(word.effectiveEndMs) - Double(word.effectiveStartMs) >= emphasisMinimumDurationMs
    }

    /// 是否展开逐字母宽缓波浪与柔光：仅对满足超长拖音条件且核心字符数 `>= 2` 的词启用。
    static func usesPerCharacterWave(_ metrics: KaraokeWordMetrics) -> Bool {
        isEmphasized(metrics) && metrics.coreCharacterCount >= 2
    }

    /// 长音强调强度（`0...1`）：非强调词为 `0`，强调词自阈值平滑升至满强度，句尾温和增益。
    static func emphasisStrength(for metrics: KaraokeWordMetrics) -> CGFloat {
        guard isEmphasized(metrics) else { return 0 }
        let threshold = metrics.isPhraseEnding ? phraseEndingEmphasisMinimumDurationMs : emphasisMinimumDurationMs
        let denominator = max(1, emphasisFullStrengthDurationMs - threshold)
        let raw = 0.56 + 0.44 * smoothstep((metrics.durationMs - threshold) / denominator)
        let boosted = metrics.isPhraseEnding ? raw * 1.12 : raw
        return CGFloat(min(max(boosted, 0), 1))
    }

    /// 计算超长拖音单字或单字母在 `visualMs` 的实时波浪包络（支持 `backingScaleFactor` 像素对齐）。
    static func emphasizedSample(
        for metrics: KaraokeWordMetrics,
        characterTimeRange: ClosedRange<Double>,
        atVisualMs visualMs: Double,
        style: KaraokeLiftStyle
    ) -> KaraokeEmphasisSample {
        guard visualMs.isFinite else { return KaraokeEmphasisSample(liftY: 0, pulse: 0, scale: 1, glow: 0) }
        let strength = emphasisStrength(for: metrics)
        guard strength > 0 else {
            let lift = wholeWordLiftY(
                startMs: metrics.startMs, endMs: metrics.endMs, atVisualMs: visualMs, style: style
            )
            return KaraokeEmphasisSample(liftY: lift, pulse: 0, scale: 1, glow: 0)
        }
        let charStart = max(metrics.startMs, min(characterTimeRange.lowerBound, metrics.endMs))
        let charEnd = max(charStart, min(characterTimeRange.upperBound, metrics.endMs))
        let charSpan = charEnd - charStart
        let elapsed = visualMs - charStart
        guard elapsed > 0 else { return KaraokeEmphasisSample(liftY: 0, pulse: 0, scale: 1, glow: 0) }

        let baseRise = criticallyDampedFloat(elapsed, omega: letterFloatOmega, settleMs: letterFloatSettleMs)
        let clampedWave = min(
            letterWaveMaxDurationMs,
            max(letterWaveMinDurationMs, max(charSpan * 2.4, metrics.durationMs * 0.55))
        )
        // 多字母词保持 920...1350ms 温和宽波收束；单字超长音（charSpan > 1350ms）完整覆盖发声期并在词尾后 300ms 内收束。
        let waveSpan = charSpan > letterWaveMaxDurationMs ? charSpan + letterPulseTailMs : clampedWave
        let pulse = CGFloat(smoothCrestBell(elapsed / max(1, waveSpan))) * strength

        let sustained = sustainedLiftAmplitude(
            fontSize: style.fontSize, isBackground: style.isBackground, backingScaleFactor: style.backingScaleFactor
        )
        let emphasisCrest = crestLiftAmplitude(fontSize: style.fontSize, emphasized: true, isBackground: style.isBackground)
        let bgScale: CGFloat = style.isBackground ? backgroundEmphasisScale : 1.0
        let liftY = -(sustained * CGFloat(baseRise) + emphasisCrest * pulse)
        let scale = 1 + emphasisMaxScaleDelta * bgScale * pulse
        let glow = emphasisMaxGlow * bgScale * pulse
        return KaraokeEmphasisSample(liftY: liftY, pulse: pulse, scale: scale, glow: glow)
    }

    /// 兼容 5 参数重载（默认 `backingScaleFactor = 2.0`）。
    static func emphasizedSample(
        for metrics: KaraokeWordMetrics,
        characterTimeRange: ClosedRange<Double>,
        atVisualMs visualMs: Double,
        fontSize: CGFloat,
        isBackground: Bool
    ) -> KaraokeEmphasisSample {
        emphasizedSample(
            for: metrics, characterTimeRange: characterTimeRange, atVisualMs: visualMs,
            style: KaraokeLiftStyle(fontSize: fontSize, isBackground: isBackground)
        )
    }

    /// 空间前沿守卫权重（`0...1`）：在前沿左进该字符前（`glyphRect.minX >= frontX + feather * 0.35`）严格为 `0`，
    /// 随前沿掠过字形以五次平滑曲线升至 `1`，确保未唱灰字母绝不提前发胖或发光。
    static func spatialEmphasisWeight(glyphRect: CGRect, frontX: CGFloat, featherWidth: CGFloat) -> CGFloat {
        guard glyphRect.minX.isFinite, frontX.isFinite, featherWidth.isFinite else { return 0 }
        let safeFeather = max(0, featherWidth)
        let entryFrontX = glyphRect.minX - safeFeather * 0.35
        guard frontX > entryFrontX else { return 0 }
        let fullFrontX = max(glyphRect.minX + 2, glyphRect.maxX)
        let span = max(2, fullFrontX - entryFrontX)
        return CGFloat(quinticSmoothstep(Double((frontX - entryFrontX) / span)))
    }

    /// 词内字符相对词水平中心的微张防挤压水平位移（点，未缩放时严格为 `0`）。
    static func emphasisHorizontalOffset(
        characterMidX: CGFloat,
        wordMidX: CGFloat,
        scale: CGFloat,
        fontSize: CGFloat
    ) -> CGFloat {
        let extraScale = max(0, scale - 1)
        guard extraScale > 0.0001, characterMidX.isFinite, wordMidX.isFinite else { return 0 }
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let limit = safeFont * emphasisMaxHorizontalShiftRatio
        let raw = (characterMidX - wordMidX) * extraScale * emphasisBreathingSpread
        return min(max(raw, -limit), limit)
    }

    /// 光晕模糊半径（点），随字号与当前光晕强度联动并设上限，清透通亮且控制光栅化开销。
    static func glowBlur(fontSize: CGFloat, glow: CGFloat, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let base = max(5, min(11, safeFont * 0.30))
        let clampedGlow = min(max(glow, 0), 1)
        return base * (0.68 + 0.32 * clampedGlow) * (isBackground ? 0.75 : 1.0)
    }

    /// 上浮、宽拱波峰、微膨胀、水平微张与洁净白光在单侧所需的最大绘制外扩（点）。
    static func maximumMotionExtent(fontSize: CGFloat, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let lift = peakLiftAmplitude(fontSize: safeFont, emphasized: true, isBackground: isBackground)
        let scale = safeFont * (emphasisMaxScaleDelta * 0.5 + emphasisMaxHorizontalShiftRatio)
        let glow = glowBlur(fontSize: safeFont, glow: emphasisMaxGlow, isBackground: isBackground) * 1.5
        return ceil(lift + scale + glow + 2)
    }

    /// 整句回落系数：`1` 为完全附着，随时间以五次平滑曲线收敛到 `0`（用于已唱亮度、微膨胀与光晕收回）。
    static func releaseFactor(elapsedMs: Double) -> CGFloat {
        guard elapsedMs.isFinite else { return 0 }
        return CGFloat(1 - quinticSmoothstep(elapsedMs / releaseDurationMs))
    }

    /// 分离式退场上浮保持系数：退场前半程（`release >= 0.55`）恒为 `1.0` 防句子刚唱完就在眼前往下塌落，
    /// 进入后半程（文字已淡暗离开视觉焦点）再以五次平滑曲线悄然收回至 `0`。
    static func liftReleaseFactor(fromReleaseFactor release: CGFloat) -> CGFloat {
        guard release.isFinite, release > 0 else { return 0 }
        guard release < liftReleaseHoldThreshold else { return 1 }
        return CGFloat(quinticSmoothstep(Double(release / liftReleaseHoldThreshold)))
    }
}
