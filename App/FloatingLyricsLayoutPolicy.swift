import AppKit
import Foundation
import ShinAppleKit
import ShinAppServices

/// 展示层译文过滤：隐藏与原文实质相同的非人工导入冗余译文，人工译文始终保留；不修改底层文档。
enum LyricsDisplayTranslationFilter {
    static func visibleTranslation(for line: LyricLine, showsTranslations: Bool) -> ShinAppleKit.Translation? {
        guard showsTranslations,
              let translation = line.translations[LyricsSyncConstants.translationLanguage],
              !translation.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if translation.source != .manual,
           LyricMetadataLineClassifier.isTranslationIdenticalToOriginal(original: line.text, translation: translation.text) {
            return nil
        }
        return translation
    }
}

/// 悬浮歌词在多句时间轴重叠时的展示模式（仅存于本机 UserDefaults）。
enum FloatingLyricsOverlapMode: String, CaseIterable, Identifiable, Equatable {
    case cornerCompanion, singleLine, fixedSplit, compactMultiLine
    var id: String { rawValue }

    var title: String {
        switch self {
        case .cornerCompanion: return "角落伴唱（推荐）"
        case .singleLine: return "仅显示主句"
        case .fixedSplit: return "固定左右双槽"
        case .compactMultiLine: return "上下双行"
        }
    }

    var shortDescription: String {
        switch self {
        case .cornerCompanion: return "主句始终居中稳态不动，重叠的和声或副句固定在右下角独立淡入淡出，绝不晃动裁切"
        case .singleLine: return "重叠时段只居中展示当前主唱句，始终单行清爽不挤压"
        case .fixedSplit: return "全程固定左主右副双槽位，歌词进入槽位后原地唱完不跳回居中"
        case .compactMultiLine: return "重叠时居中上下展示两行，空间不足时自动微缩避免截断"
        }
    }

    static func normalized(_ rawValue: String) -> FloatingLyricsOverlapMode {
        switch rawValue {
        case "adaptive": return .cornerCompanion
        case "sideBySide": return .fixedSplit
        default: return Self(rawValue: rawValue) ?? .cornerCompanion
        }
    }
}

/// 悬浮歌词主舞台排列方式。
enum FloatingLyricsArrangement: Equatable {
    case stacked, fixedSplit(leftWidth: CGFloat, rightWidth: CGFloat, columnGap: CGFloat)
}

/// 悬浮歌词单帧排版决策结果。
struct FloatingLyricsResolvedLayout: Equatable {
    struct DisplayedLine: Identifiable, Equatable {
        let line: FloatingLyricsPresentation.Line
        let isVisualBackground, isCompactSecondary: Bool
        let fontScaleMultiplier: CGFloat
        var id: UUID { line.id }
    }

    let mainLines: [DisplayedLine]
    let cornerLine: DisplayedLine?
    let arrangement: FloatingLyricsArrangement
    let contentScale, groupSpacing, topPadding, bottomPadding: CGFloat
}

/// 悬浮歌词零闪烁排版策略：视觉和声识别、角落伴唱解耦、固定双槽与无裁切留白（纯展示层）。
@MainActor
enum FloatingLyricsLayoutPolicy {
    struct Metrics: Equatable {
        var availableSize: CGSize
        var originalFontSize, pronunciationFontSize, translationFontSize, characterSpacing: CGFloat
        var wrappedLineSpacing: CGFloat = 3, translationSpacing: CGFloat = 4, horizontalPadding: CGFloat = 24
        var overlapMode: FloatingLyricsOverlapMode = .cornerCompanion
        var karaokeHighlightEnabled = true, reservesToolbarSpace = false
        var defaultGroupSpacing: CGFloat = 12, compactGroupSpacing: CGFloat = 8
        var fontWeight: FloatingLyricsFontWeight = FloatingLyricsSettings.defaultFontWeight
        var shadowStyle: FloatingLyricsShadowStyle = FloatingLyricsSettings.defaultShadowStyle
    }

    fileprivate struct LineSlot: Equatable {
        let index: Int
        let isVisualBackground, isCompactSecondary: Bool
        let fontScaleMultiplier: CGFloat
    }

