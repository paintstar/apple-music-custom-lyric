import CoreGraphics
import Foundation
import ShinLyricsEngine

/// 单条逻辑歌词经 TextKit 折行后的物理行切片。
struct KaraokePhysicalLine {
    let glyphRange: NSRange
    let characterRange: NSRange
    let lineFragmentRect: CGRect
    let usedRect: CGRect
    /// 该物理行统一锁定的垂直缩放基准线（文本容器坐标），确保高低字母缩放时基线严格共线不歪斜。
    let scaleAnchorY: CGFloat

    init(
        glyphRange: NSRange,
        characterRange: NSRange,
        lineFragmentRect: CGRect,
        usedRect: CGRect,
        scaleAnchorY: CGFloat? = nil
    ) {
        self.glyphRange = glyphRange
        self.characterRange = characterRange
        self.lineFragmentRect = lineFragmentRect
        self.usedRect = usedRect
        self.scaleAnchorY = scaleAnchorY ?? usedRect.midY
    }
}

/// 词段或子音节在一维扫词轴上的时间与水平区间。
///
/// 扫词轴把同一句歌词的各物理折行按字形宽度首尾拼接成一条直线，
/// 跨折行时前沿从上一行行尾自然延续到下一行行首，不在折行处断裂。
struct KaraokeAxisWord: Equatable, Sendable {
    let startMs: Double
    let endMs: Double
    let axisStart: CGFloat
    let axisEnd: CGFloat
}

/// 连续扫词前沿轨迹（Fritsch–Carlson 保单调三次 Hermite 样条，全程单调不减且变速平滑，无 AppKit 依赖）。
///
/// 既可服务逻辑词内部单音节/多音节（如 `our`+`selves`）的词级精准扫光，也服务整句连续扫光轨迹测试：
/// - 首音节从 `a₀ - f/2` 起扫（柔边整体位于词首左外，未唱前 100% 保持纯净未唱底色）；
/// - 末音节推进到 `bₙ + f/2` 止（柔边整体越过词尾，唱完瞬间 100% 锐利纯白）；
/// - 音节间无时间空隙（`< minimumBridgeMs`）时并入上一音节尾部连续扫过；
///   有短时间空隙时前沿在停顿期水平保持（`d_k == 0` 两侧切线置 `0`），并在下一音节前至多 `gapBridgeMs` 内平滑滑过；
/// - 严格递增时间子段采用加权调和切线与 `α² + β² <= 9` 单调圆约束，保证音节交界 $C^1$ 连续且零速度折角。
struct KaraokeSweepTrack: Equatable, Sendable {
    struct Knot: Equatable, Sendable {
        let timeMs: Double
        let axis: CGFloat
    }

