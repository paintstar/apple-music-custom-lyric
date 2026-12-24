import AppKit
import ShinLyricsEngine

/// `KaraokeSweepGeometry` 的帧计划构建：一维扫词轴、静止整片快路径、逐字符空间连续波浪、前沿追光与覆盖判定。
@MainActor
extension KaraokeSweepGeometry {
    struct LineAxis {
        let minX: [CGFloat]
        let offsets: [CGFloat]
    }

    struct CharacterWaveSlice {
        let characterRange: NSRange
        let liftY: CGFloat
    }

    struct WordState {
        let range: NSRange
        let word: LyricsWordProgress
        let uniformLiftY: CGFloat
        let firstCharacterLiftY: CGFloat
        let lastCharacterLiftY: CGFloat
        let intensity: CGFloat
        let wordMidXByLine: [Int: CGFloat]
        /// 仅多字符词处于活跃波浪或强调起落窗口内时非空；完全未起浮或全部已回舒落定时为空以走整片快路径。
        let characterSlices: [CharacterWaveSlice]
    }

    struct WordWaveSample {
        let visualMs: Double
        let release: CGFloat
        let intensity: CGFloat
    }

    struct Segment {
        let characterRange: NSRange, wordIndex: Int?
    }

    struct SweepFront {
        let x: CGFloat, feather: CGFloat
    }

    struct LinePieceEnvironment {
        let lineIndex: Int
        let line: KaraokePhysicalLine
        let front: SweepFront
        let context: KaraokeWaveContext
    }

    struct IndexedWord {
        let order: Int, word: LyricsWordProgress, range: NSRange
    }

    static func lineAxis(for lines: [KaraokePhysicalLine], context: KaraokeWaveContext) -> LineAxis {
        var minX: [CGFloat] = [], offsets: [CGFloat] = [], cumulative: CGFloat = 0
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
        var result: [(word: LyricsWordProgress, range: NSRange)] = [], cursor = baseRange.location
        for entry in indexed {
            let start = max(entry.range.location, cursor), end = NSMaxRange(entry.range)
            guard end > start else { continue }
            result.append((entry.word, NSRange(location: start, length: end - start)))
            cursor = end
        }
        return result
    }

    static func axisSpan(
        of range: NSRange, axis: LineAxis, lines: [KaraokePhysicalLine], context: KaraokeWaveContext
    ) -> ClosedRange<CGFloat>? {
        var lower: CGFloat?, upper: CGFloat?
        for (index, line) in lines.enumerated() {
            let overlap = NSIntersectionRange(range, line.characterRange)
            guard overlap.length > 0 else { continue }
            let glyphs = NSIntersectionRange(
                context.layoutManager.glyphRange(forCharacterRange: overlap, actualCharacterRange: nil), line.glyphRange
            )
            guard glyphs.length > 0 else { continue }
            let rect = context.layoutManager.boundingRect(forGlyphRange: glyphs, in: context.textContainer)
            let start = axis.offsets[index] + (rect.minX - axis.minX[index])
            let end = axis.offsets[index] + (rect.maxX - axis.minX[index])
            if lower == nil { lower = start }
            upper = end
        }
        guard let lower, let upper else { return nil }
        return lower...max(lower, upper)
    }

    // MARK: - 词态与逐字符空间波浪构建

    static func buildWordState(
        entry: (word: LyricsWordProgress, range: NSRange),
        visualMs: Double,
        release: CGFloat,
        context: KaraokeWaveContext
    ) -> WordState {
        if KaraokeWaveEnvelope.isWordWaveStatic(for: entry.word, atVisualMs: visualMs) {
            let staticLift = KaraokeWaveEnvelope.liftY(
                for: entry.word, atVisualMs: visualMs,
                fontSize: context.fontSize, isBackground: context.isBackground
            ) * release
            return WordState(
                range: entry.range, word: entry.word,
                uniformLiftY: staticLift, firstCharacterLiftY: staticLift, lastCharacterLiftY: staticLift,
                intensity: 0, wordMidXByLine: [:], characterSlices: []
            )
        }

        let sample = WordWaveSample(
            visualMs: visualMs,
            release: release,
            intensity: KaraokeWaveEnvelope.emphasisIntensity(for: entry.word, atVisualMs: visualMs) * release
        )
        guard let string = context.layoutManager.textStorage?.string as NSString?,
              NSMaxRange(entry.range) <= string.length else {
            return buildSingleCharacterWordState(entry: entry, sample: sample, context: context)
        }
        let characters = composedCharacterRanges(in: entry.range, string: string)
        guard characters.count > 1 else {
            return buildSingleCharacterWordState(entry: entry, sample: sample, context: context)
        }
        return buildMultiCharacterWordState(
            entry: entry, characters: characters, sample: sample, context: context
        )
    }