    private struct CacheKey: Hashable {
        let lines: [FloatingLyricsPresentation.ContentLineKey]
        let mainLineIds: [UUID]
        let cornerLineId: UUID?
        let widthBucket, heightBucket, originalFontBucket, pronunciationFontBucket, translationFontBucket, spacingBucket: Int
        let wrappedSpacingBucket, translationSpacingBucket, horizontalPaddingBucket: Int
        let defaultGroupSpacingBucket, compactGroupSpacingBucket: Int
        let overlapMode: FloatingLyricsOverlapMode
        let fontWeight: FloatingLyricsFontWeight
        let shadowStyle: FloatingLyricsShadowStyle
        let karaokeHighlightEnabled, reservesToolbarSpace: Bool
    }

    private struct WidthCacheKey: Hashable {
        let text: String
        let fontSizeBucket, spacingBucket, weightBucket: Int
    }

    fileprivate struct CachedDecision {
        let mainSlots: [LineSlot]
        let cornerSlot: LineSlot?
        let arrangement: FloatingLyricsArrangement
        let contentScale, groupSpacing, topPadding, bottomPadding: CGFloat
    }

    static let backgroundVocalScale: CGFloat = 0.84, fixedSplitSecondaryScale: CGFloat = 0.80
    static let compactSecondaryScale: CGFloat = 0.78, secondaryAnnotationScale: CGFloat = 0.88
    static let minimumCompactContentScale: CGFloat = 0.62
    static let fixedSplitColumnGap: CGFloat = 24, minimumFixedSplitUsableWidth: CGFloat = 360
    static let fixedSplitLeftRatio: CGFloat = 0.58

    private static let cacheLimit = 32
    private static var cache: [CacheKey: CachedDecision] = [:], cacheOrder: [CacheKey] = []
    private static var widthCache: [WidthCacheKey: CGFloat] = [:], widthCacheOrder: [WidthCacheKey] = []

    /// 判断整行文本是否由单一成对全/半角圆括号完整包裹且内部含非空白非括号字符（拒绝 `"(())"`、`"(a) (b)"`、`"(oh) yeah"`）。
    nonisolated static func isFullyEnclosedInParentheses(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, let first = trimmed.first, let last = trimmed.last,
              isOpeningParen(first), isClosingParen(last) else { return false }
        var depth = 0
        let lastIndex = trimmed.index(before: trimmed.endIndex)
        for index in trimmed.indices {
            if isOpeningParen(trimmed[index]) {
                depth += 1
            } else if isClosingParen(trimmed[index]) {
                depth -= 1
                if depth < 0 || (depth == 0 && index < lastIndex) { return false }
            }
        }
        guard depth == 0 else { return false }
        let innerStart = trimmed.index(after: trimmed.startIndex)
        return trimmed[innerStart..<lastIndex].contains {
            !$0.isWhitespace && !$0.isNewline && !isOpeningParen($0) && !isClosingParen($0)
        }
    }

    nonisolated static func isVisualBackground(_ line: FloatingLyricsPresentation.Line) -> Bool {
        line.isBackground || isFullyEnclosedInParentheses(line.text)
    }

    nonisolated static func selectFocusLine(from lines: [FloatingLyricsPresentation.Line]) -> FloatingLyricsPresentation.Line {
        lines[selectFocusIndex(in: lines)]
    }

    nonisolated static func simultaneousPrimaryIndices(in lines: [FloatingLyricsPresentation.Line]) -> [Int]? {
        let primary = lines.indices.filter { !isVisualBackground(lines[$0]) }
        guard primary.count >= 2 else { return nil }
        let starts = primary.compactMap { lines[$0].startMs }
        guard starts.count == primary.count, let first = starts.first, starts.allSatisfy({ $0 == first }) else { return nil }
        return primary
    }

