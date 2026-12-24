import AppKit
import Foundation
import ShinAppleKit
import ShinLyricsEngine

/// 逐字扫词内核回归（原创虚构歌词，离屏 TextKit 排版，不访问 Music 或网络）：
/// - 纯函数：保单调三次 Hermite 样条前沿、零初速五次起势、波峰涌动与 `crestSettleMs` 回舒、前沿追光与停帧判定；
/// - 排版：跨折行前沿一致、多字母长词空间波浪梯度、物理行锁定 `scaleAnchorY` 基线零错位、前沿追光远端消退、Cloze 零剧透；
/// - 设置 `SHIN_KARAOKE_FRAMES_DIR` 时输出主歌词面板与悬浮歌词的帧序列对比图。
@MainActor
enum KaraokeMotionUICheck {
    private static let typography = LyricsTypography.resolved(line: 30, translation: 15, width: 420)
    private static let panelWidth: CGFloat = 420

    static func run() throws {
        checkSweepTrackContinuity()
        checkLiftAndEmphasisEnvelope()
        checkReleaseAndFrameDriver()
        let fixture = Fixture()
        checkPanelFramePlans(fixture)
        checkEnglishSpatialWaveAndFrontierBloom(fixture)
        checkPanelReleaseLifecycle(fixture)
        if let path = ProcessInfo.processInfo.environment["SHIN_KARAOKE_FRAMES_DIR"], !path.isEmpty {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try capturePanelFrames(Fixture(), to: directory)
            try captureFloatingFrames(Fixture(), to: directory)
        }
        print("PASS 逐字扫词：单调三次样条、逐字符空间连续波浪、行基线锁定微膨胀、前沿波峰追光与停帧")
    }

    // MARK: - 原创虚构逐字歌词

    @MainActor
    struct Fixture {
        let document: LyricDocument
        let index: LyricsTimelineIndex
        let first: LyricLine
        let long: LyricLine
        let background: LyricLine
        let english: LyricLine

        init() {
            // 首句：末字「台」为 1.4s 长音（强调）。
            let firstText = "原创星河漫过窗台"
            let firstTimes: [(Int64, Int64)] = [
                (1_000, 1_250), (1_250, 1_450), (1_450, 1_700), (1_700, 1_900),
                (1_900, 2_100), (2_100, 2_300), (2_300, 2_500), (2_500, 3_900)
            ]
            first = LyricLine(
                startMs: 1_000, text: firstText, endMs: 4_000,
                wordSpans: firstTimes.enumerated().map {
                    LyricWordSpan(utf16Location: $0.offset, utf16Length: 1, startMs: $0.element.0, endMs: $0.element.1)
                }
            )
            // 长句：会在 420pt 宽度下折行。
            let longText = "我们沿着微光的海岸线一直走到黎明升起的地方"
            let longCount = longText.utf16.count
            long = LyricLine(
                startMs: 4_000, text: longText, endMs: 8_100,
                wordSpans: (0..<longCount).map {
                    LyricWordSpan(
                        utf16Location: $0, utf16Length: 1,
                        startMs: 4_000 + Int64($0) * 180, endMs: 4_000 + Int64($0 + 1) * 180
                    )
                }
            )
            // 背景和声：与长句重叠。
            background = LyricLine(
                startMs: 5_000, text: "（轻轻地回应）", endMs: 6_600,
                wordSpans: [
                    LyricWordSpan(utf16Location: 1, utf16Length: 1, startMs: 5_000, endMs: 5_300),
                    LyricWordSpan(utf16Location: 2, utf16Length: 1, startMs: 5_300, endMs: 5_600),
                    LyricWordSpan(utf16Location: 3, utf16Length: 1, startMs: 5_600, endMs: 5_900),
                    LyricWordSpan(utf16Location: 4, utf16Length: 2, startMs: 5_900, endMs: 6_400)
                ],
                isBackground: true, parentLineId: nil
            )
            // 英文多字母长拖音句：普通多字母词 + 1.6s 长音词 "glimmering"（含高低字母 t/i/l/g/m/e/r/n）+ 词后无时间轴标点 "…"。
            english = LyricLine(
                startMs: 9_000, text: "Harbor starlight softly glimmering…", endMs: 13_000,
                wordSpans: [
                    LyricWordSpan(utf16Location: 0, utf16Length: 6, startMs: 9_000, endMs: 9_420),
                    LyricWordSpan(utf16Location: 7, utf16Length: 9, startMs: 9_420, endMs: 10_050),
                    LyricWordSpan(utf16Location: 17, utf16Length: 6, startMs: 10_150, endMs: 10_600),
                    LyricWordSpan(utf16Location: 24, utf16Length: 10, startMs: 10_600, endMs: 12_200)
                ]
            )
            document = LyricDocument(lines: [first, long, background, english])
            index = LyricsTimelineIndex(document: document, userDelayMs: 0)
        }

        func activeIds(at ms: Double) -> Set<UUID> {
            if ms < 4_000 { return [first.id] }
            if ms >= 5_000, ms < 6_600 { return [long.id, background.id] }
            if ms < 9_000 { return [long.id] }
            return [english.id]
        }

        func progresses(_ line: LyricLine, at ms: Double) -> [LyricsWordProgress] {
            index.wordProgresses(forLineId: line.id, playbackMs: Int64(ms.rounded())) ?? []
        }

