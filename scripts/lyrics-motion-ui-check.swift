import AppKit
import Foundation
import SwiftUI
import ShinAppleKit
import ShinAppleData
import ShinAppServices
import ShinLyricsEngine

/// 真实窗口中的原创歌词回归；只观察实际视口、绘制结果与播放输入，不复刻动画公式。
@MainActor
enum LyricsMotionUICheck {
    static func run() async throws {
        runCompactWaitingChecks()
        checkKaraokeLookahead()
        checkGlyphPixelAlignment()
        try await checkConfigurableFocusBlur()
        try await checkPlaybackFocus()
        try await checkContinuousMotion()
        try await checkNarrowLongMotion()
        try await checkScrollerPresentation()
        try await checkVisibilityResume()
        try await checkWaitingPresentation()
    }

    private static func checkKaraokeLookahead() {
        let fixture = KaraokeMotionUICheck.Fixture()
        let layout = fixture.makeLayout(blurRadius: 3, focusesPlayback: true)
        let previous = fixture.first.id
        let next = fixture.long.id
        let previousRange = layout.rows[0].originalRange
        fixture.step(layout, at: 3_700)
        layout.animatesEmphasis = true
        func previousAlpha(at ms: Int64) -> CGFloat {
            _ = layout.updateKaraokeOverlays(
                enabled: true, visualPositionMs: Double(ms), reduceMotion: false, nowMonotonicMs: ms,
                wordProgressesForLine: { id, time in fixture.index.wordProgresses(forLineId: id, playbackMs: time) }
            )
            return layout.manager.karaokeOverlays.first { $0.originalRange == previousRange }?.playedColor.alphaComponent ?? -1
        }

        _ = layout.highlight(lineIds: [previous], focusDistance: 400, karaokeScrollAnchor: next)
        precondition(previousAlpha(at: 3_720) == 1)
        layout.advanceEmphasis(by: 0.12, focusStep: 0)
        precondition(layout.activeWordTimedLineIds == [previous] && layout.manager.karaokeOverlays.count == 1,
                     "预滚不能把下一句加入当前演唱集合")
        precondition((layout.emphasisMotions[1]?.sharpness.position ?? 0) > 0.75
                     && (layout.emphasisMotions[1]?.original.position ?? 0) > 0.45,
                     "预滚中途下一句应已清晰且提亮")
        precondition(previousAlpha(at: 3_890) == 1, "预滚不能提前熄灭仍在唱的尾音")
        let dimmed = previousAlpha(at: 3_990)
        precondition((0.39...0.42).contains(dimmed), "尾音结束后快速淡至邻行亮度")
        _ = layout.highlight(lineIds: [next], focusDistance: 400, karaokeScrollAnchor: next)
        precondition(abs(previousAlpha(at: 4_000) - dimmed) < 0.001 && layout.hasPendingKaraokeReleases,
                     "起唱时上一句延续退场亮度，字形继续回落")
    }

    /// 纯排版/圆点状态回归，可单独执行而不创建测试窗口。
    static func runCompactWaitingChecks() {
        let typography = LyricsTypography.resolved(line: 30, translation: 15, width: 520)
        let first = LyricLine(startMs: 0, text: "原创窗边的纸船")
        let last = LyricLine(startMs: 7_000, text: "原创微风经过浅湾")
        let baseline = LyricsTextLayout()
        baseline.rebuild(document: LyricDocument(lines: [first, last]), typography: typography, showTranslations: true)
        let baselineHeight = baseline.layout(width: 520)
        let blanks = [LyricLine(startMs: 1_000, text: ""), LyricLine(startMs: 2_000, text: " "), LyricLine(startMs: 4_000, text: "")]
        let document = LyricDocument(lines: [first] + blanks + [last])
        let layout = LyricsTextLayout()
        layout.rebuild(document: document, typography: typography, showTranslations: true)
        let height = layout.layout(width: 520)
        precondition(abs(height - baselineHeight - LyricsSyncConstants.waitingSlotHeight) < 1,
                     "多个明确空白只能共用一个紧凑槽，不能按歌词字号逐行叠高")
        precondition(layout.rows[1].frame.height == LyricsSyncConstants.waitingSlotHeight
                     && layout.rows[2].frame.height == 0 && layout.rows[3].frame.height == 0)
        let lastRow = layout.rows[4]
        precondition(layout.storage.attributedSubstring(from: lastRow.originalRange).string == last.text
                     && layout.row(at: NSPoint(x: 40, y: lastRow.frame.minY + 2))?.id == last.id,
                     "压缩空行后下一句的复制范围及真实行命中不能错位")
        let shortEnd = LyricLine(startMs: 2_999, text: last.text)
        let short = LyricsTextLayout()
        short.rebuild(document: LyricDocument(lines: [first] + blanks.prefix(2) + [shortEnd]),
                      typography: typography, showTranslations: true)
        precondition(short.layout(width: 520) == baselineHeight && short.rows[1].frame.height == 0,
                     "不足三秒的空白不保留额外占位")

        let introDocument = LyricDocument(sourceOffsetMs: 11, lines: [LyricLine(startMs: 3_010, text: first.text)])
        let intro = LyricsTextLayout()
        intro.rebuild(document: introDocument, typography: typography, showTranslations: false, userDelayMs: 0)
        let shortIntroHeight = intro.layout(width: 520)
        precondition(intro.preludeFrame == nil, "来源offset让实际前奏不足三秒时不预留槽")
        intro.rebuild(document: introDocument, typography: typography, showTranslations: false, userDelayMs: 1)
        precondition(abs(intro.layout(width: 520) - shortIntroHeight - LyricsSyncConstants.waitingSlotHeight) < 1
                     && intro.preludeFrame?.height == LyricsSyncConstants.waitingSlotHeight,
                     "用户延迟使有效前奏达到三秒时预计算紧凑槽")

        let translatedBlank = LyricLine(startMs: 1_000, text: "", translations: [
            "zh-Hans": Translation(text: "原创人工译文仍保留")
        ])
        let translated = LyricsTextLayout()
        translated.rebuild(document: LyricDocument(lines: [first, translatedBlank, shortEnd]),
                           typography: typography, showTranslations: true)
        _ = translated.layout(width: 520)
        precondition(translated.storage.string.contains("原创人工译文仍保留"), "压缩空白不得隐藏人工译文")
        precondition(document.lines.count == 5 && document.lines[2].text == " ", "排版不得改写原始空行")
        let plain = LyricsTextLayout()
        plain.rebuild(document: LyricDocument(lines: [
            LyricLine(startMs: nil, text: first.text), LyricLine(startMs: nil, text: ""), LyricLine(startMs: nil, text: last.text)
        ]), typography: typography, showTranslations: false)
        _ = plain.layout(width: 520)
        precondition(plain.rows[1].originalRange.length > 0 && plain.rows[1].frame.height > 0,
                     "未打轴纯文本的人工段落空行保持原有排版，不套用短等待收起规则")

        let dots = InterludeDotsView(frame: NSRect(x: 0, y: 0, width: 90, height: LyricsSyncConstants.waitingSlotHeight))
        let interval = LyricsWaitingInterval(startMs: 0, endMs: 6_000, nextLineId: last.id, anchorLineId: blanks[0].id)
        dots.configure(interval: interval, positionMs: nil, reduceMotion: false)
        precondition(dots.progress == nil && dots.fillAmounts == nil, "未知时间不得冒充零进度")
        for (position, expected) in [(1_000, [0.5, 0, 0]), (3_000, [1, 0.5, 0]), (5_000, [1, 1, 0.5])] {
            dots.configure(interval: interval, positionMs: Int64(position), reduceMotion: false)
            precondition(dots.fillAmounts == expected, "三点按真实等待区间依次填满")
        }
        dots.configure(interval: interval, positionMs: 500, reduceMotion: false)
        precondition(dots.fillAmounts == [0.25, 0, 0], "seek必须立即校正三点填充，不能沿旧动画推进")
        dots.configure(interval: interval, positionMs: nil, reduceMotion: false)
        precondition(dots.fillAmounts == [0.25, 0, 0], "同一等待段未知/过期样本冻结最近画面")
        dots.configure(interval: interval, positionMs: 500, reduceMotion: true)
        precondition(dots.fillAmounts == [0.25, 0, 0], "减少动态效果保留真实进度，不能把三点冒充已填满")
        let shortInterval = LyricsWaitingInterval(startMs: 0, endMs: 2_999, nextLineId: first.id, anchorLineId: nil)
        dots.configure(interval: shortInterval, positionMs: 500, reduceMotion: false)
        precondition(dots.isHidden && dots.fillAmounts == nil, "短等待不展示或保留旧圆点状态")
        print("PASS 三秒显示阈值、有效offset/延迟、连续空白单个24点槽、人工译文保留、三点依次填满与seek/未知冻结")
    }