    static func resolve(
        lines: [FloatingLyricsPresentation.Line],
        slotState: FloatingLyricsSlotState? = nil,
        metrics: Metrics
    ) -> FloatingLyricsResolvedLayout {
        guard !lines.isEmpty else {
            let emptyTop: CGFloat = metrics.reservesToolbarSpace ? 36 : (metrics.availableSize.height >= 160 ? 34 : 22)
            return .init(mainLines: [], cornerLine: nil, arrangement: .stacked, contentScale: 1.0,
                         groupSpacing: metrics.defaultGroupSpacing, topPadding: emptyTop, bottomPadding: 22)
        }
        let resolvedSlots = slotState ?? stepSlotState(previous: .empty, lines: lines, mode: metrics.overlapMode)
        var safe = metrics
        let fallback = FloatingLyricsWindowGeometry.defaultSize
        let rawW = safe.availableSize.width.isFinite && safe.availableSize.width > 1 ? safe.availableSize.width : fallback.width
        let rawH = safe.availableSize.height.isFinite && safe.availableSize.height > 1 ? safe.availableSize.height : fallback.height
        safe.availableSize = CGSize(width: floor(rawW), height: floor(rawH))
        let key = CacheKey(
            lines: lines.map(\.contentLineKey), mainLineIds: resolvedSlots.mainLineIds, cornerLineId: resolvedSlots.cornerLineId,
            widthBucket: Int(safe.availableSize.width), heightBucket: Int(safe.availableSize.height),
            originalFontBucket: d10(safe.originalFontSize), pronunciationFontBucket: d10(safe.pronunciationFontSize),
            translationFontBucket: d10(safe.translationFontSize), spacingBucket: d10(safe.characterSpacing),
            wrappedSpacingBucket: d10(safe.wrappedLineSpacing), translationSpacingBucket: d10(safe.translationSpacing),
            horizontalPaddingBucket: d10(safe.horizontalPadding), defaultGroupSpacingBucket: d10(safe.defaultGroupSpacing),
            compactGroupSpacingBucket: d10(safe.compactGroupSpacing), overlapMode: safe.overlapMode,
            fontWeight: safe.fontWeight, shadowStyle: safe.shadowStyle,
            karaokeHighlightEnabled: safe.karaokeHighlightEnabled, reservesToolbarSpace: safe.reservesToolbarSpace
        )
        let decision = cache[key] ?? {
            let computed = computeDecision(lines: lines, slotState: resolvedSlots, metrics: safe)
            if cacheOrder.count >= cacheLimit { cache.removeValue(forKey: cacheOrder.removeFirst()) }
            cacheOrder.append(key); cache[key] = computed
            return computed
        }()
        let toDisplay: (LineSlot) -> FloatingLyricsResolvedLayout.DisplayedLine = {
            .init(line: lines[$0.index], isVisualBackground: $0.isVisualBackground,
                  isCompactSecondary: $0.isCompactSecondary, fontScaleMultiplier: $0.fontScaleMultiplier)
        }
        return .init(mainLines: decision.mainSlots.map(toDisplay), cornerLine: decision.cornerSlot.map(toDisplay),
                     arrangement: decision.arrangement, contentScale: decision.contentScale,
                     groupSpacing: decision.groupSpacing, topPadding: decision.topPadding, bottomPadding: decision.bottomPadding)
    }

    /// 供角落伴唱胶囊计算紧凑自然宽（含尾随 `.kern` 收敛与 `@MainActor` 32 条有界缓存）。
    static func measureSingleLineWidth(_ text: String, fontSize: CGFloat, weight: NSFont.Weight, characterSpacing: CGFloat) -> CGFloat {
        let key = WidthCacheKey(
            text: text, fontSizeBucket: d10(fontSize), spacingBucket: d10(characterSpacing),
            weightBucket: Int((weight.rawValue * 1_000).rounded())
        )
        if let cached = widthCache[key] { return cached }
        let width = measureTextSize(text, font: .systemFont(ofSize: fontSize, weight: weight),
                                    spacing: characterSpacing, lineSpacing: 2, width: .greatestFiniteMagnitude).width
        if widthCacheOrder.count >= cacheLimit { widthCache.removeValue(forKey: widthCacheOrder.removeFirst()) }
        widthCacheOrder.append(key); widthCache[key] = width
        return width
    }

    private static func d10(_ value: CGFloat) -> Int { Int((value * 10).rounded()) }
    nonisolated private static func isOpeningParen(_ char: Character) -> Bool { char == "(" || char == "（" }
    nonisolated private static func isClosingParen(_ char: Character) -> Bool { char == ")" || char == "）" }

    nonisolated fileprivate static func selectFocusIndex(in lines: [FloatingLyricsPresentation.Line]) -> Int {
        let primary = lines.indices.filter { !isVisualBackground(lines[$0]) }
        let pool = primary.isEmpty ? Array(lines.indices) : primary
        if let maxMs = pool.compactMap({ lines[$0].startMs }).max(), let hit = pool.first(where: { lines[$0].startMs == maxMs }) {
            return hit
        }
        return pool.last ?? 0
    }
}