    let knots: [Knot]
    private let tangents: [Double]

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
        let sanitized = Self.sanitizeKnots(raw)
        self.knots = sanitized
        self.tangents = Self.computeMonotoneTangents(for: sanitized)
    }

    /// 指定视觉时刻的前沿中心轴坐标；无词段时返回极小值（整句保持未唱）。
    func position(atVisualMs visualMs: Double) -> CGFloat {
        guard let first = knots.first, let last = knots.last else { return -.greatestFiniteMagnitude }
        guard visualMs.isFinite else { return first.axis }
        if visualMs < first.timeMs { return first.axis }
        if visualMs >= last.timeMs { return last.axis }

        // 二分定位最后一个 `timeMs <= visualMs` 的节点；同时刻跳变节点取最后者以瞬时跨越零时长段。
        var lower = 0
        var upper = knots.count - 1
        while lower < upper {
            let middle = (lower + upper + 1) / 2
            if knots[middle].timeMs <= visualMs { lower = middle } else { upper = middle - 1 }
        }
        let rightIndex = min(lower + 1, knots.count - 1)
        let left = knots[lower]
        let right = knots[rightIndex]
        let span = right.timeMs - left.timeMs
        guard span > 0 else { return right.axis }
        let y0 = Double(left.axis)
        let y1 = Double(right.axis)
        guard y1 > y0 else { return left.axis }

        let u = min(max((visualMs - left.timeMs) / span, 0), 1)
        let u2 = u * u
        let u3 = u2 * u
        let h00 = 2 * u3 - 3 * u2 + 1
        let h10 = u3 - 2 * u2 + u
        let h01 = -2 * u3 + 3 * u2
        let h11 = u3 - u2
        let interpolated = h00 * y0 + h10 * span * tangents[lower] + h01 * y1 + h11 * span * tangents[rightIndex]
        return CGFloat(min(max(interpolated, y0), y1))
    }

    // MARK: - 节点清洗与 Fritsch–Carlson 保单调切线

    private static func sanitizeKnots(_ raw: [Knot]) -> [Knot] {
        var sanitized: [Knot] = []
        sanitized.reserveCapacity(raw.count)
        for knot in raw where knot.timeMs.isFinite && knot.axis.isFinite {
            if let last = sanitized.last {
                let clampedTime = max(knot.timeMs, last.timeMs)
                let clampedAxis = max(knot.axis, last.axis)
                // 合并完全重合的交界点，使相邻词在公共时刻保持一阶导数连续；保留零时长轴跳变点。
                if clampedTime == last.timeMs && clampedAxis == last.axis {
                    continue
                }
                if clampedTime == last.timeMs,
                   sanitized.count >= 2,
                   sanitized[sanitized.count - 2].timeMs == clampedTime {
                    sanitized[sanitized.count - 1] = Knot(timeMs: clampedTime, axis: clampedAxis)
                } else {
                    sanitized.append(Knot(timeMs: clampedTime, axis: clampedAxis))
                }
            } else {
                sanitized.append(knot)
            }
        }
        return sanitized
    }

    private static func computeMonotoneTangents(for knots: [Knot]) -> [Double] {
        let count = knots.count
        guard count >= 2 else { return Array(repeating: 0, count: count) }
        var tangents = Array(repeating: 0.0, count: count)
        var chainStart = 0
        while chainStart < count - 1 {
            if knots[chainStart + 1].timeMs <= knots[chainStart].timeMs {
                chainStart += 1
                continue
            }
            var chainEnd = chainStart + 1
            while chainEnd < count - 1, knots[chainEnd + 1].timeMs > knots[chainEnd].timeMs {
                chainEnd += 1
            }
            populateChainTangents(knots: knots, start: chainStart, end: chainEnd, tangents: &tangents)
            chainStart = chainEnd + 1
        }
        return tangents
    }

    private static func populateChainTangents(
        knots: [Knot],
        start: Int,
        end: Int,
        tangents: inout [Double]
    ) {
        let intervalCount = end - start
        var spans = [Double]()
        var slopes = [Double]()
        spans.reserveCapacity(intervalCount)
        slopes.reserveCapacity(intervalCount)
        for index in 0..<intervalCount {
            let span = knots[start + index + 1].timeMs - knots[start + index].timeMs
            let delta = Double(knots[start + index + 1].axis - knots[start + index].axis)
            spans.append(span)
            slopes.append(span > 0 ? max(0, delta / span) : 0)
        }
        if intervalCount == 1 {
            tangents[start] = slopes[0]
            tangents[end] = slopes[0]
            return
        }
        tangents[start] = endpointTangent(
            hPrimary: spans[0], hAdjacent: spans[1], dPrimary: slopes[0], dAdjacent: slopes[1]
        )
        tangents[end] = endpointTangent(
            hPrimary: spans[intervalCount - 1], hAdjacent: spans[intervalCount - 2],
            dPrimary: slopes[intervalCount - 1], dAdjacent: slopes[intervalCount - 2]
        )
        for index in 1..<intervalCount {
            let leftSlope = slopes[index - 1]
            let rightSlope = slopes[index]
            if leftSlope > 0 && rightSlope > 0 {
                let w1 = 2 * spans[index] + spans[index - 1]
                let w2 = spans[index] + 2 * spans[index - 1]
                tangents[start + index] = (w1 + w2) / (w1 / leftSlope + w2 / rightSlope)
            } else {
                tangents[start + index] = 0
            }
        }
        for index in 0..<intervalCount {
            let slope = slopes[index]
            if slope <= 0 {
                tangents[start + index] = 0
                tangents[start + index + 1] = 0
                continue
            }
            let alpha = max(0, tangents[start + index] / slope)
            let beta = max(0, tangents[start + index + 1] / slope)
            let radiusSquared = alpha * alpha + beta * beta
            let scale = radiusSquared > 9 ? 3.0 / radiusSquared.squareRoot() : 1.0
            tangents[start + index] = scale * alpha * slope
            tangents[start + index + 1] = scale * beta * slope
        }
    }

    private static func endpointTangent(
        hPrimary: Double,
        hAdjacent: Double,
        dPrimary: Double,
        dAdjacent: Double
    ) -> Double {
        guard dPrimary > 0, hPrimary + hAdjacent > 0 else { return 0 }
        let raw = ((2 * hPrimary + hAdjacent) * dPrimary - hPrimary * dAdjacent) / (hPrimary + hAdjacent)
        guard raw > 0 else { return 0 }
        return min(raw, 3 * dPrimary)
    }
}

