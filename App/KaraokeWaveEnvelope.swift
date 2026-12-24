import CoreGraphics
import Foundation
import ShinLyricsEngine

/// Apple Music 风格逐字空间波浪与前沿追光包络（纯时间/空间函数，无内部状态，主歌词面板与桌面悬浮歌词共用）。
///
/// - **保单调样条扫词**：见 `KaraokeSweepTrack`，结合 `1.08em` 五次平滑宽柔边；
/// - **逐字符空间连续波浪**：零初速 `quinticSmoothstep` 起势，由 `0.036em` 稳态微浮基底与波峰涌动叠加而成，
///   扫过后在 `crestSettleMs` 内柔和回舒落定至稳态基底，消除弹射起步与整词刚体跳台阶；
/// - **普通词不缩放、不发光**；
/// - **克制长音呼吸与前沿波峰追光（Frontier Bloom）**：仅时长 `>= emphasisMinimumDurationMs` 的拖音词做峰值 `1.038x`
///   行基线锁定微膨胀与水平防挤补偿，白光仅聚焦在扫词前沿附近，已唱过远端字符自动褪去白雾恢复锐利纯白；
/// - **整句回落**：离开活跃集合后以 `releaseFactor` 在 `releaseDurationMs` 内把上浮、已唱色与光晕一并收回。
enum KaraokeWaveEnvelope {
    /// 稳态微浮基底占字号比例（`0.036em`）；背景和声乘 `backgroundLiftScale`。
    static let sustainedLiftRatio: CGFloat = 0.036
    /// 普通词扫词波峰增量（`0.032em`，峰值总上浮 `0.068em`）。
    static let normalCrestLiftRatio: CGFloat = 0.032
    /// 长拖音词扫词波峰增量（`0.052em`，峰值总上浮 `0.088em`）。
    static let emphasisCrestLiftRatio: CGFloat = 0.052
    /// 兼容稳态基底别名。
    static let liftRatio: CGFloat = sustainedLiftRatio
    static let backgroundLiftScale: CGFloat = 0.6

    /// 上浮相对字符子区间起点的提前量（毫秒）：略早于前沿抵达零初速起势，与宽柔边视觉同步。
    static let liftLeadMs: Double = 55
    /// 单字符最短起浮时长（毫秒）：极短音节也以零初速五次曲线温柔涌起。
    static let minimumLiftRampMs: Double = 220
    /// 单字符最长起浮时长上限（毫秒）：长拖音在前半程平稳抵达波峰，不在句末才迟滞升起。
    static let maximumLiftRampMs: Double = 380
    /// 字符扫过/发声结束后波峰回舒至稳态基底的时长（毫秒）。
    static let crestSettleMs: Double = 340

    /// 宽柔边宽度占字号比例（`1.08em`）与最小宽度（点）。
    static let featherRatio: CGFloat = 1.08
    static let minimumFeatherWidth: CGFloat = 14
    /// 柔边渐变停靠点数量：13 点采样五次 smoothstep，呈现丝滑光学过渡。
    static let featherStopCount = 13
    /// 词间时间空隙内前沿滑过空格/标点的最长时长（毫秒）。
    static let gapBridgeMs: Double = 120
    /// 词间空隙短于该值（毫秒）时并入上一词尾部扫过，避免极短停顿再起步。
    static let minimumBridgeMs: Double = 40

    /// 强调长音阈值（毫秒）：`>= 950ms` 视为明显拖腔，仅此类词启用微膨胀与前沿追光。
    static let emphasisMinimumDurationMs: Double = 950
    /// 强调音节克制峰值放大增量（峰值 `1.038x`）；背景和声乘 `backgroundEmphasisScale`。
    static let emphasisMaxScaleDelta: CGFloat = 0.038
    static let backgroundEmphasisScale: CGFloat = 0.6
    /// 强调强度起势时长上限（毫秒，且不超过词时长的 40%）。
    static let emphasisRiseMs: Double = 300
    /// 强调音节唱完后缩放与余光回落时长（毫秒）。
    static let emphasisReleaseMs: Double = 420
    /// 单字符错峰膨胀的最大归一化进度跨度。
    static let emphasisMaxCharacterProgressSpan: Double = 0.45
    /// 词内字符水平微张呼吸补偿系数与最大单侧位移占字号比例。
    static let emphasisBreathingSpread: CGFloat = 0.85
    static let emphasisMaxHorizontalShiftRatio: CGFloat = 0.065

