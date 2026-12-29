import AppKit
import Foundation
import Metal
import QuartzCore
import ShinAppleKit
import ShinAppServices
import ShinLyricsEngine

/// 逐词滚动歌词与逐行错峰滚动内核回归（全原创虚构歌词，离屏 TextKit 排版，不访问 Music 或网络）：
/// - A 部分（逐词扫光与浮升）：Apple Music 同频临界阻尼缓浮（`k = 4.5`、`920...1200ms`、1x 整像素 `-2.00px` 锁死）、
///   收敛后的超长拖音温和波浪（`+0.012em`、`1.016x`）、句中 >600ms 停顿保活防瞬移、未唱亮度（主唱 `0.50` / 背景 `0.40`）、
///   分离式防下坠退场、CoreGraphics 2x 垂直亚像素无跳格实测、1x 单通道无回弹、整词齐平、多音节合并、Cloze 零剧透与 120Hz 脏区隔离；
/// - B 部分（逐行错峰波浪滚动）：`LyricsRowCascadeMotion` 旧句领动与逐行错峰、快速切句无缝续接、收敛归零、`applyRowCascadeOffsets` 零重排；
/// - 设置 `SHIN_KARAOKE_FRAMES_DIR` 时输出主歌词面板、桌面悬浮歌词与逐行错峰波浪滚动的离屏对比帧图。
@MainActor
enum KaraokeMotionUICheck {
    private static let typography = LyricsTypography.resolved(line: 30, translation: 15, width: 420)
    private static let panelWidth: CGFloat = 420

    static func run() throws {
        checkSweepTrackAndFeather()
        checkCriticallyDampedFloatAndWideWave()
        checkReleaseAndFrameDriver()
        checkSubpixelVerticalSmoothness()
        checkSinglePassStability()
        checkLiveMetalSubpixel()
        checkSideRailPostHighlightSettlement()
        checkRowCascadeMotion()
        checkTransitionFlickerAndContinuity()
        let fixture = Fixture()
        checkPanelFramePlans(fixture)
        checkEnglishWholeWordAndGapSilence(fixture)
        checkEnglishSyllableMergeAndLongWave(fixture)
        checkPhraseEndingWave(fixture)
        checkPanelReleaseLifecycle(fixture)
        checkDirtyRectIsolationAndShadowPadding(fixture)
        if let path = ProcessInfo.processInfo.environment["SHIN_KARAOKE_FRAMES_DIR"], !path.isEmpty {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try capturePanelFrames(Fixture(), to: directory)
            try captureFloatingFrames(Fixture(), to: directory)
            try captureCascadeFrames(to: directory)
        }
        print("PASS 逐词扫光与逐行错峰滚动：临界阻尼缓浮、bright 宽波浪、亚像素无跳格、换句逐行错峰滚动与 120Hz 脏区隔离")
    }

    // MARK: - 原创虚构逐词歌词

    @MainActor
    struct Fixture {
        let document: LyricDocument
        let index: LyricsTimelineIndex
        let first: LyricLine
        let long: LyricLine
        let background: LyricLine
        let english: LyricLine
        let englishWholeWord: LyricLine
        let phraseEndingWave: LyricLine