    private static func buildSingleCharacterWordState(
        entry: (word: LyricsWordProgress, range: NSRange),
        sample: WordWaveSample,
        context: KaraokeWaveContext
    ) -> WordState {
        let liftY = KaraokeWaveEnvelope.characterLiftY(
            for: entry.word, characterSpan: 0...1, atVisualMs: sample.visualMs,
            fontSize: context.fontSize, isBackground: context.isBackground
        ) * sample.release
        return WordState(
            range: entry.range, word: entry.word,
            uniformLiftY: liftY, firstCharacterLiftY: liftY, lastCharacterLiftY: liftY,
            intensity: sample.intensity, wordMidXByLine: [:], characterSlices: []
        )
    }

    private static func buildMultiCharacterWordState(
        entry: (word: LyricsWordProgress, range: NSRange),
        characters: [NSRange],
        sample: WordWaveSample,
        context: KaraokeWaveContext
    ) -> WordState {
        let widths: [CGFloat] = characters.map { charRange in
            let glyphs = context.layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return 1 }
            return max(1, context.layoutManager.boundingRect(forGlyphRange: glyphs, in: context.textContainer).width)
        }
        let totalWidth = max(1, widths.reduce(0, +))
        let midpoints = sample.intensity > 0.001 ? wordLineMidpoints(for: entry.range, context: context) : [:]

        var cumulative: CGFloat = 0
        var slices: [CharacterWaveSlice] = []
        slices.reserveCapacity(characters.count)
        for index in characters.indices {
            let lower = Double(cumulative / totalWidth)
            cumulative += widths[index]
            let span = lower...min(1, max(lower, Double(cumulative / totalWidth)))
            let liftY = KaraokeWaveEnvelope.characterLiftY(
                for: entry.word, characterSpan: span, atVisualMs: sample.visualMs,
                fontSize: context.fontSize, isBackground: context.isBackground
            ) * sample.release
            slices.append(CharacterWaveSlice(characterRange: characters[index], liftY: liftY))
        }

        let firstLift = slices.first?.liftY ?? 0
        let lastLift = slices.last?.liftY ?? 0
        let canCollapse = sample.intensity <= 0.001 && slices.allSatisfy { abs($0.liftY - firstLift) < 0.0005 }
        return WordState(
            range: entry.range, word: entry.word,
            uniformLiftY: firstLift, firstCharacterLiftY: firstLift, lastCharacterLiftY: lastLift,
            intensity: sample.intensity, wordMidXByLine: midpoints,
            characterSlices: canCollapse ? [] : slices
        )
    }

    private static func wordLineMidpoints(for wordRange: NSRange, context: KaraokeWaveContext) -> [Int: CGFloat] {
        var midpoints: [Int: CGFloat] = [:]
        for (index, line) in context.physicalLines.enumerated() {
            let overlap = NSIntersectionRange(wordRange, line.characterRange)
            guard overlap.length > 0 else { continue }
            let glyphs = NSIntersectionRange(
                context.layoutManager.glyphRange(forCharacterRange: overlap, actualCharacterRange: nil),
                line.glyphRange
            )
            guard glyphs.length > 0 else { continue }
            midpoints[index] = context.layoutManager.boundingRect(forGlyphRange: glyphs, in: context.textContainer).midX
        }
        return midpoints
    }
}

// MARK: - 物理折行字形片拆分与空间追光判定

@MainActor
extension KaraokeSweepGeometry {
    private struct SingleSegmentSlice {
        let range: NSRange
        let isHidden: Bool
        let fallbackLift: CGFloat
        let state: WordState?
    }

    static func linePieces(
        line: KaraokePhysicalLine,
        front: SweepFront,
        wordStates: [WordState],
        hidden: [NSRange],
        context: KaraokeWaveContext
    ) -> [KaraokeGlyphPiece] {
        let lineIndex = context.physicalLines.firstIndex { $0.glyphRange == line.glyphRange } ?? 0
        let env = LinePieceEnvironment(lineIndex: lineIndex, line: line, front: front, context: context)
        var glyphCursor = line.glyphRange.location
        var pieces: [KaraokeGlyphPiece] = []
        for segment in segments(in: line, wordStates: wordStates) {
            let state = segment.wordIndex.map { wordStates[$0] }
            let fallbackLift = segmentFallbackLift(segment, wordStates: wordStates)
            for (subRange, isHidden) in splitHidden(segment.characterRange, hidden: hidden) {
                if !isHidden, let state, !state.characterSlices.isEmpty {
                    appendCharacterWavePieces(
                        in: subRange, state: state, env: env, glyphCursor: &glyphCursor, into: &pieces
                    )
                    continue
                }
                let slice = SingleSegmentSlice(
                    range: subRange, isHidden: isHidden, fallbackLift: fallbackLift, state: state
                )
                appendSingleSegmentPiece(slice, env: env, glyphCursor: &glyphCursor, into: &pieces)
            }
        }
        let lineGlyphEnd = NSMaxRange(line.glyphRange)
        if glyphCursor < lineGlyphEnd {
            let remaining = NSRange(location: glyphCursor, length: lineGlyphEnd - glyphCursor)
            let chars = context.layoutManager.characterRange(forGlyphRange: remaining, actualGlyphRange: nil)
            let rect = context.layoutManager.boundingRect(forGlyphRange: remaining, in: context.textContainer)
            pieces.append(KaraokeGlyphPiece(
                characterRange: NSIntersectionRange(chars, line.characterRange),
                glyphRange: remaining, rect: rect, liftY: pieces.last?.liftY ?? 0,
                coverage: coverage(of: rect, front: front, emphasized: false),
                isHidden: false, glow: 0, emphasisGlyphs: []
            ))
        }
        return enforceMonotonicLineCoverage(pieces)
    }

