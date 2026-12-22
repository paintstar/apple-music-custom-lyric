import AppKit
import ShinLyricsEngine

/// `KaraokeSweepGeometry` 的帧计划构建：一维扫词轴、词段排序、字形片拆分、覆盖判定与强调字符缩放。
@MainActor
extension KaraokeSweepGeometry {
    struct LineAxis {
        let minX: [CGFloat]
        let offsets: [CGFloat]
    }

    struct WordState {
        let range: NSRange
        let word: LyricsWordProgress
        let liftY: CGFloat
        let intensity: CGFloat
        let progress: Double
    }

    struct Segment {
        let characterRange: NSRange
        let wordIndex: Int?
    }

    struct SweepFront {
        let x: CGFloat
        let feather: CGFloat
    }

    struct IndexedWord {
        let order: Int
        let word: LyricsWordProgress
        let range: NSRange
    }

    static func lineAxis(for lines: [KaraokePhysicalLine], context: KaraokeWaveContext) -> LineAxis {
        var minX: [CGFloat] = []
        var offsets: [CGFloat] = []
        var cumulative: CGFloat = 0
        for line in lines {
            let rect = context.layoutManager.boundingRect(forGlyphRange: line.glyphRange, in: context.textContainer)
            minX.append(rect.minX)
            offsets.append(cumulative)
            cumulative += max(0, rect.width)
        }
        return LineAxis(minX: minX, offsets: offsets)
    }

    /// 按文本顺序排列并裁去重叠的词段（每个字符至多归属一个词）。
    static func orderedWords(
        _ wordProgresses: [LyricsWordProgress],
        baseRange: NSRange
    ) -> [(word: LyricsWordProgress, range: NSRange)] {
        let indexed = wordProgresses.enumerated().compactMap { order, word -> IndexedWord? in
            let range = clampedRange(relativeLocation: word.utf16Location, length: word.utf16Length, in: baseRange)
            return range.length > 0 ? IndexedWord(order: order, word: word, range: range) : nil
        }.sorted { $0.range.location != $1.range.location ? $0.range.location < $1.range.location : $0.order < $1.order }
        var result: [(word: LyricsWordProgress, range: NSRange)] = []
        var cursor = baseRange.location
        for entry in indexed {
            let start = max(entry.range.location, cursor)
            let end = NSMaxRange(entry.range)
            guard end > start else { continue }
            result.append((entry.word, NSRange(location: start, length: end - start)))
            cursor = end
        }
        return result
    }

    static func axisSpan(
        of range: NSRange,
        axis: LineAxis,
        lines: [KaraokePhysicalLine],
        context: KaraokeWaveContext
    ) -> ClosedRange<CGFloat>? {
        var lower: CGFloat?
        var upper: CGFloat?
        for (index, line) in lines.enumerated() {
            let overlap = NSIntersectionRange(range, line.characterRange)
            guard overlap.length > 0 else { continue }
            let glyphs = context.layoutManager.glyphRange(forCharacterRange: overlap, actualCharacterRange: nil)
            let clipped = NSIntersectionRange(glyphs, line.glyphRange)
            guard clipped.length > 0 else { continue }
            let rect = context.layoutManager.boundingRect(forGlyphRange: clipped, in: context.textContainer)
            let start = axis.offsets[index] + (rect.minX - axis.minX[index])
            let end = axis.offsets[index] + (rect.maxX - axis.minX[index])
            if lower == nil { lower = start }
            upper = end
        }
        guard let lower, let upper else { return nil }
        return lower...max(lower, upper)
    }