        init() {
            // 1. 首句（CJK 逐字 + 末字「台」1.4s 单字长音）。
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
            // 2. 长句（420pt 宽度下跨折行）。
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
            // 3. 背景和声（紧邻长句且与长句时间重叠）。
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
            // 4. 英文多音节合并 + 1.6s 超长拖音 "glimmering" + 词后紧邻无时间轴标点 "…"。
            english = LyricLine(
                startMs: 9_000, text: "Harbor starlight softly glimmering…", endMs: 13_000,
                wordSpans: [
                    LyricWordSpan(utf16Location: 0, utf16Length: 6, startMs: 9_000, endMs: 9_420),
                    LyricWordSpan(utf16Location: 7, utf16Length: 4, startMs: 9_420, endMs: 9_700),
                    LyricWordSpan(utf16Location: 11, utf16Length: 5, startMs: 9_700, endMs: 10_050),
                    LyricWordSpan(utf16Location: 17, utf16Length: 6, startMs: 10_150, endMs: 10_600),
                    LyricWordSpan(utf16Location: 24, utf16Length: 10, startMs: 10_600, endMs: 12_200)
                ]
            )
            // 5. 普通英文整词起伏 + "simply" 与 "drift" 间 250ms 停顿校验纯净词界零渗漏。
            englishWholeWord = LyricLine(
                startMs: 13_200, text: "We simply drift beyond the quiet harbor", endMs: 16_100,
                wordSpans: [
                    LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 13_200, endMs: 13_420),
                    LyricWordSpan(utf16Location: 3, utf16Length: 6, startMs: 13_420, endMs: 13_820),
                    LyricWordSpan(utf16Location: 10, utf16Length: 5, startMs: 14_070, endMs: 14_420),
                    LyricWordSpan(utf16Location: 16, utf16Length: 6, startMs: 14_420, endMs: 14_840),
                    LyricWordSpan(utf16Location: 23, utf16Length: 3, startMs: 14_840, endMs: 15_040),
                    LyricWordSpan(utf16Location: 27, utf16Length: 5, startMs: 15_040, endMs: 15_460),
                    LyricWordSpan(utf16Location: 33, utf16Length: 6, startMs: 15_460, endMs: 15_920)
                ]
            )
            // 6. 短词整词齐平 + 句尾拖腔逐字母宽波浪（原创拟声句，woah~ 1.25s 句尾拖腔）。
            phraseEndingWave = LyricLine(
                startMs: 16_500, text: "La da di da woah~", endMs: 19_000,
                wordSpans: [
                    LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 16_500, endMs: 16_720),
                    LyricWordSpan(utf16Location: 3, utf16Length: 2, startMs: 16_720, endMs: 16_940),
                    LyricWordSpan(utf16Location: 6, utf16Length: 2, startMs: 16_940, endMs: 17_160),
                    LyricWordSpan(utf16Location: 9, utf16Length: 2, startMs: 17_160, endMs: 17_380),
                    LyricWordSpan(utf16Location: 12, utf16Length: 5, startMs: 17_380, endMs: 18_630)
                ]
            )
            document = LyricDocument(lines: [first, long, background, english, englishWholeWord, phraseEndingWave])
            index = LyricsTimelineIndex(document: document, userDelayMs: 0)
        }

        func activeIds(at ms: Double) -> Set<UUID> {
            if ms < 4_000 { return [first.id] }
            if ms >= 5_000, ms < 6_600 { return [long.id, background.id] }
            if ms < 9_000 { return [long.id] }
            if ms < 13_200 { return [english.id] }
            if ms < 16_500 { return [englishWholeWord.id] }
            return [phraseEndingWave.id]
        }

        func progresses(_ line: LyricLine, at ms: Double) -> [LyricsWordProgress] {
            index.wordProgresses(forLineId: line.id, playbackMs: Int64(ms.rounded())) ?? []
        }

        func makeLayout(blurRadius: CGFloat = 0, focusesPlayback: Bool = false) -> LyricsTextLayout {
            let layout = LyricsTextLayout()
            layout.animatesEmphasis = false
            layout.karaokeHighlightEnabled = true
            layout.focusesPlayback = focusesPlayback
            layout.manager.blurRadius = blurRadius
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

    // MARK: - A. 纯函数、临界阻尼弹簧、宽波浪与保单调样条

    private static func checkSweepTrackAndFeather() {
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
        precondition(abs(KaraokeWaveEnvelope.featherWidth(fontSize: 30) - 21.6) < 0.001, "基准柔边为 0.72em（30pt 对应 21.6pt）")
        precondition(KaraokeWaveEnvelope.featherWidth(fontSize: 10) == 12, "柔边下限为 12pt")
        precondition(KaraokeWaveEnvelope.featherWidth(fontSize: 64) == 36, "柔边上限为 36pt")
        precondition(abs(KaraokeWaveEnvelope.wordFeatherWidth(fontSize: 30, wordWidth: 18) - 15.3) < 0.001, "窄词自适应收窄防发糊")
        precondition(abs(KaraokeWaveEnvelope.wordFeatherWidth(fontSize: 30, wordWidth: 120) - 21.6) < 0.001, "宽词使用字号基准柔边")
        let stops = KaraokeWaveEnvelope.featherStops()
        precondition(stops.count == 13 && stops.first?.alpha == 1 && stops.last?.alpha == 0, "13 停靠点五次平滑柔边")

        let feather: CGFloat = 20
        let multiSyllable = KaraokeSweepTrack(words: [
            KaraokeAxisWord(startMs: 1_000, endMs: 1_250, axisStart: 0, axisEnd: 40),
            KaraokeAxisWord(startMs: 1_250, endMs: 1_800, axisStart: 40, axisEnd: 100)
        ], featherWidth: feather)
        precondition(multiSyllable.position(atVisualMs: 900) == -feather / 2, "起扫前柔边整体位于首字左外")
        precondition(multiSyllable.position(atVisualMs: 1_000) == -feather / 2, "起扫起点精确为 a0 - f/2")
        precondition(abs(multiSyllable.position(atVisualMs: 1_250) - 40) < 0.0001, "音节交界精确通过")
        precondition(multiSyllable.position(atVisualMs: 1_800) == 100 + feather / 2, "唱完瞬间精确到 bn + f/2")
        let stepBefore = multiSyllable.position(atVisualMs: 1_250) - multiSyllable.position(atVisualMs: 1_249)
        let stepAfter = multiSyllable.position(atVisualMs: 1_251) - multiSyllable.position(atVisualMs: 1_250)
        precondition(abs(stepAfter - stepBefore) < 0.02, "音节交界一阶导数连续无折角突变")
        assertContinuous(multiSyllable, from: 950, to: 1_900, maxStep: 1.0, "多音节词级样条")
        precondition(KaraokeSweepTrack(words: [], featherWidth: feather).position(atVisualMs: 0) < -1_000, "无词段保持未唱")
    }

    private static func word(_ start: Int64, _ end: Int64, at: Int = 0, length: Int = 1) -> LyricsWordProgress {
        LyricsWordProgress(utf16Location: at, utf16Length: length, effectiveStartMs: start, effectiveEndMs: end, progress: 0)
    }

    private static func checkCriticallyDampedFloatAndWideWave() {
        // 1. 核对 Apple Music 同频临界阻尼缓浮、整像素对齐与收敛后的长音常量。
        precondition(abs(KaraokeWaveEnvelope.sustainedLiftRatio - 0.070) < 0.0001)
        precondition(KaraokeWaveEnvelope.normalCrestLiftRatio == 0)
        precondition(abs(KaraokeWaveEnvelope.emphasisCrestLiftRatio - 0.012) < 0.0001)
        precondition(abs(KaraokeWaveEnvelope.emphasisMaxScaleDelta - 0.016) < 0.0001)
        precondition(abs(KaraokeWaveEnvelope.emphasisMaxHorizontalShiftRatio - 0.008) < 0.0001)
        precondition(KaraokeWaveEnvelope.liftLeadMs == 0 && KaraokeWaveEnvelope.letterRiseLeadMs == 0, "严禁未唱先动")
        precondition(abs(KaraokeWaveEnvelope.wholeWordSpringShape - 4.5) < 0.0001)
        precondition(KaraokeWaveEnvelope.wholeWordMinSettleMs == 920 && KaraokeWaveEnvelope.wholeWordMaxSettleMs == 1_200)
        precondition(KaraokeWaveEnvelope.emphasisMinimumDurationMs == 1_400
                     && KaraokeWaveEnvelope.phraseEndingEmphasisMinimumDurationMs == 1_150)
        precondition(KaraokeWaveEnvelope.letterFloatSettleMs == 820
                     && KaraokeWaveEnvelope.letterWaveMinDurationMs == 920
                     && KaraokeWaveEnvelope.letterWaveMaxDurationMs == 1_350)
        precondition(abs(LyricsTextLayout.karaokeUnplayedOpacity(isBackground: false) - 0.50) < 0.001
                     && abs(LyricsTextLayout.karaokeUnplayedOpacity(isBackground: true) - 0.40) < 0.001)

        // 2. 1x / 2x 屏幕整设备像素稳态对齐验证（1x 屏 25~30pt 精准落定 -2.00px）。
        for fontSize in [CGFloat(25.5), 28.0, 30.0] {
            let lift1x = KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: fontSize, isBackground: false, backingScaleFactor: 1.0)
            let lift2x = KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: fontSize, isBackground: false, backingScaleFactor: 2.0)
            precondition(abs(lift1x - 2.0) < 0.0001, "1x 屏 \(fontSize)pt 主唱精准对齐 2.00px（实际 \(lift1x)）")
            precondition(abs(lift2x - 2.0) < 0.0001, "2x 屏 \(fontSize)pt 主唱精准对齐 2.00pt/4.00px（实际 \(lift2x)）")
        }

        // 3. Apple Music 同频临界阻尼缓浮验证：220ms 短词 100ms 处于 7%~13%、200ms 处于 22%~34%、
        //    60fps 单帧最大步进 < 0.08pt、920ms 处 100% 锁死 -2.00px 且之后零漂移。
        let short220 = KaraokeWaveEnvelope.wordMetrics(text: "We", startMs: 1_000, endMs: 1_220, isPhraseEnding: false)
        let style1x = KaraokeLiftStyle(fontSize: 30, isBackground: false, backingScaleFactor: 1.0)
        let sustained1x = KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: 30, isBackground: false, backingScaleFactor: 1.0)
        precondition(KaraokeWaveEnvelope.wholeWordLiftY(startMs: 1_000, endMs: 1_220, atVisualMs: 1_000, style: style1x) == 0)
        let ratioAt100 = abs(KaraokeWaveEnvelope.wholeWordLiftY(startMs: 1_000, endMs: 1_220, atVisualMs: 1_100, style: style1x)) / sustained1x
        let ratioAt200 = abs(KaraokeWaveEnvelope.wholeWordLiftY(startMs: 1_000, endMs: 1_220, atVisualMs: 1_200, style: style1x)) / sustained1x
        let ratioAt500 = abs(KaraokeWaveEnvelope.wholeWordLiftY(startMs: 1_000, endMs: 1_220, atVisualMs: 1_500, style: style1x)) / sustained1x
        let ratioAt800 = abs(KaraokeWaveEnvelope.wholeWordLiftY(startMs: 1_000, endMs: 1_220, atVisualMs: 1_800, style: style1x)) / sustained1x
        let ratioAt920 = abs(KaraokeWaveEnvelope.wholeWordLiftY(startMs: 1_000, endMs: 1_220, atVisualMs: 1_920, style: style1x)) / sustained1x
        precondition(ratioAt100 >= 0.07 && ratioAt100 <= 0.13, "220ms 短词 100ms 处于 7%~13%（实际 \(ratioAt100)）")
        precondition(ratioAt200 >= 0.22 && ratioAt200 <= 0.34, "220ms 短词 200ms 处于 22%~34%（实际 \(ratioAt200)）")
        precondition(ratioAt500 > 0.68 && ratioAt500 < 0.80 && ratioAt800 > 0.93 && ratioAt800 < 0.99,
                     "500ms/800ms 缓浮曲线平滑贴合 Apple Music 实测")
        precondition(abs(ratioAt920 - 1.0) < 0.0001, "220ms 短词在 920ms 处 100% 锁死 -2.00px 静止")
        precondition(KaraokeWaveEnvelope.animationWindow(for: short220).end == 1_920)
        precondition(abs(KaraokeWaveEnvelope.wholeWordSettleDuration(forDurationMs: 800) - 1_080) < 0.001)
        precondition(abs(KaraokeWaveEnvelope.wholeWordSettleDuration(forDurationMs: 1_000) - 1_200) < 0.001)

        // 60fps 峰值单帧步进检查（彻底杜绝突然跳起）。
        let frameMs = 1_000.0 / 60.0
        var maxStep60fps: CGFloat = 0
        var prevFrameLift: CGFloat = 0
        var frameTime = 1_000.0 + frameMs
        while frameTime <= 2_000.0 {
            let current = abs(KaraokeWaveEnvelope.wholeWordLiftY(startMs: 1_000, endMs: 1_220, atVisualMs: frameTime, style: style1x))
            maxStep60fps = max(maxStep60fps, current - prevFrameLift)
            prevFrameLift = current
            frameTime += frameMs
        }
        precondition(maxStep60fps > 0.02 && maxStep60fps < 0.08, "60fps 单帧最大缓浮步进必须 < 0.08pt（实际 \(maxStep60fps)pt）")

        // 零初速与全程单调不回落检查（包括后续 4 秒静止期零变化）。
        let first16ms = KaraokeWaveEnvelope.organicFloatCurve(16.0 / 920.0)
        precondition(first16ms > 0 && first16ms < 0.01, "临界阻尼缓浮起势零初速极柔（16ms=\(first16ms)）")
        var prevAbsLift: CGFloat = 0
        for time in stride(from: 1_000.0, through: 5_000.0, by: 4.0) {
            let absLift = abs(KaraokeWaveEnvelope.wholeWordLiftY(startMs: 1_000, endMs: 1_220, atVisualMs: time, style: style1x))
            precondition(absLift >= prevAbsLift - 0.00001, "普通词全程严格单调永不回落（t=\(time)）")
            if time >= 1_920 { precondition(abs(absLift - sustained1x) < 0.0001, "920ms 后锁死在 -2.00px 零漂移") }
            prevAbsLift = absLift
        }

        // 4. smoothCrestBell：两端 0 值且导数为 0、严格单峰无平顶。
        precondition(KaraokeWaveEnvelope.smoothCrestBell(0) == 0 && KaraokeWaveEnvelope.smoothCrestBell(1) == 0)
        precondition(KaraokeWaveEnvelope.smoothCrestBell(0.005) / 0.005 < 0.3)
        precondition(KaraokeWaveEnvelope.smoothCrestBell(0.995) / 0.005 < 0.3)
        let bellSamples = (1..<200).map { KaraokeWaveEnvelope.smoothCrestBell(Double($0) / 200.0) }
        let peakIdx = bellSamples.indices.max { bellSamples[$0] < bellSamples[$1] }!
        precondition(bellSamples[peakIdx] > 0.999)
        for idx in 1...peakIdx { precondition(bellSamples[idx] > bellSamples[idx - 1]) }
        for idx in (peakIdx + 1)..<bellSamples.count { precondition(bellSamples[idx] < bellSamples[idx - 1]) }

        // 5. 收紧后的长音阈值：1.0s 普通词及 1.1s 句尾 / 1.35s 句中绝不误拆；1.2s+ 句尾与 1.4s+ 句中优雅触发。
        let normal1sMid = KaraokeWaveEnvelope.wordMetrics(text: "forever", startMs: 0, endMs: 1_000, isPhraseEnding: false)
        let normal1sEnd = KaraokeWaveEnvelope.wordMetrics(text: "forever", startMs: 0, endMs: 1_100, isPhraseEnding: true)
        let mid1350 = KaraokeWaveEnvelope.wordMetrics(text: "glowed", startMs: 0, endMs: 1_350, isPhraseEnding: false)
        precondition(!KaraokeWaveEnvelope.isEmphasized(normal1sMid) && !KaraokeWaveEnvelope.isEmphasized(normal1sEnd)
                     && !KaraokeWaveEnvelope.isEmphasized(mid1350), "1.0s~1.1s 正常慢词与 <1.4s 句中词绝不误拆")

        let end1200 = KaraokeWaveEnvelope.wordMetrics(text: "woah~", startMs: 0, endMs: 1_200, isPhraseEnding: true)
        let mid1400 = KaraokeWaveEnvelope.wordMetrics(text: "glowed", startMs: 0, endMs: 1_400, isPhraseEnding: false)
        precondition(end1200.coreCharacterCount == 4 && KaraokeWaveEnvelope.usesPerCharacterWave(end1200), "1.2s 句尾触发逐字母波浪")
        precondition(KaraokeWaveEnvelope.usesPerCharacterWave(mid1400), "1.4s 句中触发逐字母波浪")

        let cjkSingle = KaraokeWaveEnvelope.wordMetrics(text: "台", startMs: 0, endMs: 1_400, isPhraseEnding: true)
        precondition(cjkSingle.coreCharacterCount == 1 && cjkSingle.containsCJK
                     && KaraokeWaveEnvelope.isEmphasized(cjkSingle) && !KaraokeWaveEnvelope.usesPerCharacterWave(cjkSingle))

        // 6. bright 2.2s 超长拖音：温和宽波浪（920...1350ms）、轻柔 +0.012em 拱顶、极克制 1.016x 微膨、融回整像素稳态线。
        let bright = KaraokeWaveEnvelope.wordMetrics(text: "bright", startMs: 1_000, endMs: 3_200, isPhraseEnding: true)
        precondition(KaraokeWaveEnvelope.isEmphasized(bright) && KaraokeWaveEnvelope.usesPerCharacterWave(bright))
        var maxBrightLift: CGFloat = 0
        var maxBrightScale: CGFloat = 1
        var maxBrightGlow: CGFloat = 0
        let sustained2x = KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: 30, isBackground: false, backingScaleFactor: 2.0)
        for time in stride(from: 950.0, through: 4_500.0, by: 8.0) {
            let sample = KaraokeWaveEnvelope.emphasizedSample(
                for: bright, characterTimeRange: 1_000...1_366, atVisualMs: time, fontSize: 30, isBackground: false
            )
            if time <= 1_000 { precondition(sample.liftY == 0 && sample.scale == 1 && sample.glow == 0) }
            if time >= 1_820 {
                precondition(abs(sample.liftY) >= sustained2x - 0.01, "波浪收束后稳停整像素稳态线，绝不落回基线 0")
            }
            maxBrightLift = max(maxBrightLift, abs(sample.liftY))
            maxBrightScale = max(maxBrightScale, sample.scale)
            maxBrightGlow = max(maxBrightGlow, sample.glow)
        }
        let settledBright = KaraokeWaveEnvelope.emphasizedSample(
            for: bright, characterTimeRange: 1_000...1_366, atVisualMs: 2_360, fontSize: 30, isBackground: false
        )
        precondition(maxBrightLift > 2.15 && maxBrightLift <= 2.38, "bright 30pt 温和拱顶约 2.2pt（实际 \(maxBrightLift)pt）")
        precondition(abs(abs(settledBright.liftY) - sustained2x) < 0.001 && settledBright.scale == 1 && settledBright.glow == 0,
                     "bright 首字母收束后稳停整像素稳态线且缩放/光晕归位")
        precondition(maxBrightScale > 1.015 && maxBrightScale <= 1.017, "极克制 1.016x 光学微膨（实际 \(maxBrightScale)）")
        precondition(maxBrightGlow > 0.66 && maxBrightGlow <= 0.681, "洁净柔白光晕峰值约 0.68")

        // 7. drawGroups 链式漂移修复校验：相对组首元素 liftY < 0.002，连续小增量不得链式吸并成一组。
        let driftingPieces = (0..<6).map { idx in
            KaraokeGlyphPiece(
                characterRange: NSRange(location: idx, length: 1), glyphRange: NSRange(location: idx, length: 1),
                rect: CGRect(x: CGFloat(idx) * 12, y: 0, width: 12, height: 30),
                liftY: -CGFloat(idx) * 0.0015, coverage: .lit, isHidden: false, glow: 0, emphasisGlyphs: []
            )
        }
        let groups = KaraokeSweepGeometry.drawGroups(driftingPieces)
        precondition(groups.count >= 3, "drawGroups 必须相对首元素判定，禁止链式漂移（groups=\(groups.count)）")
        for group in groups {
            let firstLift = group[0].liftY
            precondition(group.allSatisfy { abs($0.liftY - firstLift) < 0.002 })
        }

        let glyphRect = CGRect(x: 100, y: 0, width: 18, height: 30)
        precondition(KaraokeWaveEnvelope.spatialEmphasisWeight(glyphRect: glyphRect, frontX: 90, featherWidth: 20) == 0)
        precondition(KaraokeWaveEnvelope.spatialEmphasisWeight(glyphRect: glyphRect, frontX: 120, featherWidth: 20) == 1)
    }

    private static func checkReleaseAndFrameDriver() {
        precondition(KaraokeWaveEnvelope.releaseFactor(elapsedMs: 0) == 1)
        precondition(KaraokeWaveEnvelope.releaseFactor(elapsedMs: KaraokeWaveEnvelope.releaseDurationMs) == 0)
        var previous: CGFloat = 1
        for elapsed in stride(from: 0.0, through: 650.0, by: 4) {
            let factor = KaraokeWaveEnvelope.releaseFactor(elapsedMs: elapsed)
            precondition(factor <= previous + 0.0001 && previous - factor < 0.03)
            previous = factor
        }
        precondition(KaraokeWaveEnvelope.liftReleaseFactor(fromReleaseFactor: 1.0) == 1.0)
        precondition(KaraokeWaveEnvelope.liftReleaseFactor(fromReleaseFactor: 0.55) == 1.0, "退场前半程上浮纹丝不动绝不下坠")
        precondition(KaraokeWaveEnvelope.liftReleaseFactor(fromReleaseFactor: 0.0) == 0.0)

        let normalOnly = [word(1_000, 1_220, at: 0, length: 4)]
        let normalEnd = KaraokeWaveEnvelope.animationWindow(for: normalOnly[0]).end
        precondition(abs(normalEnd - 1_920) < 0.001, "220ms 短词动画窗口精确对齐 920ms 锁死点")
        precondition(KaraokeWaveEnvelope.isAnimating(wordProgresses: normalOnly, atVisualMs: 1_900))
        precondition(!KaraokeWaveEnvelope.isAnimating(wordProgresses: normalOnly, atVisualMs: normalEnd))

        // 句中存在 >600ms 静默停顿：停顿期不触发无效重绘（!isAnimating），但帧驱动持续保活防下词瞬移，末词靠岸后停帧省电。
        let gappedWords = [word(1_000, 1_200, at: 0, length: 4), word(3_000, 3_300, at: 5, length: 5)]
        precondition(!KaraokeWaveEnvelope.isAnimating(wordProgresses: gappedWords, atVisualMs: 2_200),
                     "句中 >600ms 静默停顿期 isAnimating 必须为 false（零无效重绘）")
        precondition(KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: gappedWords, atVisualMs: 2_200),
                     "句中 >600ms 静默停顿期 needsFrameDriver 必须保持 true 防停帧瞬移")
        let gappedEnd = KaraokeWaveEnvelope.animationWindow(for: gappedWords[1]).end
        precondition(abs(gappedEnd - 3_920) < 0.001)
        precondition(!KaraokeWaveEnvelope.isAnimating(wordProgresses: gappedWords, atVisualMs: gappedEnd)
                     && !KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: gappedWords, atVisualMs: gappedEnd),
                     "句末词靠岸静止后立即停帧省电")

        let words = [word(1_000, 1_200, at: 0), word(1_200, 1_400, at: 1), word(1_400, 2_800, at: 2)]
        let animationEnd = words.map { KaraokeWaveEnvelope.animationWindow(for: $0).end }.max() ?? 0
        precondition(KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: 1_300))
        precondition(KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: 500))
        precondition(!KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: 100))
        precondition(KaraokeWaveEnvelope.isAnimating(wordProgresses: words, atVisualMs: animationEnd - 1))
        precondition(!KaraokeWaveEnvelope.isAnimating(wordProgresses: words, atVisualMs: animationEnd))
        precondition(!KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: animationEnd + 1))

        let mergedLong = [word(1_000, 1_650, at: 0, length: 4), word(1_650, 2_300, at: 4, length: 5)]
        precondition(KaraokeWaveEnvelope.isAnimating(wordProgresses: mergedLong, atVisualMs: 3_000), "多音节合并长音波浪收束期不提前冻帧")
    }

    /// CoreGraphics 垂直亚像素字形定位实测：连续 5 帧微步进（每次 ~0.04~0.14pt < 0.5px）必须每帧平滑变化、无整像素跳格。
    private static func checkSubpixelVerticalSmoothness() {
        let renderer = KaraokeLineRenderer()
        let style = KaraokeLineStyle(
            font: NSFont.systemFont(ofSize: 30, weight: .bold),
            characterSpacing: 0, lineSpacing: 0, alignment: .left,
            unplayedColor: NSColor.white.withAlphaComponent(0.42),
            playedColor: .white, shadows: [],
            featherWidth: KaraokeWaveEnvelope.featherWidth(fontSize: 30), isBackground: false
        )
        let text = "Harbor"
        let words = [LyricsWordProgress(utf16Location: 0, utf16Length: 6, effectiveStartMs: 1_000, effectiveEndMs: 1_180, progress: 1)]
        let size = renderer.measureSize(forText: text, style: style, containerWidth: 260)
        let pad: CGFloat = 16
        let widthPx = Int(ceil(size.width + pad * 2)) * 2
        let heightPx = Int(ceil(size.height + pad * 2)) * 2
        let sampleTimes: [Double] = [1_200, 1_220, 1_240, 1_260, 1_280]
        let lifts = sampleTimes.map {
            KaraokeWaveEnvelope.wholeWordLiftY(startMs: 1_000, endMs: 1_180, atVisualMs: $0, fontSize: 30, isBackground: false)
        }
        for index in 1..<lifts.count {
            let delta = abs(lifts[index] - lifts[index - 1])
            precondition(delta > 0.03 && delta < 0.16, "亚像素实测步长应在 0.03...0.16pt 之间（实际 \(delta)pt）")
        }

        func renderPixels(at ms: Double) -> [UInt8] {
            var bytes = Array(repeating: UInt8(0), count: widthPx * heightPx * 4)
            bytes.withUnsafeMutableBytes { raw in
                guard let ctx = CGContext(
                    data: raw.baseAddress, width: widthPx, height: heightPx, bitsPerComponent: 8,
                    bytesPerRow: widthPx * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { preconditionFailure("无法创建亚像素测试位图") }
                ctx.translateBy(x: 0, y: CGFloat(heightPx))
                ctx.scaleBy(x: 2, y: -2)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                renderer.draw(
                    in: ctx, origin: CGPoint(x: pad, y: pad),
                    wordProgresses: words, visualPositionMs: ms, reduceMotion: false
                )
                NSGraphicsContext.restoreGraphicsState()
            }
            return bytes
        }

        let frames = sampleTimes.map(renderPixels)
        var diffs: [Int] = []
        for index in 1..<frames.count {
            var diff = 0
            let prev = frames[index - 1]
            let curr = frames[index]
            for byteIndex in prev.indices { diff += abs(Int(curr[byteIndex]) - Int(prev[byteIndex])) }
            precondition(diff > 4_000, "相邻微步进必须产生真实亚像素平滑变化（step \(index) pixelDiff=\(diff)）")
            diffs.append(diff)
        }
        let minDiff = diffs.min() ?? 0
        let maxDiff = diffs.max() ?? 0
        precondition(minDiff > 0 && Double(maxDiff) / Double(minDiff) < 3.0,
                     "相邻微步进像素变化分布均匀、无整像素跳格（diffs=\(diffs)）")
        print("PASS CoreGraphics 垂直亚像素定位：连续微步进平滑无跳格（diffs=\(diffs)）")
    }

    /// 1x 实窗单通道渲染验证（2560×1440 非 Retina 1x 屏实测同构）：
    /// 1) `.band -> .lit` 切换无双倍 alpha 发胖、无亮度倒退、无反向质心回弹跳动；
    /// 2) 已唱完锁死词在后续词上浮期间像素差严格为 0（100% 静止绝不抖动）；
    /// 3) 主面板生词青色下划线在 `.band` 与 `.lit` 均准确绘出，且 Cloze 隐藏词段严格零像素泄词。
    private static func checkSinglePassStability() {
        let renderer = KaraokeLineRenderer()
        renderer.backingScaleFactor = 1.0
        let style = KaraokeLineStyle(
            font: NSFont.systemFont(ofSize: 30, weight: .bold),
            characterSpacing: 0, lineSpacing: 0, alignment: .left,
            unplayedColor: NSColor.white.withAlphaComponent(0.42),
            playedColor: .white, shadows: [],
            featherWidth: KaraokeWaveEnvelope.featherWidth(fontSize: 30), isBackground: false
        )
        let text = "HI harbor"
        let words = [
            LyricsWordProgress(utf16Location: 0, utf16Length: 2, effectiveStartMs: 1_000, effectiveEndMs: 1_220, progress: 0),
            LyricsWordProgress(utf16Location: 3, utf16Length: 6, effectiveStartMs: 2_000, effectiveEndMs: 2_400, progress: 0)
        ]
        let size = renderer.measureSize(forText: text, style: style, containerWidth: 320)
        let pad: CGFloat = 16
        let widthPx = Int(ceil(size.width + pad * 2))
        let heightPx = Int(ceil(size.height + pad * 2))
        // "HI"（上下对称等高大写字母，消除高低字形重心差干扰）所在水平像素窗口，严格避开右侧 "harbor"。
        let firstWordBoxMaxX = min(widthPx, Int(pad) + 34)
        let harborBoxMinX = min(widthPx, Int(pad) + 38)

        func render1x(at ms: Double) -> [UInt8] {
            var bytes = Array(repeating: UInt8(0), count: widthPx * heightPx * 4)
            bytes.withUnsafeMutableBytes { raw in
                guard let ctx = CGContext(
                    data: raw.baseAddress, width: widthPx, height: heightPx, bitsPerComponent: 8,
                    bytesPerRow: widthPx * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { preconditionFailure("无法创建 1x 位图") }
                ctx.translateBy(x: 0, y: CGFloat(heightPx))
                ctx.scaleBy(x: 1, y: -1)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
                renderer.draw(
                    in: ctx, origin: CGPoint(x: pad, y: pad),
                    wordProgresses: words, visualPositionMs: ms, reduceMotion: false
                )
                NSGraphicsContext.restoreGraphicsState()
            }
            return bytes
        }

        func regionMetrics(_ bytes: [UInt8], xRange: Range<Int>) -> (lumaSum: Double, centroidY: Double) {
            var lumaSum = 0.0
            var weightedY = 0.0
            for y in 0..<heightPx {
                for x in xRange {
                    let offset = (y * widthPx + x) * 4
                    let luma = Double(bytes[offset])
                    lumaSum += luma
                    weightedY += luma * Double(y)
                }
            }
            return (lumaSum, lumaSum > 0 ? weightedY / lumaSum : 0)
        }

        func regionDiff(_ lhs: [UInt8], _ rhs: [UInt8], xRange: Range<Int>) -> Int {
            var diff = 0
            for y in 0..<heightPx {
                for x in xRange {
                    let offset = (y * widthPx + x) * 4
                    for ch in 0..<4 { diff += abs(Int(rhs[offset + ch]) - Int(lhs[offset + ch])) }
                }
            }
            return diff
        }

        // 检查 A：.band -> .lit 切换过程亮度单调上升（无双倍 alpha 发胖后骤降）且质心严格单调上移（无反向回弹）。
        let transitionTimes: [Double] = [1_160, 1_190, 1_210, 1_218, 1_220, 1_250]
        var prevLuma = -1.0
        var prevCentroid = Double.greatestFiniteMagnitude
        for ms in transitionTimes {
            let metrics = regionMetrics(render1x(at: ms), xRange: 0..<firstWordBoxMaxX)
            if prevLuma >= 0 {
                // 允许 8-bit 亚像素光栅化 0.5% 舍入误差；双倍叠画切 .lit 会暴跌 >3%，这里严格拦截。
                precondition(metrics.lumaSum >= prevLuma * 0.995,
                             "1x .band -> .lit 不得因双重叠画变细导致亮度倒退（t=\(ms) luma=\(metrics.lumaSum) < \(prevLuma)）")
                precondition(metrics.centroidY <= prevCentroid + 0.008,
                             "1x .band -> .lit 质心必须单调上移无反向回弹（t=\(ms) y=\(metrics.centroidY) > \(prevCentroid)）")
            }
            prevLuma = metrics.lumaSum
            prevCentroid = metrics.centroidY
        }

        // 检查 B：1_920ms 后 "HI" 已锁死在 -2.00px；在 "harbor" 扫光缓浮期间（2_000...2_350ms），"HI" 像素差严格为 0！
        let harborTimes: [Double] = [2_000, 2_060, 2_140, 2_240, 2_350]
        let harborFrames = harborTimes.map(render1x)
        var harborChanged = false
        for index in 1..<harborFrames.count {
            let firstWordDiff = regionDiff(harborFrames[index - 1], harborFrames[index], xRange: 0..<firstWordBoxMaxX)
            let harborDiff = regionDiff(harborFrames[index - 1], harborFrames[index], xRange: harborBoxMinX..<widthPx)
            precondition(firstWordDiff == 0, "已锁死单词在后续单词上浮期间像素差必须严格为 0（实际 diff=\(firstWordDiff)）")
            if harborDiff > 2_000 { harborChanged = true }
        }
        precondition(harborChanged, "同期第二词 harbor 正在扫光上浮")

        // 检查 C：主歌词面板生词青色下划线在 .band 与 .lit 均准确渲染，且 Cloze 隐藏词段严格零泄词。
        let studyLine = LyricLine(
            startMs: 1_000, text: "We harbor", endMs: 2_600,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_000, endMs: 1_220),
                LyricWordSpan(utf16Location: 3, utf16Length: 6, startMs: 2_000, endMs: 2_400)
            ]
        )
        let studyDoc = LyricDocument(lines: [studyLine])
        let studyIndex = LyricsTimelineIndex(document: studyDoc, userDelayMs: 0)
        let layout = LyricsTextLayout()
        layout.animatesEmphasis = false
        layout.karaokeHighlightEnabled = true
        layout.manager.blurRadius = 0
        layout.rebuild(document: studyDoc, typography: typography, showTranslations: false)
        let h = layout.layout(width: panelWidth)
        layout.textView.textContainerInset = NSSize(width: 0, height: 16)
        layout.textView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: ceil(h) + 32)
        let baseRange = layout.rows[0].originalRange
        let weRange = NSRange(location: baseRange.location, length: 2)
        let harborRange = NSRange(location: baseRange.location + 3, length: 6)
        layout.manager.addTemporaryAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, forCharacterRange: weRange)
        layout.manager.addTemporaryAttribute(.underlineColor, value: NSColor.systemCyan, forCharacterRange: weRange)
        layout.clozeEnabled = true
        layout.clozeRangesByLine = [studyLine.id: [harborRange]]
        _ = layout.highlight(lineIds: [studyLine.id], focusDistance: nil)
        layout.finishEmphasis()

        for ms in [1_110.0, 1_300.0] {
            _ = layout.updateKaraokeOverlays(
                enabled: true, visualPositionMs: ms, reduceMotion: false, nowMonotonicMs: Int64(ms),
                wordProgressesForLine: { id, playbackMs in studyIndex.wordProgresses(forLineId: id, playbackMs: playbackMs) }
            )
            let img = renderView(layout.textView, rect: layout.textView.bounds, scale: 1)
            let w = img.width, hh = img.height
            var rgba = Array(repeating: UInt8(0), count: w * hh * 4)
            rgba.withUnsafeMutableBytes { raw in
                let ctx = CGContext(
                    data: raw.baseAddress, width: w, height: hh, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: hh))
            }
            var cyanPixels = 0
            for idx in stride(from: 0, to: rgba.count, by: 4) {
                let r = Int(rgba[idx]), g = Int(rgba[idx + 1]), b = Int(rgba[idx + 2]), a = Int(rgba[idx + 3])
                if a > 40 && b > r + 25 && g > r + 15 { cyanPixels += 1 }
            }
            precondition(cyanPixels >= 8, "生词青色下划线在 t=\(ms)（.band/.lit）必须清晰可见（cyanPixels=\(cyanPixels)）")
        }
        print("PASS 1x 单通道与稳定性：.band->.lit 零回弹不发胖、已锁死词像素差严格 0、青色下划线与 Cloze 完整保留")
    }

    /// 真实 Metal `CARenderer` + `NSViewBackingLayer`（`CGDisplayListContext`）1x 亚像素防退化校验：
    /// 验证主歌词面板与桌面悬浮歌词在真实 layer-backed 窗口路径下连续微步进零整像素冻帧/硬跳。
    private static func checkLiveMetalSubpixel() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            print("INFO 跳过 Metal CARenderer 实时亚像素回归（当前环境无可用 Metal 设备）")
            return
        }

        let widthPx = 180
        let heightPx = 110
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: widthPx, height: heightPx, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            preconditionFailure("无法创建 Metal 共享纹理")
        }

        func rootLayer(for view: NSView) -> CALayer {
            guard var layer = view.layer else { preconditionFailure("layer-backed 视图缺少 CALayer") }
            while let parent = layer.superlayer { layer = parent }
            return layer
        }

        func clearTexture() {
            guard let clearBuffer = queue.makeCommandBuffer() else { return }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            pass.colorAttachments[0].storeAction = .store
            if let encoder = clearBuffer.makeRenderCommandEncoder(descriptor: pass) {
                encoder.endEncoding()
            }
            clearBuffer.commit()
        }

        func captureFrame(using renderer: CARenderer) -> [UInt8] {
            clearTexture()
            CATransaction.flush()
            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()
            if let fence = queue.makeCommandBuffer() {
                fence.commit()
                fence.waitUntilCompleted()
            }
            var bytes = [UInt8](repeating: 0, count: widthPx * heightPx * 4)
            texture.getBytes(&bytes, bytesPerRow: widthPx * 4, from: MTLRegionMake2D(0, 0, widthPx, heightPx), mipmapLevel: 0)
            return bytes
        }

        func lumaMetrics(_ bytes: [UInt8]) -> (sum: Double, centroidY: Double) {
            var sum = 0.0
            var weightedY = 0.0
            for y in 0..<heightPx {
                for x in 0..<widthPx {
                    let offset = (y * widthPx + x) * 4
                    // BGRA8：只统计 RGB 亮度，忽略悬浮窗纯黑投影像素，精准追踪白色字形垂直质心。
                    let luma = 0.0722 * Double(bytes[offset])
                        + 0.7152 * Double(bytes[offset + 1])
                        + 0.2126 * Double(bytes[offset + 2])
                    sum += luma
                    weightedY += luma * Double(y)
                }
            }
            return (sum, sum > 0 ? weightedY / sum : 0)
        }

        func rgbDiff(_ lhs: [UInt8], _ rhs: [UInt8]) -> Int {
            var total = 0
            for idx in stride(from: 0, to: lhs.count, by: 4) {
                total += abs(Int(rhs[idx]) - Int(lhs[idx]))
                    + abs(Int(rhs[idx + 1]) - Int(lhs[idx + 1]))
                    + abs(Int(rhs[idx + 2]) - Int(lhs[idx + 2]))
            }
            return total
        }

        func verifyFrames(_ frames: [[UInt8]], label: String) {
            let metrics = frames.map(lumaMetrics)
            precondition((metrics.first?.sum ?? 0) > 2_000, "\(label) 首帧必须渲染出有效字形像素")
            var diffs: [Int] = []
            var upwardSteps: [Double] = []
            for index in 1..<frames.count {
                let diff = rgbDiff(frames[index - 1], frames[index])
                // CARenderer 渲染到 MTLTexture 时 row 0 在底部，向上微浮严格对应 centroidY 递增。
                let upward = metrics[index].centroidY - metrics[index - 1].centroidY
                precondition(diff > 400, "\(label) 步进 #\(index) 不得发生整像素冻帧（diff=\(diff)）")
                precondition(upward >= 0.06 && upward <= 0.45,
                             "\(label) 步进 #\(index) 垂直质心必须均匀亚像素上移（dy=\(upward)px）")
                diffs.append(diff)
                upwardSteps.append(upward)
            }
            let minDiff = diffs.min() ?? 0
            let maxDiff = diffs.max() ?? 0
            precondition(minDiff > 0 && Double(maxDiff) / Double(minDiff) < 3.5,
                         "\(label) 连续微步进像素变化分布须均匀、无整像素硬跳（diffs=\(diffs), dy=\(upwardSteps)）")
            let formattedSteps = upwardSteps.map { String(format: "%.3f", $0) }.joined(separator: ", ")
            print("PASS Metal CARenderer \(label)（1x CGDisplayListContext）：diffs=\(diffs), dy=[\(formattedSteps)]px")
        }

        let sampleTimes: [Double] = [1_100, 1_170, 1_240, 1_310, 1_380]
        let wordSpan = LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_000, endMs: 1_400)
        let line = LyricLine(startMs: 1_000, text: "HI", endMs: 2_000, wordSpans: [wordSpan])
        let doc = LyricDocument(lines: [line])
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)

        func makeOffscreenWindow() -> NSWindow {
            let window = NSWindow(
                contentRect: NSRect(x: -4_000, y: -4_000, width: widthPx, height: heightPx),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isOpaque = false
            window.backgroundColor = .clear
            window.contentView?.wantsLayer = true
            window.contentView?.layer?.contentsScale = 1.0
            return window
        }

        // 1. 主歌词面板真实 LyricsInteractiveTextView（layer-backed NSViewBackingLayer）。
        let panelWindow = makeOffscreenWindow()
        defer { panelWindow.close() }
        let layout = LyricsTextLayout()
        layout.animatesEmphasis = false
        layout.karaokeHighlightEnabled = true
        layout.focusesPlayback = false
        layout.manager.blurRadius = 0
        layout.rebuild(document: doc, typography: typography, showTranslations: false)
        _ = layout.layout(width: CGFloat(widthPx))
        layout.textView.textContainerInset = NSSize(width: 16, height: 24)
        layout.textView.frame = NSRect(x: 0, y: 0, width: widthPx, height: heightPx)
        layout.textView.wantsLayer = true
        layout.textView.drawsBackground = false
        panelWindow.contentView?.addSubview(layout.textView)
        panelWindow.orderBack(nil)
        layout.textView.layer?.contentsScale = 1.0
        panelWindow.displayIfNeeded()
        _ = layout.highlight(lineIds: [line.id], focusDistance: nil)
        layout.finishEmphasis()

        let panelRenderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: queue])
        panelRenderer.layer = rootLayer(for: layout.textView)
        panelRenderer.bounds = CGRect(x: 0, y: 0, width: widthPx, height: heightPx)
        var panelFrames: [[UInt8]] = []
        for ms in sampleTimes {
            _ = layout.updateKaraokeOverlays(
                enabled: true, visualPositionMs: ms, reduceMotion: false, nowMonotonicMs: Int64(ms),
                wordProgressesForLine: { id, playbackMs in index.wordProgresses(forLineId: id, playbackMs: playbackMs) }
            )
            layout.textView.layer?.contentsScale = 1.0
            layout.textView.needsDisplay = true
            layout.textView.displayIfNeeded()
            panelFrames.append(captureFrame(using: panelRenderer))
        }
        verifyFrames(panelFrames, label: "主歌词面板")

        // 2. 桌面悬浮歌词真实 KaraokeLineNSView（layer-backed NSViewBackingLayer）。
        let floatingWindow = makeOffscreenWindow()
        defer { floatingWindow.close() }
        let floatingStyle = KaraokeLineStyle.floatingLyrics(
            fontSize: 30, weight: .bold, characterSpacing: 0, lineSpacing: 0, isBackground: false, alignment: .left
        )
        let floatingView = KaraokeLineNSView(frame: NSRect(x: 0, y: 0, width: widthPx, height: heightPx))
        floatingView.wantsLayer = true
        floatingWindow.contentView?.addSubview(floatingView)
        floatingWindow.orderBack(nil)
        floatingView.layer?.contentsScale = 1.0
        floatingWindow.displayIfNeeded()

        let floatingRenderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: queue])
        floatingRenderer.layer = rootLayer(for: floatingView)
        floatingRenderer.bounds = CGRect(x: 0, y: 0, width: widthPx, height: heightPx)
        var floatingFrames: [[UInt8]] = []
        for ms in sampleTimes {
            let progresses = index.wordProgresses(forLineId: line.id, playbackMs: Int64(ms)) ?? []
            floatingView.update(
                text: line.text, style: floatingStyle, wordProgresses: progresses,
                visualPositionMs: ms, reduceMotion: false
            )
            floatingView.layer?.contentsScale = 1.0
            floatingView.needsDisplay = true
            floatingView.displayIfNeeded()
            floatingFrames.append(captureFrame(using: floatingRenderer))
        }
        verifyFrames(floatingFrames, label: "桌面悬浮歌词")
    }

    /// 1x 侧边窄栏换句停稳回归（真实 `LyricsScrollView` + `CARenderer` + 离屏 `NSWindow`）：
    /// 覆盖预滚、滚屏、错峰、高亮切入到 `scrollMotion == nil && rowCascade.isIdle && !textLayout.hasActiveEmphasis`
    /// 收尾全过程，验证普通 LRC / 逐字歌词 / 关模糊三种场景下原文与注音/译文均无单帧反向回跳或收尾跳变。
    private static func checkSideRailPostHighlightSettlement() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            print("INFO 跳过 1x 侧边栏换句停稳回归（当前环境无可用 Metal 设备）")
            return
        }

        let widthPx = 216
        let heightPx = 683
        let anchorFraction: CGFloat = 0.10
        let railTypography = LyricsTypography.resolved(line: 30, pronunciation: 16, translation: 15, width: CGFloat(widthPx))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: widthPx, height: heightPx, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            preconditionFailure("无法创建侧边栏 Metal 共享纹理")
        }

        func applyScale1x(to layer: CALayer?) {
            guard let layer else { return }
            layer.contentsScale = 1.0
            for child in layer.sublayers ?? [] {
                applyScale1x(to: child)
            }
        }

        func rootLayer(for view: NSView) -> CALayer {
            guard var layer = view.layer else { preconditionFailure("侧边栏 layer-backed 视图缺少 CALayer") }
            while let parent = layer.superlayer { layer = parent }
            return layer
        }

        func clearTexture() {
            guard let clearBuffer = queue.makeCommandBuffer() else { return }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            pass.colorAttachments[0].storeAction = .store
            if let encoder = clearBuffer.makeRenderCommandEncoder(descriptor: pass) {
                encoder.endEncoding()
            }
            clearBuffer.commit()
        }

        func captureFrame(using renderer: CARenderer) -> [UInt8] {
            clearTexture()
            CATransaction.flush()
            renderer.beginFrame(atTime: CACurrentMediaTime(), timeStamp: nil)
            renderer.addUpdate(renderer.bounds)
            renderer.render()
            renderer.endFrame()
            if let fence = queue.makeCommandBuffer() {
                fence.commit()
                fence.waitUntilCompleted()
            }
            var bytes = [UInt8](repeating: 0, count: widthPx * heightPx * 4)
            texture.getBytes(&bytes, bytesPerRow: widthPx * 4, from: MTLRegionMake2D(0, 0, widthPx, heightPx), mipmapLevel: 0)
            return bytes
        }

        /// 按屏幕自顶向下坐标（0 在顶部，向上滚动对应数值减小）计算指定垂直像素带内的亮度质心。
        func screenTopDownCentroidY(_ bytes: [UInt8], yRange: Range<Int>) -> (lumaSum: Double, centroidY: Double) {
            let clampedStart = max(0, min(heightPx, yRange.lowerBound))
            let clampedEnd = max(clampedStart, min(heightPx, yRange.upperBound))
            var lumaSum = 0.0
            var weightedScreenY = 0.0
            for screenY in clampedStart..<clampedEnd {
                // CARenderer 渲染到 MTLTexture 时 row 0 在底部，需要镜像换算为屏幕自顶向下行号。
                let texY = heightPx - 1 - screenY
                let rowBase = texY * widthPx * 4
                for x in 0..<widthPx {
                    let offset = rowBase + x * 4
                    let luma = 0.0722 * Double(bytes[offset])
                        + 0.7152 * Double(bytes[offset + 1])
                        + 0.2126 * Double(bytes[offset + 2])
                    lumaSum += luma
                    weightedScreenY += luma * Double(screenY)
                }
            }
            return (lumaSum, lumaSum > 0 ? weightedScreenY / lumaSum : 0)
        }

        func makeSideRailDocument(wordTimed: Bool) -> LyricDocument {
            let entries: [(Int64, String, String, String)] = [
                (0, "星明かり揺れる静かな港", "hoshiakari yureru shizuka na minato", "星光摇曳的安静港口"),
                (4_000, "紙の舟が夜の潮を渡る", "kami no fune ga yoru no shio wo wataru", "纸船驶过夜色潮汐"),
                (8_000, "遠くの鐘が波間に響く", "tooku no kane ga namima ni hibiku", "远方钟声在波光间回响"),
                (12_000, "淡い灯りが岸辺を照らす", "awai akari ga kishibe wo terasu", "微光温柔照亮岸边"),
                (16_000, "そよ風が朝の気配を運ぶ", "soyokaze ga asa no kehai wo hakobu", "微风轻轻送来清晨气息"),
                (20_000, "澄んだ空へ白い鳥が昇る", "sunda sora e shiroi tori ga noboru", "白鸟飞向澄澈天空")
            ]
            let lines = entries.map { entry -> LyricLine in
                let spans: [LyricWordSpan]?
                if wordTimed {
                    let count = entry.1.utf16.count
                    let stepMs: Int64 = max(160, 3_200 / Int64(max(1, count)))
                    spans = (0..<count).map { idx in
                        let start = entry.0 + Int64(idx) * stepMs
                        return LyricWordSpan(utf16Location: idx, utf16Length: 1, startMs: start, endMs: start + stepMs)
                    }
                } else {
                    spans = nil
                }
                return LyricLine(
                    startMs: entry.0,
                    text: entry.1,
                    translations: ["zh-Hans": Translation(text: entry.3)],
                    pronunciation: LinePronunciation(style: .romaji, text: entry.2, source: .manual()),
                    endMs: entry.0 + 3_900,
                    wordSpans: spans
                )
            }
            return LyricDocument(lines: lines)
        }

        struct Scenario {
            let name: String
            let wordTimed: Bool
            let blurRadius: CGFloat
        }

        let scenarios: [Scenario] = [
            Scenario(name: "普通LRC+注音译文(blur=3.0)", wordTimed: false, blurRadius: 3.0),
            Scenario(name: "逐字歌词+注音译文(blur=3.0)", wordTimed: true, blurRadius: 3.0),
            Scenario(name: "普通LRC+注音译文(blur=0.0)", wordTimed: false, blurRadius: 0.0)
        ]

        var summaries: [String] = []
        for scenario in scenarios {
            let doc = makeSideRailDocument(wordTimed: scenario.wordTimed)
            let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)
            let lines = doc.lines

            let window = NSWindow(
                contentRect: NSRect(x: -4_000, y: -4_000, width: widthPx, height: heightPx),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            defer { window.close() }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.contentView?.wantsLayer = true

            let scrollView = LyricsScrollView()
            scrollView.frame = NSRect(x: 0, y: 0, width: widthPx, height: heightPx)
            scrollView.wantsLayer = true
            window.contentView?.addSubview(scrollView)
            window.orderBack(nil)
            applyScale1x(to: window.contentView?.layer)

            var currentMs = 3_400.0
            func makeConfig(
                currentIds: Set<UUID>,
                request: LyricsPanelModel.ScrollAnchorRequest?
            ) -> NativeLyricsScrollView {
                NativeLyricsScrollView(
                    document: doc,
                    typography: railTypography,
                    showTranslations: true,
                    showPronunciations: true,
                    currentLineIds: currentIds,
                    request: request,
                    followsPlayback: true,
                    reduceMotion: false,
                    onInteraction: {},
                    onDragStateChange: { _ in },
                    onTapLine: { _ in },
                    viewportAnchorFraction: anchorFraction,
                    focusesPlayback: scenario.blurRadius > 0,
                    focusBlurRadius: scenario.blurRadius,
                    karaokeHighlightEnabled: true,
                    karaokePosition: { Int64(currentMs.rounded()) },
                    karaokeEstimate: {
                        PlaybackEstimate(
                            positionMs: Int64(currentMs.rounded()),
                            isExtrapolated: true,
                            isStale: false
                        )
                    },
                    wordProgressesForLine: { id, ms in index.wordProgresses(forLineId: id, playbackMs: ms) },
                    karaokeIsPlaying: true
                )
            }

            let req0 = LyricsPanelModel.ScrollAnchorRequest(requestId: UUID(), lineId: lines[0].id)
            scrollView.configure(makeConfig(currentIds: [lines[0].id], request: req0))
            scrollView.layoutSubtreeIfNeeded()
            scrollView.textLayout.finishEmphasis()
            scrollView.stopDisplayLink()
            applyScale1x(to: rootLayer(for: scrollView))
            window.displayIfNeeded()
            scrollView.textLayout.textView.needsDisplay = true
            scrollView.textLayout.textView.displayIfNeeded()

            let row1 = scrollView.textLayout.rows[1]
            let origLayoutRect = row1.frame
            let pronGlyphs = scrollView.textLayout.manager.glyphRange(
                forCharacterRange: row1.pronunciationRange!, actualCharacterRange: nil
            )
            let pronLayoutRect = scrollView.textLayout.manager.boundingRect(
                forGlyphRange: pronGlyphs, in: scrollView.textLayout.container
            )
            let transGlyphs = scrollView.textLayout.manager.glyphRange(
                forCharacterRange: row1.translationRange!, actualCharacterRange: nil
            )
            let transLayoutRect = scrollView.textLayout.manager.boundingRect(
                forGlyphRange: transGlyphs, in: scrollView.textLayout.container
            )
            let layoutSplitY = (origLayoutRect.maxY + pronLayoutRect.minY) * 0.5

            let renderer = CARenderer(mtlTexture: texture, options: [kCARendererMetalCommandQueue: queue])
            renderer.layer = rootLayer(for: scrollView)
            renderer.bounds = CGRect(x: 0, y: 0, width: widthPx, height: heightPx)

            func sampleRow1Centroids() -> (origY: Double, auxY: Double) {
                applyScale1x(to: renderer.layer)
                scrollView.textLayout.textView.needsDisplay = true
                scrollView.textLayout.textView.displayIfNeeded()
                window.displayIfNeeded()
                let bytes = captureFrame(using: renderer)
                let cascadeY = scrollView.textLayout.manager.rowCascadeOffsets
                    .first { $0.characters == row1.fullBlockRange }?.offsetY ?? 0
                let shiftY = scrollView.textTopInset + cascadeY - scrollView.contentView.bounds.minY
                let splitScreenY = layoutSplitY + shiftY
                let origBand = Int(floor(origLayoutRect.minY + shiftY - 6))..<Int(ceil(splitScreenY))
                let auxBand = Int(floor(splitScreenY))..<Int(ceil(transLayoutRect.maxY + shiftY + 6))
                let orig = screenTopDownCentroidY(bytes, yRange: origBand)
                let aux = screenTopDownCentroidY(bytes, yRange: auxBand)
                precondition(orig.lumaSum > 500 && aux.lumaSum > 500,
                             "\(scenario.name) 第 1 句原文/译注区域必须渲染出有效字形像素（orig=\(orig.lumaSum), aux=\(aux.lumaSum), origBand=\(origBand), auxBand=\(auxBand), full=\(screenTopDownCentroidY(bytes, yRange: 0..<heightPx).lumaSum)）")
                return (orig.centroidY, aux.centroidY)
            }

            // 预滚触发（第 1 句起唱前 350ms）：先发出滚动请求，仍高亮第 0 句。
            currentMs = 3_650.0
            let req1 = LyricsPanelModel.ScrollAnchorRequest(requestId: UUID(), lineId: lines[1].id)
            let focusDistance = CGFloat(heightPx) * LyricsMotionStyle.jumpViewportFraction
            if scenario.blurRadius > 0, scenario.wordTimed {
                _ = scrollView.textLayout.highlight(
                    lineIds: [lines[0].id], focusDistance: focusDistance, karaokeScrollAnchor: lines[1].id
                )
            }
            scrollView.configure(makeConfig(currentIds: [lines[0].id], request: req1))
            scrollView.stopDisplayLink()
            precondition(scrollView.scrollMotion != nil, "\(scenario.name) 预滚必须启动 scrollMotion")

            var previous = sampleRow1Centroids()
            var didHighlightLine1 = false
            var scrollSettledAtStartOfStep = false
            var sawFocusSharpnessTransition = false
            var converged = false
            var extraSettledFrames = 0
            var maxOrigReverse = 0.0
            var maxAuxReverse = 0.0
            var maxPostScrollOrigJump = 0.0
            var maxPostScrollAuxJump = 0.0

            for step in 1...260 {
                currentMs += 10.0
                if !didHighlightLine1, currentMs >= 4_000.0 {
                    didHighlightLine1 = true
                    if scenario.blurRadius > 0 {
                        // 离屏窗口无可见遮挡状态，显式传入 focusDistance 还原实窗清晰度渐变收尾路径。
                        _ = scrollView.textLayout.highlight(
                            lineIds: [lines[1].id],
                            focusDistance: focusDistance,
                            karaokeScrollAnchor: scenario.wordTimed ? lines[1].id : nil
                        )
                    }
                    scrollView.configure(makeConfig(currentIds: [lines[1].id], request: req1))
                    scrollView.stopDisplayLink()
                }
                let wasScrollSettled = scrollView.scrollMotion == nil
                scrollView.advanceMotion(by: 0.010)
                scrollView.stopDisplayLink()
                if let sharpness = scrollView.textLayout.emphasisMotions[1]?.sharpness.position,
                   sharpness > 0.01, sharpness < 0.99 {
                    sawFocusSharpnessTransition = true
                }
                let isScrollSettled = scrollView.scrollMotion == nil
                let current = sampleRow1Centroids()

                let origDelta = current.origY - previous.origY
                let auxDelta = current.auxY - previous.auxY
                if origDelta > maxOrigReverse { maxOrigReverse = origDelta }
                if auxDelta > maxAuxReverse { maxAuxReverse = auxDelta }
                precondition(origDelta < 0.05,
                             "\(scenario.name) step \(step) 原文发生反向回跳（dy=\(origDelta)px）")
                precondition(auxDelta < 0.05,
                             "\(scenario.name) step \(step) 注音/译文发生反向回跳（dy=\(auxDelta)px）")

                // scrollMotion 停稳后（进入滚动后期，仅剩错峰与清晰度收尾归零），单帧跳变必须 < 0.05px。
                if scrollSettledAtStartOfStep && wasScrollSettled && isScrollSettled {
                    let auxAbs = abs(auxDelta)
                    if auxAbs > maxPostScrollAuxJump { maxPostScrollAuxJump = auxAbs }
                    precondition(auxAbs < 0.05,
                                 "\(scenario.name) step \(step) scrollMotion 停稳后注音/译文收尾跳变超限（|dy|=\(auxAbs)px）")
                    if !scenario.wordTimed {
                        let origAbs = abs(origDelta)
                        if origAbs > maxPostScrollOrigJump { maxPostScrollOrigJump = origAbs }
                        precondition(origAbs < 0.05,
                                     "\(scenario.name) step \(step) scrollMotion 停稳后原文收尾跳变超限（|dy|=\(origAbs)px）")
                    }
                }
                if isScrollSettled { scrollSettledAtStartOfStep = true }
                previous = current

                if didHighlightLine1 && isScrollSettled && scrollView.rowCascade.isIdle
                    && !scrollView.textLayout.hasActiveEmphasis {
                    converged = true
                    extraSettledFrames += 1
                    if extraSettledFrames >= 5 { break }
                }
            }

            if scenario.blurRadius > 0 {
                precondition(sawFocusSharpnessTransition,
                             "\(scenario.name) 必须覆盖 focus.sharpness 渐变收尾至 1.0 的真实切换路径")
            }

            precondition(converged && scrollView.scrollMotion == nil && scrollView.rowCascade.isIdle,
                         "\(scenario.name) 必须在步进窗口内完成收敛（scrollMotion=\(scrollView.scrollMotion != nil), cascadeIdle=\(scrollView.rowCascade.isIdle), activeEmphasis=\(scrollView.textLayout.hasActiveEmphasis)）")
            summaries.append(String(
                format: "%@: rev=(%.3f,%.3f)px settle=(%.3f,%.3f)px",
                scenario.name, maxOrigReverse, maxAuxReverse, maxPostScrollOrigJump, maxPostScrollAuxJump
            ))
        }

        print("PASS 1x 侧边窄栏换句停稳（CARenderer）：\(summaries.joined(separator: " | "))")
    }

    // MARK: - B. Apple Music 逐行错峰波浪滚动回归（LyricsRowCascadeMotion）

    private static func makeBilingualCascadeDocument() -> LyricDocument {
        let pairs: [(Int64, String, String)] = [
            (0, "Quiet twilight drifts above the bay", "静谧暮色掠过港湾"),
            (4_000, "Silver lanterns flicker by the pier", "银色灯火在码头摇曳"),
            (8_000, "Soft ripples carry distant chimes", "轻柔涟漪送来远方钟声"),
            (12_000, "We watch the tide turn bright and clear", "我们凝望潮水变得澄澈明亮"),
            (16_000, "Warm breezes trace the harbor line", "暖风轻描港口轮廓"),
            (20_000, "Paper boats sail past the quiet stones", "纸船驶过安静礁石"),
            (24_000, "Gentle echoes linger in the night", "温柔回响徘徊夜色之中"),
            (28_000, "Morning stars await the coming dawn", "晨星静候即将到来的破晓")
        ]
        return LyricDocument(lines: pairs.map {
            LyricLine(
                startMs: $0.0, text: $0.1,
                translations: ["zh-Hans": Translation(text: $0.2)],
                endMs: $0.0 + 3_900
            )
        })
    }

    private static func checkRowCascadeMotion() {
        // 1. 纯数学回归：模拟 147pt 换句滚动，验证 旧句先行、新句接续、行距逐渐拉开、快速连续切句无突跳与停稳归零。
        let distance: CGFloat = 147
        let omega = LyricsMotionStyle.response(forDistance: distance, viewport: 620)
        var scroll = LyricsScrollMotion(position: 0)
        scroll.retarget(distance, from: 0, omega: omega, transfersFocus: true)
        var cascade = LyricsRowCascadeMotion()
        let orderedRows = Array(0...7)
        let anchorRow = 2
        cascade.trigger(from: 0, to: distance, omega: omega, orderedRowIndices: orderedRows, anchorRowIndex: anchorRow)
        precondition(!cascade.isIdle, "触发 147pt 滚动后错峰状态机进入活跃")

        // 先移动旧句，再依次移动目标句和更远的行。比较实际位移而非内部延迟值。
        scroll.advance(by: 0.040)
        let at40ms = cascade.advance(by: 0.040, baseScrollOffset: scroll.position)
        let leadTravel = scroll.position - (at40ms[anchorRow - 1] ?? 0)
        let targetTravel = scroll.position - (at40ms[anchorRow] ?? 0)
        precondition(leadTravel > targetTravel && targetTravel > 1, "旧句先起步，目标句紧随其后")
        for row in 3...7 {
            precondition(abs((at40ms[row] ?? 0) - scroll.position) < 0.05, "下方歌词过早起步")
        }

        var offsetsAt220ms: [Int: CGFloat] = [:]
        for stepIndex in 1...9 {
            scroll.advance(by: 0.020)
            let offsets = cascade.advance(by: 0.020, baseScrollOffset: scroll.position)
            if stepIndex == 4 {
                precondition((0.45...0.56).contains(scroll.position / distance), "普通换句在约 120ms 移过一半")
            }
            if stepIndex == 9 { offsetsAt220ms = offsets }
        }
        precondition((offsetsAt220ms[anchorRow] ?? 0) > 0, "滚动中途新旧句仍保留适度间隔")
        for row in 2..<7 {
            let current = offsetsAt220ms[row] ?? 0
            let next = offsetsAt220ms[row + 1] ?? 0
            precondition(next > current + 2.0,
                         "220ms 滚动中途行距错峰拉开（row \(row)=\(current), row \(row + 1)=\(next)）")
        }

        // 快速连续切句：在 220ms 中途直接切到下一目标 294pt，验证无缝续接、单步偏移无反向猛跳。
        let beforeRetarget = offsetsAt220ms
        scroll.retarget(294, from: scroll.position, omega: omega, transfersFocus: true)
        cascade.trigger(from: scroll.position, to: 294, omega: omega, orderedRowIndices: orderedRows, anchorRowIndex: 3)
        scroll.advance(by: 1.0 / 60.0)
        let afterRetarget = cascade.advance(by: 1.0 / 60.0, baseScrollOffset: scroll.position)
        for row in 3...7 {
            let delta = abs((afterRetarget[row] ?? 0) - (beforeRetarget[row] ?? 0))
            precondition(delta < 28, "连续快速切句无缝保留进度不突跳（row \(row) Δ=\(delta)）")
        }

        // 推进至停稳：isIdle == true 且偏移精确归零。
        var finalOffsets: [Int: CGFloat] = afterRetarget
        for _ in 0..<180 {
            scroll.advance(by: 1.0 / 60.0)
            finalOffsets = cascade.advance(by: 1.0 / 60.0, baseScrollOffset: scroll.position)
            if cascade.isIdle { break }
        }
        precondition(cascade.isIdle && finalOffsets.isEmpty, "滚动停稳后错峰状态机进入 idle 且全部偏移精确归零")

        // 反向跟随镜像错峰，换向时不能压缩原有的块间距。
        scroll.retarget(0, from: scroll.position, omega: omega, transfersFocus: true)
        cascade.trigger(from: scroll.position, to: 0, omega: omega, orderedRowIndices: orderedRows, anchorRowIndex: 4)
        for _ in 0..<12 {
            scroll.advance(by: 1.0 / 120.0)
            let offsets = cascade.advance(by: 1.0 / 120.0, baseScrollOffset: scroll.position)
            let sequence = orderedRows.map { offsets[$0] ?? 0 }
            precondition(sequence == sequence.sorted(), "反向移动时保持行序")
        }
        precondition(scroll.position < 294 && scroll.position > 0, "反向跟随在多帧间平滑移动")

        // 2. 排版零重排校验：applyRowCascadeOffsets 绝不改变任何 rows[i].frame 与 interactionFrame。
        let doc = makeBilingualCascadeDocument()
        let layout = LyricsTextLayout()
        layout.animatesEmphasis = false
        layout.focusesPlayback = true
        layout.manager.blurRadius = 3.5
        layout.rebuild(document: doc, typography: typography, showTranslations: true)
        let height = layout.layout(width: panelWidth)
        layout.textView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: ceil(height) + 40)
        let originalFrames = layout.rows.map(\.frame)
        let originalInteractionFrames = layout.rows.map(\.interactionFrame)

        layout.applyRowCascadeOffsets([2: 0, 3: 18.5, 4: 36.2, 5: 52.0, 6: 64.8, 7: 74.1])
        precondition(layout.manager.rowCascadeOffsets.count == 5, "applyRowCascadeOffsets 仅写入可见非零错峰行")
        precondition(layout.rows.map(\.frame) == originalFrames
                     && layout.rows.map(\.interactionFrame) == originalInteractionFrames,
                     "applyRowCascadeOffsets 绝不修改任何 rows[i].frame 或触发布局重排")
        let shifted = layout.rows[5]
        let hit = NSPoint(x: 40, y: shifted.interactionFrame.maxY + 42)
        precondition(layout.row(at: hit)?.id == shifted.id, "双击和悬停应命中当前可见的译文")
        precondition(layout.lineAnchorRect(for: shifted.id, viewportRectConverter: { $0 }) == shifted.frame.offsetBy(dx: 0, dy: 52),
                     "右键学习菜单跟随当前显示的歌词块")
        layout.applyRowCascadeOffsets([:])
        precondition(layout.row(at: hit)?.id != shifted.id, "错峰完成后不应保留过时命中区")
        precondition(layout.manager.rowCascadeOffsets.isEmpty, "清空后恢复零开销原生绘制路径")
        print("PASS 逐行错峰波浪滚动：旧句先行、正反向错峰、连续切句接续、点击坐标与停稳归零")
    }

    /// 1x 换句防闪与连续性回归：覆盖 5 大抖动/频闪根因的像素与状态机闭环断言。
    private static func checkTransitionFlickerAndContinuity() {
        precondition(abs(LyricsTextLayout.karaokeInactiveOpacity(distance: 1) - 0.40) < 0.001, "逐字模式邻行透明度应为 0.40")
        precondition(abs(LyricsTextLayout.karaokeInactiveOpacity(distance: 5) - 0.26) < 0.001, "逐字模式远端封底透明度应为 0.26")
        precondition(LyricsTextLayout.karaokeInactiveOpacity(distance: 1) <= LyricsTextLayout.karaokeUnplayedOpacity(isBackground: false),
                     "逐字模式邻行不得亮于当前未唱底色，避免新句先暗再亮")

        // 构造 6 行双语逐字原创歌词：行 1 在 3_500ms 提前换句时首词已唱完、尾词（3_800...4_800ms）尚未开唱。
        let lineSpecs: [(Int64, Int64, String, String, [(Int, Int, Int64, Int64)])] = [
            (0, 1_900, "Lantern glow", "微光轻落", [(0, 7, 0, 900), (8, 4, 900, 1_800)]),
            (2_000, 4_900, "Quiet harbor", "安静港湾", [(0, 5, 2_000, 3_100), (6, 6, 3_800, 4_800)]),
            (5_000, 7_900, "Paper drifting", "纸船漂流", [(0, 5, 5_000, 6_000), (6, 8, 6_100, 7_600)]),
            (8_000, 10_900, "Silver twilight", "银色暮光", [(0, 6, 8_000, 9_200), (7, 8, 9_300, 10_600)]),
            (11_000, 13_900, "Gentle ripples", "轻柔涟漪", [(0, 6, 11_000, 12_200), (7, 7, 12_300, 13_600)]),
            (14_000, 16_900, "Morning chorus", "晨间和声", [(0, 7, 14_000, 15_200), (8, 6, 15_300, 16_600)])
        ]
        let lines = lineSpecs.map { spec in
            LyricLine(
                startMs: spec.0, text: spec.2,
                translations: ["zh-Hans": Translation(text: spec.3)],
                endMs: spec.1,
                wordSpans: spec.4.map {
                    LyricWordSpan(utf16Location: $0.0, utf16Length: $0.1, startMs: $0.2, endMs: $0.3)
                }
            )
        }
        let doc = LyricDocument(lines: lines)
        let index = LyricsTimelineIndex(document: doc, userDelayMs: 0)
        let layout = LyricsTextLayout()
        layout.animatesEmphasis = true
        layout.karaokeHighlightEnabled = true
        layout.focusesPlayback = true
        layout.manager.blurRadius = 3.0
        layout.rebuild(document: doc, typography: typography, showTranslations: true)
        let height = layout.layout(width: panelWidth)
        layout.textView.textContainerInset = NSSize(width: 12, height: 24)
        layout.textView.frame = NSRect(x: 0, y: 0, width: panelWidth + 24, height: ceil(height) + 80)

        func peakLuma1x(in rect: NSRect) -> Double {
            let image = renderView(layout.textView, rect: rect.integral, scale: 1)
            let w = image.width, h = image.height
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            rgba.withUnsafeMutableBytes { raw in
                let ctx = CGContext(
                    data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            var peak = 0.0
            for idx in stride(from: 0, to: rgba.count, by: 4) {
                let luma = 0.2126 * Double(rgba[idx]) + 0.7152 * Double(rgba[idx + 1]) + 0.0722 * Double(rgba[idx + 2])
                if luma > peak { peak = luma }
            }
            return peak
        }

        let origin = layout.textView.textContainerOrigin
        func rowOriginalRect(_ rowIndex: Int) -> NSRect {
            layout.rows[rowIndex].frame.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -6, dy: -6)
        }
        func rowTranslationRect(_ rowIndex: Int) -> NSRect {
            let transGlyphs = layout.manager.glyphRange(
                forCharacterRange: layout.rows[rowIndex].translationRange!, actualCharacterRange: nil
            )
            return layout.manager.boundingRect(forGlyphRange: transGlyphs, in: layout.container)
                .offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -6, dy: -6)
        }

        // 1. 先稳定在行 1（3_500ms：首词 "Quiet" 已唱完，尾词 "harbor" 未开唱），验证 offsetY=0 与 0.25 间无字体平滑切换频闪。
        _ = layout.highlight(lineIds: [lines[1].id], focusDistance: nil)
        layout.finishEmphasis()
        _ = layout.updateKaraokeOverlays(
            enabled: true, visualPositionMs: 3_500, reduceMotion: false, nowMonotonicMs: 3_500,
            wordProgressesForLine: { id, ms in index.wordProgresses(forLineId: id, playbackMs: ms) }
        )
        let row4Rect = rowOriginalRect(4)
        let row3TransRect = rowTranslationRect(3)
        let row4LumaZero = peakLuma1x(in: row4Rect)
        let row3TransZero = peakLuma1x(in: row3TransRect)
        layout.applyRowCascadeOffsets([3: 0.25, 4: 0.25])
        let row4LumaOffset = peakLuma1x(in: row4Rect)
        let row3TransOffset = peakLuma1x(in: row3TransRect)
        layout.applyRowCascadeOffsets([:])
        precondition(abs(row4LumaOffset - row4LumaZero) <= 10 && abs(row3TransOffset - row3TransZero) <= 10,
                     "1x 下 offsetY=0 与非零间不得因 shouldSmoothFonts 切换发生亮度频闪（row4: \(row4LumaZero)->\(row4LumaOffset), trans: \(row3TransZero)->\(row3TransOffset)）")

        // 记录换句前：行 2（即将成为新句）临时前景色与 1x 亮度；行 1 右侧未唱尾词 "harbor" 区域 1x 亮度。
        let row2Start = layout.rows[2].originalRange.location
        let row2AlphaBefore = (layout.manager.temporaryAttribute(.foregroundColor, atCharacterIndex: row2Start, effectiveRange: nil) as? NSColor)?.alphaComponent ?? 0
        precondition(abs(row2AlphaBefore - 0.40) < 0.01, "换句前行 2（distance=1）透明度应为 0.40（实际 \(row2AlphaBefore)）")
        let row1Base = layout.rows[1].originalRange
        let row1TailGlyphs = layout.manager.glyphRange(
            forCharacterRange: NSRange(location: row1Base.location + 6, length: 6), actualCharacterRange: nil
        )
        let row1TailRect = layout.manager.boundingRect(forGlyphRange: row1TailGlyphs, in: layout.container)
            .offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -2, dy: -4)
        let row1TailBaselineLuma = peakLuma1x(in: row1TailRect)

        // 2. 模拟 1x 实窗提前换句滚动（行 1 -> 行 2，刻意先测试 hasKaraokeProgressData=false 瞬间绝不白闪）。
        let startOffset = layout.rows[1].frame.minY
        let targetOffset = layout.rows[2].frame.minY
        let distance = targetOffset - startOffset
        let omega = LyricsMotionStyle.response(forDistance: distance, viewport: 460)
        layout.hasKaraokeProgressData = false
        let advances = layout.highlight(lineIds: [lines[2].id], focusDistance: 360)
        precondition(advances && layout.hasPendingKaraokeReleases, "提前换句须平滑过渡焦点并建立单通道 karaokeRelease")
        let unplayed = LyricsTextLayout.karaokeUnplayedOpacity(isBackground: false)
        precondition((layout.emphasisMotions[1]?.original.position ?? 1) <= unplayed + 0.01,
                     "已建 karaokeRelease 的旧句底色不得硬跳 1.00，避免未唱尾词闪白")
        let row2TargetAlpha = layout.emphasisMotions[2]?.original.target ?? 0
        precondition(abs(row2TargetAlpha - unplayed) < 0.01,
                     "逐字新句在 progress 注入前即保持未唱底色，绝不单帧白闪 1.00（实际 \(row2TargetAlpha)）")

        var scroll = LyricsScrollMotion(position: startOffset)
        scroll.retarget(targetOffset, from: startOffset, omega: omega, transfersFocus: true)
        var cascade = LyricsRowCascadeMotion()
        cascade.trigger(
            from: startOffset, to: targetOffset, omega: omega,
            orderedRowIndices: Array(layout.rows.indices), anchorRowIndex: 2
        )

        var prevRow4Luma: Double?
        var previousRow2Alpha = row2AlphaBefore
        var maxRow4StepDelta = 0.0
        var lastNonEmptyMaxOffset: CGFloat = 0
        var activeFocusFrames = 0
        var frozenFocusFrames = 0
        let frameDelta = 1.0 / 60.0

        for frameIndex in 1...120 {
            let nowMs = 3_500.0 + Double(frameIndex) * (1_000.0 / 60.0)
            var focusStep: Double?
            if !scroll.isSettled {
                scroll.advance(by: frameDelta)
                let travel = Double((scroll.position - startOffset) / distance)
                let step = scroll.focusStep(at: scroll.position)
                focusStep = step
                if (0.28...0.88).contains(travel) {
                    activeFocusFrames += 1
                    if (step ?? 0) <= 0 { frozenFocusFrames += 1 }
                }
            }
            // 模拟 1x 屏幕整像素滚屏网格（setScrollOffset(..., alignsToBacking: true)）。
            let backingOffset = scroll.isSettled ? targetOffset : scroll.position.rounded()
            if !cascade.isIdle {
                let offsets = cascade.advance(by: frameDelta, baseScrollOffset: backingOffset)
                if !offsets.isEmpty {
                    lastNonEmptyMaxOffset = offsets.values.map { abs($0) }.max() ?? 0
                }
                layout.applyRowCascadeOffsets(offsets)
            }
            layout.advanceEmphasis(by: frameDelta, focusStep: focusStep)
            _ = layout.updateKaraokeOverlays(
                enabled: true, visualPositionMs: nowMs, reduceMotion: false, nowMonotonicMs: Int64(nowMs.rounded()),
                wordProgressesForLine: { id, ms in index.wordProgresses(forLineId: id, playbackMs: ms) }
            )

            // 断言新句未唱底色单调不倒跌、不白闪（整段 3_500..4_950ms 均在新句首词 5_000ms 开唱之前）。
            let row2Alpha = (layout.manager.temporaryAttribute(.foregroundColor, atCharacterIndex: row2Start, effectiveRange: nil) as? NSColor)?.alphaComponent ?? 0
            precondition(row2Alpha >= previousRow2Alpha - 0.002 && row2Alpha <= unplayed + 0.01,
                         "新句切入透明度须逐帧平滑升至未唱亮度，不得倒跌变暗或白闪（frame \(frameIndex) alpha=\(row2Alpha)）")
            previousRow2Alpha = row2Alpha

            // 断言旧句右侧未唱尾词在退场全程绝不闪白。
            if frameIndex <= 45 {
                let offset1 = layout.manager.rowCascadeOffsets.first { $0.characters == layout.rows[1].fullBlockRange }?.offsetY ?? 0
                let tailLuma = peakLuma1x(in: row1TailRect.offsetBy(dx: 0, dy: offset1))
                precondition(tailLuma <= row1TailBaselineLuma + 16 && tailLuma < 150,
                             "旧句退场时未唱尾词绝不得闪白（frame \(frameIndex) tailLuma=\(tailLuma), baseline=\(row1TailBaselineLuma)）")
            }

            // 断言稳态远景行（行 4）相邻帧 1x 亮度平滑，彻底消除 30Hz ±26/255 频闪。
            let offset4 = layout.manager.rowCascadeOffsets.first { $0.characters == layout.rows[4].fullBlockRange }?.offsetY ?? 0
            let row4Luma = peakLuma1x(in: row4Rect.offsetBy(dx: 0, dy: offset4))
            if let prev = prevRow4Luma {
                let delta = abs(row4Luma - prev)
                if delta > maxRow4StepDelta { maxRow4StepDelta = delta }
                precondition(delta <= 14, "1x 换句全程相邻帧亮度不得频闪跳变（frame \(frameIndex) \(prev)->\(row4Luma) Δ=\(delta)）")
            }
            prevRow4Luma = row4Luma
            if scroll.isSettled && cascade.isIdle && !layout.hasActiveEmphasis && !layout.hasPendingKaraokeReleases { break }
        }

        precondition(scroll.isSettled && cascade.isIdle, "1x 换句滚动与错峰必须在 2 秒内完整停稳")
        precondition(lastNonEmptyMaxOffset < 0.05,
                     "错峰收尾归零前一帧最大偏移必须 < 0.05px，消除整屏回跳（实际 \(lastNonEmptyMaxOffset)px）")
        precondition(activeFocusFrames >= 6 && frozenFocusFrames == 0,
                     "连续 motion.position 驱动 focusStep 不得在 1x 屏出现整像素冻帧（active=\(activeFocusFrames), frozen=\(frozenFocusFrames)）")
        print(String(
            format: "PASS 1x 换句防闪与连续性：最大相邻帧亮度差 %.1f、收尾跳变 %.3fpx、焦点零冻帧（%d 帧）、新句无倒跌、旧句尾词无闪白",
            maxRow4StepDelta, lastNonEmptyMaxOffset, activeFocusFrames
        ))
    }

    // MARK: - C. 排版帧计划与核心场景回归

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
        let longRange = layout.rows[layout.rowIndices[fixture.long.id]!].originalRange
        let physicalLines = KaraokeSweepGeometry.physicalLines(in: layout.manager, characterRange: longRange)
        precondition(physicalLines.count >= 2, "长句须在 420pt 宽度下折行")

        for ms in stride(from: 3_900.0, through: 8_300.0, by: 20) {
            let linePlans = plans(layout, fixture: fixture, line: fixture.long, at: ms)
            precondition(linePlans.count == physicalLines.count)
            for plan in linePlans {
                let order = plan.pieces.filter { !$0.isHidden }.map { piece -> Int in
                    switch piece.coverage { case .lit: 0; case .band: 1; case .unlit: 2 }
                }
                precondition(zip(order, order.dropFirst()).allSatisfy { $0 <= $1 }, "物理行覆盖单调（t=\(ms)）")
                let bandRuns = KaraokeSweepGeometry.bandRuns(plan.pieces.filter { $0.coverage == .band })
                precondition(bandRuns.count <= 1, "单物理行至多 1 个活跃词透明层（t=\(ms)）")
                precondition(plan.pieces.allSatisfy { $0.emphasisGlyphs.isEmpty && $0.glow == 0 }, "普通 CJK 字不缩放不发光")
            }
        }
        let earlyWrap = plans(layout, fixture: fixture, line: fixture.long, at: 4_500)
        precondition(earlyWrap[1].pieces.allSatisfy { $0.coverage == .unlit }, "首行扫光时次行 100% 未唱零渗漏")
        let lateWrap = plans(layout, fixture: fixture, line: fixture.long, at: 7_200)
        precondition(lateWrap[0].pieces.allSatisfy { $0.coverage == .lit }, "次行扫光时首行 100% 纯白无残留")

        // 中文单字长音「台」宽呼吸与融回稳态。
        let sustained = KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: typography.lineSize, isBackground: false)
        let firstRange = layout.rows[layout.rowIndices[fixture.first.id]!].originalRange
        let longNote = NSRange(location: firstRange.location + 7, length: 1)
        let during = plans(layout, fixture: fixture, line: fixture.first, at: 3_250).flatMap(\.pieces)
        for piece in during {
            if piece.characterRange == longNote {
                precondition(piece.glow > 0.25 && piece.emphasisGlyphs.contains { $0.scale > 1.008 && $0.scale <= 1.017 },
                             "单字长音「台」温和呼吸、极克制 1.016x 微膨与洁净白光")
            } else {
                precondition(piece.emphasisGlyphs.isEmpty && piece.glow == 0, "普通汉字零缩放零光晕")
            }
        }
        let settled = plans(layout, fixture: fixture, line: fixture.first, at: 4_250).flatMap(\.pieces)
        precondition(settled.allSatisfy {
            $0.coverage == .lit && $0.emphasisGlyphs.isEmpty && $0.glow == 0 && abs($0.liftY + sustained) < 0.01
        }, "单字长音干净收束并锁死在整像素稳态线")

        // Cloze 盲听隐藏段：零位移、零高亮、零光晕。
        let hidden = [NSRange(location: firstRange.location + 2, length: 2), longNote]
        let clozed = plans(layout, fixture: fixture, line: fixture.first, at: 3_250, hidden: hidden).flatMap(\.pieces)
        let hiddenPieces = clozed.filter(\.isHidden)
        precondition(hiddenPieces.reduce(0) { $0 + $1.characterRange.length } == 3, "Cloze 隐藏段完整拆分")
        precondition(hiddenPieces.allSatisfy { $0.liftY == 0 && $0.coverage == .unlit && $0.glow == 0 && $0.emphasisGlyphs.isEmpty },
                     "Cloze 隐藏段零位移、零高亮、零光晕")
        print("PASS CJK 逐字与跨折行：词级零渗漏、单字长音宽呼吸、回舒快路径与 Cloze 零剧透")
    }

    private static func checkEnglishWholeWordAndGapSilence(_ fixture: Fixture) {
        let layout = fixture.makeLayout()
        let base = layout.rows[layout.rowIndices[fixture.englishWholeWord.id]!].originalRange
        let wordChecks: [(name: String, range: NSRange, midMs: Double)] = [
            ("simply", NSRange(location: base.location + 3, length: 6), 13_620),
            ("beyond", NSRange(location: base.location + 16, length: 6), 14_620),
            ("harbor", NSRange(location: base.location + 33, length: 6), 15_680)
        ]
        for item in wordChecks {
            let allPieces = plans(layout, fixture: fixture, line: fixture.englishWholeWord, at: item.midMs).flatMap(\.pieces)
            let wordPieces = allPieces.filter { NSIntersectionRange($0.characterRange, item.range).length > 0 }
            precondition(wordPieces.count == 1, "普通英文词 \(item.name) 绝不拆逐字母，保持单整片基线齐平")
            precondition(wordPieces[0].coverage == .band && wordPieces[0].emphasisGlyphs.isEmpty && wordPieces[0].glow == 0)
            precondition(wordPieces[0].liftY < -0.1, "普通英文词 \(item.name) 临界阻尼整词缓浮")
        }

        // 纯净词界零渗漏："simply" (13_420..13_820) 与 "drift" (14_070..14_420) 之间 250ms 停顿中点 13_945ms。
        let pausePieces = plans(layout, fixture: fixture, line: fixture.englishWholeWord, at: 13_945).flatMap(\.pieces)
        let simplyPiece = pausePieces.first { $0.characterRange == NSRange(location: base.location + 3, length: 6) }!
        let driftPiece = pausePieces.first { $0.characterRange == NSRange(location: base.location + 10, length: 5) }!
        precondition(simplyPiece.coverage == .lit, "停顿期前词 simply 严格 100% .lit，绝无半灰尾字母")
        precondition(driftPiece.coverage == .unlit, "停顿期后词 drift 严格 100% .unlit，绝不被前词提前蹭亮")
        precondition(pausePieces.filter { $0.coverage == .band }.isEmpty, "停顿期零前沿透明层")
        print("PASS 普通英文整词起伏与纯净词界：整词单片齐平、250ms 停顿零渗漏")
    }

    private static func checkEnglishSyllableMergeAndLongWave(_ fixture: Fixture) {
        let layout = fixture.makeLayout()
        let base = layout.rows[layout.rowIndices[fixture.english.id]!].originalRange
        let harborRange = NSRange(location: base.location + 0, length: 6)
        let starlightRange = NSRange(location: base.location + 7, length: 9)
        let softlyRange = NSRange(location: base.location + 17, length: 6)
        let longWordRange = NSRange(location: base.location + 24, length: 10)
        let ellipsisRange = NSRange(location: base.location + 34, length: 1)

        // 1. 多音节逻辑词合并（star + light -> starlight）与普通词整词齐平。
        let contextAtBoundary = KaraokeWaveContext(
            layoutManager: layout.manager, textContainer: layout.container,
            physicalLines: KaraokeSweepGeometry.physicalLines(in: layout.manager, characterRange: base),
            baseRange: base, visualPositionMs: 9_700, fontSize: typography.lineSize, isBackground: false
        )
        let groups = KaraokeSweepGeometry.buildLogicalWordGroups(
            wordProgresses: fixture.progresses(fixture.english, at: 9_700), context: contextAtBoundary
        )
        precondition(groups.count == 4 && groups[1].text == "starlight" && groups[1].syllables.count == 2)
        let boundaryPieces = plans(layout, fixture: fixture, line: fixture.english, at: 9_700).flatMap(\.pieces)
        let starlightPieces = boundaryPieces.filter { NSIntersectionRange($0.characterRange, starlightRange).length > 0 }
        precondition(starlightPieces.count == 1 && starlightPieces[0].coverage == .band
                     && starlightPieces[0].emphasisGlyphs.isEmpty && starlightPieces[0].glow == 0,
                     "star+light 交界保持单整片齐平，绝不劈成高低台阶")

        for (range, ms, name) in [(harborRange, 9_210.0, "Harbor"), (softlyRange, 10_360.0, "softly")] {
            let wordPieces = plans(layout, fixture: fixture, line: fixture.english, at: ms)
                .flatMap(\.pieces)
                .filter { NSIntersectionRange($0.characterRange, range).length > 0 }
            precondition(wordPieces.count == 1 && wordPieces[0].emphasisGlyphs.isEmpty && wordPieces[0].glow == 0,
                         "普通词 \(name) 严格整词起伏零拆字、零缩放零光晕")
        }

        // 2. 1.6s 超长拖音 "glimmering" 温和宽波浪：逐字母微拱（高于稳态线）、统一 scaleAnchorY、极克制 1.016x 与未达前沿零光晕。
        let midPlans = plans(layout, fixture: fixture, line: fixture.english, at: 11_420)
        guard let longWordPlan = midPlans.first(where: {
            NSIntersectionRange($0.line.characterRange, longWordRange).length == longWordRange.length
        }) else { preconditionFailure("glimmering 须位于同一物理行内") }
        precondition(longWordPlan.scaleAnchorY == longWordPlan.line.scaleAnchorY && longWordPlan.scaleAnchorY.isFinite)

        let wordPieces = longWordPlan.pieces.filter { NSIntersectionRange($0.characterRange, longWordRange).length > 0 }
        precondition(wordPieces.count == 10, "1.6s 超长拖音 glimmering 拆分为 10 个逐字母片")
        let lifts = wordPieces.map { abs($0.liftY) }
        let sustained = KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: typography.lineSize, isBackground: false)
        let maxLift = lifts.max() ?? 0
        precondition(maxLift > sustained + 0.01 && maxLift <= sustained + 0.40 && lifts[0] > lifts[5] && lifts[9] == 0,
                     "glimmering 温和宽波浪轻柔高过稳态线（maxLift=\(maxLift), sustained=\(sustained)），右侧未唱字母静止在 0")
        precondition(wordPieces[9].coverage == .unlit && wordPieces[9].emphasisGlyphs.isEmpty && wordPieces[9].glow == 0,
                     "未达前沿右侧末字母严格零膨胀零光晕")

        let baselineY = longWordPlan.line.lineFragmentRect.minY
            + layout.manager.location(forGlyphAt: wordPieces[0].glyphRange.location).y
        let scaledPieces = wordPieces.filter { !$0.emphasisGlyphs.isEmpty }
        precondition(scaledPieces.count >= 3, "前半程多个高低字母处于极克制微膨胀态")
        let mappedBaselines = scaledPieces.map { _ in
            longWordPlan.scaleAnchorY + 1.016 * (baselineY - longWordPlan.scaleAnchorY)
        }
        precondition(mappedBaselines.allSatisfy { abs($0 - mappedBaselines[0]) < 0.00001 }, "统一 scaleAnchorY 锁定基线零错位")
        if let firstGlyph = wordPieces[0].emphasisGlyphs.first {
            precondition(firstGlyph.offsetX < 0 && firstGlyph.scale <= 1.017, "词首微张且缩放严格克制在 1.016x 内")
        }
        precondition((wordPieces.map(\.glow).max() ?? 0) > 0.25, "宽波峰字母发出洁净柔白光晕")

        // 3. 词尾标点 "…" 承接末字母 liftY；唱完瞬间 100% .lit；1350ms 收束后（13_600ms）折叠单组快路径并停帧。
        for ms in [10_700.0, 11_420.0, 12_160.0, 12_800.0, 13_600.0] {
            let all = plans(layout, fixture: fixture, line: fixture.english, at: ms).flatMap(\.pieces)
            if let lastLetter = all.last(where: { NSIntersectionRange($0.characterRange, longWordRange).length > 0 }),
               let ellipsis = all.first(where: { NSIntersectionRange($0.characterRange, ellipsisRange).length > 0 }) {
                precondition(abs(lastLetter.liftY - ellipsis.liftY) < 0.001, "词尾标点 … 平滑承接末字母 liftY（t=\(ms)）")
            }
        }
        let endPieces = plans(layout, fixture: fixture, line: fixture.english, at: 12_200)
            .flatMap(\.pieces)
            .filter { NSIntersectionRange($0.characterRange, longWordRange).length > 0 }
        precondition(endPieces.allSatisfy { $0.coverage == .lit }, "glimmering 唱完瞬间 100% .lit 不留半灰边缘")

        let settledPlans = plans(layout, fixture: fixture, line: fixture.english, at: 13_600)
        for plan in settledPlans {
            precondition(plan.pieces.count <= 8, "宽波浪干净收束后折叠回整词快路径")
            precondition(KaraokeSweepGeometry.drawGroups(plan.pieces).count == 1, "已收束整行合并为单组 drawGlyphs 快路径")
        }
        let englishWords = fixture.progresses(fixture.english, at: 13_600)
        precondition(!KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: englishWords, atVisualMs: 13_600), "收束完毕准时停帧省电")
        print("PASS 多音节合并与 1.6s 超长拖音：star+light 齐平、glimmering 宽波浪、极克制缩放与静止快路径")
    }

    private static func checkPhraseEndingWave(_ fixture: Fixture) {
        let layout = fixture.makeLayout()
        let base = layout.rows[layout.rowIndices[fixture.phraseEndingWave.id]!].originalRange
        let shortRanges = [
            NSRange(location: base.location + 0, length: 2),
            NSRange(location: base.location + 3, length: 2),
            NSRange(location: base.location + 6, length: 2),
            NSRange(location: base.location + 9, length: 2)
        ]
        for (index, range) in shortRanges.enumerated() {
            let ms = 16_610.0 + Double(index) * 220.0
            let pieces = plans(layout, fixture: fixture, line: fixture.phraseEndingWave, at: ms)
                .flatMap(\.pieces)
                .filter { NSIntersectionRange($0.characterRange, range).length > 0 }
            precondition(pieces.count == 1 && pieces[0].emphasisGlyphs.isEmpty && pieces[0].glow == 0,
                         "短拟声词 #\(index) 严格整词齐平、零拆字零发光")
        }

        // 句尾拖腔 "woah~" (17_380..18_630, 1250ms)：4 核心字母紧凑宽波浪 + ~ 无断层承接 'h'。
        let woahRange = NSRange(location: base.location + 12, length: 5)
        let midPieces = plans(layout, fixture: fixture, line: fixture.phraseEndingWave, at: 17_820)
            .flatMap(\.pieces)
            .filter { NSIntersectionRange($0.characterRange, woahRange).length > 0 }
        precondition(midPieces.count == 5, "句尾拖腔 woah~ 拆为 4 核心字母 + 1 尾随 ~")
        let letterW = midPieces[0]
        let letterH = midPieces[3]
        let tilde = midPieces[4]
        precondition((letterW.emphasisGlyphs.first?.scale ?? 1) > 1.005 && (letterW.emphasisGlyphs.first?.scale ?? 1) <= 1.017
                     && letterW.glow > 0.15, "已唱核心字母极克制 1.016x 微膨与洁净白光")
        precondition(letterH.coverage == .unlit && letterH.emphasisGlyphs.isEmpty && letterH.glow == 0, "未达前沿右侧字母零膨胀零光晕")
        precondition(abs(tilde.liftY - letterH.liftY) < 0.001 && tilde.emphasisGlyphs.isEmpty && tilde.glow == 0,
                     "尾随 ~ 无断层承接末核心字母 liftY 且不单独膨胀发光")

        let endPieces = plans(layout, fixture: fixture, line: fixture.phraseEndingWave, at: 18_630)
            .flatMap(\.pieces)
            .filter { NSIntersectionRange($0.characterRange, woahRange).length > 0 }
        precondition(endPieces.allSatisfy { $0.coverage == .lit }, "句尾拖腔唱完瞬间 100% .lit")
        let settled = plans(layout, fixture: fixture, line: fixture.phraseEndingWave, at: 20_050)
        precondition(settled.allSatisfy { KaraokeSweepGeometry.drawGroups($0.pieces).count == 1 }, "句尾拖腔收束后合并单组快路径")
        print("PASS 句尾拖腔：短词整词齐平 + woah~ 逐字母宽波浪、洁净白光与 ~ 无断层承接")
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
        // 退场前半程（4_200ms，release > 0.55）：亮度柔淡，但上浮高度纹丝不动绝不下坠！
        fixture.step(layout, at: 4_200)
        let midOverlay = firstOverlay()!
        precondition(midOverlay.releaseFactor > 0.55 && midOverlay.releaseFactor < 1, "退场前半程释放系数 > 0.55")
        let releasePlan = KaraokeSweepGeometry.framePlan(
            wordProgresses: midOverlay.wordProgresses,
            context: KaraokeWaveContext(
                layoutManager: layout.manager, textContainer: layout.container,
                physicalLines: KaraokeSweepGeometry.physicalLines(in: layout.manager, characterRange: firstRange),
                baseRange: firstRange, visualPositionMs: midOverlay.visualPositionMs,
                fontSize: typography.lineSize, isBackground: false, releaseFactor: midOverlay.releaseFactor
            )
        )
        let fullSustained = KaraokeWaveEnvelope.sustainedLiftAmplitude(fontSize: typography.lineSize, isBackground: false)
        precondition(abs(releasePlan[0].pieces[0].liftY + fullSustained) < 0.01,
                     "退场前半程刚唱完的句子上浮高度纹丝不动，绝不往回掉")
        fixture.step(layout, at: 4_000 + KaraokeWaveEnvelope.releaseDurationMs + 10)
        precondition(firstOverlay() == nil && !layout.hasPendingKaraokeReleases, "回落完成后移除叠加层")
        // 切到末句 woah~ 并推进超过前句退场时长，宽波浪在 19_980ms 收束后准时停帧省电。
        fixture.step(layout, at: 19_000)
        fixture.step(layout, at: 20_050)
        precondition(!layout.hasPendingKaraokeReleases && !layout.hasActiveOrUpcomingKaraokeWave(atVisualMs: 20_050),
                     "整句宽波浪收束静止后准时停帧")
        print("PASS 主歌词整句回落：前半程防下坠、后半程悄然收回并停帧")
    }

    private static func checkDirtyRectIsolationAndShadowPadding(_ fixture: Fixture) {
        let layout = fixture.makeLayout(blurRadius: 5.0, focusesPlayback: true)
        fixture.step(layout, at: 4_400)
        let longIndex = layout.rowIndices[fixture.long.id]!
        let bgIndex = layout.rowIndices[fixture.background.id]!
        let firstIndex = layout.rowIndices[fixture.first.id]!
        let origin = layout.textView.textContainerOrigin
        let longFrame = layout.rows[longIndex].frame.offsetBy(dx: origin.x, dy: origin.y)
        let bgFrame = layout.rows[bgIndex].frame.offsetBy(dx: origin.x, dy: origin.y)
        let firstBottom = layout.rows[firstIndex].interactionFrame.maxY + origin.y
        guard let dirty = layout.karaokeDirtyRect(forOriginalRange: layout.rows[longIndex].originalRange) else {
            preconditionFailure("活跃主唱行必须返回有效局部脏矩形")
        }
        let nearBlurPad = ceil(layout.manager.blurRadius * CGFloat(LyricsFocusDepthStyle.nearBlurScale))
        let nextBlurTop = bgFrame.minY - nearBlurPad - 1
        let peakLift = KaraokeWaveEnvelope.peakLiftAmplitude(fontSize: typography.lineSize, emphasized: true, isBackground: false)
        precondition(dirty.minX <= longFrame.minX - 24 && dirty.maxX >= longFrame.maxX + 24, "水平外扩完整容纳柔边与微张")
        precondition(dirty.minY <= longFrame.minY - ceil(peakLift + 4), "顶边完整容纳满强度宽波峰")
        precondition(dirty.maxY >= longFrame.maxY + 4, "底边至少保留 4pt 余量绝不裁切本行底边")
        precondition(dirty.maxY <= max(longFrame.maxY + 4, nextBlurTop) + 0.001,
                     "底边安全隔离下方非活跃背景和声模糊卷积带（dirty.maxY=\(dirty.maxY), nextBlurTop=\(nextBlurTop)）")
        if firstBottom + nearBlurPad + 1 <= longFrame.minY - ceil(peakLift + 4) {
            precondition(dirty.minY >= firstBottom + nearBlurPad + 1 - 0.001, "顶边避免无谓侵入上方非活跃模糊行")
        }

        let largeFloating = KaraokeLineStyle.floatingLyrics(
            fontSize: 42, weight: .bold, characterSpacing: 0, lineSpacing: 4, isBackground: false
        )
        let motionExtent = KaraokeWaveEnvelope.maximumMotionExtent(fontSize: 42, isBackground: false)
        precondition(largeFloating.shadowPadding >= min(34, motionExtent) && largeFloating.shadowPadding <= 34,
                     "大号悬浮歌词 shadowPadding=\(largeFloating.shadowPadding) 完整容纳 \(motionExtent)pt 绘制外扩")
        print("PASS 120Hz 脏区隔离与悬浮边距：非对称外扩避开相邻模糊行卷积，大号悬浮歌词不切边")
    }

    // MARK: - D. 离屏可视化帧序列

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
            return NSRect(x: 0, y: union.minY - 16, width: min(panelWidth, union.maxX + 18), height: union.height + 32).integral
        }
        let firstRect = rowRect([fixture.first])
        let longRect = rowRect([fixture.long, fixture.background])
        let englishRect = rowRect([fixture.english])
        let wholeWordRect = rowRect([fixture.englishWholeWord])
        let phraseEndRect = rowRect([fixture.phraseEndingWave])
        let span: (ClosedRange<Double>, Double) -> [Double] = { Array(stride(from: $0.lowerBound, through: $0.upperBound, by: $1)) }

        try writeSheet(
            replayFrames(fixture, times: span(900...2_740, 80), rect: firstRect, scale: 2), columns: 3,
            title: "主歌词面板 · 首句逐字扫光（每 80ms）", to: directory.appendingPathComponent("panel-01-first-line.png")
        )
        try writeSheet(
            replayFrames(fixture, times: span(2_760...4_600, 80), rect: firstRect, scale: 2), columns: 3,
            title: "主歌词面板 · 1.4s 单字长音宽呼吸与分离式退场（每 80ms）",
            to: directory.appendingPathComponent("panel-02-long-note-release.png")
        )
        try writeSheet(
            replayFrames(fixture, times: span(4_000...6_000, 80), rect: longRect, scale: 2), columns: 3,
            title: "主歌词面板 · 长句与背景和声（每 80ms）", to: directory.appendingPathComponent("panel-03-long-line.png")
        )
        try writeSheet(
            replayFrames(fixture, times: span(6_080...8_400, 80), rect: longRect, scale: 2), columns: 3,
            title: "主歌词面板 · 长句跨折行与句尾（每 80ms）", to: directory.appendingPathComponent("panel-04-wrap.png")
        )
        try writeSheet(
            replayFrames(fixture, times: span(1_400...1_576, 16), rect: firstRect, scale: 3), columns: 3,
            title: "细节 · 词边界零渗漏（每 16ms）", to: directory.appendingPathComponent("panel-05-boundary-detail.png")
        )
        try writeSheet(
            replayFrames(fixture, times: span(3_880...4_480, 40), rect: firstRect, scale: 3), columns: 3,
            title: "细节 · 首句分离式退场（每 40ms，前半程不下坠）",
            to: directory.appendingPathComponent("panel-06-release-detail.png")
        )
        try writeSheet(
            replayFrames(fixture, times: span(6_480...7_080, 40), rect: longRect, scale: 2), columns: 3,
            title: "细节 · 背景和声退场（每 40ms）", to: directory.appendingPathComponent("panel-07-background-release.png")
        )
        try writeSheet(
            replayFrames(fixture, times: span(9_040...12_720, 160), rect: englishRect, scale: 2), columns: 3,
            title: "主歌词面板 · 多音节齐平与 1.6s 长音宽波浪（每 160ms）",
            to: directory.appendingPathComponent("panel-08-english-wave-bloom.png")
        )
        try writeSheet(
            replayFrames(fixture, times: span(13_200...16_080, 120), rect: wholeWordRect, scale: 2), columns: 3,
            title: "主歌词面板 · 普通多字母英文临界阻尼缓浮与纯净词界（每 120ms）",
            to: directory.appendingPathComponent("panel-09-english-whole-word.png")
        )
        try writeSheet(
            replayFrames(fixture, times: span(16_500...19_000, 100), rect: phraseEndRect, scale: 2), columns: 3,
            title: "主歌词面板 · 短词齐平与句尾拖腔 woah~ 宽波浪（每 100ms）",
            to: directory.appendingPathComponent("panel-10-phrase-ending-wave.png")
        )
    }

    /// 展示多行英中双语歌词在换句滚动 `0ms -> 600ms`（每 50ms）的 Apple Music 逐行错峰波浪滑动帧序列。
    private static func captureCascadeFrames(to directory: URL) throws {
        let doc = makeBilingualCascadeDocument()
        let layout = LyricsTextLayout()
        layout.animatesEmphasis = false
        layout.focusesPlayback = true
        layout.manager.blurRadius = 3.5
        layout.rebuild(document: doc, typography: typography, showTranslations: true)
        let docHeight = layout.layout(width: panelWidth)
        let viewportHeight: CGFloat = 460
        layout.textView.textContainerInset = NSSize(width: 14, height: 24)
        layout.textView.frame = NSRect(x: 0, y: 0, width: panelWidth + 28, height: ceil(docHeight) + viewportHeight)

        let fromRow = 1
        let toRow = 2
        let anchorTopInset: CGFloat = 68
        let originY = layout.textView.textContainerOrigin.y
        let startOffset = max(0, layout.rows[fromRow].frame.minY + originY - anchorTopInset)
        let destinationOffset = max(0, layout.rows[toRow].frame.minY + originY - anchorTopInset)
        let omega = LyricsMotionStyle.response(forDistance: abs(destinationOffset - startOffset), viewport: viewportHeight)

        _ = layout.highlight(lineIds: [doc.lines[toRow].id], focusDistance: nil)
        layout.finishEmphasis()

        var scroll = LyricsScrollMotion(position: startOffset)
        scroll.retarget(destinationOffset, from: startOffset, omega: omega, transfersFocus: true)
        var cascade = LyricsRowCascadeMotion()
        let orderedRows = Array(layout.rows.indices)
        cascade.trigger(
            from: startOffset, to: destinationOffset, omega: omega,
            orderedRowIndices: orderedRows, anchorRowIndex: toRow
        )

        var frames: [Frame] = []
        let stepMs = 50
        for ms in stride(from: 0, through: 600, by: stepMs) {
            if ms > 0 {
                scroll.advance(by: Double(stepMs) / 1_000.0)
                let offsets = cascade.advance(by: Double(stepMs) / 1_000.0, baseScrollOffset: scroll.position)
                layout.applyRowCascadeOffsets(offsets)
            }
            let viewport = NSRect(x: 0, y: scroll.position, width: panelWidth + 28, height: viewportHeight).integral
            frames.append(Frame(label: "\(ms) ms", image: renderView(layout.textView, rect: viewport, scale: 1.5)))
        }
        try writeSheet(
            frames, columns: 3,
            title: "Apple Music 逐行错峰波浪滚动 · 英中双语换句（0ms → 600ms，每 50ms）",
            to: directory.appendingPathComponent("panel-11-staggered-cascade-scroll.png")
        )
    }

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
            title: "桌面悬浮歌词 · 首句（含 1.4s 单字长音宽呼吸，每 120ms）",
            to: directory.appendingPathComponent("floating-01-first-line.png")
        )
        try writeSheet(
            floatingFrames(fixture.long, times: Array(stride(from: 6_400.0, through: 8_120, by: 80)), width: 360), columns: 3,
            title: "桌面悬浮歌词 · 长句跨折行（每 80ms）",
            to: directory.appendingPathComponent("floating-02-wrap.png")
        )
        try writeSheet(
            floatingFrames(fixture.english, times: Array(stride(from: 9_100.0, through: 12_620, by: 160)), width: 460), columns: 3,
            title: "桌面悬浮歌词 · 多音节齐平与 1.6s 长音宽波浪（每 160ms）",
            to: directory.appendingPathComponent("floating-03-english-wave-bloom.png")
        )
        try writeSheet(
            floatingFrames(fixture.phraseEndingWave, times: Array(stride(from: 16_500.0, through: 18_800, by: 100)), width: 380),
            columns: 3,
            title: "桌面悬浮歌词 · 短词齐平与句尾拖腔 woah~ 宽波浪（每 100ms）",
            to: directory.appendingPathComponent("floating-04-phrase-ending-wave.png")
        )
    }
}