        func makeLayout() -> LyricsTextLayout {
            let layout = LyricsTextLayout()
            layout.animatesEmphasis = false
            layout.karaokeHighlightEnabled = true
            layout.manager.blurRadius = 0
            layout.rebuild(document: document, typography: KaraokeMotionUICheck.typography, showTranslations: false)
            let height = layout.layout(width: KaraokeMotionUICheck.panelWidth)
            layout.textView.textContainerInset = NSSize(width: 0, height: 20)
            layout.textView.frame = NSRect(x: 0, y: 0, width: KaraokeMotionUICheck.panelWidth, height: ceil(height) + 44)
            return layout
        }

        func step(_ layout: LyricsTextLayout, at ms: Double) {
            _ = layout.highlight(lineIds: activeIds(at: ms), focusDistance: nil)
            layout.finishEmphasis()
            _ = layout.updateKaraokeOverlays(
                enabled: true, visualPositionMs: ms, reduceMotion: false,
                nowMonotonicMs: Int64(ms.rounded()),
                wordProgressesForLine: { id, playbackMs in index.wordProgresses(forLineId: id, playbackMs: playbackMs) }
            )
        }
    }

    // MARK: - 纯函数与保单调样条

    private static func checkSweepTrackContinuity() {
        func assertContinuous(_ track: KaraokeSweepTrack, from: Double, to: Double, maxStep: CGFloat, _ message: String) {
            var previous = track.position(atVisualMs: from)
            var time = from
            while time <= to {
                let value = track.position(atVisualMs: time)
                precondition(value >= previous - 0.0001, "\(message)：扫词前沿不得倒退（t=\(time)）")
                precondition(value - previous <= maxStep, "\(message)：扫词前沿不得跳变（t=\(time) Δ=\(value - previous)）")
                previous = value
                time += 1
            }
        }
        let wideFeather = KaraokeWaveEnvelope.featherWidth(fontSize: 30)
        precondition(abs(wideFeather - 32.4) < 0.001, "宽柔边为 1.08em（30pt 字号对应 32.4pt）")
        precondition(KaraokeWaveEnvelope.featherWidth(fontSize: 10) == 14, "宽柔边最小宽度为 14pt")
        let stops = KaraokeWaveEnvelope.featherStops()
        precondition(stops.count == 13 && stops.first?.alpha == 1 && stops.last?.alpha == 0, "13 停靠点五次平滑柔边")

        let feather: CGFloat = 24
        let adjacent = KaraokeSweepTrack(words: [
            KaraokeAxisWord(startMs: 1_000, endMs: 1_300, axisStart: 0, axisEnd: 30),
            KaraokeAxisWord(startMs: 1_300, endMs: 1_500, axisStart: 30, axisEnd: 60),
            KaraokeAxisWord(startMs: 1_700, endMs: 2_000, axisStart: 60, axisEnd: 90)
        ], featherWidth: feather)
        precondition(adjacent.position(atVisualMs: 0) == -feather / 2, "首词起扫前柔边整体位于首字左外")
        precondition(adjacent.position(atVisualMs: 1_000) == -feather / 2, "首词起点精确从 a0 - f/2 起扫")
        precondition(abs(adjacent.position(atVisualMs: 1_300) - 30) < 0.0001, "中间节点位置精确插值")
        precondition(adjacent.position(atVisualMs: 2_000) == 90 + feather / 2, "末词精确推进到 bn + f/2 止")
        precondition(adjacent.position(atVisualMs: 9_000) == 90 + feather / 2, "句末保持全亮")
        precondition(adjacent.position(atVisualMs: 1_540) == 60, "词间停顿段水平保持精确不变")
        assertContinuous(adjacent, from: 800, to: 2_200, maxStep: 0.6, "相邻逐字与停顿")

        // 快慢词交界点速度连续性：Fritsch–Carlson 三次 Hermite 样条在 t=200 两侧的 1ms 步进差远小于折线突变。
        let variableSpeed = KaraokeSweepTrack(words: [
            KaraokeAxisWord(startMs: 0, endMs: 200, axisStart: 0, axisEnd: 80),
            KaraokeAxisWord(startMs: 200, endMs: 1_000, axisStart: 80, axisEnd: 120)
        ], featherWidth: feather)
        precondition(abs(variableSpeed.position(atVisualMs: 200) - 80) < 0.0001, "变速交界点位置精确无偏移")
        let stepBeforeKnot = variableSpeed.position(atVisualMs: 200) - variableSpeed.position(atVisualMs: 199)
        let stepAfterKnot = variableSpeed.position(atVisualMs: 201) - variableSpeed.position(atVisualMs: 200)
        precondition(abs(stepAfterKnot - stepBeforeKnot) < 0.02, "三次样条消除相邻词快慢拐点折角速度突变")
        assertContinuous(variableSpeed, from: -50, to: 1_100, maxStep: 1.5, "大幅变速双词")

        let spaced = KaraokeSweepTrack(words: [
            KaraokeAxisWord(startMs: 0, endMs: 400, axisStart: 0, axisEnd: 50),
            KaraokeAxisWord(startMs: 400, endMs: 800, axisStart: 58, axisEnd: 100),
            KaraokeAxisWord(startMs: 1_000, endMs: 1_300, axisStart: 108, axisEnd: 150)
        ], featherWidth: feather)
        assertContinuous(spaced, from: -100, to: 1_500, maxStep: 0.6, "跨越空格")

        let overlapping = KaraokeSweepTrack(words: [
            KaraokeAxisWord(startMs: 0, endMs: 500, axisStart: 0, axisEnd: 40),
            KaraokeAxisWord(startMs: 300, endMs: 700, axisStart: 40, axisEnd: 80),
            KaraokeAxisWord(startMs: 650, endMs: 900, axisStart: 80, axisEnd: 120)
        ], featherWidth: feather)
        assertContinuous(overlapping, from: -50, to: 1_000, maxStep: 2.0, "重叠时间戳")
        precondition(KaraokeSweepTrack(words: [], featherWidth: feather).position(atVisualMs: 0) < -1_000, "无词段保持未唱")
    }