// MARK: - 各模式排版决策与高度估算

extension FloatingLyricsLayoutPolicy {
    private static func singleSlot(at index: Int, in lines: [FloatingLyricsPresentation.Line]) -> LineSlot {
        let isBg = isVisualBackground(lines[index]), scale: CGFloat = isBg ? backgroundVocalScale : 1
        return .init(index: index, isVisualBackground: isBg, isCompactSecondary: false, fontScaleMultiplier: scale)
    }

    private static func computeDecision(
        lines: [FloatingLyricsPresentation.Line], slotState: FloatingLyricsSlotState, metrics: Metrics
    ) -> CachedDecision {
        let indexById = Dictionary(uniqueKeysWithValues: lines.enumerated().map { ($0.element.id, $0.offset) })
        let raw: CachedDecision
        switch metrics.overlapMode {
        case .singleLine:
            let idx = slotState.mainLineIds.first.flatMap { indexById[$0] } ?? selectFocusIndex(in: lines)
            raw = makeDecision(slots: ([singleSlot(at: idx, in: lines)], nil), arrangement: .stacked,
                               lines: lines, style: (1.0, metrics.defaultGroupSpacing), metrics: metrics)
        case .cornerCompanion:
            let mains = slotState.mainLineIds.compactMap { indexById[$0] }.map { singleSlot(at: $0, in: lines) }
            let corner = slotState.cornerLineId.flatMap { indexById[$0] }.map {
                LineSlot(index: $0, isVisualBackground: isVisualBackground(lines[$0]), isCompactSecondary: true, fontScaleMultiplier: 1)
            }
            raw = makeDecision(slots: (mains, corner), arrangement: .stacked,
                               lines: lines, style: (1.0, metrics.defaultGroupSpacing), metrics: metrics)
        case .fixedSplit: raw = resolveFixedSplit(lines: lines, slotState: slotState, indexById: indexById, metrics: metrics)
        case .compactMultiLine: raw = resolveCompactStacked(lines: lines, metrics: metrics)
        }
        guard !metrics.reservesToolbarSpace, metrics.availableSize.height < 160, raw.topPadding < 34,
              measureMainHeight(raw, lines: lines, metrics: metrics) > metrics.availableSize.height + 0.5 else { return raw }
        return .init(mainSlots: raw.mainSlots, cornerSlot: raw.cornerSlot, arrangement: raw.arrangement,
                     contentScale: raw.contentScale, groupSpacing: raw.groupSpacing,
                     topPadding: max(34, raw.topPadding), bottomPadding: raw.bottomPadding)
    }

    private static func resolveFixedSplit(
        lines: [FloatingLyricsPresentation.Line], slotState: FloatingLyricsSlotState, indexById: [UUID: Int], metrics: Metrics
    ) -> CachedDecision {
        let mains = slotState.mainLineIds.compactMap { indexById[$0] }.map { singleSlot(at: $0, in: lines) }
        let corner = slotState.cornerLineId.flatMap { indexById[$0] }.map { idx -> LineSlot in
            let isBg = isVisualBackground(lines[idx])
            return .init(index: idx, isVisualBackground: isBg, isCompactSecondary: true,
                         fontScaleMultiplier: isBg ? fixedSplitSecondaryScale : 0.90)
        }
        let usableWidth = max(40, metrics.availableSize.width - metrics.horizontalPadding * 2)
        guard usableWidth >= minimumFixedSplitUsableWidth else {
            let fallback = !mains.isEmpty ? mains : (corner.map { [$0] } ?? [singleSlot(at: 0, in: lines)])
            return makeDecision(slots: (fallback, nil), arrangement: .stacked, lines: lines,
                                style: (1.0, metrics.defaultGroupSpacing), metrics: metrics)
        }
        let budget = usableWidth - fixedSplitColumnGap, leftWidth = floor(budget * fixedSplitLeftRatio)
        return makeDecision(slots: (mains, corner),
                            arrangement: .fixedSplit(leftWidth: leftWidth, rightWidth: budget - leftWidth, columnGap: fixedSplitColumnGap),
                            lines: lines, style: (1.0, metrics.defaultGroupSpacing), metrics: metrics)
    }