// MARK: - 文本分析与帧驱动时间窗口（纯 Foundation，无 AppKit 依赖）

extension KaraokeWaveEnvelope {
    /// 判断 Unicode 标量是否属于汉字、平假名、片假名、韩文音节或兼容表意文字。
    static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x11FF, 0x3005...0x3006, 0x3040...0x309F, 0x30A0...0x30FF,
             0x3130...0x318F, 0x31F0...0x31FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF66...0xFF9F,
             0x20000...0x2EBEF, 0x2F800...0x2FA1F, 0x30000...0x323AF:
            return true
        default:
            return false
        }
    }

    /// 检测字符串是否包含 CJK 字符。
    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isCJKScalar)
    }

    /// 判断单个组合字符是否属于词核心字符（字母、数字或 CJK 字符；非空白、非纯标点符号）。
    static func isCoreWordCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            isCJKScalar(scalar) || scalar.properties.isAlphabetic || scalar.properties.numericType != nil
        }
    }

    /// 从词文本与时间戳提取 `KaraokeWordMetrics`（去除首尾空白并剥离尾部非词内标点/符号）。
    static func wordMetrics(
        text: String,
        startMs: Double,
        endMs: Double,
        isPhraseEnding: Bool
    ) -> KaraokeWordMetrics {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCJK = containsCJK(trimmed)
        var coreEnd = trimmed.endIndex
        while coreEnd > trimmed.startIndex {
            let previous = trimmed.index(before: coreEnd)
            if isCoreWordCharacter(trimmed[previous]) { break }
            coreEnd = previous
        }
        return KaraokeWordMetrics(
            startMs: startMs,
            endMs: max(startMs, endMs),
            coreCharacterCount: trimmed[..<coreEnd].count,
            containsCJK: hasCJK,
            isPhraseEnding: isPhraseEnding
        )
    }

    /// 判断逻辑词是否处于完全静止态（尚未起浮或全部字符波峰、微膨胀与光晕均已回舒落定）。
    static func isWordWaveStatic(for metrics: KaraokeWordMetrics, atVisualMs visualMs: Double) -> Bool {
        guard visualMs.isFinite else { return true }
        let window = animationWindow(for: metrics)
        return visualMs <= window.start || visualMs >= window.end
    }

    /// 判断单词段是否处于完全静止态（无文本语境兼容接口）。
    static func isWordWaveStatic(for word: LyricsWordProgress, atVisualMs visualMs: Double) -> Bool {
        guard visualMs.isFinite else { return true }
        let window = animationWindow(for: word)
        return visualMs <= window.start || visualMs >= window.end
    }

    /// 精确计算逻辑词仍可能产生视觉变化（扫光、临界阻尼缓浮或长音宽波浪收束）的时间窗口 `[start, end)`。
    static func animationWindow(for metrics: KaraokeWordMetrics) -> (start: Double, end: Double) {
        let start = metrics.startMs
        let end = max(start, metrics.endMs)
        let duration = end - start
        let windowStart = start - liftLeadMs
        guard isEmphasized(metrics) else {
            let settle = wholeWordSettleDuration(forDurationMs: duration)
            return (windowStart, max(end, start + settle))
        }
        let maxTail = max(letterFloatSettleMs, letterWaveMaxDurationMs)
        let latestEnd = usesPerCharacterWave(metrics)
            ? end + maxTail
            : max(end + letterPulseTailMs, start + maxTail)
        return (windowStart, max(end, latestEnd))
    }

    /// 无文本语境下的单词段保守动画窗口（覆盖 920...1200ms 临界阻尼缓浮靠岸与长音宽波浪收束，确保准时停帧）。
    static func animationWindow(for word: LyricsWordProgress) -> (start: Double, end: Double) {
        let start = Double(word.effectiveStartMs)
        return conservativeWordWindow(startMs: start, endMs: max(start, Double(word.effectiveEndMs)))
    }

    /// 句中是否仍有词处于扫光、临界阻尼缓浮或长音宽波浪收尾窗口内（全部静止时返回 `false`，静默停顿期零无效重绘）。
    static func isAnimating(wordProgresses: [LyricsWordProgress], atVisualMs visualMs: Double) -> Bool {
        guard visualMs.isFinite else { return false }
        return animationWindows(for: wordProgresses).contains { visualMs >= $0.start && visualMs < $0.end }
    }

    /// 是否仍需保持高刷帧驱动：整句自首词前瞻窗口至末词完全靠岸期间持续保活（避免句中停顿 >600ms 时停帧导致下词瞬移），
    /// 末词靠岸静止后立即停帧省电。
    static func needsFrameDriver(
        wordProgresses: [LyricsWordProgress],
        atVisualMs visualMs: Double,
        upcomingHorizonMs: Double = defaultUpcomingHorizonMs
    ) -> Bool {
        guard visualMs.isFinite else { return false }
        let windows = animationWindows(for: wordProgresses)
        guard let minStart = windows.map(\.start).min(),
              let maxEnd = windows.map(\.end).max() else { return false }
        let horizon = max(0, upcomingHorizonMs)
        return visualMs >= minStart - horizon && visualMs < maxEnd
    }

    private static func conservativeWordWindow(startMs: Double, endMs: Double) -> (start: Double, end: Double) {
        let safeEnd = max(startMs, endMs)
        let duration = safeEnd - startMs
        let windowStart = startMs - liftLeadMs
        let settle = wholeWordSettleDuration(forDurationMs: duration)
        let normalEnd = max(safeEnd, startMs + settle)
        guard duration >= phraseEndingEmphasisMinimumDurationMs else { return (windowStart, normalEnd) }
        let emphasisEnd = safeEnd + max(letterFloatSettleMs, letterWaveMaxDurationMs)
        return (windowStart, max(normalEnd, emphasisEnd))
    }

    /// 汇总每个词段及潜在紧邻多音节合并簇的保守动画窗口（防多音节拉丁词合并达到长音阈值后提前停帧）。
    private static func animationWindows(for wordProgresses: [LyricsWordProgress]) -> [(start: Double, end: Double)] {
        guard !wordProgresses.isEmpty else { return [] }
        var windows: [(start: Double, end: Double)] = []
        windows.reserveCapacity(wordProgresses.count + 4)
        var clusterStartMs: Double?
        var clusterEndMs: Double = 0
        var clusterCount = 0
        var previous: LyricsWordProgress?
        func flushCluster() {
            if clusterCount > 1, let start = clusterStartMs {
                windows.append(conservativeWordWindow(startMs: start, endMs: clusterEndMs))
            }
            clusterStartMs = nil; clusterEndMs = 0; clusterCount = 0
        }
        for word in wordProgresses {
            let start = Double(word.effectiveStartMs)
            let end = max(start, Double(word.effectiveEndMs))
            windows.append(conservativeWordWindow(startMs: start, endMs: end))
            if let prev = previous,
               prev.utf16Location + prev.utf16Length == word.utf16Location,
               max(prev.utf16Length, word.utf16Length) >= 2,
               start - Double(prev.effectiveEndMs) <= syllableMergeMaxGapMs {
                if clusterStartMs == nil {
                    clusterStartMs = Double(prev.effectiveStartMs)
                    clusterEndMs = max(Double(prev.effectiveStartMs), Double(prev.effectiveEndMs))
                    clusterCount = 1
                }
                clusterEndMs = max(clusterEndMs, end)
                clusterCount += 1
            } else {
                flushCluster()
            }
            previous = word
        }
        flushCluster()
        return windows
    }
}