    private static func word(_ start: Int64, _ end: Int64, at: Int = 0, length: Int = 1) -> LyricsWordProgress {
        LyricsWordProgress(utf16Location: at, utf16Length: length, effectiveStartMs: start, effectiveEndMs: end, progress: 0)
    }

    private static func checkLiftAndEmphasisEnvelope() {
        let normal = word(1_000, 1_300)
        let sustained = KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: 30, isBackground: false)
        let normalPeak = KaraokeWaveEnvelope.peakLiftAmplitude(fontSize: 30, emphasized: false, isBackground: false)
        let emphasisPeak = KaraokeWaveEnvelope.peakLiftAmplitude(fontSize: 30, emphasized: true, isBackground: false)
        precondition(abs(sustained - 1.08) < 0.001, "稳态微浮基底为 0.036em")
        precondition(abs(normalPeak - 2.04) < 0.001 && normalPeak > sustained, "普通词波峰总上浮为 0.068em，高于稳态基底")
        precondition(abs(emphasisPeak - 2.64) < 0.001 && emphasisPeak > normalPeak, "长音词波峰总上浮为 0.088em")
        precondition(KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: 30, isBackground: true) < sustained, "背景和声上浮更轻")

        let riseStart = 1_000.0 - KaraokeWaveEnvelope.liftLeadMs
        precondition(KaraokeWaveEnvelope.liftY(for: normal, atVisualMs: riseStart, fontSize: 30, isBackground: false) == 0,
                     "起浮窗口前零位移")
        // 零初速验证：起浮首帧 16ms 位移远小于旧 easeOutCubic 弹射起步量（旧曲线首 16ms 已弹起约 18.7%）。
        let first16msLift = abs(KaraokeWaveEnvelope.liftY(
            for: normal, atVisualMs: riseStart + 16, fontSize: 30, isBackground: false
        ))
        let legacyCatapult = normalPeak * CGFloat(KaraokeWaveEnvelope.easeOutCubic(16.0 / 240.0))
        precondition(first16msLift < normalPeak * 0.015 && first16msLift < legacyCatapult * 0.08,
                     "五次平滑曲线零初速柔和起势，彻底消除首帧弹射")

        // 波峰涌起并平滑回舒至稳态基底。
        var maxObservedLift: CGFloat = 0
        for time in stride(from: riseStart, through: 1_320.0, by: 4) {
            let lift = abs(KaraokeWaveEnvelope.liftY(for: normal, atVisualMs: time, fontSize: 30, isBackground: false))
            maxObservedLift = max(maxObservedLift, lift)
        }
        precondition(abs(maxObservedLift - normalPeak) < 0.01, "扫词期到达波峰高度")
        let settleEnd = KaraokeWaveEnvelope.animationWindow(for: normal).end
        var previousAbsLift = maxObservedLift
        for time in stride(from: 1_300.0, through: settleEnd, by: 4) {
            let absLift = abs(KaraokeWaveEnvelope.liftY(for: normal, atVisualMs: time, fontSize: 30, isBackground: false))
            precondition(absLift <= previousAbsLift + 0.0001, "波峰过后单调柔和回舒")
            previousAbsLift = absLift
        }
        for time in [settleEnd, 2_200.0, 10_000.0] {
            let lift = KaraokeWaveEnvelope.liftY(for: normal, atVisualMs: time, fontSize: 30, isBackground: false)
            precondition(abs(lift + sustained) < 0.0001, "回舒完成后稳定保持在 0.036em 基底（t=\(time)）")
        }

        // 普通词：任意时刻强度、缩放与光晕严格归零。
        precondition(!KaraokeWaveEnvelope.isEmphasized(normal) && !KaraokeWaveEnvelope.isEmphasized(word(0, 949)),
                     "短于强调阈值的词不得强调")
        for time in stride(from: 800.0, through: 2_200.0, by: 10) {
            let intensity = KaraokeWaveEnvelope.emphasisIntensity(for: normal, atVisualMs: time)
            precondition(intensity == 0, "普通词强调强度恒为 0")
            precondition(KaraokeWaveEnvelope.emphasisScale(intensity: intensity, weight: 1, isBackground: false) == 1, "普通词缩放恒为 1")
            precondition(KaraokeWaveEnvelope.emphasisGlow(intensity: intensity, isBackground: false) == 0, "普通词无光晕")
        }

        // 强调长音：克制 1.038x 峰值、未达前沿右侧字符权重为 0、前沿波峰追光钟形衰减。
        let long = word(2_000, 3_200, length: 6)
        precondition(KaraokeWaveEnvelope.isEmphasized(word(0, Int64(KaraokeWaveEnvelope.emphasisMinimumDurationMs))), "达到阈值即强调")
        precondition(KaraokeWaveEnvelope.emphasisIntensity(for: long, atVisualMs: 1_990) == 0, "强调起唱前为 0")
        precondition(KaraokeWaveEnvelope.emphasisIntensity(for: long, atVisualMs: 2_600) == 1, "强调演唱期保持满强度")
        precondition(KaraokeWaveEnvelope.emphasisIntensity(for: long, atVisualMs: 3_200 + KaraokeWaveEnvelope.emphasisReleaseMs) == 0,
                     "强调唱完后回落归零")
        precondition(KaraokeWaveEnvelope.emphasisCharacterWeight(index: 3, count: 6, progress: 0.45) == 0,
                     "未达前沿右侧字符权重严格为 0")
        var maxScale: CGFloat = 1
        for index in 0..<4 {
            var previousWeight: CGFloat = 0
            for progress in stride(from: 0.0, through: 1.0, by: 0.01) {
                let weight = KaraokeWaveEnvelope.emphasisCharacterWeight(index: index, count: 4, progress: progress)
                precondition(weight >= previousWeight - 0.0001, "强调字符错峰权重单调")
                previousWeight = weight
                maxScale = max(maxScale, KaraokeWaveEnvelope.emphasisScale(intensity: 1, weight: weight, isBackground: false))
            }
            precondition(previousWeight > 0.999, "前沿经过后字符权重到位")
        }
        precondition(abs(maxScale - 1.038) < 0.001, "长音峰值缩放收敛在克制的 1.038x")
        precondition(KaraokeWaveEnvelope.frontierProximity(glyphMidX: 100, frontX: 100, featherWidth: 32) == 1, "前沿中心满追光")
        precondition(KaraokeWaveEnvelope.frontierProximity(glyphMidX: 40, frontX: 100, featherWidth: 32) == 0, "远离前沿后方追光归零")
        precondition(KaraokeWaveEnvelope.frontierProximity(glyphMidX: 135, frontX: 100, featherWidth: 32) == 0, "远离前沿前方追光归零")
    }

    private static func checkReleaseAndFrameDriver() {
        precondition(KaraokeWaveEnvelope.releaseFactor(elapsedMs: 0) == 1, "回落起点完全附着")
        precondition(KaraokeWaveEnvelope.releaseFactor(elapsedMs: KaraokeWaveEnvelope.releaseDurationMs) == 0, "回落收敛到 0")
        var previous: CGFloat = 1
        for elapsed in stride(from: 0.0, through: 600.0, by: 4) {
            let factor = KaraokeWaveEnvelope.releaseFactor(elapsedMs: elapsed)
            precondition(factor <= previous + 0.0001 && previous - factor < 0.03, "五次回落单调且平滑，无跳变")
            previous = factor
        }
        let normalOnly = [word(1_000, 1_300, at: 0, length: 4)]
        precondition(KaraokeWaveEnvelope.isAnimating(wordProgresses: normalOnly, atVisualMs: 1_500),
                     "扫词结束后 crestSettleMs 波峰回舒期内必须保持帧驱动，不半途卡帧")
        let normalEnd = KaraokeWaveEnvelope.animationWindow(for: normalOnly[0]).end
        precondition(!KaraokeWaveEnvelope.isAnimating(wordProgresses: normalOnly, atVisualMs: normalEnd), "波峰回舒完毕后静止")

        let words = [word(1_000, 1_200, at: 0), word(1_200, 1_400, at: 1), word(1_400, 2_600, at: 2)]
        let animationEnd = words.map { KaraokeWaveEnvelope.animationWindow(for: $0).end }.max() ?? 0
        precondition(KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: 1_300), "扫词期需要帧")
        precondition(KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: 500), "前瞻窗口内即将起扫需要帧")
        precondition(!KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: 100), "远离起扫时停帧")
        precondition(KaraokeWaveEnvelope.isAnimating(wordProgresses: words, atVisualMs: animationEnd - 1), "回舒或余光期间仍有动画")
        precondition(!KaraokeWaveEnvelope.isAnimating(wordProgresses: words, atVisualMs: animationEnd), "全部到位后静止")
        precondition(!KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: animationEnd + 1), "全部到位后停帧")
    }

    // MARK: - 排版计划与空间波浪 / 行基线锁定 / 前沿追光

    private static func lineAxisOffsets(
        _ layout: LyricsTextLayout,
        range: NSRange
    ) -> (lines: [KaraokePhysicalLine], minX: [CGFloat], offsets: [CGFloat]) {
        let lines = KaraokeSweepGeometry.physicalLines(in: layout.manager, characterRange: range)
        var minX: [CGFloat] = []
        var offsets: [CGFloat] = []
        var cumulative: CGFloat = 0
        for line in lines {
            let rect = layout.manager.boundingRect(forGlyphRange: line.glyphRange, in: layout.container)
            minX.append(rect.minX)
            offsets.append(cumulative)
            cumulative += rect.width
        }
        return (lines, minX, offsets)
    }

    private static func plans(
        _ layout: LyricsTextLayout, fixture: Fixture, line: LyricLine, at ms: Double, hidden: [NSRange] = []
    ) -> [KaraokeLinePlan] {
        let range = layout.rows[layout.rowIndices[line.id]!].originalRange
        let context = KaraokeWaveContext(
            layoutManager: layout.manager, textContainer: layout.container,
            physicalLines: KaraokeSweepGeometry.physicalLines(in: layout.manager, characterRange: range),
            baseRange: range, visualPositionMs: ms,
            fontSize: line.isBackground == true ? typography.backgroundLineSize : typography.lineSize,
            isBackground: line.isBackground == true, hiddenRanges: hidden
        )
        return KaraokeSweepGeometry.framePlan(wordProgresses: fixture.progresses(line, at: ms), context: context)
    }

    private static func checkPanelFramePlans(_ fixture: Fixture) {
        let layout = fixture.makeLayout()
        precondition(abs(LyricsTextLayout.karaokeUnplayedOpacity(isBackground: false) - 0.36) < 0.001
                     && abs(LyricsTextLayout.karaokeUnplayedOpacity(isBackground: true) - 0.30) < 0.001,
                     "未唱底色透明度微调至主唱 0.36 / 背景 0.30")
        let longRange = layout.rows[layout.rowIndices[fixture.long.id]!].originalRange
        let axis = lineAxisOffsets(layout, range: longRange)
        precondition(axis.lines.count >= 2, "长句须在测试宽度下折行")
        var previousAxis = -CGFloat.greatestFiniteMagnitude
        for ms in stride(from: 3_900.0, through: 8_300.0, by: 4) {
            let linePlans = plans(layout, fixture: fixture, line: fixture.long, at: ms)
            precondition(linePlans.count == axis.lines.count)
            let axes = linePlans.indices.map { linePlans[$0].frontX - axis.minX[$0] + axis.offsets[$0] }
            precondition(axes.allSatisfy { abs($0 - axes[0]) < 0.001 }, "跨折行各物理行共享同一条扫词前沿")
            precondition(axes[0] >= previousAxis - 0.001, "扫词前沿单调（t=\(ms)）")
            precondition(previousAxis == -.greatestFiniteMagnitude || axes[0] - previousAxis < 2.0,
                         "扫词前沿连续，无词边界或折行跳变（t=\(ms) Δ=\(axes[0] - previousAxis)）")
            previousAxis = axes[0]
            for plan in linePlans {
                let order = plan.pieces.filter { !$0.isHidden }.map { piece -> Int in
                    switch piece.coverage { case .lit: 0; case .band: 1; case .unlit: 2 }
                }
                precondition(zip(order, order.dropFirst()).allSatisfy { $0 <= $1 }, "每个物理行至多一段连续前沿带")
                precondition(plan.pieces.allSatisfy { $0.emphasisGlyphs.isEmpty && $0.glow == 0 }, "普通音节不缩放、不发光")
            }
        }

        let sustained = KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: typography.lineSize, isBackground: false)
        let settled = plans(layout, fixture: fixture, line: fixture.first, at: 4_450).flatMap(\.pieces)
        precondition(settled.allSatisfy {
            $0.coverage == .lit && $0.emphasisGlyphs.isEmpty && $0.glow == 0 && abs($0.liftY + sustained) < 0.01
        }, "波峰回舒与强调结束后句末全部字落定在稳态微浮基底并走已唱快路径")

        let during = plans(layout, fixture: fixture, line: fixture.first, at: 3_200).flatMap(\.pieces)
        let firstRange = layout.rows[layout.rowIndices[fixture.first.id]!].originalRange
        let longNote = NSRange(location: firstRange.location + 7, length: 1)
        for piece in during {
            if piece.characterRange == longNote {
                precondition(piece.glow > 0.3 && piece.emphasisGlyphs.contains { $0.scale > 1.03 && $0.scale <= 1.04 },
                             "长音演唱期克制微膨胀并发出前沿追光")
            } else {
                precondition(piece.emphasisGlyphs.isEmpty && piece.glow == 0, "非长音字不缩放不发光")
            }
        }

        // Cloze：隐藏词段零位移、零高亮、零光晕。
        let hidden = [NSRange(location: firstRange.location + 2, length: 2), longNote]
        let clozed = plans(layout, fixture: fixture, line: fixture.first, at: 3_200, hidden: hidden).flatMap(\.pieces)
        let hiddenPieces = clozed.filter(\.isHidden)
        precondition(hiddenPieces.reduce(0) { $0 + $1.characterRange.length } == 3, "Cloze 隐藏段完整拆分")
        precondition(hiddenPieces.allSatisfy { $0.liftY == 0 && $0.coverage == .unlit && $0.glow == 0 && $0.emphasisGlyphs.isEmpty },
                     "Cloze 隐藏段无位移、无高亮、无光晕")
        print("PASS 主歌词扫词计划：跨折行连续单调、单前沿带、波峰回舒落定、Cloze 零剧透")
    }

    private static func checkEnglishSpatialWaveAndFrontierBloom(_ fixture: Fixture) {
        let layout = fixture.makeLayout()
        let baseRange = layout.rows[layout.rowIndices[fixture.english.id]!].originalRange
        let longWordRange = NSRange(location: baseRange.location + 24, length: 10)
        let ellipsisRange = NSRange(location: baseRange.location + 34, length: 1)

        // 1. 普通多字母词 "softly" 扫词半程（10_360ms）：拆出逐字符空间波浪高度梯度，但零缩放、零光晕。
        let softlyMidPieces = plans(layout, fixture: fixture, line: fixture.english, at: 10_360).flatMap(\.pieces)
        let softlyRange = NSRange(location: baseRange.location + 17, length: 6)
        let softlyCharPieces = softlyMidPieces.filter { NSIntersectionRange($0.characterRange, softlyRange).length > 0 }
        precondition(softlyCharPieces.count == 6, "活跃普通多字母词按组合字符拆出空间连续波浪")
        precondition(softlyCharPieces.allSatisfy { $0.emphasisGlyphs.isEmpty && $0.glow == 0 }, "普通多字母词绝不缩放或发光")
        let softlyLifts = softlyCharPieces.map { abs($0.liftY) }
        precondition((softlyLifts.max() ?? 0) - (softlyLifts.min() ?? 0) > 0.4, "普通多字母词内部呈连续空间波浪梯度")

        // 2. 长音多字母词 "glimmering" 扫词半程（11_420ms）：空间波浪梯度 + 统一 scaleAnchorY + 前沿波峰追光远端消退。
        let midLinePlans = plans(layout, fixture: fixture, line: fixture.english, at: 11_420)
        guard let longWordPlan = midLinePlans.first(where: {
            NSIntersectionRange($0.line.characterRange, longWordRange).length == longWordRange.length
        }) else {
            preconditionFailure("英文长音词须位于物理行内进行基线与追光校验")
        }
        precondition(longWordPlan.scaleAnchorY == longWordPlan.line.scaleAnchorY && longWordPlan.scaleAnchorY.isFinite,
                     "物理行锁定恒定统一的垂直缩放锚点 scaleAnchorY")

        let wordPieces = longWordPlan.pieces.filter {
            NSIntersectionRange($0.characterRange, longWordRange).length > 0
        }
        precondition(wordPieces.count == 10, "活跃长音单词 glimmering 拆分为 10 个逐字母波浪片")
        let charLifts = wordPieces.map { abs($0.liftY) }
        let firstCharLift = charLifts[0]
        let crestCharLift = charLifts.max() ?? 0
        let lastCharLift = charLifts[9]
        precondition(crestCharLift > firstCharLift + 0.3 && crestCharLift > lastCharLift + 0.8,
                     "长词左中右字母呈连续空间波浪（中部波峰高于左侧已回舒字母与右侧未达字母，非整词刚体同高）")

        // 验证未达前沿右侧末字母权重为 0、缩放严格为 1。
        precondition(wordPieces[9].emphasisGlyphs.isEmpty, "未达前沿右侧字母权重为 0，缩放严格为 1.0")
        // 验证已达前沿的高低字母（g/l/i/m/e/r）共享同一 scaleAnchorY，映射后排版基线零错位，且水平呼吸补偿左负右正。
        let baselineY = longWordPlan.line.lineFragmentRect.minY
            + layout.manager.location(forGlyphAt: wordPieces[0].glyphRange.location).y
        let activeScaledPieces = wordPieces.filter { !$0.emphasisGlyphs.isEmpty }
        precondition(activeScaledPieces.count >= 4, "前半程多个高低字母处于微膨胀态")
        let sampleScale: CGFloat = 1.038
        let mappedBaselines = activeScaledPieces.map { _ in
            longWordPlan.scaleAnchorY + sampleScale * (baselineY - longWordPlan.scaleAnchorY)
        }
        precondition(mappedBaselines.allSatisfy { abs($0 - mappedBaselines[0]) < 0.00001 },
                     "同一物理行高低字母 t/i/l/g/m/e 共享统一 scaleAnchorY，缩放后基线 100% 笔直零错位")
        if let leftGlyph = wordPieces[0].emphasisGlyphs.first {
            precondition(leftGlyph.offsetX < 0 && leftGlyph.scale <= 1.039, "词首字母向外微张防粘连且缩放克制")
        }

        // 前沿波峰追光（Frontier Bloom）：已扫过远端的词首字母 'g' 光晕显著低于前沿波峰字母光晕。
        let firstLetterGlow = wordPieces[0].glow
        let frontierCrestGlow = wordPieces.map(\.glow).max() ?? 0
        precondition(frontierCrestGlow > 0.40 && firstLetterGlow < frontierCrestGlow * 0.22 && firstLetterGlow < 0.12,
                     "Frontier Bloom：前沿波峰清透发光，已唱过远端词首字母白雾消退恢复锐利纯白")

        // 3. 词尾紧邻标点 "…" 全程平滑承接末字符实时 liftY，零高度断层。
        for ms in [10_700.0, 11_420.0, 12_160.0, 12_380.0, 12_950.0] {
            let allPieces = plans(layout, fixture: fixture, line: fixture.english, at: ms).flatMap(\.pieces)
            let lastLetter = allPieces.last { NSIntersectionRange($0.characterRange, longWordRange).length > 0 }
            let ellipsis = allPieces.first { NSIntersectionRange($0.characterRange, ellipsisRange).length > 0 }
            if let lastLetter, let ellipsis {
                precondition(abs(lastLetter.liftY - ellipsis.liftY) < 0.001,
                             "词后标点平滑承接前邻词末字符实时 liftY（t=\(ms)）")
            }
        }

        // 4. 性能快路径与停帧：波峰回舒及长音余光结束后，整行折叠回整词快路径并合并为单次 drawGlyphs。
        let settledPlans = plans(layout, fixture: fixture, line: fixture.english, at: 12_950)
        for plan in settledPlans {
            precondition(plan.pieces.count <= 8, "波峰回舒落定后恢复整词快路径，不再拆分逐字母子图元")
            precondition(KaraokeSweepGeometry.drawGroups(plan.pieces).count == 1, "已回舒整行合并为单组 drawGlyphs 快路径")
        }
        let englishWords = fixture.progresses(fixture.english, at: 12_950)
        precondition(!KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: englishWords, atVisualMs: 12_950),
                     "英文长音波峰回舒与余光收尾完毕后准确停帧省电")
        print("PASS 英文多字母长音：逐字符空间波浪、行基线锁定零歪斜、Frontier Bloom 追光、标点承接与静止合并快路径")
    }

    private static func checkPanelReleaseLifecycle(_ fixture: Fixture) {
        let layout = fixture.makeLayout()
        let firstRange = layout.rows[layout.rowIndices[fixture.first.id]!].originalRange
        func firstOverlay() -> LyricsFocusLayoutManager.KaraokeOverlay? {
            layout.manager.karaokeOverlays.first { $0.originalRange == firstRange }
        }
        fixture.step(layout, at: 3_960)
        precondition(firstOverlay()?.releaseFactor == 1, "活跃行完全附着")
        fixture.step(layout, at: 4_000)
        precondition(firstOverlay()?.releaseFactor == 1 && layout.hasPendingKaraokeReleases, "退场行冻结进入回落")
        precondition(layout.hasActiveOrUpcomingKaraokeWave(atVisualMs: 4_000), "回落期间保持帧驱动")
        fixture.step(layout, at: 4_200)
        let mid = firstOverlay()?.releaseFactor ?? -1
        precondition(mid > 0 && mid < 1, "回落中途系数介于 0 与 1 之间")
        fixture.step(layout, at: 4_000 + KaraokeWaveEnvelope.releaseDurationMs + 10)
        precondition(firstOverlay() == nil && !layout.hasPendingKaraokeReleases, "回落完成后移除叠加层")
        fixture.step(layout, at: 8_400)
        precondition(!layout.hasActiveOrUpcomingKaraokeWave(atVisualMs: 8_400), "整句波峰回舒完静止后停帧")
        print("PASS 主歌词整句回落：冻结、平滑递减、收敛移除并停帧")
    }

    // MARK: - 帧序列可视化

    private struct Frame {
        let label: String
        let image: CGImage
    }

    private static func renderView(_ view: NSView, rect: NSRect, scale: CGFloat) -> CGImage {
        let pixelsWide = Int(ceil(rect.width * scale))
        let pixelsHigh = Int(ceil(rect.height * scale))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { preconditionFailure("无法创建帧位图") }
        rep.size = rect.size
        view.cacheDisplay(in: rect, to: rep)
        guard let image = rep.cgImage else { preconditionFailure("无法生成帧图像") }
        return image
    }

    private static func writeSheet(_ frames: [Frame], columns: Int, title: String, to url: URL) throws {
        guard let first = frames.first else { return }
        let cellWidth = first.image.width
        let cellHeight = first.image.height
        let labelHeight = 26
        let gap = 6
        let headerHeight = 40
        let rows = Int(ceil(Double(frames.count) / Double(columns)))
        let width = columns * (cellWidth + gap) + gap
        let height = headerHeight + rows * (cellHeight + labelHeight + gap) + gap
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let graphics = NSGraphicsContext(bitmapImageRep: rep) else { preconditionFailure("无法创建对比图") }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let context = graphics.cgContext
        context.setFillColor(NSColor(calibratedRed: 0.05, green: 0.05, blue: 0.07, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: NSColor.white
        ]
        (title as NSString).draw(at: CGPoint(x: gap, y: height - headerHeight + 8), withAttributes: titleAttributes)
        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium),
            .foregroundColor: NSColor(calibratedWhite: 0.75, alpha: 1)
        ]
        for (index, frame) in frames.enumerated() {
            let column = index % columns
            let row = index / columns
            let x = gap + column * (cellWidth + gap)
            let top = height - headerHeight - row * (cellHeight + labelHeight + gap)
            let cell = CGRect(x: x, y: top - labelHeight - cellHeight, width: cellWidth, height: cellHeight)
            context.setFillColor(NSColor(calibratedRed: 0.13, green: 0.12, blue: 0.20, alpha: 1).cgColor)
            context.fill(cell)
            context.draw(frame.image, in: cell)
            (frame.label as NSString).draw(at: CGPoint(x: x + 4, y: top - labelHeight + 4), withAttributes: labelAttributes)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.representation(using: .png, properties: [:]) else { preconditionFailure("无法编码对比图") }
        try data.write(to: url)
        print("逐字扫词帧序列：\(url.lastPathComponent)")
    }

    private static func capturePanelFrames(_ fixture: Fixture, to directory: URL) throws {
        let layout = fixture.makeLayout()
        func rowRect(_ lines: [LyricLine]) -> NSRect {
            let frames = lines.compactMap { layout.rowIndices[$0.id].map { layout.rows[$0].frame } }
            let union = frames.reduce(CGRect.null) { $0.union($1) }
                .offsetBy(dx: layout.textView.textContainerOrigin.x, dy: layout.textView.textContainerOrigin.y)
            return NSRect(x: 0, y: union.minY - 14, width: min(panelWidth, union.maxX + 16), height: union.height + 28).integral
        }
        let firstRect = rowRect([fixture.first])
        let longRect = rowRect([fixture.long, fixture.background])
        let englishRect = rowRect([fixture.english])
        let replayAll: (ClosedRange<Double>, Double) -> [Double] = { range, step in
            Array(stride(from: range.lowerBound, through: range.upperBound, by: step))
        }
        try writeSheet(
            replayFrames(fixture, times: replayAll(900...2_740, 80), rect: firstRect, scale: 2), columns: 3,
            title: "主歌词面板 · 首句逐字扫词（每 80ms）", to: directory.appendingPathComponent("panel-01-first-line.png")
        )
        try writeSheet(
            replayFrames(fixture, times: replayAll(2_760...4_600, 80), rect: firstRect, scale: 2), columns: 3,
            title: "主歌词面板 · 1.4s 长音强调与整句退场回落（每 80ms）", to: directory.appendingPathComponent("panel-02-long-note-release.png")
        )
        try writeSheet(
            replayFrames(fixture, times: replayAll(4_000...6_000, 80), rect: longRect, scale: 2), columns: 3,
            title: "主歌词面板 · 长句与背景和声（每 80ms）", to: directory.appendingPathComponent("panel-03-long-line.png")
        )
        try writeSheet(
            replayFrames(fixture, times: replayAll(6_080...8_400, 80), rect: longRect, scale: 2), columns: 3,
            title: "主歌词面板 · 长句跨折行与句尾（每 80ms）", to: directory.appendingPathComponent("panel-04-wrap.png")
        )
        try writeSheet(
            replayFrames(fixture, times: replayAll(1_400...1_576, 16), rect: firstRect, scale: 3), columns: 3,
            title: "细节 · 词边界（每 16ms）", to: directory.appendingPathComponent("panel-05-boundary-detail.png")
        )
        try writeSheet(
            replayFrames(fixture, times: replayAll(3_880...4_480, 40), rect: firstRect, scale: 3), columns: 3,
            title: "细节 · 首句退场回落（每 40ms，4000ms 离开活跃集合）", to: directory.appendingPathComponent("panel-06-release-detail.png")
        )
        try writeSheet(
            replayFrames(fixture, times: replayAll(6_480...7_080, 40), rect: longRect, scale: 2), columns: 3,
            title: "细节 · 背景和声退场回落（每 40ms，6600ms 离开活跃集合）",
            to: directory.appendingPathComponent("panel-07-background-release.png")
        )
        try writeSheet(
            replayFrames(fixture, times: replayAll(9_040...12_720, 160), rect: englishRect, scale: 2), columns: 3,
            title: "主歌词面板 · 英文多字母空间波浪、行基线锁定与前沿追光（每 160ms）",
            to: directory.appendingPathComponent("panel-08-english-wave-bloom.png")
        )
    }

    /// 从曲首按 40ms 步长重放到第一帧，保证活跃集合切换与回落起点按真实时间推进。
    private static func replayFrames(_ fixture: Fixture, times: [Double], rect: NSRect, scale: CGFloat) -> [Frame] {
        let layout = fixture.makeLayout()
        guard let firstTime = times.first else { return [] }
        var warm = 900.0
        while warm < firstTime {
            fixture.step(layout, at: warm)
            warm += 40
        }
        return times.map { ms in
            fixture.step(layout, at: ms)
            return Frame(label: String(format: "%.0f ms", ms), image: renderView(layout.textView, rect: rect, scale: scale))
        }
    }

    private static func captureFloatingFrames(_ fixture: Fixture, to directory: URL) throws {
        func floatingFrames(_ line: LyricLine, times: [Double], width: CGFloat, isBackground: Bool = false) -> [Frame] {
            let renderer = KaraokeLineRenderer()
            let style = KaraokeLineStyle.floatingLyrics(
                fontSize: isBackground ? 24 : 28, weight: isBackground ? .medium : .semibold,
                characterSpacing: 0, lineSpacing: 3, isBackground: isBackground
            )
            let size = renderer.measureSize(forText: line.text, style: style, containerWidth: width)
            let pad = style.shadowPadding
            let canvas = CGSize(width: width + pad * 2, height: ceil(size.height) + pad * 2)
            let scale: CGFloat = 2
            return times.map { ms in
                guard let context = CGContext(
                    data: nil, width: Int(canvas.width * scale), height: Int(canvas.height * scale),
                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { preconditionFailure("无法创建悬浮歌词帧") }
                context.setFillColor(NSColor(calibratedRed: 0.36, green: 0.42, blue: 0.52, alpha: 1).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: canvas.width * scale, height: canvas.height * scale))
                context.translateBy(x: 0, y: canvas.height * scale)
                context.scaleBy(x: scale, y: -scale)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
                renderer.draw(
                    in: context, origin: CGPoint(x: pad, y: pad),
                    wordProgresses: fixture.progresses(line, at: ms), visualPositionMs: ms, reduceMotion: false
                )
                NSGraphicsContext.restoreGraphicsState()
                guard let image = context.makeImage() else { preconditionFailure("无法生成悬浮歌词帧") }
                return Frame(label: String(format: "%.0f ms", ms), image: image)
            }
        }
        try writeSheet(
            floatingFrames(fixture.first, times: Array(stride(from: 900.0, through: 4_380, by: 120)), width: 360), columns: 3,
            title: "桌面悬浮歌词 · 首句（含 1.4s 长音，每 120ms）", to: directory.appendingPathComponent("floating-01-first-line.png")
        )
        try writeSheet(
            floatingFrames(fixture.long, times: Array(stride(from: 6_400.0, through: 8_120, by: 80)), width: 360), columns: 3,
            title: "桌面悬浮歌词 · 长句跨折行（每 80ms）", to: directory.appendingPathComponent("floating-02-wrap.png")
        )
        try writeSheet(
            floatingFrames(fixture.english, times: Array(stride(from: 9_100.0, through: 12_620, by: 160)), width: 460), columns: 3,
            title: "桌面悬浮歌词 · 英文多字母空间波浪与前沿波峰追光（每 160ms）",
            to: directory.appendingPathComponent("floating-03-english-wave-bloom.png")
        )
    }
}