    static func linePieces(
        line: KaraokePhysicalLine,
        front: SweepFront,
        wordStates: [WordState],
        hidden: [NSRange],
        context: KaraokeWaveContext
    ) -> [KaraokeGlyphPiece] {
        var glyphCursor = line.glyphRange.location
        var pieces: [KaraokeGlyphPiece] = []
        for segment in segments(in: line, wordStates: wordStates) {
            let liftY = segmentLift(segment, wordStates: wordStates)
            for (range, isHidden) in splitHidden(segment.characterRange, hidden: hidden) {
                let rawGlyphs = context.layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let glyphs = clippedGlyphs(rawGlyphs, within: line.glyphRange, cursor: &glyphCursor)
                guard glyphs.length > 0 else { continue }
                let rect = context.layoutManager.boundingRect(forGlyphRange: glyphs, in: context.textContainer)
                let state = segment.wordIndex.map { wordStates[$0] }
                let emphasis = isHidden ? [] : emphasisGlyphs(
                    in: range, pieceGlyphs: glyphs, state: state, context: context
                )
                let glow = (isHidden || emphasis.isEmpty) ? 0 : KaraokeWaveEnvelope.emphasisGlow(
                    intensity: state?.intensity ?? 0, isBackground: context.isBackground
                )
                pieces.append(KaraokeGlyphPiece(
                    characterRange: range,
                    glyphRange: glyphs,
                    rect: rect,
                    liftY: isHidden ? 0 : liftY,
                    coverage: isHidden ? .unlit : coverage(
                        of: rect, frontX: front.x, feather: front.feather, emphasized: !emphasis.isEmpty
                    ),
                    isHidden: isHidden,
                    glow: glow,
                    emphasisGlyphs: emphasis
                ))
            }
        }
        // 兜底：折行内未被字符映射覆盖的剩余字形按底色绘制，确保每个字形恰好绘制一次。
        let lineGlyphEnd = NSMaxRange(line.glyphRange)
        if glyphCursor < lineGlyphEnd {
            let remaining = NSRange(location: glyphCursor, length: lineGlyphEnd - glyphCursor)
            let chars = context.layoutManager.characterRange(forGlyphRange: remaining, actualGlyphRange: nil)
            let rect = context.layoutManager.boundingRect(forGlyphRange: remaining, in: context.textContainer)
            pieces.append(KaraokeGlyphPiece(
                characterRange: NSIntersectionRange(chars, line.characterRange),
                glyphRange: remaining, rect: rect, liftY: pieces.last?.liftY ?? 0,
                coverage: coverage(of: rect, frontX: front.x, feather: front.feather, emphasized: false),
                isHidden: false, glow: 0, emphasisGlyphs: []
            ))
        }
        return pieces
    }

    static func segments(in line: KaraokePhysicalLine, wordStates: [WordState]) -> [Segment] {
        var result: [Segment] = []
        var cursor = line.characterRange.location
        let lineEnd = NSMaxRange(line.characterRange)
        for (index, state) in wordStates.enumerated() {
            let overlap = NSIntersectionRange(state.range, line.characterRange)
            guard overlap.length > 0 else { continue }
            if overlap.location > cursor {
                result.append(Segment(characterRange: NSRange(location: cursor, length: overlap.location - cursor), wordIndex: nil))
            }
            result.append(Segment(characterRange: overlap, wordIndex: index))
            cursor = NSMaxRange(overlap)
        }
        if cursor < lineEnd {
            result.append(Segment(characterRange: NSRange(location: cursor, length: lineEnd - cursor), wordIndex: nil))
        }
        return result
    }

    /// 词片取自身上浮；间隙（空格/标点）随前一个词，句首间隙随后一个词。
    static func segmentLift(_ segment: Segment, wordStates: [WordState]) -> CGFloat {
        if let index = segment.wordIndex { return wordStates[index].liftY }
        let location = segment.characterRange.location
        if let previous = wordStates.last(where: { NSMaxRange($0.range) <= location }) { return previous.liftY }
        return wordStates.first(where: { $0.range.location >= NSMaxRange(segment.characterRange) })?.liftY ?? 0
    }

    static func splitHidden(_ range: NSRange, hidden: [NSRange]) -> [(NSRange, Bool)] {
        guard !hidden.isEmpty else { return [(range, false)] }
        var result: [(NSRange, Bool)] = []
        var cursor = range.location
        let end = NSMaxRange(range)
        for excluded in hidden {
            let clipped = NSIntersectionRange(excluded, range)
            guard clipped.length > 0, NSMaxRange(clipped) > cursor else { continue }
            let hiddenStart = max(clipped.location, cursor)
            if hiddenStart > cursor { result.append((NSRange(location: cursor, length: hiddenStart - cursor), false)) }
            result.append((NSRange(location: hiddenStart, length: NSMaxRange(clipped) - hiddenStart), true))
            cursor = NSMaxRange(clipped)
        }
        if cursor < end { result.append((NSRange(location: cursor, length: end - cursor), false)) }
        return result
    }