    /// 前沿波峰追光归一化峰值强度（配合绘制侧 `glowShadowAlphaFactor = 0.50` 使峰值白光 alpha 约为 `0.38`）。
    static let emphasisMaxGlow: CGFloat = 0.76
    static let glowShadowAlphaFactor: CGFloat = 0.50
    /// 前沿追光钟形窗口：前沿后方 `1.45 * feather` 内平滑衰减归零，前沿前方 `0.85 * feather` 内柔边预热。
    static let frontierTrailingFeatherMultiplier: CGFloat = 1.45
    static let frontierLeadingFeatherMultiplier: CGFloat = 0.85

    /// 整句离开活跃集合后的回落时长（毫秒）。
    static let releaseDurationMs: Double = 450
    /// 帧驱动前瞻窗口（毫秒）：大于 400ms 采样间隔 + 提前量，确保句内长空隙后不错过下一词起扫。
    static let defaultUpcomingHorizonMs: Double = 600
    /// 光晕可见阈值：低于此值直接跳过阴影光栅化。
    static let minimumVisibleGlow: CGFloat = 0.01
    /// 扫词前沿透明层四周最小外扩（点）。
    static let minimumTransparencyLayerPadding: CGFloat = 8

    // MARK: - 基础曲线

    /// 五次平滑曲线 `u³(10 - 15u + 6u²)`（两端一阶、二阶导数均为 `0`，零初速起势、零折角收尾）。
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

    // MARK: - 扫词与柔边

    /// 自适应宽柔边宽度（点）。
    static func featherWidth(fontSize: CGFloat) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        return max(minimumFeatherWidth, safeFont * featherRatio)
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

    // MARK: - 双分量空间连续波浪（稳态基底 + 波峰涌动回舒）

    /// 已唱字符回舒后的稳态微浮幅度（点，`0.036em`）。
    static func sustainedLiftAmplitude(fontSize: CGFloat, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        return safeFont * sustainedLiftRatio * (isBackground ? backgroundLiftScale : 1.0)
    }

    /// 字符处于活跃波峰时的附加涌动幅度（点，普通词 `0.032em` / 长音词 `0.052em`）。
    static func crestLiftAmplitude(fontSize: CGFloat, emphasized: Bool, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let ratio = emphasized ? emphasisCrestLiftRatio : normalCrestLiftRatio
        return safeFont * ratio * (isBackground ? backgroundLiftScale : 1.0)
    }

    /// 字符波峰总上浮幅度（点，普通词 `0.068em` / 长音词 `0.088em`）。
    static func peakLiftAmplitude(fontSize: CGFloat, emphasized: Bool, isBackground: Bool) -> CGFloat {
        sustainedLiftAmplitude(fontSize: fontSize, isBackground: isBackground)
            + crestLiftAmplitude(fontSize: fontSize, emphasized: emphasized, isBackground: isBackground)
    }

    /// 稳态上浮基底幅度（点）。
    static func liftAmplitude(fontSize: CGFloat, isBackground: Bool) -> CGFloat {
        sustainedLiftAmplitude(fontSize: fontSize, isBackground: isBackground)
    }

    /// 词内指定归一化空间子区间 `characterSpan`（`0...1`）在 `visualMs` 的垂直波浪位移（点，flipped 向上为负）。
    static func characterLiftY(
        for word: LyricsWordProgress,
        characterSpan: ClosedRange<Double>,
        atVisualMs visualMs: Double,
        fontSize: CGFloat,
        isBackground: Bool
    ) -> CGFloat {
        let sustained = sustainedLiftAmplitude(fontSize: fontSize, isBackground: isBackground)
        guard visualMs.isFinite else { return word.progress > 0 ? -sustained : 0 }
        let start = Double(word.effectiveStartMs)
        let duration = max(0, Double(word.effectiveEndMs) - start)
        let lower = min(max(characterSpan.lowerBound, 0), 1)
        let upper = min(max(characterSpan.upperBound, lower), 1)
        let charStart = start + duration * lower
        let charEnd = start + duration * upper

        let riseStart = charStart - liftLeadMs
        guard visualMs > riseStart else { return 0 }
        let riseDuration = max(minimumLiftRampMs, min(maximumLiftRampMs, (charEnd - charStart) + liftLeadMs))
        let rise = quinticSmoothstep((visualMs - riseStart) / riseDuration)

        let settleStart = max(charEnd, riseStart + riseDuration)
        let crestSettle: Double
        if visualMs <= settleStart {
            crestSettle = 1.0
        } else {
            crestSettle = 1.0 - quinticSmoothstep((visualMs - settleStart) / crestSettleMs)
        }
        let crest = crestLiftAmplitude(
            fontSize: fontSize,
            emphasized: isEmphasized(word),
            isBackground: isBackground
        )
        return -(sustained * CGFloat(rise) + crest * CGFloat(rise * crestSettle))
    }

