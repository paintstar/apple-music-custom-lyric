import AppKit
import ShinLyricsEngine

/// `KaraokeSweepGeometry` 的帧计划构建：一维扫词轴、逻辑词分组、词级保单调样条扫光与逐字母波浪包络规划。
@MainActor
extension KaraokeSweepGeometry {
    struct LineAxis { let minX: [CGFloat]; let offsets: [CGFloat] }
    struct SyllableEntry { let word: LyricsWordProgress; let range: NSRange; let startMs: Double; let endMs: Double }
    struct LogicalWordGroup {
        let range: NSRange; let syllables: [SyllableEntry]; let text: String
        let startMs: Double; let endMs: Double; let metrics: KaraokeWordMetrics
    }
    enum WordTimePhase: Equatable { case beforeStart, sweeping, completed }
    struct SweepFront { let x: CGFloat; let feather: CGFloat }
    struct WordSweepMeta { let phase: WordTimePhase; let sweepAxis: CGFloat; let featherWidth: CGFloat }
    struct Segment { let characterRange: NSRange; let wordIndex: Int? }

    struct CharacterWaveSlice {
        let characterRange: NSRange; let liftY: CGFloat; let scale: CGFloat
        let glow: CGFloat; let isTrailingPunctuation: Bool
    }

    struct FramePlanContext {
        let axis: LineAxis; let lines: [KaraokePhysicalLine]; let baseFeather: CGFloat
        let visualMs: Double; let release: CGFloat; let context: KaraokeWaveContext

        var liftRelease: CGFloat { KaraokeWaveEnvelope.liftReleaseFactor(fromReleaseFactor: release) }
        var liftStyle: KaraokeLiftStyle {
            KaraokeLiftStyle(
                fontSize: context.fontSize, isBackground: context.isBackground,
                backingScaleFactor: context.backingScaleFactor
            )
        }
    }

    struct LinePieceEnvironment {
        let lineIndex: Int; let line: KaraokePhysicalLine; let axis: LineAxis
        let hidden: [NSRange]; let storageString: NSString?; let context: KaraokeWaveContext
    }

    struct WordState {
        let range: NSRange; let metrics: KaraokeWordMetrics; let sweep: WordSweepMeta
        let uniformLiftY: CGFloat; let firstCharacterLiftY: CGFloat; let lastCharacterLiftY: CGFloat
        let singleEmphasis: KaraokeEmphasisSample?; let release: CGFloat
        let wordMidXByLine: [Int: CGFloat]; let characterSlices: [CharacterWaveSlice]

        var phase: WordTimePhase { sweep.phase }
        func front(onLine lineIndex: Int, axis: LineAxis) -> SweepFront {
            SweepFront(
                x: axis.minX[lineIndex] + (sweep.sweepAxis - axis.offsets[lineIndex]),
                feather: sweep.featherWidth
            )
        }
    }

    private struct IndexedWord { let order: Int; let word: LyricsWordProgress; let range: NSRange }
    private struct TrimmedSyllable { let entry: SyllableEntry; let text: String; let containsCJK: Bool }
    private struct PendingGroup {
        var syllables: [SyllableEntry]; var text: String; var containsCJK: Bool; var endMs: Double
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
        _ wordProgresses: [LyricsWordProgress], baseRange: NSRange
    ) -> [(word: LyricsWordProgress, range: NSRange)] {
        let indexed = wordProgresses.enumerated().compactMap { order, word -> IndexedWord? in
            let range = clampedRange(relativeLocation: word.utf16Location, length: word.utf16Length, in: baseRange)
            return range.length > 0 ? IndexedWord(order: order, word: word, range: range) : nil
        }.sorted {
            $0.range.location != $1.range.location ? $0.range.location < $1.range.location : $0.order < $1.order
        }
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
        of range: NSRange, axis: LineAxis, lines: [KaraokePhysicalLine], context: KaraokeWaveContext
    ) -> ClosedRange<CGFloat>? {
        var lower: CGFloat?
        var upper: CGFloat?
        for (index, line) in lines.enumerated() {
            let overlap = NSIntersectionRange(range, line.characterRange)
            guard overlap.length > 0 else { continue }
            let glyphs = NSIntersectionRange(
                context.layoutManager.glyphRange(forCharacterRange: overlap, actualCharacterRange: nil),
                line.glyphRange
            )
            guard glyphs.length > 0 else { continue }
            let rect = context.layoutManager.boundingRect(forGlyphRange: glyphs, in: context.textContainer)
            if lower == nil { lower = axis.offsets[index] + (rect.minX - axis.minX[index]) }
            upper = axis.offsets[index] + (rect.maxX - axis.minX[index])
        }
        guard let lower, let upper else { return nil }
        return lower...max(lower, upper)
    }