    static func clippedGlyphs(_ rawGlyphs: NSRange, within lineGlyphRange: NSRange, cursor: inout Int) -> NSRange {
        let withinLine = NSIntersectionRange(rawGlyphs, lineGlyphRange)
        guard withinLine.length > 0 else { return NSRange(location: cursor, length: 0) }
        let start = max(withinLine.location, cursor)
        let end = NSMaxRange(withinLine)
        guard end > start else { return NSRange(location: cursor, length: 0) }
        cursor = end
        return NSRange(location: start, length: end - start)
    }

    static func coverage(of rect: CGRect, frontX: CGFloat, feather: CGFloat, emphasized: Bool) -> KaraokeCoverage {
        // 普通字形允许 0.5pt 内收容差（柔边端点处遮罩不透明度已趋近 1/0），句末字形可直接走已唱快路径；
        // 强调字形按最大放大外扩判定，避免放大后越过柔边端点。
        let margin: CGFloat = emphasized ? rect.width * KaraokeWaveEnvelope.emphasisMaxScaleDelta : -0.5
        if rect.maxX + margin <= frontX - feather / 2 { return .lit }
        if rect.minX - margin >= frontX + feather / 2 { return .unlit }
        return .band
    }

    /// 强调长音按字符（组合字符序列）拆分并计算错峰缩放；普通词或强度为 0 时返回空数组。
    static func emphasisGlyphs(
        in range: NSRange,
        pieceGlyphs: NSRange,
        state: WordState?,
        context: KaraokeWaveContext
    ) -> [KaraokeEmphasisGlyph] {
        guard let state, state.intensity > 0.001,
              let string = context.layoutManager.textStorage?.string as NSString?,
              NSMaxRange(state.range) <= string.length else { return [] }
        let characters = composedCharacterRanges(in: state.range, string: string)
        guard !characters.isEmpty else { return [] }
        var result: [KaraokeEmphasisGlyph] = []
        for (index, character) in characters.enumerated() {
            let overlap = NSIntersectionRange(character, range)
            guard overlap.length > 0 else { continue }
            let glyphs = NSIntersectionRange(
                context.layoutManager.glyphRange(forCharacterRange: overlap, actualCharacterRange: nil),
                pieceGlyphs
            )
            guard glyphs.length > 0 else { continue }
            let weight = KaraokeWaveEnvelope.emphasisCharacterWeight(
                index: index, count: characters.count, progress: state.progress
            )
            result.append(KaraokeEmphasisGlyph(
                glyphRange: glyphs,
                rect: context.layoutManager.boundingRect(forGlyphRange: glyphs, in: context.textContainer),
                scale: KaraokeWaveEnvelope.emphasisScale(
                    intensity: state.intensity, weight: weight, isBackground: context.isBackground
                )
            ))
        }
        // 字形映射不完整（连字等）时退化为整片无缩放，保证每个字形恰好绘制一次。
        let covered = result.reduce(0) { $0 + $1.glyphRange.length }
        return covered == pieceGlyphs.length ? result : []
    }

    static func composedCharacterRanges(in range: NSRange, string: NSString) -> [NSRange] {
        var result: [NSRange] = []
        var cursor = range.location
        let end = NSMaxRange(range)
        while cursor < end {
            let composed = string.rangeOfComposedCharacterSequence(at: cursor)
            let clipped = NSIntersectionRange(composed, range)
            let length = max(1, NSMaxRange(clipped) - cursor)
            result.append(NSRange(location: cursor, length: length))
            cursor += length
        }
        return result
    }

    static func effectiveProgress(for word: LyricsWordProgress, visualPositionMs: Double?) -> Double {
        if let visualMs = visualPositionMs {
            return KaraokeWaveEnvelope.smoothProgress(for: word, atVisualMs: visualMs)
        }
        return word.progress.isFinite ? min(max(word.progress, 0), 1) : 0
    }
}