    /// 单字符或整词等效垂直位移（点；flipped 坐标系中向上为负）。
    static func liftY(
        for word: LyricsWordProgress,
        atVisualMs visualMs: Double,
        fontSize: CGFloat,
        isBackground: Bool
    ) -> CGFloat {
        characterLiftY(
            for: word,
            characterSpan: 0...1,
            atVisualMs: visualMs,
            fontSize: fontSize,
            isBackground: isBackground
        )
    }

    /// 判断词内所有字符的波浪与强调是否均处于完全静止态（全部未起浮 `0` 或全部已回舒至稳态基底且无缩放光晕）。
    static func isWordWaveStatic(for word: LyricsWordProgress, atVisualMs visualMs: Double) -> Bool {
        guard visualMs.isFinite else { return true }
        let start = Double(word.effectiveStartMs)
        if visualMs <= start - liftLeadMs { return true }
        return visualMs >= animationWindow(for: word).end
    }

    // MARK: - 克制长音呼吸与前沿波峰追光（Frontier Bloom）

    static func isEmphasized(_ word: LyricsWordProgress) -> Bool {
        Double(word.effectiveEndMs) - Double(word.effectiveStartMs) >= emphasisMinimumDurationMs
    }

    /// 强调强度（`0...1`）：普通词恒为 `0`；长音词以五次平滑曲线起势与回落。
    static func emphasisIntensity(for word: LyricsWordProgress, atVisualMs visualMs: Double) -> CGFloat {
        guard isEmphasized(word), visualMs.isFinite else { return 0 }
        let start = Double(word.effectiveStartMs)
        let end = Double(word.effectiveEndMs)
        guard visualMs > start else { return 0 }
        let riseMs = max(1, min(emphasisRiseMs, (end - start) * 0.4))
        if visualMs <= end {
            return CGFloat(quinticSmoothstep((visualMs - start) / riseMs))
        }
        return CGFloat(1 - quinticSmoothstep((visualMs - end) / emphasisReleaseMs))
    }

    /// 强调词内占据归一化空间区间 `characterSpan` 的字符错峰权重：未达前沿右侧字符严格为 `0`。
    static func emphasisCharacterWeight(characterSpan: ClosedRange<Double>, progress: Double) -> CGFloat {
        let clamped = min(max(progress, 0), 1)
        let lower = min(max(characterSpan.lowerBound, 0), 1)
        guard clamped > lower else { return 0 }
        let upper = min(max(characterSpan.upperBound, lower), 1)
        let span = max(0.05, min(upper - lower, emphasisMaxCharacterProgressSpan))
        return CGFloat(quinticSmoothstep((clamped - lower) / span))
    }

    /// 按字符索引与总字符数计算错峰权重（等宽映射辅助接口）。
    static func emphasisCharacterWeight(index: Int, count: Int, progress: Double) -> CGFloat {
        let safeCount = max(1, count)
        let clampedIndex = min(max(index, 0), safeCount - 1)
        let lower = Double(clampedIndex) / Double(safeCount)
        let upper = Double(clampedIndex + 1) / Double(safeCount)
        return emphasisCharacterWeight(characterSpan: lower...upper, progress: progress)
    }

    /// 按字形真实几何位置与当前物理行扫词前沿 `frontX` 计算空间锁定膨胀权重：
    /// 未达前沿右侧字符（`glyphRect.minX >= frontX`）严格为 `0`，前沿扫过字形宽度区间时以五次曲线平滑升至 `1`。
    static func spatialEmphasisWeight(glyphRect: CGRect, frontX: CGFloat, featherWidth: CGFloat) -> CGFloat {
        guard glyphRect.minX.isFinite, frontX.isFinite, featherWidth.isFinite else { return 0 }
        let entryX = glyphRect.minX
        guard frontX > entryX else { return 0 }
        let fullX = max(entryX + 2, glyphRect.maxX)
        return CGFloat(quinticSmoothstep(Double((frontX - entryX) / (fullX - entryX))))
    }