    // MARK: - 逻辑词分组与词态构建

    /// 将紧邻无空格非 CJK 音节合并为逻辑词组，CJK 保持独立词单元，并计算各词停顿语境与 `KaraokeWordMetrics`。
    static func buildLogicalWordGroups(
        wordProgresses: [LyricsWordProgress], context: KaraokeWaveContext
    ) -> [LogicalWordGroup] {
        let ordered = orderedWords(wordProgresses, baseRange: context.baseRange)
        guard !ordered.isEmpty else { return [] }
        let storageString = context.layoutManager.textStorage?.string as NSString?
        let trimmed = ordered.compactMap { entry -> TrimmedSyllable? in
            let range = storageString.map { trimWhitespace(entry.range, in: $0) } ?? entry.range
            guard range.length > 0 else { return nil }
            let text = (storageString.map { NSMaxRange(range) <= $0.length ? $0.substring(with: range) : "" }) ?? ""
            let start = Double(entry.word.effectiveStartMs)
            let end = max(start, Double(entry.word.effectiveEndMs))
            let syllable = SyllableEntry(word: entry.word, range: range, startMs: start, endMs: end)
            return TrimmedSyllable(entry: syllable, text: text, containsCJK: KaraokeWaveEnvelope.containsCJK(text))
        }
        guard !trimmed.isEmpty else { return [] }

        var pending: [PendingGroup] = []
        pending.reserveCapacity(trimmed.count)
        for item in trimmed {
            if var last = pending.last, canMergeSyllables(previous: last, next: item) {
                last.syllables.append(item.entry)
                last.text += item.text
                last.endMs = max(last.endMs, item.entry.endMs)
                pending[pending.count - 1] = last
            } else {
                pending.append(PendingGroup(
                    syllables: [item.entry], text: item.text, containsCJK: item.containsCJK, endMs: item.entry.endMs
                ))
            }
        }
        return pending.indices.map { index in
            let group = pending[index]
            let first = group.syllables[0]
            let last = group.syllables[group.syllables.count - 1]
            let fullRange = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
            let isPhraseEnding = index == pending.count - 1
                || pending[index + 1].syllables[0].startMs - group.endMs >= KaraokeWaveEnvelope.phraseEndingPauseGapMs
            let metrics = KaraokeWaveEnvelope.wordMetrics(
                text: group.text, startMs: first.startMs, endMs: group.endMs, isPhraseEnding: isPhraseEnding
            )
            return LogicalWordGroup(
                range: fullRange, syllables: group.syllables, text: group.text,
                startMs: first.startMs, endMs: group.endMs, metrics: metrics
            )
        }
    }

    private static func canMergeSyllables(previous: PendingGroup, next: TrimmedSyllable) -> Bool {
        guard !previous.containsCJK, !next.containsCJK,
              let prevLast = previous.syllables.last,
              NSMaxRange(prevLast.range) == next.entry.range.location,
              next.entry.startMs >= prevLast.startMs,
              next.entry.startMs - prevLast.endMs <= KaraokeWaveEnvelope.syllableMergeMaxGapMs,
              let lastChar = previous.text.last else { return false }
        return KaraokeWaveEnvelope.isCoreWordCharacter(lastChar)
            || lastChar == "-" || lastChar == "'" || lastChar == "\u{2019}"
    }