    private static func resolveCompactStacked(lines: [FloatingLyricsPresentation.Line], metrics: Metrics) -> CachedDecision {
        let candidates = compactStackedCandidates(for: lines)
        let build: (CGFloat) -> (CachedDecision, CGFloat) = { scale in
            let decision = makeDecision(slots: (candidates, nil), arrangement: .stacked, lines: lines,
                                        style: (scale, metrics.compactGroupSpacing), metrics: metrics)
            return (decision, measureMainHeight(decision, lines: lines, metrics: metrics))
        }
        let (full, fullH) = build(1.0)
        if fullH <= metrics.availableSize.height + 0.5 || candidates.count <= 1 { return full }
        let fullPad = full.topPadding + full.bottomPadding
        let initScale = quantizedScale(max(24, metrics.availableSize.height - fullPad) / max(1, fullH - fullPad))
        var (chosen, chosenH) = build(initScale)
        if chosenH > metrics.availableSize.height + 0.5, initScale > minimumCompactContentScale {
            let pad = chosen.topPadding + chosen.bottomPadding
            let retry = quantizedScale(min(initScale, initScale * max(24, metrics.availableSize.height - pad) / max(1, chosenH - pad)))
            (chosen, chosenH) = build(retry)
            if chosenH > metrics.availableSize.height + 0.5, retry > minimumCompactContentScale {
                (chosen, _) = build(minimumCompactContentScale)
            }
        } else if chosenH < metrics.availableSize.height - 12, initScale < 0.99 {
            let (trial, trialH) = build(quantizedScale((initScale + 1.0) * 0.5))
            if trialH <= metrics.availableSize.height + 0.5 { chosen = trial }
        }
        return chosen
    }

    private static func compactStackedCandidates(for lines: [FloatingLyricsPresentation.Line]) -> [LineSlot] {
        guard lines.count >= 2 else { return [singleSlot(at: 0, in: lines)] }
        let focus = selectFocusIndex(in: lines), remaining = lines.indices.filter { $0 != focus }
        let primaries = remaining.filter { !isVisualBackground(lines[$0]) }
        let companion: Int
        if let fs = lines[focus].startMs, let same = primaries.first(where: { lines[$0].startMs == fs }) {
            companion = same
        } else if !primaries.isEmpty {
            companion = primaries.compactMap { lines[$0].startMs }.max()
                .flatMap { ms in primaries.last { lines[$0].startMs == ms } } ?? primaries.last!
        } else {
            let bgId = bestBackgroundId(in: remaining.map { lines[$0] }, matching: [lines[focus]])
            companion = remaining.first { lines[$0].id == bgId } ?? remaining[0]
        }
        let ordered = focus < companion ? [focus, companion] : [companion, focus]
        let mixed = isVisualBackground(lines[ordered[0]]) != isVisualBackground(lines[ordered[1]])
        return ordered.map { idx in
            let isBg = isVisualBackground(lines[idx])
            return .init(index: idx, isVisualBackground: isBg, isCompactSecondary: mixed && isBg,
                         fontScaleMultiplier: mixed ? (isBg ? compactSecondaryScale : 1) : (isBg ? backgroundVocalScale : 1))
        }
    }

    private static func makeDecision(
        slots: (main: [LineSlot], corner: LineSlot?), arrangement: FloatingLyricsArrangement,
        lines: [FloatingLyricsPresentation.Line], style: (contentScale: CGFloat, groupSpacing: CGFloat), metrics: Metrics
    ) -> CachedDecision {
        var maxPad: CGFloat = 18
        let relevant = arrangement == .stacked ? slots.main : (slots.main + (slots.corner.map { [$0] } ?? []))
        for slot in relevant where metrics.karaokeHighlightEnabled && lines[slot.index].hasWordSpans {
            let ks = KaraokeLineStyle.floatingLyrics(
                fontSize: metrics.originalFontSize * slot.fontScaleMultiplier * style.contentScale,
                weight: slot.isVisualBackground ? metrics.fontWeight.backgroundNSWeight : metrics.fontWeight.primaryNSWeight,
                characterSpacing: metrics.characterSpacing,
                lineSpacing: metrics.wrappedLineSpacing,
                isBackground: slot.isVisualBackground,
                shadows: metrics.shadowStyle.karaokeShadows
            )
            maxPad = max(maxPad, ks.shadowPadding)
        }
        let minBleed = max(20, maxPad)
        let top = metrics.reservesToolbarSpace
            ? max(36, minBleed) : (metrics.availableSize.height >= 160 ? max(34, minBleed) : max(22, minBleed))
        return .init(mainSlots: slots.main, cornerSlot: slots.corner, arrangement: arrangement,
                     contentScale: style.contentScale, groupSpacing: style.groupSpacing,
                     topPadding: top, bottomPadding: max(22, minBleed))
    }