    private struct ResolvedPieceEmphasis {
        let coverage: KaraokeCoverage
        let glow: CGFloat
        let emphasis: [KaraokeEmphasisGlyph]
    }

    private static func resolvedPieceEmphasis(
        glyphs: NSRange,
        rect: CGRect,
        state: WordState?,
        allowHorizontalShift: Bool,
        env: LinePieceEnvironment
    ) -> ResolvedPieceEmphasis {
        guard let state, state.intensity > 0.001 else {
            return ResolvedPieceEmphasis(
                coverage: coverage(of: rect, front: env.front, emphasized: false), glow: 0, emphasis: []
            )
        }
        let weight = KaraokeWaveEnvelope.spatialEmphasisWeight(
            glyphRect: rect, frontX: env.front.x, featherWidth: env.front.feather
        )
        guard weight > 0.0001 else {
            return ResolvedPieceEmphasis(
                coverage: coverage(of: rect, front: env.front, emphasized: false), glow: 0, emphasis: []
            )
        }
        let scale = KaraokeWaveEnvelope.emphasisScale(
            intensity: state.intensity, weight: weight, isBackground: env.context.isBackground
        )
        let wordMidX = state.wordMidXByLine[env.lineIndex] ?? rect.midX
        let offsetX = allowHorizontalShift
            ? KaraokeWaveEnvelope.emphasisHorizontalOffset(
                characterMidX: rect.midX, wordMidX: wordMidX, scale: scale, fontSize: env.context.fontSize
            )
            : 0
        let cov = coverage(of: rect, front: env.front, scale: scale, offsetX: offsetX, emphasized: true)
        guard cov != .unlit else {
            return ResolvedPieceEmphasis(coverage: .unlit, glow: 0, emphasis: [])
        }
        let proximity = KaraokeWaveEnvelope.frontierProximity(
            glyphMidX: rect.midX, frontX: env.front.x, featherWidth: env.front.feather
        )
        let glow = KaraokeWaveEnvelope.emphasisGlow(
            intensity: state.intensity, frontierProximity: proximity, isBackground: env.context.isBackground
        )
        return ResolvedPieceEmphasis(
            coverage: cov, glow: glow,
            emphasis: [KaraokeEmphasisGlyph(glyphRange: glyphs, rect: rect, scale: scale, offsetX: offsetX)]
        )
    }

    private static func appendCharacterWavePieces(
        in visibleRange: NSRange,
        state: WordState,
        env: LinePieceEnvironment,
        glyphCursor: inout Int,
        into pieces: inout [KaraokeGlyphPiece]
    ) {
        for slice in state.characterSlices {
            let overlap = NSIntersectionRange(slice.characterRange, visibleRange)
            guard overlap.length > 0 else { continue }
            let rawGlyphs = env.context.layoutManager.glyphRange(forCharacterRange: overlap, actualCharacterRange: nil)
            let glyphs = clippedGlyphs(rawGlyphs, within: env.line.glyphRange, cursor: &glyphCursor)
            guard glyphs.length > 0 else { continue }
            let rect = env.context.layoutManager.boundingRect(forGlyphRange: glyphs, in: env.context.textContainer)
            let resolved = resolvedPieceEmphasis(
                glyphs: glyphs, rect: rect, state: state, allowHorizontalShift: true, env: env
            )
            pieces.append(KaraokeGlyphPiece(
                characterRange: overlap, glyphRange: glyphs, rect: rect,
                liftY: slice.liftY, coverage: resolved.coverage, isHidden: false,
                glow: resolved.glow, emphasisGlyphs: resolved.emphasis
            ))
        }
    }