    private static func makeWindow(size: NSSize = NSSize(width: 520, height: 480)) async throws -> (NSWindow, LyricsScrollView) {
        let view = LyricsScrollView()
        view.frame = NSRect(origin: .zero, size: size)
        view.drawsBackground = true
        view.backgroundColor = .black
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 90, y: 90), size: size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "原创歌词动效检查"
        window.backgroundColor = .black
        window.contentView = view
        // 独立后台回归也需要实际可见；生产中的遮挡暂停规则保持生效。
        window.level = .floating
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        try await settle("歌词动效夹具必须实际可见且未被遮挡") {
            window.isVisible && window.occlusionState.contains(.visible)
        }
        return (window, view)
    }

    private static func settle(
        _ message: String, attempts: Int = 300, diagnostic: (() -> String)? = nil, _ predicate: () -> Bool
    ) async throws {
        for _ in 0..<attempts {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        preconditionFailure(diagnostic.map { message + "\n" + $0() } ?? message)
    }

    private static func sampleOffsets(_ view: LyricsScrollView, count: Int = 12) async throws -> [CGFloat] {
        var result = [view.contentView.bounds.minY]
        for _ in 0..<count {
            try await Task.sleep(for: .milliseconds(8))
            result.append(view.contentView.bounds.minY)
        }
        return result
    }

    private static func assertForward(_ offsets: [CGFloat], target: CGFloat) {
        precondition(zip(offsets, offsets.dropFirst()).allSatisfy { $1 >= $0 - 0.5 },
                     "同方向歌词滚动不能反向或回弹")
        precondition(offsets.allSatisfy { $0 <= target + 0.5 }, "歌词不能越过目标后再退回")
    }

    private static func pixels(of view: NSView, inside rect: NSRect? = nil) -> Data {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let captureRect = rect ?? view.bounds
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: captureRect) else {
            preconditionFailure("无法获取真实歌词视图的绘制结果")
        }
        view.cacheDisplay(in: captureRect, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            preconditionFailure("无法编码歌词绘制结果")
        }
        return data
    }

    private static func capture(_ view: NSView, name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["SHIN_LYRICS_CAPTURE_DIR"], !path.isEmpty else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try pixels(of: view).write(to: directory.appendingPathComponent(name + ".png"))
        print("原创歌词截图：\(name).png")
    }

    private static func checkGlyphPixelAlignment() {
        let original = "紙の舟がそこを渡る  Clear night 23\n"
        let translation = "纸船轻轻驶过岸边。\n"
        let text = NSTextStorage(string: original + translation + "水面に灯りがともる\n", attributes: [
            .foregroundColor: NSColor.white.withAlphaComponent(0.91), .font: NSFont.systemFont(ofSize: 27.2, weight: .bold)
        ])
        text.addAttribute(.font, value: NSFont.systemFont(ofSize: 13.3),
                          range: NSRange(location: original.utf16.count, length: translation.utf16.count))
        let manager = LyricsFocusLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 460, height: 170))
        text.addLayoutManager(manager)
        manager.addTextContainer(container)
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 145), textContainer: container)
        view.drawsBackground = false
        let glyphs = manager.glyphRange(for: container)
        let focused = NSRange(location: 0, length: original.utf16.count + translation.utf16.count - 1)

        func pixelsAt(_ scale: Int, phase: CGFloat, sharpness: Double) -> Data {
            manager.focusedRanges = [.init(characters: focused, sharpness: sharpness)]
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * scale, pixelsHigh: Int(view.bounds.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            let context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
            context.setFillColor(NSColor.black.cgColor)
            context.fill(NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
            // 模拟一个落在非整数设备坐标的歌词视口，同时固定字形坐标和亮度。
            context.translateBy(x: phase, y: CGFloat(bitmap.pixelsHigh) - phase)
            context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            manager.drawGlyphs(forGlyphRange: glyphs, at: NSPoint(x: 12.13, y: 24.31))
            NSGraphicsContext.restoreGraphicsState()
            return bitmap.representation(using: .png, properties: [:])!
        }

        for scale in [1, 2] {
            for phase in [0.38, 0.62, 0.83] {
                let sharp = pixelsAt(scale, phase: phase, sharpness: 1)
                precondition(sharp == pixelsAt(scale, phase: phase, sharpness: 0.999),
                             "明暗相同的歌词完成柔化时不能移动一个像素")
                precondition(sharp != pixelsAt(scale, phase: phase, sharpness: 0.5), "必须比较实际绘制的柔化字形")
            }
        }
        print("PASS 1x/2x 非整数视口下，原文与译文切回全清晰时像素一致")
    }

    private static func checkConfigurableFocusBlur() async throws {
        // 1. 归一化边界与步进检查
        precondition(LyricsFocusBlurSettings.normalizedRadius(0) == 0, "0 点应保持关闭状态")
        precondition(LyricsFocusBlurSettings.normalizedRadius(3) == 3, "默认 3 点应保持不变")
        precondition(LyricsFocusBlurSettings.normalizedRadius(6) == 6, "最大 6 点应保持不变")
        precondition(LyricsFocusBlurSettings.normalizedRadius(-2.5) == 0, "负值应裁剪到 0")
        precondition(LyricsFocusBlurSettings.normalizedRadius(9.4) == 6, "超出上限的值应裁剪到 6")
        precondition(LyricsFocusBlurSettings.normalizedRadius(.nan) == LyricsFocusBlurSettings.defaultRadius, "NaN 应回退默认值")
        precondition(LyricsFocusBlurSettings.normalizedRadius(.infinity) == LyricsFocusBlurSettings.defaultRadius, "正无穷应回退默认值")
        precondition(LyricsFocusBlurSettings.normalizedRadius(-.infinity) == LyricsFocusBlurSettings.defaultRadius, "负无穷应回退默认值")
        for (input, expected) in [(0.24, 0.0), (0.25, 0.5), (1.26, 1.5), (2.74, 2.5), (4.8, 5.0), (5.75, 6.0)] {
            precondition(LyricsFocusBlurSettings.normalizedRadius(input) == expected, "0.5 点步进归一化结果不正确：\(input)")
        }

        // 2. LayoutManager 多档半径（1x / 2x）像素级校验
        let currentText = "紙の舟が岸を渡る Clear sky\n"
        let inactiveText = "水面に小さな灯りが揺れる Distant tide\n"
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 32
        let text = NSTextStorage(string: currentText + inactiveText, attributes: [
            .foregroundColor: NSColor.white.withAlphaComponent(0.9),
            .font: NSFont.systemFont(ofSize: 26, weight: .bold),
            .paragraphStyle: paragraph
        ])
        let manager = LyricsFocusLayoutManager()
        manager.blurRadius = -1
        precondition(manager.blurRadius == 0, "LayoutManager 负半径应归一化为 0")
        manager.blurRadius = 10
        precondition(manager.blurRadius == 6, "LayoutManager 超界半径应归一化为 6")
        manager.blurRadius = .nan
        precondition(manager.blurRadius == CGFloat(LyricsFocusBlurSettings.defaultRadius), "LayoutManager NaN 半径应回退默认值")
        manager.blurRadius = 1.7
        precondition(manager.blurRadius == 1.5, "LayoutManager 小数半径应按 0.5 点步进归一化")

        let container = NSTextContainer(size: NSSize(width: 460, height: 220))
        text.addLayoutManager(manager)
        manager.addTextContainer(container)
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 220), textContainer: container)
        textView.drawsBackground = false
        let allGlyphs = manager.glyphRange(for: container)
        let currentRange = NSRange(location: 0, length: currentText.utf16.count - 1)
        let inactiveRange = NSRange(location: currentText.utf16.count, length: inactiveText.utf16.count - 1)
        let origin = NSPoint(x: 16, y: 20)
        let currentRect = manager.boundingRect(
            forGlyphRange: manager.glyphRange(forCharacterRange: currentRange, actualCharacterRange: nil),
            in: container
        ).offsetBy(dx: origin.x, dy: origin.y)
        let inactiveRect = manager.boundingRect(
            forGlyphRange: manager.glyphRange(forCharacterRange: inactiveRange, actualCharacterRange: nil),
            in: container
        ).offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -8, dy: -8)

        func cropRegion(_ bitmap: NSBitmapImageRep, userRect: CGRect, scale: Int) -> Data {
            let scaleFactor = CGFloat(scale)
            let x = max(0, floor(userRect.minX * scaleFactor))
            let y = max(0, floor(userRect.minY * scaleFactor))
            let width = min(CGFloat(bitmap.pixelsWide) - x, ceil(userRect.width * scaleFactor))
            let height = min(CGFloat(bitmap.pixelsHigh) - y, ceil(userRect.height * scaleFactor))
            let cropped = bitmap.cgImage!.cropping(to: CGRect(x: x, y: y, width: width, height: height))!
            return NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])!
        }

        func renderRows(scale: Int, radius: CGFloat, focused: [LyricsFocusLayoutManager.FocusedRange]?) -> (current: Data, inactive: Data) {
            manager.blurRadius = radius
            manager.focusedRanges = focused
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(textView.bounds.width) * scale, pixelsHigh: Int(textView.bounds.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            let context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
            context.setFillColor(NSColor.black.cgColor)
            context.fill(NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
            context.translateBy(x: 0, y: CGFloat(bitmap.pixelsHigh))
            context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            manager.drawGlyphs(forGlyphRange: allGlyphs, at: origin)
            NSGraphicsContext.restoreGraphicsState()
            return (cropRegion(bitmap, userRect: currentRect, scale: scale),
                    cropRegion(bitmap, userRect: inactiveRect, scale: scale))
        }

        let focusedCurrent: [LyricsFocusLayoutManager.FocusedRange] = [.init(characters: currentRange, sharpness: 1)]
        for scale in [1, 2] {
            let baseline = renderRows(scale: scale, radius: 3.0, focused: nil)
            var inactiveSamples: [Data] = []
            for radius: CGFloat in [0, 1.5, 3.0, 5.0] {
                let sample = renderRows(scale: scale, radius: radius, focused: focusedCurrent)
                precondition(sample.current == baseline.current,
                             "当前行（sharpness=1）在 \(scale)x、半径 \(radius) 下必须与全清晰像素一致")
                if radius == 0 {
                    precondition(sample.inactive == baseline.inactive,
                                 "blurRadius=0 在 \(scale)x 下非当前行必须与全清晰像素完全一致")
                }
                inactiveSamples.append(sample.inactive)
            }
            precondition(Set(inactiveSamples).count == 4,
                         "\(scale)x 下 0 / 1.5 / 3.0 / 5.0 必须产出彼此不同的非当前行柔化像素")
            let softest = renderRows(scale: scale, radius: 0.5, focused: focusedCurrent)
            precondition(softest.current == baseline.current && softest.inactive != baseline.inactive,
                         "\(scale)x 下最小 0.5 点柔化必须真实生效且不影响当前行")
        }

        // 3. LyricsScrollView.configure 动态切换 3.0 -> 0 -> 5.0 且不重建 textLayout
        let document = LyricDocument(lines: [
            LyricLine(startMs: 0, text: "紙の舟が静かな川を渡る", translations: ["zh-Hans": Translation(text: "纸船渡过安静的河面。")]),
            LyricLine(startMs: 2_000, text: "窓のそばに小さな灯りが点く", translations: ["zh-Hans": Translation(text: "窗边点亮一盏小灯。")]),
            LyricLine(startMs: 4_000, text: "遠い岸へやさしい風が吹く")
        ])
        let (window, view) = try await makeWindow(size: NSSize(width: 560, height: 620))
        defer { view.prepareForRemoval(); window.orderOut(nil) }
        view.textLayout.textView.onHoverLine = nil
        let anchorRequest = LyricsPanelModel.ScrollAnchorRequest(requestId: UUID(), lineId: document.lines[0].id)
        func configure(focused: Bool, radius: CGFloat) {
            view.configure(NativeLyricsScrollView(
                document: document, typography: .resolved(line: 30, translation: 15, width: view.frame.width),
                showTranslations: true, currentLineIds: [document.lines[0].id],
                request: anchorRequest, followsPlayback: true, reduceMotion: true,
                onInteraction: {}, onDragStateChange: { _ in }, onTapLine: { _ in },
                focusesPlayback: focused, focusBlurRadius: radius
            ))
            view.layoutSubtreeIfNeeded()
        }

        configure(focused: false, radius: 3.0)
        let frames = view.textLayout.rows.map(\.frame)
        let interactionFrames = view.textLayout.rows.map(\.interactionFrame)
        let initialOffset = view.contentView.bounds.minY
        func rowPixels(_ index: Int) -> Data {
            let row = view.convert(interactionFrames[index], from: view.textLayout.textView).intersection(view.bounds).integral
            return pixels(of: view, inside: row)
        }
        let sharpRow0 = rowPixels(0)
        let sharpRow1 = rowPixels(1)

        var storageEdits = 0
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: view.textLayout.storage,
            queue: nil
        ) { _ in
            MainActor.assumeIsolated { storageEdits += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        configure(focused: true, radius: 3.0)
        precondition(view.textLayout.manager.blurRadius == 3.0 && view.textLayout.focusesPlayback
                     && view.textLayout.manager.focusedRanges != nil, "3.0 档位应启用播放焦点与默认半径")
        let blur3Row1 = rowPixels(1)
        precondition(rowPixels(0) == sharpRow0 && blur3Row1 != sharpRow1, "3.0 档位应保持当前行清晰、柔化非当前行")

        configure(focused: true, radius: 0)
        precondition(view.textLayout.manager.blurRadius == 0 && !view.textLayout.focusesPlayback
                     && view.textLayout.manager.focusedRanges == nil, "focusBlurRadius=0 时应关闭 focusesPlayback 且清空焦点范围")
        precondition(rowPixels(0) == sharpRow0 && rowPixels(1) == sharpRow1, "focusBlurRadius=0 时所有行应立即恢复全清晰")

        configure(focused: true, radius: 5.0)
        precondition(view.textLayout.manager.blurRadius == 5.0 && view.textLayout.focusesPlayback
                     && view.textLayout.manager.focusedRanges != nil, "切回 5.0 档位应重新启用播放焦点并立即生效")
        let blur5Row1 = rowPixels(1)
        precondition(rowPixels(0) == sharpRow0 && blur5Row1 != sharpRow1 && blur5Row1 != blur3Row1,
                     "5.0 档位应保持当前行清晰并产出区别于 3.0 的更强柔化像素")
        precondition(storageEdits == 0 && view.textLayout.rows.map(\.frame) == frames
                     && abs(view.contentView.bounds.minY - initialOffset) < 0.01,
                     "动态调整模糊程度绝不能重建 textLayout、改变排版或重置滚动位置")

        // 4. 5 档离散预设映射与歌词选项原生子菜单回归
        try await checkFocusBlurLevelAndMenu(document: document)
        print("PASS 非当前歌词模糊程度归一化、5档预设与子菜单、1x/2x 多档柔化像素区分与动态切换无重建回归")
    }

    private static func checkFocusBlurLevelAndMenu(document: LyricDocument) async throws {
        // 4.1 全部 5 档精确值、0.5 步进中间值、细碎小数与异常边界映射
        let levelCases: [(Double, LyricsFocusBlurLevel)] = [
            (0.0, .off), (1.5, .subtle), (3.0, .standard), (4.5, .strong), (6.0, .intense),
            (0.5, .off), (1.0, .subtle), (2.0, .subtle), (2.5, .standard),
            (3.5, .standard), (4.0, .strong), (5.0, .strong), (5.5, .intense),
            (-3.0, .off), (0.2, .off), (0.8, .subtle), (2.3, .standard),
            (3.8, .strong), (5.3, .intense), (9.5, .intense),
            (.nan, .standard), (.infinity, .standard), (-.infinity, .standard)
        ]
        for (input, expected) in levelCases {
            precondition(LyricsFocusBlurLevel.nearest(to: input) == expected,
                         "LyricsFocusBlurLevel.nearest(to: \(input)) 应映射到 \(expected)")
        }

        // 4.2 focusBlurMenuItem 独立验证：图标、顺序、勾选、点击改值、禁用
        var blurRadius = 2.0
        let blurBinding = Binding(get: { blurRadius }, set: { blurRadius = $0 })
        let directItem = LyricsMenuActions.focusBlurMenuItem(inactiveBlurRadius: blurBinding)
        precondition(directItem.title == "非当前歌词模糊" && directItem.isEnabled && directItem.action == nil,
                     "focusBlurMenuItem 应生成启用的子菜单父项")
        guard let directSymbol = directItem.symbol,
              NSImage(systemSymbolName: directSymbol, accessibilityDescription: nil) != nil else {
            preconditionFailure("「非当前歌词模糊」菜单项图标应可加载")
        }
        guard let directChildren = directItem.submenu, directChildren.count == LyricsFocusBlurLevel.allCases.count else {
            preconditionFailure("「非当前歌词模糊」子菜单必须包含全部 5 档预设")
        }
        precondition(directChildren.map(\.title) == LyricsFocusBlurLevel.allCases.map(\.title),
                     "5 档模糊子菜单标题顺序应与 LyricsFocusBlurLevel.allCases 一致")
        precondition(directChildren.map(\.isChecked) == [false, true, false, false, false],
                     "非标准半径 2.0 应就近勾选「轻柔」档位")
        for (index, level) in LyricsFocusBlurLevel.allCases.enumerated() {
            let refreshed = LyricsMenuActions.focusBlurMenuItem(inactiveBlurRadius: blurBinding)
            refreshed.submenu?[index].action?()
            precondition(blurRadius == level.radius, "点击子项「\(level.title)」应将绑定半径更新为 \(level.radius)")
            let afterClick = LyricsMenuActions.focusBlurMenuItem(inactiveBlurRadius: blurBinding)
            let checkedIndices = (afterClick.submenu ?? []).enumerated().compactMap { $0.element.isChecked ? $0.offset : nil }
            precondition(checkedIndices == [index], "切换至「\(level.title)」后应仅勾选该项")
        }
        let disabledDirect = LyricsMenuActions.focusBlurMenuItem(inactiveBlurRadius: blurBinding, isEnabled: false)
        precondition(!disabledDirect.isEnabled && (disabledDirect.submenu ?? []).allSatisfy { !$0.isEnabled },
                     "禁用态下父项与 5 个子项均应禁用")

        // 4.3 LyricsMenuActions.items 与原生 NSMenu 子菜单联动（无文档 / 就绪 / 挂起）
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shin-blur-menu-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLyricsStore(path: directory.appendingPathComponent("lyrics.sqlite").path)
        let binding = SongBinding(persistentID: "ABC90201", lyricDocumentId: document.id)
        try await store.save(document: document, binding: binding)
        let panel = LyricsPanelModel(store: store)
        let coordinator = PlaybackLyricsCoordinator(onDisplayChange: { _ in })
        let snapshot = PlaybackSnapshot(trackEpoch: 1, title: "原创模糊菜单测试", positionMs: 500, durationMs: 12_000,
                                        status: .playing, seq: 1, sessionEpoch: 1, trackRef: binding.trackKey)
        coordinator.update(snapshot: snapshot)
        panel.attach(coordinator: coordinator)
        await panel.refresh(trackKey: binding.trackKey, trackEpoch: 1)
        panel.apply(display: coordinator.currentDisplay())

        var showTranslations = true
        blurRadius = LyricsFocusBlurSettings.defaultRadius
        func menuItems(for target: LyricsPanelModel?, onSyncToAppleMusic: (() -> Void)? = nil) -> [PlaybackMenu.Item] {
            LyricsMenuActions.items(
                panel: target,
                showTranslations: Binding(get: { showTranslations }, set: { showTranslations = $0 }),
                inactiveBlurRadius: blurBinding,
                onSyncToAppleMusic: onSyncToAppleMusic,
                onUnlink: {},
                onEdit: {}
            )
        }

        let noDocItems = menuItems(for: nil)
        guard let noDocBlur = noDocItems.first(where: { $0.title == "非当前歌词模糊" }) else {
            preconditionFailure("无文档菜单应保留「非当前歌词模糊」项并置灰")
        }
        precondition(!noDocBlur.isEnabled && (noDocBlur.submenu ?? []).allSatisfy { !$0.isEnabled },
                     "无文档时「非当前歌词模糊」父项与子项均应自动禁用")

        let readyItems = menuItems(for: panel)
        guard let clozeIndex = readyItems.firstIndex(where: { $0.title == "盲听生词挖空" }),
              let blurIndex = readyItems.firstIndex(where: { $0.title == "非当前歌词模糊" }) else {
            preconditionFailure("就绪菜单应包含「盲听生词挖空」与「非当前歌词模糊」")
        }
        precondition(blurIndex == clozeIndex + 1 && readyItems[blurIndex + 1].isSeparator,
                     "「非当前歌词模糊」应位于「盲听生词挖空」之后、分隔线之前")
        let readyBlur = readyItems[blurIndex]
        precondition(readyBlur.isEnabled && readyBlur.submenu?.count == 5, "就绪状态下子菜单应可用且含 5 档")

        let menuCoordinator = PlaybackMenu.Coordinator(PlaybackMenu(
            items: readyItems, accessibilityLabel: "歌词选项", help: ""
        ))
        let nativeMenu = menuCoordinator.buildMenu()
        guard let nativeBlurItem = nativeMenu.items.first(where: { $0.title == "非当前歌词模糊" }),
              let nativeSubmenu = nativeBlurItem.submenu else {
            preconditionFailure("PlaybackMenu 必须为子菜单项生成原生 NSMenu.submenu")
        }
        precondition(nativeBlurItem.isEnabled && nativeBlurItem.image != nil && nativeSubmenu.items.count == 5,
                     "原生模糊子菜单父项应启用、带图标并挂载 5 个子项")
        precondition(nativeSubmenu.items.map(\.state) == [.off, .off, .on, .off, .off],
                     "默认 3.0 半径在原生子菜单中应勾选「标准（默认）」")
        // 通过原生 performAction 依次点击子项与外层项，确认内外层 tag 无冲突
        let nativeOffItem = nativeSubmenu.items[0]
        menuCoordinator.performAction(nativeOffItem)
        precondition(blurRadius == LyricsFocusBlurLevel.off.radius, "点击原生子菜单「关闭」应将半径设为 0")
        let nativeIntenseItem = nativeSubmenu.items[4]
        menuCoordinator.performAction(nativeIntenseItem)
        precondition(blurRadius == LyricsFocusBlurLevel.intense.radius, "点击原生子菜单「浓郁」应将半径设为 6.0")
        guard let nativeTranslationItem = nativeMenu.items.first(where: { $0.title == "显示译文" }) else {
            preconditionFailure("原生菜单应包含「显示译文」外层项")
        }
        menuCoordinator.performAction(nativeTranslationItem)
        precondition(!showTranslations, "子菜单 tag 分配不得覆盖或干扰外层菜单动作")

        let syncMenu = PlaybackMenu.Coordinator(PlaybackMenu(
            items: menuItems(for: panel, onSyncToAppleMusic: {}),
            accessibilityLabel: "歌词选项",
            help: ""
        )).buildMenu()
        guard let nativeSyncItem = syncMenu.items.first(where: {
            $0.accessibilityTitle() == "写入「音乐」自定义歌词"
        }) else {
            preconditionFailure("开启 onSyncToAppleMusic 时原生菜单应包含「写入「音乐」自定义歌词」项")
        }
        guard let syncAttributedTitle = nativeSyncItem.attributedTitle else {
            preconditionFailure("「写入「音乐」自定义歌词」菜单项应构建带问号图标附件的 attributedTitle")
        }
        var hasHelpAttachment = false
        syncAttributedTitle.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: syncAttributedTitle.length)
        ) { value, _, stop in
            if value is NSTextAttachment {
                hasHelpAttachment = true
                stop.pointee = true
            }
        }
        precondition(hasHelpAttachment, "attributedTitle 必须包含 NSTextAttachment 问号图标")
        precondition(
            nativeSyncItem.toolTip?.contains("覆盖") == true && nativeSyncItem.toolTip?.contains("无歌词") == true,
            "「写入「音乐」自定义歌词」菜单项 toolTip 应包含覆盖风险与无歌词推荐说明"
        )

        panel.setAutoScrollSuspended(true)
        let suspendedItems = menuItems(for: panel)
        guard let suspendedBlur = suspendedItems.first(where: { $0.title == "非当前歌词模糊" }) else {
            preconditionFailure("挂起状态菜单应包含「非当前歌词模糊」项")
        }
        precondition(!suspendedBlur.isEnabled && (suspendedBlur.submenu ?? []).allSatisfy { !$0.isEnabled },
                     "挂起时「非当前歌词模糊」父项与子项均应自动禁用")
        let suspendedNativeMenu = PlaybackMenu.Coordinator(PlaybackMenu(
            items: suspendedItems, accessibilityLabel: "歌词选项", help: ""
        )).buildMenu()
        precondition(suspendedNativeMenu.items.first(where: { $0.title == "非当前歌词模糊" })?.isEnabled == false,
                     "挂起时原生子菜单父项应处于禁用态")
        panel.setAutoScrollSuspended(false)
    }

    private static func checkPlaybackFocus() async throws {
        let document = LyricDocument(lines: [
            LyricLine(startMs: 0, text: "紙の舟が夕暮れを渡る", translations: ["zh-Hans": Translation(text: "纸船划过暮色。")],
                      pronunciation: LinePronunciation(style: .romaji, text: "Kami no fune ga yūgure o wataru", source: .manual())),
            LyricLine(startMs: 0, text: "窓に灯りがともる", translations: ["zh-Hans": Translation(text: "窗边亮起了灯。")]),
            LyricLine(startMs: 2_000, text: "小さな波が岸に着く", translations: ["zh-Hans": Translation(text: "小小的浪涌向岸边。")]),
            LyricLine(startMs: 4_000, text: "川の向こうに星が見える")
        ])
        let (window, view) = try await makeWindow(size: NSSize(width: 560, height: 620))
        defer { view.prepareForRemoval(); window.orderOut(nil) }
        let textView = view.textLayout.textView
        func show(focused: Bool, following: Bool = true, current: [Int] = [0, 1], reduceMotion: Bool = true) {
            view.configure(NativeLyricsScrollView(
                document: document, typography: .resolved(line: 30, translation: 15, width: view.frame.width),
                showTranslations: true, currentLineIds: Set(current.map { document.lines[$0].id }),
                request: nil, followsPlayback: following, reduceMotion: reduceMotion,
                onInteraction: {}, onDragStateChange: { _ in }, onTapLine: { _ in }, focusesPlayback: focused
            ))
            view.layoutSubtreeIfNeeded()
        }

        show(focused: false)
        let frames = view.textLayout.rows.map(\.interactionFrame)
        func rowPixels(_ index: Int) -> Data {
            let row = view.convert(frames[index], from: textView).intersection(view.bounds).integral
            return pixels(of: view, inside: row)
        }

        let sharpRows = (0..<3).map(rowPixels)
        show(focused: true)
        precondition(rowPixels(0) == sharpRows[0] && rowPixels(1) == sharpRows[1], "同时间组整组保持清晰")
        precondition(rowPixels(2) != sharpRows[2], "播放焦点必须改变非当前行的实际像素")
        try capture(view, name: "lyrics-playback-focus")

        textView.setSelectedRange(view.textLayout.rows[0].originalRange)
        precondition(rowPixels(2) == sharpRows[2], "选择文字时其他行恢复清晰")
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        precondition(rowPixels(2) != sharpRows[2], "取消选择后恢复播放焦点")

        view.textLayout.hover(lineId: document.lines[2].id)
        let hoveredPixels = rowPixels(2)
        show(focused: false)
        precondition(rowPixels(2) == hoveredPixels, "悬停行与清晰绘制像素一致")
        view.textLayout.hover(lineId: nil)
        precondition(rowPixels(2) == sharpRows[2], "暂停时清晰绘制所有行")
        show(focused: true, following: false)
        precondition(rowPixels(2) == sharpRows[2], "手动浏览时清晰绘制所有行")
        precondition(view.textLayout.rows.map(\.interactionFrame) == frames, "歌词焦点不改变排版和命中范围")
        print("PASS 播放焦点保留同时间组与悬停行的清晰度；暂停、划词、手动浏览可读且排版稳定")

        // 悬停单独覆盖，窗口下的实际鼠标位置不应影响换句像素采样。
        textView.onHoverLine = nil
        textView.clearInteraction()
        view.textLayout.hover(lineId: nil)
        func sharpness(_ index: Int) -> Double {
            let start = view.textLayout.rows[index].originalRange.location
            return view.textLayout.manager.focusedRanges?.first { $0.characters.location == start }?.sharpness ?? 0
        }
        func focusDiagnostic() -> String {
            let motions = view.textLayout.emphasisMotions.sorted { $0.key < $1.key }.map { index, motion in
                "\(index)=\(motion.sharpness.position)→\(motion.sharpness.target)"
            }
            return "focus=\(view.textLayout.focusesPlayback), visible=\(window.occlusionState.contains(.visible)), "
                + "link=\(view.hasActiveDisplayLink), running=\(view.textLayout.hasActiveEmphasis), motions=\(motions)"
        }

        show(focused: true, current: [2])
        let nextEndpoint = rowPixels(2)
        show(focused: true)
        let before = rowPixels(2)
        show(focused: true, current: [2], reduceMotion: false)
        precondition(rowPixels(2) == before && sharpness(0) == 1 && sharpness(1) == 1 && sharpness(2) == 0,
                     "换句应从上一帧开始，当前视觉及同时间组不能跳变")
        try await settle("自然推进时必须出现旧句柔化与新句清晰的中间帧", diagnostic: focusDiagnostic) {
            (0.15..<0.85).contains(sharpness(2)) && (0.15..<0.85).contains(sharpness(0))
        }
        let middle = rowPixels(2)
        precondition(middle != before && middle != nextEndpoint, "清晰度过渡必须实际绘制中间像素")
        try capture(view, name: "lyrics-focus-transition")

        let movingFocus = sharpness(2)
        let lastFocus = sharpness(0)
        let nextWhileMoving = rowPixels(3)
        show(focused: true, current: [3], reduceMotion: false)
        precondition(sharpness(2) == movingFocus && sharpness(0) == lastFocus && rowPixels(3) == nextWhileMoving,
                     "连续换句应接续正在绘制的清晰度")
        try await settle("快速推进后最后一句必须清晰，之前的句子全部柔化") {
            sharpness(3) == 1 && sharpness(2) == 0 && sharpness(0) == 0 && !view.hasActiveDisplayLink
        }

        show(focused: true, current: [0, 1], reduceMotion: false)
        precondition(sharpness(0) == 1 && sharpness(1) == 1 && sharpness(3) == 0, "回跳应直接应用最新的歌词焦点")
        show(focused: true, current: [2], reduceMotion: false)
        try await settle("切换减少动态效果前需要真实中间帧") { (0.15..<0.85).contains(sharpness(2)) }
        show(focused: true, current: [2])
        precondition(sharpness(0) == 0 && sharpness(2) == 1 && !view.hasActiveDisplayLink,
                     "打开减少动态效果应立即完成焦点动画")
        precondition(rowPixels(2) == nextEndpoint && view.textLayout.rows.map(\.interactionFrame) == frames,
                     "歌词动画完成后保持原生字形与行坐标")
        print("PASS 换句的真实清晰度中间帧、快速接续、回跳及减少动态效果")
        try await checkProgressiveDepthBlur()
    }

    private struct RowBlurSample {
        let png: Data
        let peakLuma: Double
        let normalizedEdgeContrast: Double
    }

    private static func sampleRowBlur(of view: NSView, inside rect: NSRect) -> RowBlurSample {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: rect) else {
            preconditionFailure("无法创建渐进景深采样位图")
        }
        view.cacheDisplay(in: rect, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]),
              let cgImage = bitmap.cgImage else {
            preconditionFailure("无法读取渐进景深采样图像")
        }
        let width = cgImage.width
        let height = cgImage.height
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            preconditionFailure("无法建立渐进景深灰度分析上下文")
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        var luma = [Double](repeating: 0, count: width * height)
        var peakLuma = 0.0
        var totalLuma = 0.0
        for idx in 0..<(width * height) {
            let base = idx * 4
            let value = 0.2126 * Double(rgba[base]) + 0.7152 * Double(rgba[base + 1]) + 0.0722 * Double(rgba[base + 2])
            luma[idx] = value
            if value > peakLuma { peakLuma = value }
            totalLuma += value
        }
        var edgeGradientSum = 0.0
        for y in 0..<height {
            let rowOffset = y * width
            for x in 0..<width {
                let current = luma[rowOffset + x]
                if x + 1 < width { edgeGradientSum += abs(luma[rowOffset + x + 1] - current) }
                if y + 1 < height { edgeGradientSum += abs(luma[rowOffset + width + x] - current) }
            }
        }
        return RowBlurSample(
            png: png,
            peakLuma: peakLuma,
            normalizedEdgeContrast: edgeGradientSum / max(1.0, totalLuma)
        )
    }

    private static func checkProgressiveDepthBlur() async throws {
        let identicalProbeLine = "紙の舟が静かな浅瀬を渡る Harbor Light 47"
        let document = LyricDocument(lines: [
            LyricLine(startMs: 0, text: "夕暮れの桟橋に小さな灯りがともる"),
            LyricLine(startMs: 2_000, text: identicalProbeLine),
            LyricLine(startMs: 4_000, text: identicalProbeLine),
            LyricLine(startMs: 6_000, text: identicalProbeLine),
            LyricLine(startMs: 8_000, text: "遠い水面にやわらかな風が吹く")
        ])
        let (window, view) = try await makeWindow(size: NSSize(width: 620, height: 720))
        defer { view.prepareForRemoval(); window.orderOut(nil) }
        let textView = view.textLayout.textView
        textView.onHoverLine = nil
        textView.clearInteraction()

        func show(focused: Bool, radius: CGFloat = 3.0, current: [Int] = [0], reduceMotion: Bool = true) {
            view.configure(NativeLyricsScrollView(
                document: document,
                typography: .resolved(line: 28, translation: 14, width: view.frame.width),
                showTranslations: false,
                currentLineIds: Set(current.map { document.lines[$0].id }),
                request: nil,
                followsPlayback: true,
                reduceMotion: reduceMotion,
                onInteraction: {},
                onDragStateChange: { _ in },
                onTapLine: { _ in },
                focusesPlayback: focused,
                focusBlurRadius: radius
            ))
            view.layoutSubtreeIfNeeded()
        }

        show(focused: false)
        let frames = view.textLayout.rows.map(\.interactionFrame)
        func rowCaptureRect(_ index: Int) -> NSRect {
            let expanded = frames[index].insetBy(dx: 0, dy: -8)
            let converted = view.convert(expanded, from: textView).integral
            precondition(view.bounds.contains(converted), "渐进景深夹具第 \(index) 行必须完整落在视口内")
            return converted
        }
        func sampleRow(_ index: Int) -> RowBlurSample {
            sampleRowBlur(of: view, inside: rowCaptureRect(index))
        }

        let sharpSamples = (0..<5).map(sampleRow)
        show(focused: true, radius: 3.0)
        let depthSamples = (0..<5).map(sampleRow)
        precondition(depthSamples[0].png == sharpSamples[0].png, "第 0 行（当前活跃行）必须与全清晰基准逐字节一致")
        precondition(
            depthSamples[1].png != sharpSamples[1].png
                && depthSamples[2].png != sharpSamples[2].png
                && depthSamples[3].png != sharpSamples[3].png,
            "开启播放焦点模糊后，distance=1/2/3 各行均应柔化"
        )
        precondition(
            Set([depthSamples[1].png, depthSamples[2].png, depthSamples[3].png]).count == 3,
            "distance=1（近邻）、distance=2（中景）、distance=3（远景）同文行像素必须彼此严格区分"
        )
        precondition(
            depthSamples[1].peakLuma > depthSamples[2].peakLuma
                && depthSamples[2].peakLuma > depthSamples[3].peakLuma,
            "同文行峰值亮度必须随距离 1 -> 2 -> 3 单调递减"
        )
        let peakRetention1 = depthSamples[1].peakLuma / sharpSamples[1].peakLuma
        let peakRetention2 = depthSamples[2].peakLuma / sharpSamples[2].peakLuma
        let peakRetention3 = depthSamples[3].peakLuma / sharpSamples[3].peakLuma
        precondition(
            peakRetention1 > peakRetention2 && peakRetention2 > peakRetention3,
            "扣除行透明度后的归一化峰值保持率也必须随距离 1 -> 2 -> 3 单调递减"
        )
        precondition(
            depthSamples[0].normalizedEdgeContrast > depthSamples[1].normalizedEdgeContrast
                && depthSamples[1].normalizedEdgeContrast > depthSamples[2].normalizedEdgeContrast
                && depthSamples[2].normalizedEdgeContrast > depthSamples[3].normalizedEdgeContrast,
            "透明度无关的归一化高频边缘对比度必须随距离 0 -> 1 -> 2 -> 3 单调递减：\(depthSamples.map(\.normalizedEdgeContrast))"
        )

        // distance == 1 处 0 / 0.5 / 1.5 / 3.0 / 5.0 仍须产出彼此严格区分的柔化像素
        var nearRadiusSamples: [Data] = []
        for radius: CGFloat in [0, 0.5, 1.5, 3.0, 5.0] {
            show(focused: true, radius: radius)
            precondition(sampleRow(0).png == sharpSamples[0].png, "半径 \(radius) 下当前行必须保持全清晰")
            let near = sampleRow(1).png
            if radius == 0 {
                precondition(near == sharpSamples[1].png, "blurRadius=0 时近邻行必须全清晰")
            } else {
                precondition(near != sharpSamples[1].png, "blurRadius=\(radius) 时近邻行柔化必须真实生效")
            }
            nearRadiusSamples.append(near)
        }
        precondition(Set(nearRadiusSamples).count == 5, "近邻行在 0 / 0.5 / 1.5 / 3.0 / 5.0 下必须产出 5 种不同柔化像素")

        // 换句连续过渡：0 -> 1 时各层景深平滑过渡，无首帧阶跃跳变
        func sharpness(_ index: Int) -> Double {
            let start = view.textLayout.rows[index].originalRange.location
            return view.textLayout.manager.focusedRanges?.first { $0.characters.location == start }?.sharpness ?? 0
        }
        func bandScale(_ index: Int) -> Double? {
            let start = view.textLayout.rows[index].originalRange.location
            return view.textLayout.manager.distanceBlurBands?.first { $0.characters.location == start }?.blurScale
        }
        show(focused: false, current: [1])
        let sharpRow1Active = sampleRow(1).png
        show(focused: true, radius: 3.0, current: [0], reduceMotion: true)
        let before1 = sampleRow(1).png
        let before2 = sampleRow(2).png
        let before3 = sampleRow(3).png
        show(focused: true, radius: 3.0, current: [1], reduceMotion: false)
        precondition(
            sampleRow(1).png == before1 && sampleRow(2).png == before2 && sampleRow(3).png == before3,
            "换句触发首帧不得发生模糊半径阶跃跳变"
        )
        try await settle("换句期间近邻与中远景模糊倍率应平滑连续过渡") {
            guard (0.15..<0.85).contains(sharpness(1)),
                  let scale2 = bandScale(2), let scale3 = bandScale(3) else { return false }
            return (0.73..<0.99).contains(scale2) && (1.01..<1.29).contains(scale3)
        }
        let midTransition2 = sampleRow(2).png
        precondition(midTransition2 != before2, "行距 2->1 过渡帧必须绘制平滑中间景深像素")
        try await settle("换句完成后景深动画必须收敛并停帧") {
            sharpness(1) == 1 && !view.hasActiveDisplayLink
        }
        precondition(sampleRow(1).png == sharpRow1Active, "新当前行收敛后必须与全清晰原生字形逐字节一致")
        print("PASS 按行距渐进景深模糊（0 / 1 / 2 / 3+ 单调对比度递减、近邻5档区分与换句无跳变过渡）")
    }

    private static func checkContinuousMotion() async throws {
        let starts: [Int64] = [0, 180, 360, 680] + (4..<12).map { Int64($0) * 2_000 }
        let document = LyricDocument(lines: starts.enumerated().map { index, start in
            LyricLine(startMs: start, text: "Paper boats follow the evening light \(index).",
                      translations: ["zh-Hans": Translation(text: "纸船沿着晚霞向前，原创第 \(index) 句。")])
        })
        let (window, view) = try await makeWindow()
        defer { view.prepareForRemoval(); window.orderOut(nil) }
        view.textLayout.textView.onHoverLine = nil
        var unexpectedManual = 0
        func show(_ index: Int, reduceMotion: Bool = false, request: LyricsPanelModel.ScrollAnchorRequest? = nil) {
            view.configure(NativeLyricsScrollView(
                document: document, typography: .resolved(line: 30, translation: 15, width: view.frame.width),
                showTranslations: true, currentLineIds: [document.lines[index].id],
                request: request ?? .init(requestId: UUID(), lineId: document.lines[index].id),
                followsPlayback: true, reduceMotion: reduceMotion,
                onInteraction: { unexpectedManual += 1 }, onDragStateChange: { _ in }, onTapLine: { _ in },
                focusesPlayback: true
            ))
            view.layoutSubtreeIfNeeded()
        }
        show(0)
        try await Task.sleep(for: .milliseconds(250))
        let initialFrames = view.textLayout.rows.map(\.frame)
        let initialPixels = pixels(of: view)
        try capture(view, name: "lyrics-current")
        let firstDistance = view.textLayout.rows[2].frame.minY
        show(2) // 一次 400 ms 播放样本从首句跨过 180 ms 的短句。
        precondition(view.textLayout.activeIds == [document.lines[2].id]
                     && renderedFocus(view, row: 0).sharpness == 1 && renderedFocus(view, row: 2).sharpness == 0,
                     "近距离跨短句仍从上一帧交接，活动身份直接使用真实样本")
        view.advanceMotion(by: 0.25)
        precondition(view.contentView.bounds.minY <= firstDistance * 0.04
                     && renderedFocus(view, row: 2).sharpness == 0,
                     "首帧延迟也必须轻起步，下一句仍等视口靠近后再清晰")
        try await settle("屏幕刷新应产生真实滚动中间帧") {
            view.contentView.bounds.minY > 2 && view.isScrollAnimating
        }
        let before = try await sampleOffsets(view, count: 8)
        precondition(before.last! - before.first! > 1, "普通换行必须跨多帧移动")
        precondition(initialPixels != pixels(of: view), "实际绘制结果应随歌词移动变化")
        let interruptedAt = view.contentView.bounds.minY
        let beforeRetarget = renderedFocus(view, row: 2)
        show(3)
        precondition(abs(view.contentView.bounds.minY - interruptedAt) < 1 && renderedFocus(view, row: 2) == beforeRetarget,
                     "新目标应从当前位移、亮度和清晰度接续")
        precondition(renderedFocus(view, row: 1).sharpness == 0, "被跨过的短句不会伪造为当前句")
        let after = try await sampleOffsets(view, count: 8)
        let previousTravel = before.last! - before.first!
        precondition(after.last! - after.first! > previousTravel * 0.2,
                     "同方向新目标不能让正在移动的歌词突然停下重新起步")
        let target = view.textLayout.rows[3].frame.minY
        var remainder = after
        while view.isScrollAnimating, remainder.count < 200 {
            try await Task.sleep(for: .milliseconds(8))
            remainder.append(view.contentView.bounds.minY)
        }
        assertForward(before, target: target)
        assertForward(remainder, target: target)
        assertBackingGrid(before + remainder, in: window)
        precondition(!view.isScrollAnimating && abs(view.contentView.bounds.minY - target) < 1,
                     "连续换行必须准确停在最新目标")
        precondition(initialFrames == view.textLayout.rows.map(\.frame), "高亮及动画不能改变歌词排版")
        let inFlightRequest = LyricsPanelModel.ScrollAnchorRequest(requestId: UUID(), lineId: document.lines[4].id)
        show(4, request: inFlightRequest)
        try await settle("减少动态效果切换检查需要真实的滚动中间帧") {
            let offset = view.contentView.bounds.minY
            return view.isScrollAnimating && offset > target + 1 && offset < view.textLayout.rows[4].frame.minY - 1
        }
        // 设置变化不会生成新的播放定位请求；必须沿用 requestId 才能覆盖中途切换的真实路径。
        show(4, reduceMotion: true, request: inFlightRequest)
        precondition(!view.isScrollAnimating && abs(view.contentView.bounds.minY - view.textLayout.rows[4].frame.minY) < 1,
                     "滚动中打开减少动态效果，即使请求不变也必须立即定位，不能停在中间")
        show(11)
        try await settle("远距离 seek 应经过真实淡出中间态") { view.documentView!.alphaValue < 0.95 }
        show(9)
        try await settle("远距落位后必须有真实淡入中间帧") {
            view.jump?.positioned == true && view.canvas.alphaValue > 0.05 && view.canvas.alphaValue < 0.85
        }
        let fadingAlpha = view.canvas.alphaValue
        show(9)
        precondition(abs(view.canvas.alphaValue - fadingAlpha) < 0.01 && view.isScrollAnimating,
                     "淡入中重发同目标请求必须接续，不能突然变为全亮")
        show(10)
        precondition(abs(view.canvas.alphaValue - fadingAlpha) < 0.01 && view.jump != nil,
                     "淡入中进入相邻组时须保持亮度接续，同时自然移动")
        try await settle("淡出中改变目标后应抵达最新歌词") {
            !view.isScrollAnimating && abs(view.contentView.bounds.minY - view.textLayout.rows[10].frame.minY) < 1
        }
        precondition(view.documentView!.alphaValue == 1, "新目标完成后必须恢复正文透明度")
        precondition(unexpectedManual == 0, "程序动画不能误触发手动阅读")
        show(0)
        try await settle("手动取消检查需要正在淡出的正文") { view.documentView!.alphaValue < 0.95 }
        // 与已有辅助功能滚动检查相同：真实移动 clip，经过用户浏览检测路径取消自动定位。
        view.contentView.scroll(to: NSPoint(x: 0, y: view.contentView.bounds.minY + 24))
        let manualOffset = view.contentView.bounds.minY
        try await Task.sleep(for: .milliseconds(120))
        precondition(unexpectedManual == 1 && !view.isScrollAnimating && view.documentView!.alphaValue == 1
                     && abs(view.contentView.bounds.minY - manualOffset) < 0.01,
                     "手动阅读应取消远距定位并恢复透明度，旧目标不能再次滚回")
        // 手动取消后的坐标取决于落位时机；先固定起点，再建立独立的远距过渡。
        show(0, reduceMotion: true)
        show(11)
        try await settle("卸载检查需要一个正在运行且正文淡出的动画") {
            view.hasActiveDisplayLink && view.isScrollAnimating && view.canvas.alphaValue < 0.95
        }
        view.prepareForRemoval()
        let removedOffset = view.contentView.bounds.minY
        try await Task.sleep(for: .milliseconds(120))
        precondition(!view.hasActiveDisplayLink && !view.isScrollAnimating
                     && abs(view.contentView.bounds.minY - removedOffset) < 0.01,
                     "卸载必须停止显示刷新，旧动画不得回写")
        precondition(view.documentView?.alphaValue == 1 && view.textLayout.textView.alphaValue == 1,
                     "卸载中断过渡后必须恢复正文透明度")
        print("PASS 歌词实际绘制中间帧、同向接续、终点无回弹、固定排版、减少动态效果与卸载清理")
    }

    private struct RenderedFocus: Equatable {
        let sharpness: Double
        let brightness: CGFloat
    }

    private static func renderedFocus(_ view: LyricsScrollView, row: Int) -> RenderedFocus {
        let layout = view.textLayout
        let start = layout.rows[row].originalRange.location
        let sharpness = layout.manager.focusedRanges?.first { $0.characters.location == start }?.sharpness ?? 0
        let color = layout.manager.temporaryAttribute(.foregroundColor, atCharacterIndex: start, effectiveRange: nil)
            ?? layout.storage.attribute(.foregroundColor, at: start, effectiveRange: nil)
        return RenderedFocus(sharpness: sharpness, brightness: (color as? NSColor)?.alphaComponent ?? 0)
    }

    private struct MotionSamples {
        var offsets: [CGFloat] = []
        var focus: [(offset: CGFloat, display: RenderedFocus)] = []
        var minimumAlpha: CGFloat = 1
        var duration: TimeInterval = 0
        var maximumStep: CGFloat {
            zip(offsets, offsets.dropFirst()).map { abs($1 - $0) }.max() ?? 0
        }
    }

    private static func collectMotion(_ view: LyricsScrollView, following row: Int? = nil) async throws -> MotionSamples {
        let started = ProcessInfo.processInfo.systemUptime
        var sample = MotionSamples(offsets: [view.contentView.bounds.minY])
        if let row { sample.focus.append((view.contentView.bounds.minY, renderedFocus(view, row: row))) }
        while view.isScrollAnimating && ProcessInfo.processInfo.systemUptime - started < 2.5 {
            try await Task.sleep(for: .milliseconds(5))
            let offset = view.contentView.bounds.minY
            sample.offsets.append(offset)
            if let row { sample.focus.append((offset, renderedFocus(view, row: row))) }
            sample.minimumAlpha = min(sample.minimumAlpha, view.canvas.alphaValue)
        }
        sample.duration = ProcessInfo.processInfo.systemUptime - started
        precondition(!view.isScrollAnimating, "普通歌词推进必须及时收敛")
        return sample
    }

    private static func checkNarrowLongMotion() async throws {
        let document = LyricDocument(lines: [
            LyricLine(startMs: 0, text: "Fold a paper boat."),
            LyricLine(startMs: 2_000,
                      text: "Beside the quiet river, we fold another paper boat and let the evening breeze carry a little lantern beneath the open bridge, past the garden, and toward the soft light on the far bank.",
                      translations: ["zh-Hans": Translation(text: "原创长句：我们折好纸船，沿着河边放下小灯，看它经过花园和小桥，慢慢驶向远处的灯光。")]),
            LyricLine(startMs: 4_000, text: ""),
            LyricLine(startMs: 4_250, text: ""),
            LyricLine(startMs: 4_500, text: ""),
            LyricLine(startMs: 4_750, text: ""),
            LyricLine(startMs: 5_000, text: ""),
            LyricLine(startMs: 5_250, text: ""),
            LyricLine(startMs: 6_000, text: "A small light waits."),
            LyricLine(startMs: 6_000, text: "Two paper boats drift together."),
            LyricLine(startMs: 8_000, text: "The garden falls asleep."),
            LyricLine(startMs: 10_000, text: "We watch the water turn."),
            LyricLine(startMs: 12_000, text: "A soft breeze follows."),
            LyricLine(startMs: 14_000, text: "Our last lantern rests.")
        ])
        let (window, view) = try await makeWindow(size: NSSize(width: 230, height: 360))
        defer { view.prepareForRemoval(); window.orderOut(nil) }
        view.textLayout.textView.onHoverLine = nil
        func show(_ index: Int) {
            let current = document.lines.filter { $0.startMs == document.lines[index].startMs }
            view.configure(NativeLyricsScrollView(
                document: document, typography: .resolved(line: 30, translation: 15, width: view.frame.width),
                showTranslations: true, currentLineIds: Set(current.map(\.id)),
                request: .init(requestId: UUID(), lineId: document.lines[index].id),
                followsPlayback: true, reduceMotion: false,
                onInteraction: {}, onDragStateChange: { _ in }, onTapLine: { _ in }, focusesPlayback: true
            ))
            view.layoutSubtreeIfNeeded()
        }
        show(0)
        try await Task.sleep(for: .milliseconds(250))
        let frames = view.textLayout.rows.map(\.frame)
        show(1)
        let short = try await collectMotion(view, following: 1)
        let shortTarget = view.textLayout.rows[1].frame.minY
        assertForward(short.offsets, target: shortTarget)
        precondition(short.minimumAlpha == 1 && short.maximumStep < shortTarget * 0.3,
                     "短句应连续跨帧平移，不能淡出或单帧跳跃")
        checkFocusAlignment(short, startingAt: 0, distance: shortTarget)
        show(8)
        let long = try await collectMotion(view, following: 8)
        let longTarget = view.textLayout.rows[2].frame.minY
        let longDistance = longTarget - shortTarget
        precondition(longDistance > view.contentSize.height * LyricsMotionStyle.jumpViewportFraction,
                     "窄栏夹具必须覆盖超出远跳距离门槛的相邻长句")
        assertForward(long.offsets, target: longTarget)
        assertBackingGrid(short.offsets, in: window)
        assertBackingGrid(long.offsets, in: window)
        precondition(long.minimumAlpha == 1 && long.maximumStep < longDistance * 0.3,
                     "窄栏长句正常推进也必须连续平移，不能误作远seek让整栏闪淡")
        checkFocusAlignment(long, startingAt: shortTarget, distance: longDistance)
        precondition(long.duration < 1.7 && long.duration > short.duration,
                     "长句应适度放缓且及时停稳，不能留下过长拖尾")
        let resumedDistance = view.textLayout.rows[8].frame.minY - longTarget
        precondition(resumedDistance == 0 && view.textLayout.rows[2..<8].allSatisfy { $0.frame.height == 0 },
                     "合并的两秒短空白必须全部收起，不能继续撑出大块等待留白")
        for index in [9, 10] {
            show(index)
            let normal = try await collectMotion(view)
            precondition(normal.minimumAlpha == 1, "合并多个明确空白后的实词及同时间组接续不能触发整栏淡出")
        }
        precondition(frames == view.textLayout.rows.map(\.frame), "相邻长句推进不能重排文本")
        print("歌词真实采样：短句 \(Int(short.duration * 1_000)) ms、最大步进 \(Int(short.maximumStep.rounded())) pt；"
              + "窄栏长句 \(Int(long.duration * 1_000)) ms、最大步进 \(Int(long.maximumStep.rounded())) pt")
        print("PASS 窄栏双语长句、明确空白、同时间组、连续相邻推进保持可见且及时停稳")
    }

    private static func checkFocusAlignment(_ motion: MotionSamples, startingAt start: CGFloat, distance: CGFloat) {
        let frames = motion.focus.map { (travel: ($0.offset - start) / distance, display: $0.display) }
        let early = frames.last { (0.06...0.21).contains($0.travel) }
        let middle = frames.first { (0.46...0.72).contains($0.travel) }
        let late = frames.first { $0.travel >= 0.94 }
        guard let early, let middle, let late else { preconditionFailure("位移比例采样必须覆盖起步、交接和停稳") }
        precondition(early.display == frames.first?.display && early.display.sharpness == 0,
                     "视口移开初段应保持原来的文字亮度和清晰度")
        precondition((0.1...0.9).contains(middle.display.sharpness) && early.display.brightness < middle.display.brightness
                     && middle.display.brightness < late.display.brightness,
                     "视口靠近新句时，文字亮度和清晰度都应在中间状态")
        precondition(late.display.sharpness == 1 && late.display.brightness == 1,
                     "新句到阅读锚点附近才完整清晰且高亮")
    }

    private static func assertBackingGrid(_ offsets: [CGFloat], in window: NSWindow) {
        let scale = window.backingScaleFactor
        precondition(offsets.allSatisfy { ($0 * scale).rounded() == $0 * scale }, "自动滚动应逐个设备像素同步移动整组歌词")
        precondition(zip(offsets, offsets.dropFirst()).allSatisfy { $1 >= $0 }, "自动前进停稳时不能有半像素回摆")
    }

    private static func checkScrollerPresentation() async throws {
        let document = LyricDocument(lines: (0..<15).map { index in
            LyricLine(startMs: Int64(index) * 1_000, text: "An original paper boat carries a lantern \(index).")
        })
        let (window, view) = try await makeWindow(size: NSSize(width: 300, height: 400))
        defer { view.prepareForRemoval(); window.orderOut(nil) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shin-scroller-check-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLyricsStore(path: directory.appendingPathComponent("lyrics.sqlite").path)
        let binding = SongBinding(persistentID: "00000000B0000001", lyricDocumentId: document.id)
        try await store.save(document: document, binding: binding)
        let panel = LyricsPanelModel(store: store)
        await panel.refresh(trackKey: binding.trackKey, trackEpoch: 1)
        let area = UUID()
        panel.lyricsAreaAppeared(area)
        defer { panel.lyricsAreaDisappeared(area) }
        view.catcher.onInteraction = { [weak view] in
            view?.beginUserInteraction()
            panel.enterManualBrowsing()
        }
        view.catcher.onDragStateChange = { [weak view] active in
            if active { view?.beginUserInteraction() }
            panel.setManualInteractionActive(active, in: area)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        try await settle("原生滚动条测试窗口应取得键盘焦点") { window.isKeyWindow }
        func show(_ index: Int) {
            view.configure(NativeLyricsScrollView(
                document: document, typography: .resolved(line: 30, translation: 15, width: 300),
                showTranslations: false, currentLineIds: [document.lines[index].id],
                request: .init(requestId: UUID(), lineId: document.lines[index].id),
                followsPlayback: panel.browseMode == .follow, reduceMotion: false,
                onInteraction: { panel.enterManualBrowsing() },
                onDragStateChange: { panel.setManualInteractionActive($0, in: area) }, onTapLine: { _ in }
            ))
            view.layoutSubtreeIfNeeded()
        }
        show(0)
        try await Task.sleep(for: .milliseconds(250))
        let scroller = view.lyricsScroller
        let quietPixels = pixels(of: scroller)
        let originalSize = view.contentSize
        let originalScroller = view.verticalScroller
        for index in 1...3 {
            show(index)
            var changedFrameCount = 0
            let initialOffset = view.contentView.bounds.minY
            let started = ProcessInfo.processInfo.systemUptime
            while view.isScrollAnimating && ProcessInfo.processInfo.systemUptime - started < 2.5 {
                try await Task.sleep(for: .milliseconds(12))
                if view.contentView.bounds.minY != initialOffset { changedFrameCount += 1 }
                precondition(pixels(of: scroller) == quietPixels,
                             "自动歌词滚动的实际叠加条绘制必须稳定，不能每次换句闪现")
            }
            precondition(!view.isScrollAnimating, "滚动条多帧检查超时：显示刷新未在2.5秒内完成歌词运动")
            precondition(changedFrameCount > 5, "滚动条检查必须覆盖实际歌词运动中间帧")
        }
        precondition(view.verticalScroller === originalScroller && view.scrollerStyle == .overlay
                     && view.contentSize == originalSize && scroller.doubleValue > 0,
                     "跟随时必须保留原生条及准确几何，不能切换条样式或挤动视口")
        try await checkScrollerGestures(view: view, window: window, panel: panel, quietPixels: quietPixels, show: show)
        print("PASS 原生滚动条真实多帧绘制稳定、悬停退出、原生拖动、跟随恢复与卸载")
    }

    private static func checkScrollerGestures(
        view: LyricsScrollView, window: NSWindow, panel: LyricsPanelModel, quietPixels: Data, show: (Int) -> Void
    ) async throws {
        let scroller = view.lyricsScroller
        let point = scroller.convert(NSPoint(x: scroller.bounds.midX, y: scroller.bounds.midY), to: nil)
        func pointerEvent(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.enterExitEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                  trackingNumber: 0, userData: nil)!
        }
        scroller.mouseEntered(with: pointerEvent(.mouseEntered))
        try await settle("鼠标进入滚动条区域必须绘制可用的原生条") { pixels(of: scroller) != quietPixels }
        precondition(view.hitTest(view.convert(point, from: nil)) === scroller,
                     "可见原生条必须保留真实命中，不能被歌词或透明覆盖层拦截")
        scroller.mouseExited(with: pointerEvent(.mouseExited))
        try await settle("跟随时鼠标离开条区域应恢复稳定隐去") { pixels(of: scroller) == quietPixels }
        scroller.mouseEntered(with: pointerEvent(.mouseEntered))
        try await settle("原生拖动前滚动条应再次显示") { pixels(of: scroller) != quietPixels }
        let beforeDrag = view.contentView.bounds.minY
        try await dragScroller(view: view, window: window)
        precondition(abs(view.contentView.bounds.minY - beforeDrag) > 10 && panel.browseMode == .manual,
                     "真实滚动条按下/拖动/松手必须移动视口并进入面板手动浏览")
        scroller.mouseExited(with: pointerEvent(.mouseExited))
        show(3)
        try await settle("手动浏览必须恢复原生滚动条实际绘制") { pixels(of: scroller) != quietPixels }
        let manualOffset = view.contentView.bounds.minY
        try await Task.sleep(for: .milliseconds(80))
        precondition(panel.browseMode == .manual && abs(view.contentView.bounds.minY - manualOffset) < 0.01,
                     "松手后的手动浏览期间不能抢回歌词位置")
        panel.resumeFollowing()
        show(4)
        let resumed = try await collectMotion(view)
        precondition(resumed.minimumAlpha == 1 && pixels(of: scroller) == quietPixels,
                     "恢复跟随后条绘制再次稳定，歌词继续自然平移")
        scroller.mouseEntered(with: pointerEvent(.mouseEntered))
        try await settle("卸载检查前鼠标悬停应再次显示原生条") { pixels(of: scroller) != quietPixels }
        view.prepareForRemoval()
        precondition(pixels(of: scroller) == quietPixels, "卸载必须清除未收到mouseExited的条悬停状态")
    }

    private static func dragScroller(view: LyricsScrollView, window: NSWindow) async throws {
        let scroller = view.lyricsScroller
        let knob = scroller.rect(for: .knob)
        precondition(knob.width > 0 && knob.height > 0, "原生滚动条拖动须命中真实旋钮")
        let start = NSPoint(x: knob.midX, y: knob.midY)
        let end = NSPoint(x: start.x, y: start.y + (start.y + 60 < scroller.bounds.maxY ? 60 : -60))
        let event: @MainActor @Sendable (NSEvent.EventType, NSPoint) -> NSEvent = { type, point in
            let value = NSEvent.mouseEvent(with: type, location: scroller.convert(point, to: nil), modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            precondition(value.window === window, "滚动条鼠标事件只能属于测试窗口")
            return value
        }
        let dragging = Timer(timeInterval: 0.03, repeats: false) { _ in
            MainActor.assumeIsolated { NSApplication.shared.postEvent(event(.leftMouseDragged, end), atStart: false) }
        }
        let release = Timer(timeInterval: 0.07, repeats: false) { _ in
            MainActor.assumeIsolated { NSApplication.shared.postEvent(event(.leftMouseUp, end), atStart: false) }
        }
        for timer in [dragging, release] {
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .eventTracking)
        }
        defer { dragging.invalidate(); release.invalidate() }
        NSApplication.shared.postEvent(event(.leftMouseDown, start), atStart: false)
        try await Task.sleep(for: .milliseconds(140))
    }

    private static func checkVisibilityResume() async throws {
        let document = LyricDocument(lines: (0..<6).map { index in
            LyricLine(startMs: Int64(index) * 2_000, text: "An original lantern rests beside a paper boat \(index).")
        })
        let (window, view) = try await makeWindow()
        defer { view.prepareForRemoval(); window.orderOut(nil) }
        func show(_ index: Int) {
            view.configure(NativeLyricsScrollView(
                document: document, typography: .resolved(line: 30, translation: 15, width: view.frame.width),
                showTranslations: false, currentLineIds: [document.lines[index].id],
                request: .init(requestId: UUID(), lineId: document.lines[index].id),
                followsPlayback: true, reduceMotion: false,
                onInteraction: {}, onDragStateChange: { _ in }, onTapLine: { _ in }
            ))
            view.layoutSubtreeIfNeeded()
        }
        show(0)
        try await Task.sleep(for: .milliseconds(250))
        window.orderOut(nil)
        try await settle("隐藏歌词窗口应停止显示刷新") {
            !window.isVisible && !window.occlusionState.contains(.visible) && !view.hasActiveDisplayLink
        }
        show(1)
        precondition(view.scrollMotion != nil && !view.hasActiveDisplayLink,
                     "隐藏夹具必须覆盖已排队但尚未启动的相邻歌词运动")
        let target = view.textLayout.rows[1].frame.minY
        var offsets = [view.contentView.bounds.minY]
        let observer = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: view.contentView, queue: nil
        ) { _ in
            MainActor.assumeIsolated { offsets.append(view.contentView.bounds.minY) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        window.orderFrontRegardless()
        try await settle("窗口恢复可见后应准确定位最新组并结束排队位移", attempts: 500, diagnostic: {
            "offset=\(view.contentView.bounds.minY) target=\(target) animating=\(view.isScrollAnimating)"
                + " motion=\(String(describing: view.scrollMotion)) jump=\(String(describing: view.jump))"
                + " displayLink=\(view.hasActiveDisplayLink) visible=\(window.isVisible)"
                + " unoccluded=\(window.occlusionState.contains(.visible))"
                + " latestRequest=\(view.configuration?.request?.lineId == document.lines[1].id)"
        }) {
            window.occlusionState.contains(.visible) && !view.isScrollAnimating
                && abs(view.contentView.bounds.minY - target) < 1
        }
        try await Task.sleep(for: .milliseconds(100))
        assertForward(offsets, target: target)
        precondition(abs(view.contentView.bounds.minY - target) < 1 && view.canvas.alphaValue == 1,
                     "恢复显示后旧motion不能回写旧位置，也不能留下透明正文")
        print("PASS 真实窗口隐藏时切换目标、恢复定位无回退、正文透明度及显示刷新清理")
    }

    private static func checkWaitingPresentation() async throws {
        let document = LyricDocument(lines: [
            LyricLine(startMs: 4_000, text: "A paper boat carries a little lantern.",
                      translations: ["zh-Hans": Translation(text: "一只纸船载着小灯，慢慢驶向浅湾。")]),
            LyricLine(startMs: 8_000, text: ""),
            LyricLine(startMs: 12_000,
                      text: "Along the quiet river, we fold another paper boat and let the evening breeze carry our little lantern toward the open bridge.",
                      translations: ["zh-Hans": Translation(text: "安静的河边，我们再折一只纸船，让晚风把小灯送往桥下；这是一段用于检查换行和双语排版的原创文字。")])
        ])
        let (window, view) = try await makeWindow()
        defer { view.prepareForRemoval(); window.orderOut(nil) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("shin-lyrics-motion-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try GRDBLyricsStore(path: directory.appendingPathComponent("lyrics.sqlite").path)
        let binding = SongBinding(persistentID: "ABC90101", lyricDocumentId: document.id)
        try await store.save(document: document, binding: binding)
        let panel = LyricsPanelModel(store: store)
        let coordinator = PlaybackLyricsCoordinator(onDisplayChange: { _ in })
        var snapshot = PlaybackSnapshot(trackEpoch: 1, title: "原创等待测试", positionMs: 500, durationMs: 24_000,
                                        status: .playing, seq: 1, sessionEpoch: 1, trackRef: binding.trackKey)
        coordinator.update(snapshot: snapshot)
        panel.attach(coordinator: coordinator)
        await panel.refresh(trackKey: binding.trackKey, trackEpoch: 1)
        panel.apply(display: coordinator.currentDisplay())
        let introRequest = panel.scrollRequest
        var position: Int64 = 500
        let intro = LyricsWaitingInterval(startMs: 0, endMs: 4_000, nextLineId: document.lines[0].id, anchorLineId: nil)
        let interlude = LyricsWaitingInterval(startMs: 8_000, endMs: 12_000,
                                             nextLineId: document.lines[2].id, anchorLineId: document.lines[1].id)
        func show(waiting: LyricsWaitingInterval?, current: Int? = nil, playing: Bool = true,
                  reduceMotion: Bool = false, request: LyricsPanelModel.ScrollAnchorRequest? = nil) {
            let anchor = waiting?.anchorLineId ?? waiting?.nextLineId ?? document.lines[current ?? 0].id
            view.configure(NativeLyricsScrollView(
                document: document, typography: .resolved(line: 30, translation: 15, width: view.frame.width),
                showTranslations: true, currentLineIds: Set(current.map { [document.lines[$0].id] } ?? []),
                request: request ?? .init(requestId: UUID(), lineId: anchor), followsPlayback: true, reduceMotion: reduceMotion,
                onInteraction: {}, onDragStateChange: { _ in }, onTapLine: { _ in },
                waitingInterval: waiting, waitingPosition: { position }, waitingIsPlaying: playing
            ))
            view.layoutSubtreeIfNeeded()
        }
        precondition(panel.syncDisplay.waitingInterval == intro && introRequest?.lineId == document.lines[0].id,
                     "真实面板前奏请求应指向首句，并携带等待区间")
        show(waiting: panel.syncDisplay.waitingInterval, request: introRequest)
        try await settle("前奏等待区间必须显示圆点") { !view.waitingIndicator.isHidden && view.waitingIndicator.progress != nil }
        let viewport = view.contentSize
        let documentSize = view.documentView!.frame.size
        let rowFrames = view.textLayout.rows.map(\.frame)
        let firstProgress = view.waitingIndicator.progress!
        let firstPixels = pixels(of: view.waitingIndicator)
        position = 2_000
        try await settle("圆点进度必须随播放位置推进") { (view.waitingIndicator.progress ?? 0) > firstProgress }
        precondition(firstPixels != pixels(of: view.waitingIndicator), "播放推进应改变圆点实际绘制")
        try capture(view, name: "lyrics-waiting")
        show(waiting: intro, playing: false)
        try await settle("暂停像素比较前等待入场过渡完成") { !view.isScrollAnimating && view.documentView!.alphaValue == 1 }
        let pausedProgress = view.waitingIndicator.progress
        let pausedPixels = pixels(of: view.waitingIndicator)
        try await Task.sleep(for: .milliseconds(180))
        precondition(view.waitingIndicator.progress == pausedProgress && pixels(of: view.waitingIndicator) == pausedPixels,
                     "暂停时圆点必须停在当前位置，不能继续呼吸或倒计时")
        show(waiting: intro, reduceMotion: true)
        try await Task.sleep(for: .milliseconds(40))
        precondition(!view.hasActiveDisplayLink, "减少动态效果时等待指示不能保留连续动画刷新")
        position = 4_000
        snapshot.positionMs = position
        snapshot.seq += 1
        coordinator.update(snapshot: snapshot)
        panel.apply(display: coordinator.currentDisplay())
        precondition(panel.scrollRequest?.lineId == introRequest?.lineId
                     && panel.scrollRequest?.requestId != introRequest?.requestId,
                     "前奏到首句即使 lineId 相同，也必须发出新的定位请求")
        show(waiting: panel.syncDisplay.waitingInterval, current: 0, reduceMotion: true, request: panel.scrollRequest)
        precondition(view.waitingIndicator.isHidden, "首句开始后必须隐藏前奏圆点")
        precondition(abs(view.contentView.bounds.minY - view.textLayout.rows[0].frame.minY) < 1,
                     "首句应从前奏槽移动到当前歌词锚点")
        precondition(view.contentSize == viewport && view.documentView!.frame.size == documentSize
                     && view.textLayout.rows.map(\.frame) == rowFrames,
                     "前奏圆点退出不能改变视口高度或歌词坐标")
        position = 9_000
        show(waiting: interlude, reduceMotion: true)
        precondition(!view.waitingIndicator.isHidden, "明确时间戳空白必须在间奏显示圆点")
        let dotFrame = view.waitingIndicator.convert(view.waitingIndicator.bounds, to: view.textLayout.textView)
        precondition(dotFrame.intersects(view.textLayout.rows[1].interactionFrame.insetBy(dx: -2, dy: -2)),
                     "间奏圆点应落在原空白行位置")
        position = 12_000
        show(waiting: nil, current: 2, reduceMotion: true)
        precondition(view.waitingIndicator.isHidden && view.contentSize == viewport
                     && view.documentView!.frame.size == documentSize && view.textLayout.rows.map(\.frame) == rowFrames,
                     "间奏结束接续双语长句不能重新排版或改变视口")
        try capture(view, name: "lyrics-bilingual-long-line")
        let shortWait = LyricsWaitingInterval(startMs: 11_000, endMs: 12_000,
                                             nextLineId: document.lines[2].id, anchorLineId: document.lines[1].id)
        position = 11_500
        panel.apply(display: PlaybackLyricsDisplay(content: .cleared(startMs: 11_000), userDelayMs: 0, waitingInterval: shortWait))
        precondition(panel.scrollRequest == nil, "短清屏必须清掉旧跟随请求，不能滚向已收起的空白")
        show(waiting: shortWait, reduceMotion: true)
        precondition(view.waitingIndicator.isHidden && view.textLayout.rows.map(\.frame) == rowFrames,
                     "短等待隐藏圆点且不随播放状态重排原文")
        position = 500
        show(waiting: intro)
        try await settle("等待指示应恢复显示刷新") { view.waitingNeedsFrames && view.hasActiveDisplayLink }
        view.prepareForRemoval()
        precondition(!view.hasActiveDisplayLink, "卸载等待歌词视图后必须停止显示刷新")
        print("PASS 前奏及明确空白圆点、真实进度绘制、暂停冻结、稳定视口、双语长句接续与等待卸载")
    }
}