    /// 为单个逻辑词计算词级样条扫光前沿、临界阻尼整词单调上浮或超长拖音单字/逐字母宽波浪包络。
    static func buildWordState(group: LogicalWordGroup, frame: FramePlanContext) -> WordState {
        let wordSpan = axisSpan(of: group.range, axis: frame.axis, lines: frame.lines, context: frame.context)
        let wordWidth = wordSpan.map { max(0, $0.upperBound - $0.lowerBound) } ?? 0
        let minFeather = min(frame.baseFeather, KaraokeWaveEnvelope.minimumFeatherWidth)
        let wordFeather = wordWidth > 0 ? min(frame.baseFeather, max(minFeather, wordWidth * 0.85)) : frame.baseFeather

        var axisWords = group.syllables.compactMap { syllable -> KaraokeAxisWord? in
            guard let span = axisSpan(of: syllable.range, axis: frame.axis, lines: frame.lines, context: frame.context) else {
                return nil
            }
            return KaraokeAxisWord(
                startMs: syllable.startMs, endMs: syllable.endMs,
                axisStart: span.lowerBound, axisEnd: span.upperBound
            )
        }
        if axisWords.isEmpty, let wordSpan {
            axisWords = [KaraokeAxisWord(
                startMs: group.startMs, endMs: group.endMs,
                axisStart: wordSpan.lowerBound, axisEnd: wordSpan.upperBound
            )]
        }
        let sweep = WordSweepMeta(
            phase: resolvedTimePhase(startMs: group.startMs, endMs: group.endMs, visualMs: frame.visualMs),
            sweepAxis: KaraokeSweepTrack(words: axisWords, featherWidth: wordFeather).position(atVisualMs: frame.visualMs),
            featherWidth: wordFeather
        )
        let metrics = group.metrics
        let liftRelease = frame.liftRelease
        let liftStyle = frame.liftStyle
        if !KaraokeWaveEnvelope.isEmphasized(metrics) {
            let lift = KaraokeWaveEnvelope.wholeWordLiftY(
                startMs: metrics.startMs, endMs: metrics.endMs, atVisualMs: frame.visualMs, style: liftStyle
            ) * liftRelease
            return WordState(
                range: group.range, metrics: metrics, sweep: sweep, uniformLiftY: lift,
                firstCharacterLiftY: lift, lastCharacterLiftY: lift, singleEmphasis: nil,
                release: frame.release, wordMidXByLine: [:], characterSlices: []
            )
        }
        if KaraokeWaveEnvelope.isWordWaveStatic(for: metrics, atVisualMs: frame.visualMs) {
            let staticLift = frame.visualMs <= metrics.startMs - KaraokeWaveEnvelope.liftLeadMs
                ? 0
                : -KaraokeWaveEnvelope.sustainedLiftAmplitude(
                    fontSize: liftStyle.fontSize, isBackground: liftStyle.isBackground,
                    backingScaleFactor: liftStyle.backingScaleFactor
                ) * liftRelease
            return WordState(
                range: group.range, metrics: metrics, sweep: sweep, uniformLiftY: staticLift,
                firstCharacterLiftY: staticLift, lastCharacterLiftY: staticLift, singleEmphasis: nil,
                release: frame.release, wordMidXByLine: [:], characterSlices: []
            )
        }
        return buildActiveEmphasizedWordState(group: group, sweep: sweep, frame: frame)
    }

    private static func buildActiveEmphasizedWordState(
        group: LogicalWordGroup, sweep: WordSweepMeta, frame: FramePlanContext
    ) -> WordState {
        let metrics = group.metrics
        let storageString = frame.context.layoutManager.textStorage?.string as NSString?
        let composedChars = (storageString.map {
            NSMaxRange(group.range) <= $0.length ? composedCharacterRanges(in: group.range, string: $0) : []
        }) ?? []
        let coreEndIndex = coreCharacterEndIndex(in: composedChars, string: storageString)

        guard KaraokeWaveEnvelope.usesPerCharacterWave(metrics), coreEndIndex >= 2 else {
            return buildSingleEmphasisState(
                group: group, sweep: sweep, composedChars: composedChars, coreEndIndex: coreEndIndex, frame: frame
            )
        }
        let coreChars = Array(composedChars[0..<coreEndIndex])
        let timeSpans = characterTimeSpans(for: coreChars, group: group, context: frame.context)
        var slices: [CharacterWaveSlice] = []
        slices.reserveCapacity(composedChars.count)
        let liftRelease = frame.liftRelease
        let liftStyle = frame.liftStyle
        for index in coreChars.indices {
            let sample = KaraokeWaveEnvelope.emphasizedSample(
                for: metrics, characterTimeRange: timeSpans[index], atVisualMs: frame.visualMs, style: liftStyle
            )
            slices.append(CharacterWaveSlice(
                characterRange: coreChars[index], liftY: sample.liftY * liftRelease,
                scale: 1 + (sample.scale - 1) * frame.release,
                glow: sample.glow * frame.release, isTrailingPunctuation: false
            ))
        }
        let lastCoreLift = slices.last?.liftY ?? 0
        for index in coreEndIndex..<composedChars.count {
            slices.append(CharacterWaveSlice(
                characterRange: composedChars[index], liftY: lastCoreLift,
                scale: 1, glow: 0, isTrailingPunctuation: true
            ))
        }
        let firstLift = slices.first?.liftY ?? 0
        let lastLift = slices.last?.liftY ?? 0
        let canCollapse = slices.allSatisfy {
            $0.scale <= 1.0005 && $0.glow <= KaraokeWaveEnvelope.minimumVisibleGlow
                && abs($0.liftY - firstLift) < 0.0005
        }
        let coreEnd = NSMaxRange(coreChars[coreChars.count - 1])
        let coreUnion = NSRange(location: coreChars[0].location, length: coreEnd - coreChars[0].location)
        let midpoints = canCollapse ? [:] : wordLineMidpoints(for: coreUnion, context: frame.context)
        return WordState(
            range: group.range, metrics: metrics, sweep: sweep, uniformLiftY: firstLift,
            firstCharacterLiftY: firstLift, lastCharacterLiftY: lastLift, singleEmphasis: nil,
            release: frame.release, wordMidXByLine: midpoints, characterSlices: canCollapse ? [] : slices
        )
    }

