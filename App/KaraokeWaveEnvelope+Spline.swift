import CoreGraphics
import Foundation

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

/// 整句连续扫词前沿轨迹（Fritsch–Carlson 保单调三次 Hermite 样条，全程单调不减且变速平滑，无 AppKit 依赖）。
///
/// - 首词从 `a₀ - f/2` 起扫（柔边整体位于首字左外，起唱瞬间不突亮）；
/// - 末词推进到 `bₙ + f/2` 止（柔边整体越过末字，句尾完整全亮）；
/// - 词间无时间空隙（`< minimumBridgeMs`）时并入上一词尾部连续扫过；
///   有时间空隙时前沿在停顿期水平保持（`d_k == 0` 两侧切线置 `0`），并在下一词前至多 `gapBridgeMs` 内平滑滑过；
/// - 严格递增时间子段采用加权调和切线与 `α² + β² <= 9` 单调圆约束，消除相邻词快慢切换拐点的折角速度突变。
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
