import AppKit
import Foundation
import ShinAppleKit
import ShinLyricsEngine

/// 逐字扫词内核回归（原创虚构歌词，离屏 TextKit 排版，不访问 Music 或网络）：
/// - 纯函数：扫词前沿连续单调、上浮保持、普通词零缩放零光晕、强调阈值、整句回落收敛与停帧判定；
/// - 排版：跨折行前沿一致、每物理行至多一段前沿带、Cloze 隐藏段零位移零高亮；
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
        checkPanelReleaseLifecycle(fixture)
        if let path = ProcessInfo.processInfo.environment["SHIN_KARAOKE_FRAMES_DIR"], !path.isEmpty {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try capturePanelFrames(Fixture(), to: directory)
            try captureFloatingFrames(Fixture(), to: directory)
        }
        print("PASS 逐字扫词：前沿连续单调、上浮保持、普通词零缩放零光晕、强调阈值、整句回落与停帧")
    }

    // MARK: - 原创虚构逐字歌词

    @MainActor
    struct Fixture {
        let document: LyricDocument
        let index: LyricsTimelineIndex
        let first: LyricLine
        let long: LyricLine
        let background: LyricLine

        init() {
            // 首句：末字「台」为 1.4s 长音（强调）。
            let firstText = "原创星河漫过窗台"
            let firstTimes: [(Int64, Int64)] = [
                (1_000, 1_250), (1_250, 1_450), (1_450, 1_700), (1_700, 1_900),
                (1_900, 2_100), (2_100, 2_300), (2_300, 2_500), (2_500, 3_900)
            ]
            first = LyricLine(
                startMs: 1_000, text: firstText, endMs: 4_000,
                wordSpans: firstTimes.enumerated().map { LyricWordSpan(utf16Location: $0.offset, utf16Length: 1, startMs: $0.element.0, endMs: $0.element.1) }
            )
            // 长句：会在 420pt 宽度下折行。
            let longText = "我们沿着微光的海岸线一直走到黎明升起的地方"
            let longCount = longText.utf16.count
            long = LyricLine(
                startMs: 4_000, text: longText, endMs: 8_100,
                wordSpans: (0..<longCount).map {
                    LyricWordSpan(utf16Location: $0, utf16Length: 1, startMs: 4_000 + Int64($0) * 180, endMs: 4_000 + Int64($0 + 1) * 180)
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
            document = LyricDocument(lines: [first, long, background])
            index = LyricsTimelineIndex(document: document, userDelayMs: 0)
        }

        func activeIds(at ms: Double) -> Set<UUID> {
            if ms < 4_000 { return [first.id] }
            if ms >= 5_000, ms < 6_600 { return [long.id, background.id] }
            return [long.id]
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
            // 顶部留白，避免首行上浮与光晕在离屏截图中被视图边缘裁切。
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

    // MARK: - 纯函数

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
        let feather: CGFloat = 16
        // 中文逐字相邻、含 200ms 词间空隙。
        let adjacent = KaraokeSweepTrack(words: [
            KaraokeAxisWord(startMs: 1_000, endMs: 1_300, axisStart: 0, axisEnd: 30),
            KaraokeAxisWord(startMs: 1_300, endMs: 1_500, axisStart: 30, axisEnd: 60),
            KaraokeAxisWord(startMs: 1_700, endMs: 2_000, axisStart: 60, axisEnd: 90)
        ], featherWidth: feather)
        precondition(adjacent.position(atVisualMs: 0) == -feather / 2, "首词起扫前柔边整体位于首字左外")
        precondition(adjacent.position(atVisualMs: 1_000) == -feather / 2, "首词起点从 a0 - f/2 起扫")
        precondition(adjacent.position(atVisualMs: 2_000) == 90 + feather / 2, "末词推进到 bn + f/2 止")
        precondition(adjacent.position(atVisualMs: 9_000) == 90 + feather / 2, "句末保持全亮")
        precondition(adjacent.position(atVisualMs: 1_600) == 60, "词间时间空隙内前沿停留在上一词尾")
        precondition(abs(adjacent.position(atVisualMs: 1_400) - 45) < 0.001, "中间词按进度线性推进")
        assertContinuous(adjacent, from: 800, to: 2_200, maxStep: 0.5, "相邻逐字")
        // 拉丁词间空格：无时间空隙时并入上一词尾部扫过；有时间空隙时在下一词前平滑滑过。
        let spaced = KaraokeSweepTrack(words: [
            KaraokeAxisWord(startMs: 0, endMs: 400, axisStart: 0, axisEnd: 50),
            KaraokeAxisWord(startMs: 400, endMs: 800, axisStart: 58, axisEnd: 100),
            KaraokeAxisWord(startMs: 1_000, endMs: 1_300, axisStart: 108, axisEnd: 150)
        ], featherWidth: feather)
        assertContinuous(spaced, from: -100, to: 1_500, maxStep: 0.5, "跨越空格")
        // 跨折行（轴坐标首尾拼接）与乱序/重叠时间戳：仍单调。
        let overlapping = KaraokeSweepTrack(words: [
            KaraokeAxisWord(startMs: 0, endMs: 500, axisStart: 0, axisEnd: 40),
            KaraokeAxisWord(startMs: 300, endMs: 700, axisStart: 40, axisEnd: 80),
            KaraokeAxisWord(startMs: 650, endMs: 900, axisStart: 80, axisEnd: 120)
        ], featherWidth: feather)
        assertContinuous(overlapping, from: -50, to: 1_000, maxStep: 2, "重叠时间戳")
        precondition(KaraokeSweepTrack(words: [], featherWidth: feather).position(atVisualMs: 0) < -1_000, "无词段保持未唱")
    }

    private static func word(_ start: Int64, _ end: Int64, at: Int = 0) -> LyricsWordProgress {
        LyricsWordProgress(utf16Location: at, utf16Length: 1, effectiveStartMs: start, effectiveEndMs: end, progress: 0)
    }

    private static func checkLiftAndEmphasisEnvelope() {
        let normal = word(1_000, 1_300)
        let amplitude = KaraokeWaveEnvelope.liftAmplitude(fontSize: 30, isBackground: false)
        precondition(abs(amplitude - 1.8) < 0.001, "上浮幅度约 0.06em")
        precondition(KaraokeWaveEnvelope.liftAmplitude(fontSize: 30, isBackground: true) < amplitude, "背景和声上浮更轻")
        precondition(KaraokeWaveEnvelope.liftY(for: normal, atVisualMs: 900, fontSize: 30, isBackground: false) == 0, "起唱前不上浮")
        var previousLift: CGFloat = 0
        for time in stride(from: 900.0, through: 1_400.0, by: 4) {
            let lift = KaraokeWaveEnvelope.liftY(for: normal, atVisualMs: time, fontSize: 30, isBackground: false)
            precondition(lift <= previousLift + 0.0001, "上浮随演唱单调升起，不回弹")
            previousLift = lift
        }
        for time in [1_400.0, 2_000, 10_000] {
            let lift = KaraokeWaveEnvelope.liftY(for: normal, atVisualMs: time, fontSize: 30, isBackground: false)
            precondition(abs(lift + amplitude) < 0.0001, "唱完后保持上浮直到整句回落（t=\(time)）")
        }
        // 普通词：任意时刻强度、缩放与光晕严格归零。
        precondition(!KaraokeWaveEnvelope.isEmphasized(normal) && !KaraokeWaveEnvelope.isEmphasized(word(0, 999)),
                     "短于强调阈值的词不得强调")
        for time in stride(from: 800.0, through: 2_000.0, by: 10) {
            let intensity = KaraokeWaveEnvelope.emphasisIntensity(for: normal, atVisualMs: time)
            precondition(intensity == 0, "普通词强调强度恒为 0")
            precondition(KaraokeWaveEnvelope.emphasisScale(intensity: intensity, weight: 1, isBackground: false) == 1, "普通词缩放恒为 1")
            precondition(KaraokeWaveEnvelope.emphasisGlow(intensity: intensity, isBackground: false) == 0, "普通词无光晕")
        }
        // 强调长音：阈值、起势、峰值上限与唱完回落。
        let long = word(2_000, 3_200)
        precondition(KaraokeWaveEnvelope.isEmphasized(word(0, Int64(KaraokeWaveEnvelope.emphasisMinimumDurationMs))), "达到阈值即强调")
        precondition(KaraokeWaveEnvelope.emphasisIntensity(for: long, atVisualMs: 1_990) == 0, "强调起唱前为 0")
        precondition(KaraokeWaveEnvelope.emphasisIntensity(for: long, atVisualMs: 2_600) == 1, "强调演唱期保持满强度")
        precondition(KaraokeWaveEnvelope.emphasisIntensity(for: long, atVisualMs: 3_200 + KaraokeWaveEnvelope.emphasisReleaseMs) == 0,
                     "强调唱完后回落归零")
        var maxScale: CGFloat = 1
        var previousIntensity: CGFloat = 1
        for time in stride(from: 3_200.0, through: 3_700.0, by: 5) {
            let intensity = KaraokeWaveEnvelope.emphasisIntensity(for: long, atVisualMs: time)
            precondition(intensity <= previousIntensity + 0.0001, "强调回落单调")
            previousIntensity = intensity
        }
        for index in 0..<3 {
            var previousWeight: CGFloat = 0
            for progress in stride(from: 0.0, through: 1.0, by: 0.01) {
                let weight = KaraokeWaveEnvelope.emphasisCharacterWeight(index: index, count: 3, progress: progress)
                precondition(weight >= previousWeight - 0.0001, "强调字符错峰权重单调")
                previousWeight = weight
                maxScale = max(maxScale, KaraokeWaveEnvelope.emphasisScale(intensity: 1, weight: weight, isBackground: false))
            }
            precondition(previousWeight > 0.99, "前沿经过后字符权重到位")
        }
        precondition(maxScale <= 1.08 && maxScale > 1.05, "强调放大限制在 1.05–1.08")
        precondition(KaraokeWaveEnvelope.emphasisCharacterWeight(index: 2, count: 3, progress: 0.2)
                     < KaraokeWaveEnvelope.emphasisCharacterWeight(index: 0, count: 3, progress: 0.2), "字符之间错峰")
    }

    private static func checkReleaseAndFrameDriver() {
        precondition(KaraokeWaveEnvelope.releaseFactor(elapsedMs: 0) == 1, "回落起点完全附着")
        precondition(KaraokeWaveEnvelope.releaseFactor(elapsedMs: KaraokeWaveEnvelope.releaseDurationMs) == 0, "回落收敛到 0")
        var previous: CGFloat = 1
        for elapsed in stride(from: 0.0, through: 600.0, by: 4) {
            let factor = KaraokeWaveEnvelope.releaseFactor(elapsedMs: elapsed)
            precondition(factor <= previous + 0.0001 && previous - factor < 0.04, "回落单调且平滑，无跳变")
            previous = factor
        }
        precondition((350...500).contains(KaraokeWaveEnvelope.releaseDurationMs), "回落时长约 350–500ms")
        let words = [word(1_000, 1_200, at: 0), word(1_200, 1_400, at: 1), word(1_400, 2_600, at: 2)]
        let animationEnd = words.map { KaraokeWaveEnvelope.animationWindow(for: $0).end }.max() ?? 0
        precondition(KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: 1_300), "扫词期需要帧")
        precondition(KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: 500), "前瞻窗口内即将起扫需要帧")
        precondition(!KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: 100), "远离起扫时停帧")
        precondition(KaraokeWaveEnvelope.isAnimating(wordProgresses: words, atVisualMs: animationEnd - 1), "强调回落期间仍有动画")
        precondition(!KaraokeWaveEnvelope.isAnimating(wordProgresses: words, atVisualMs: animationEnd), "全部到位后静止")
        precondition(!KaraokeWaveEnvelope.needsFrameDriver(wordProgresses: words, atVisualMs: animationEnd + 1), "全部到位后停帧")
    }

    // MARK: - 排版计划

    private static func lineAxisOffsets(_ layout: LyricsTextLayout, range: NSRange) -> (lines: [KaraokePhysicalLine], minX: [CGFloat], offsets: [CGFloat]) {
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
            precondition(previousAxis == -.greatestFiniteMagnitude || axes[0] - previousAxis < 1.5,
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
        // 首句：唱完的字保持上浮；长音演唱期强调放大与光晕仅出现在长音字上。
        let amplitude = KaraokeWaveEnvelope.liftAmplitude(fontSize: typography.lineSize, isBackground: false)
        let held = plans(layout, fixture: fixture, line: fixture.first, at: 3_950).flatMap(\.pieces)
        precondition(held.allSatisfy { abs($0.liftY + amplitude) < 0.01 }, "整句唱完后全部字保持上浮")
        let settled = plans(layout, fixture: fixture, line: fixture.first, at: 4_400).flatMap(\.pieces)
        precondition(settled.allSatisfy { $0.coverage == .lit && $0.emphasisGlyphs.isEmpty }, "强调回落后句末全部字直接走已唱快路径")
        let during = plans(layout, fixture: fixture, line: fixture.first, at: 3_200).flatMap(\.pieces)
        let firstRange = layout.rows[layout.rowIndices[fixture.first.id]!].originalRange
        let longNote = NSRange(location: firstRange.location + 7, length: 1)
        for piece in during {
            if piece.characterRange == longNote {
                precondition(piece.glow > 0.3 && piece.emphasisGlyphs.contains { $0.scale > 1.03 && $0.scale <= 1.08 },
                             "长音演唱期轻微放大并发光")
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
        print("PASS 主歌词扫词计划：跨折行连续单调、单前沿带、上浮保持、强调仅限长音、Cloze 零剧透")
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
        precondition(!layout.hasActiveOrUpcomingKaraokeWave(atVisualMs: 8_400), "整句静止后停帧")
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
    }
}