    private static func buildSingleEmphasisState(
        group: LogicalWordGroup, sweep: WordSweepMeta, composedChars: [NSRange],
        coreEndIndex: Int, frame: FramePlanContext
    ) -> WordState {
        let metrics = group.metrics
        let sample = KaraokeWaveEnvelope.emphasizedSample(
            for: metrics, characterTimeRange: metrics.startMs...metrics.endMs,
            atVisualMs: frame.visualMs, style: frame.liftStyle
        )
        let lift = sample.liftY * frame.liftRelease
        if coreEndIndex == 1, coreEndIndex < composedChars.count {
            let coreSlice = CharacterWaveSlice(
                characterRange: composedChars[0], liftY: lift,
                scale: 1 + (sample.scale - 1) * frame.release,
                glow: sample.glow * frame.release, isTrailingPunctuation: false
            )
            let trailing = composedChars[coreEndIndex...].map {
                CharacterWaveSlice(characterRange: $0, liftY: lift, scale: 1, glow: 0, isTrailingPunctuation: true)
            }
            return WordState(
                range: group.range, metrics: metrics, sweep: sweep, uniformLiftY: lift,
                firstCharacterLiftY: lift, lastCharacterLiftY: lift, singleEmphasis: nil,
                release: frame.release, wordMidXByLine: [:], characterSlices: [coreSlice] + trailing
            )
        }
        return WordState(
            range: group.range, metrics: metrics, sweep: sweep, uniformLiftY: lift,
            firstCharacterLiftY: lift, lastCharacterLiftY: lift, singleEmphasis: sample,
            release: frame.release, wordMidXByLine: [:], characterSlices: []
        )
    }