    private static func appendSingleSegmentPiece(
        _ slice: SingleSegmentSlice,
        env: LinePieceEnvironment,
        glyphCursor: inout Int,
        into pieces: inout [KaraokeGlyphPiece]
    ) {
        let rawGlyphs = env.context.layoutManager.glyphRange(forCharacterRange: slice.range, actualCharacterRange: nil)
        let glyphs = clippedGlyphs(rawGlyphs, within: env.line.glyphRange, cursor: &glyphCursor)
        guard glyphs.length > 0 else { return }
        let rect = env.context.layoutManager.boundingRect(forGlyphRange: glyphs, in: env.context.textContainer)
        guard !slice.isHidden else {
            pieces.append(KaraokeGlyphPiece(
                characterRange: slice.range, glyphRange: glyphs, rect: rect,
                liftY: 0, coverage: .unlit, isHidden: true, glow: 0, emphasisGlyphs: []
            ))
            return
        }
        let resolved = resolvedPieceEmphasis(
            glyphs: glyphs, rect: rect, state: slice.state, allowHorizontalShift: false, env: env
        )
        pieces.append(KaraokeGlyphPiece(
            characterRange: slice.range, glyphRange: glyphs, rect: rect,
            liftY: slice.fallbackLift, coverage: resolved.coverage, isHidden: false,
            glow: resolved.glow, emphasisGlyphs: resolved.emphasis
        ))
    }

    private static func enforceMonotonicLineCoverage(_ pieces: [KaraokeGlyphPiece]) -> [KaraokeGlyphPiece] {
        var adjusted = pieces
        var lastVisibleIndex: Int?
        for index in adjusted.indices where !adjusted[index].isHidden {
            if let prev = lastVisibleIndex, adjusted[index].rect.minX >= adjusted[prev].rect.minX - 0.5 {
                if adjusted[prev].coverage == .band && adjusted[index].coverage == .lit {
                    adjusted[index] = withCoverage(adjusted[index], .band)
                } else if adjusted[prev].coverage == .unlit && adjusted[index].coverage != .unlit {
                    adjusted[prev] = withCoverage(adjusted[prev], .band)
                }
            }
            lastVisibleIndex = index
        }
        return adjusted
    }

    private static func withCoverage(_ piece: KaraokeGlyphPiece, _ newCoverage: KaraokeCoverage) -> KaraokeGlyphPiece {
        KaraokeGlyphPiece(
            characterRange: piece.characterRange, glyphRange: piece.glyphRange, rect: piece.rect,
            liftY: piece.liftY, coverage: newCoverage, isHidden: piece.isHidden,
            glow: newCoverage == .unlit ? 0 : piece.glow, emphasisGlyphs: piece.emphasisGlyphs
        )
    }

    static func segments(in line: KaraokePhysicalLine, wordStates: [WordState]) -> [Segment] {
        var result: [Segment] = []
        var cursor = line.characterRange.location
        let lineEnd = NSMaxRange(line.characterRange)
        for (index, state) in wordStates.enumerated() {
            let overlap = NSIntersectionRange(state.range, line.characterRange)
            guard overlap.length > 0 else { continue }
            if overlap.location > cursor {
                result.append(Segment(
                    characterRange: NSRange(location: cursor, length: overlap.location - cursor),
                    wordIndex: nil
                ))
            }
            result.append(Segment(characterRange: overlap, wordIndex: index))
            cursor = NSMaxRange(overlap)
        }
        if cursor < lineEnd {
            result.append(Segment(characterRange: NSRange(location: cursor, length: lineEnd - cursor), wordIndex: nil))
        }
        return result
    }

    /// 整片词取自身位移；词后紧邻的标点/间隙承接前邻词末字符实时 `liftY`，句首标点承接后邻词首字符 `liftY`。
    static func segmentFallbackLift(_ segment: Segment, wordStates: [WordState]) -> CGFloat {
        if let index = segment.wordIndex { return wordStates[index].uniformLiftY }
        let location = segment.characterRange.location
        if let previous = wordStates.last(where: { NSMaxRange($0.range) <= location }) {
            return previous.lastCharacterLiftY
        }
        return wordStates.first(where: { $0.range.location >= NSMaxRange(segment.characterRange) })?.firstCharacterLiftY ?? 0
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

    static func coverage(
        of rect: CGRect,
        front: SweepFront,
        scale: CGFloat = 1,
        offsetX: CGFloat = 0,
        emphasized: Bool
    ) -> KaraokeCoverage {
        let extraHalf = emphasized ? rect.width * 0.5 * max(0, scale - 1) : 0
        let effectiveMinX = emphasized ? rect.minX - extraHalf + min(0, offsetX) : rect.minX + 0.5
        let effectiveMaxX = emphasized ? rect.maxX + extraHalf + max(0, offsetX) : rect.maxX - 0.5
        if effectiveMaxX <= front.x - front.feather / 2 { return .lit }
        if effectiveMinX >= front.x + front.feather / 2 { return .unlit }
        return .band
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