    /// 强调字符缩放倍率（普通词、未达前沿右侧字符或强度为 `0` 时严格为 `1`）。
    static func emphasisScale(intensity: CGFloat, weight: CGFloat, isBackground: Bool) -> CGFloat {
        let delta = emphasisMaxScaleDelta * (isBackground ? backgroundEmphasisScale : 1.0)
        return 1 + delta * min(max(intensity, 0), 1) * min(max(weight, 0), 1)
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

    /// 前沿波峰追光局部钟形权重（`0...1`）：聚焦于 `[frontX - 1.45 * feather, frontX + 0.85 * feather]`，
    /// 已唱过远离前沿的字符自动衰减归零。
    static func frontierProximity(glyphMidX: CGFloat, frontX: CGFloat, featherWidth: CGFloat) -> CGFloat {
        guard glyphMidX.isFinite, frontX.isFinite, featherWidth.isFinite else { return 0 }
        let safeFeather = max(minimumFeatherWidth, featherWidth)
        let delta = glyphMidX - frontX
        if delta < 0 {
            let trailingSpan = frontierTrailingFeatherMultiplier * safeFeather
            guard -delta < trailingSpan else { return 0 }
            return CGFloat(1 - quinticSmoothstep(Double(-delta / trailingSpan)))
        }
        let leadingSpan = frontierLeadingFeatherMultiplier * safeFeather
        guard delta < leadingSpan else { return 0 }
        return CGFloat(1 - quinticSmoothstep(Double(delta / leadingSpan)))
    }

    /// 强调字符前沿追光强度（普通词或远离前沿时归零）。
    static func emphasisGlow(
        intensity: CGFloat,
        frontierProximity: CGFloat = 1,
        isBackground: Bool
    ) -> CGFloat {
        let clampedIntensity = min(max(intensity, 0), 1)
        let clampedProximity = min(max(frontierProximity, 0), 1)
        return emphasisMaxGlow * clampedIntensity * clampedProximity * (isBackground ? backgroundEmphasisScale : 1.0)
    }

    /// 光晕模糊半径（点），随字号与局部追光强度联动并设上限，控制阴影光栅化开销。
    static func glowBlur(fontSize: CGFloat, glow: CGFloat, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let base = max(5, min(11, safeFont * 0.30))
        let clampedGlow = min(max(glow, 0), 1)
        return base * (0.68 + 0.32 * clampedGlow) * (isBackground ? 0.75 : 1.0)
    }

    /// 波峰上浮、微膨胀与追光在单侧所需的最大绘制外扩（点）。
    static func maximumMotionExtent(fontSize: CGFloat, isBackground: Bool) -> CGFloat {
        let safeFont = max(1, fontSize.isFinite ? fontSize : 26)
        let lift = peakLiftAmplitude(fontSize: safeFont, emphasized: true, isBackground: isBackground)
        let scale = safeFont * (emphasisMaxScaleDelta * 0.5 + emphasisMaxHorizontalShiftRatio)
        let glow = glowBlur(fontSize: safeFont, glow: emphasisMaxGlow, isBackground: isBackground) * 1.5
        return ceil(lift + scale + glow + 2)
    }

    // MARK: - 整句回落与帧驱动

    /// 整句回落系数：`1` 为完全附着，随时间以五次平滑曲线收敛到 `0`。
    static func releaseFactor(elapsedMs: Double) -> CGFloat {
        guard elapsedMs.isFinite else { return 0 }
        return CGFloat(1 - quinticSmoothstep(elapsedMs / releaseDurationMs))
    }

    /// 单词（含全部子字符波峰回舒与长音余光收尾）仍可能产生视觉变化的时间窗口 `[start, end)`。
    static func animationWindow(for word: LyricsWordProgress) -> (start: Double, end: Double) {
        let start = Double(word.effectiveStartMs)
        let end = max(start, Double(word.effectiveEndMs))
        let windowStart = start - max(liftLeadMs, gapBridgeMs)
        let singleRiseDuration = max(minimumLiftRampMs, min(maximumLiftRampMs, (end - start) + liftLeadMs))
        let singleSettleStart = max(end, start - liftLeadMs + singleRiseDuration)
        let latestSettleStart: Double
        if word.utf16Length > 1 {
            latestSettleStart = max(singleSettleStart, end - liftLeadMs + minimumLiftRampMs)
        } else {
            latestSettleStart = singleSettleStart
        }
        let crestSettleEnd = latestSettleStart + crestSettleMs
        let emphasisEnd = isEmphasized(word) ? end + emphasisReleaseMs : end
        return (windowStart, max(crestSettleEnd, emphasisEnd, end))
    }

    /// 句中是否仍有词处于扫词、空间波浪涌起/回舒或长音余光窗口内（全部静止时返回 `false`）。
    static func isAnimating(wordProgresses: [LyricsWordProgress], atVisualMs visualMs: Double) -> Bool {
        guard visualMs.isFinite else { return false }
        return wordProgresses.contains { word in
            let window = animationWindow(for: word)
            return visualMs >= window.start && visualMs < window.end
        }
    }

    /// 是否仍需保持高刷帧驱动：存在活跃动效，或前瞻窗口内即将起扫下一词。
    /// 全部词唱完、波峰回舒落定且长音回落后立即返回 `false`，以便停帧省电。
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