    private static func characterTimeSpans(
        for coreChars: [NSRange], group: LogicalWordGroup, context: KaraokeWaveContext
    ) -> [ClosedRange<Double>] {
        let widths = coreChars.map { charRange -> CGFloat in
            let glyphs = context.layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return 1 }
            return max(1, context.layoutManager.boundingRect(forGlyphRange: glyphs, in: context.textContainer).width)
        }
        var result = Array(repeating: group.startMs...group.endMs, count: coreChars.count)
        if group.syllables.count <= 1 {
            assignProportionalSpans(
                indices: Array(coreChars.indices), widths: widths, range: group.startMs...group.endMs, into: &result
            )
            return result
        }
        var buckets = Array(repeating: [Int](), count: group.syllables.count)
        for index in coreChars.indices {
            let loc = coreChars[index].location
            let bucket = group.syllables.firstIndex { NSLocationInRange(loc, $0.range) }
                ?? group.syllables.lastIndex { $0.range.location <= loc } ?? 0
            buckets[bucket].append(index)
        }
        for (syllableIndex, indices) in buckets.enumerated() where !indices.isEmpty {
            let s = group.syllables[syllableIndex]
            assignProportionalSpans(indices: indices, widths: widths, range: s.startMs...s.endMs, into: &result)
        }
        return result
    }

    private static func assignProportionalSpans(
        indices: [Int], widths: [CGFloat], range: ClosedRange<Double>, into spans: inout [ClosedRange<Double>]
    ) {
        let duration = max(0, range.upperBound - range.lowerBound)
        let totalWidth = max(1, indices.reduce(CGFloat(0)) { $0 + widths[$1] })
        var cumulative: CGFloat = 0
        for index in indices {
            let lower = Double(cumulative / totalWidth)
            cumulative += widths[index]
            let upper = min(1, max(lower, Double(cumulative / totalWidth)))
            let start = range.lowerBound + duration * lower
            spans[index] = start...max(start, range.lowerBound + duration * upper)
        }
    }

    private static func wordLineMidpoints(for range: NSRange, context: KaraokeWaveContext) -> [Int: CGFloat] {
        var midpoints: [Int: CGFloat] = [:]
        for (index, line) in context.physicalLines.enumerated() {
            let overlap = NSIntersectionRange(range, line.characterRange)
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

    private static func resolvedTimePhase(startMs: Double, endMs: Double, visualMs: Double) -> WordTimePhase {
        guard visualMs.isFinite else { return .beforeStart }
        if endMs <= startMs { return visualMs >= startMs ? .completed : .beforeStart }
        if visualMs <= startMs { return .beforeStart }
        return visualMs >= endMs ? .completed : .sweeping
    }

    enum GapSubsegment {
        case attachedToPrevious(NSRange, WordState)
        case whitespaceOrNeutral(NSRange)
        case attachedToNext(NSRange, WordState)

        var range: NSRange {
            switch self {
            case .attachedToPrevious(let r, _), .whitespaceOrNeutral(let r), .attachedToNext(let r, _): return r
            }
        }
    }

    static func summaryLineFront(
        pieces: [KaraokeGlyphPiece], wordStates: [WordState], fallbackFeather: CGFloat, env: LinePieceEnvironment
    ) -> SweepFront {
        if let activeBand = pieces.last(where: { !$0.isHidden && $0.coverage == .band && $0.sweepFeatherWidth > 0 }) {
            return SweepFront(x: activeBand.sweepFrontX, feather: activeBand.sweepFeatherWidth)
        }
        let lineWords = wordStates.filter { NSIntersectionRange($0.range, env.line.characterRange).length > 0 }
        if let progressed = lineWords.last(where: { $0.phase != .beforeStart }) {
            return progressed.front(onLine: env.lineIndex, axis: env.axis)
        }
        if let upcoming = lineWords.first { return upcoming.front(onLine: env.lineIndex, axis: env.axis) }
        if let prev = wordStates.last(where: { NSMaxRange($0.range) <= env.line.characterRange.location }) {
            return prev.front(onLine: env.lineIndex, axis: env.axis)
        }
        return SweepFront(x: -.greatestFiniteMagnitude, feather: fallbackFeather)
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
                    characterRange: NSRange(location: cursor, length: overlap.location - cursor), wordIndex: nil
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

    static func splitGapSubsegments(
        _ gapRange: NSRange, prevState: WordState?, nextState: WordState?, string: NSString?
    ) -> [GapSubsegment] {
        guard let string, NSMaxRange(gapRange) <= string.length else { return [.whitespaceOrNeutral(gapRange)] }
        var result: [GapSubsegment] = []
        var cursor = gapRange.location
        let end = NSMaxRange(gapRange)
        if let prevState, NSMaxRange(prevState.range) == cursor {
            let attachedEnd = leadingNonWhitespaceEnd(in: NSRange(location: cursor, length: end - cursor), string: string)
            if attachedEnd > cursor {
                result.append(.attachedToPrevious(NSRange(location: cursor, length: attachedEnd - cursor), prevState))
                cursor = attachedEnd
            }
        }
        var trailingAttached: NSRange?
        if let nextState, cursor < end, end == nextState.range.location {
            let remaining = NSRange(location: cursor, length: end - cursor)
            let attachedStart = trailingNonWhitespaceStart(in: remaining, string: string)
            if attachedStart < end { trailingAttached = NSRange(location: attachedStart, length: end - attachedStart) }
        }
        let middleEnd = trailingAttached?.location ?? end
        if middleEnd > cursor { result.append(.whitespaceOrNeutral(NSRange(location: cursor, length: middleEnd - cursor))) }
        if let trailingAttached, let nextState { result.append(.attachedToNext(trailingAttached, nextState)) }
        return result
    }

    private static func leadingNonWhitespaceEnd(in range: NSRange, string: NSString) -> Int {
        var cursor = range.location
        let end = NSMaxRange(range)
        while cursor < end {
            let remaining = NSRange(location: cursor, length: end - cursor)
            let clipped = NSIntersectionRange(string.rangeOfComposedCharacterSequence(at: cursor), remaining)
            guard clipped.length > 0, !isWhitespaceRange(clipped, in: string) else { break }
            cursor = NSMaxRange(clipped)
        }
        return cursor
    }

    private static func trailingNonWhitespaceStart(in range: NSRange, string: NSString) -> Int {
        var cursor = NSMaxRange(range)
        let start = range.location
        while cursor > start {
            let remaining = NSRange(location: start, length: cursor - start)
            let clipped = NSIntersectionRange(string.rangeOfComposedCharacterSequence(at: cursor - 1), remaining)
            guard clipped.length > 0, !isWhitespaceRange(clipped, in: string) else { break }
            cursor = clipped.location
        }
        return cursor
    }
}