    private static func measureMainHeight(
        _ decision: CachedDecision, lines: [FloatingLyricsPresentation.Line], metrics: Metrics
    ) -> CGFloat {
        func sumSlots(_ slots: [LineSlot], width: CGFloat) -> CGFloat {
            CGFloat(max(0, slots.count - 1)) * decision.groupSpacing + slots.reduce(0) {
                $0 + measureLineHeight($1, line: lines[$1.index], width: width, scale: decision.contentScale, metrics: metrics)
            }
        }
        switch decision.arrangement {
        case .stacked:
            let width = max(40, metrics.availableSize.width - metrics.horizontalPadding * 2)
            return decision.topPadding + decision.bottomPadding + sumSlots(decision.mainSlots, width: width)
        case let .fixedSplit(leftWidth, rightWidth, _):
            let leftH = sumSlots(decision.mainSlots, width: leftWidth)
            let rightH = decision.cornerSlot.map { sumSlots([$0], width: rightWidth) } ?? 0
            return max(leftH, rightH) + decision.topPadding + decision.bottomPadding
        }
    }

    private static func measureLineHeight(
        _ slot: LineSlot, line: FloatingLyricsPresentation.Line, width: CGFloat, scale: CGFloat, metrics: Metrics
    ) -> CGFloat {
        let reviewFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let reviewH = ceil(reviewFont.ascender - reviewFont.descender) + 2
        let origFont = NSFont.systemFont(
            ofSize: metrics.originalFontSize * slot.fontScaleMultiplier * scale,
            weight: slot.isVisualBackground ? metrics.fontWeight.backgroundNSWeight : metrics.fontWeight.primaryNSWeight
        )
        var total = measureTextSize(line.text, font: origFont, spacing: metrics.characterSpacing,
                                    lineSpacing: metrics.wrappedLineSpacing, width: width).height + 2
        let sub = scale * (slot.isCompactSecondary ? secondaryAnnotationScale : 1.0)
        for (text, size, needsReview) in [
            (line.pronunciation, metrics.pronunciationFontSize * sub, line.pronunciationNeedsReview),
            (line.translation, metrics.translationFontSize * sub, line.translationNeedsReview)
        ] where text != nil {
            total += metrics.translationSpacing + measureTextSize(
                text!, font: .systemFont(ofSize: size, weight: metrics.fontWeight.annotationNSWeight),
                spacing: metrics.characterSpacing, lineSpacing: metrics.wrappedLineSpacing, width: width
            ).height + 2 + (needsReview ? metrics.translationSpacing + reviewH : 0)
        }
        return total
    }

    private static func measureTextSize(
        _ text: String, font: NSFont, spacing: CGFloat, lineSpacing: CGFloat, width: CGFloat
    ) -> CGSize {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center; paragraph.lineSpacing = lineSpacing; paragraph.lineBreakMode = .byWordWrapping
        let attributed = NSMutableAttributedString(string: text, attributes: [.font: font, .paragraphStyle: paragraph])
        if abs(spacing) > 0.001, let kernRange = KaraokeLineStyle.kernRange(in: text) {
            attributed.addAttribute(.kern, value: spacing, range: kernRange)
        }
        let rect = attributed.boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading]
        )
        return CGSize(width: ceil(rect.width), height: ceil(max(rect.height, ceil(font.ascender - font.descender + font.leading))))
    }

    private static func quantizedScale(_ raw: CGFloat) -> CGFloat {
        max(minimumCompactContentScale, floor(min(max(raw.isFinite ? raw : 1.0, minimumCompactContentScale), 1.0) * 100) / 100)
    }
}
