import Foundation

// domain/lyrics：TTML / AMLL 逐字与行级歌词解析器。
// 零第三方依赖，仅使用 Foundation.XMLParser；强制禁外部实体与 DOCTYPE/ENTITY。

enum TTMLParser {

    /// 解析 TTML XML 文本并返回 `LyricParseResult`。
    /// - Note: 解除原始物理换行 10,000 行上限，改为限制产出的 `lines.count <= options.maxLines` 与 wordSpans 上限。
    static func parse(
        text: String,
        filename: String?,
        options: LyricParseOptions
    ) throws -> LyricParseResult {
        if let dtdLine = detectForbiddenDTDDeclarationLine(in: text) {
            let diagnostic = LyricDiagnostic(
                severity: .error,
                code: .xmlParseError,
                message: "检测到被禁止的 XML DTD/实体声明（<!DOCTYPE 或 <!ENTITY），已拒绝解析。",
                position: DiagnosticPosition(line: dtdLine)
            )
            let document = LyricDocument(
                sourceFormat: .ttml,
                originalText: LyricRichFormatSupport.storedOriginalText(text, format: .ttml, options: options),
                originalFilename: filename,
                lines: []
            )
            return LyricParseResult(document: document, diagnostics: [diagnostic])
        }

        let collector = TTMLXMLCollector(options: options)
        let xmlParser = XMLParser(data: Data(text.utf8))
        xmlParser.shouldResolveExternalEntities = false
        xmlParser.shouldProcessNamespaces = false
        xmlParser.shouldReportNamespacePrefixes = false
        xmlParser.delegate = collector

        let succeeded = xmlParser.parse()
        if let limitError = collector.limitError {
            throw limitError
        }

        var diagnostics = collector.diagnostics
        if !succeeded {
            if let syntaxError = collector.xmlSyntaxError {
                diagnostics.append(syntaxError)
            } else {
                diagnostics.append(
                    LyricDiagnostic(
                        severity: .error,
                        code: .xmlParseError,
                        message: "TTML XML 解析失败。",
                        position: DiagnosticPosition(line: xmlParser.lineNumber > 0 ? xmlParser.lineNumber : nil)
                    )
                )
            }
            let document = LyricDocument(
                sourceLanguage: collector.documentLanguage,
                sourceFormat: .ttml,
                originalText: LyricRichFormatSupport.storedOriginalText(text, format: .ttml, options: options),
                originalFilename: filename,
                metadata: collector.metadata,
                lines: []
            )
            return LyricParseResult(document: document, diagnostics: diagnostics)
        }

        let builtLines = try buildLines(from: collector, options: options, diagnostics: &diagnostics)
        let sortedLines = LyricsParser.sortLines(builtLines)

        let document = LyricDocument(
            sourceLanguage: collector.documentLanguage,
            sourceFormat: .ttml,
            sourceOffsetMs: 0,
            originalText: LyricRichFormatSupport.storedOriginalText(text, format: .ttml, options: options),
            originalFilename: filename,
            metadata: collector.metadata,
            lines: sortedLines
        )
        return LyricParseResult(document: document, diagnostics: diagnostics)
    }

    /// 预检拒绝 `<!DOCTYPE` / `<!ENTITY`（大小写不敏感），防 XXE 与实体膨胀攻击。
    static func detectForbiddenDTDDeclarationLine(in text: String) -> Int? {
        let upper = text.uppercased()
        let targets = ["<!DOCTYPE", "<!ENTITY"]
        var earliest: String.Index?
        for target in targets {
            if let range = upper.range(of: target) {
                if earliest == nil || range.lowerBound < earliest! {
                    earliest = range.lowerBound
                }
            }
        }
        guard let hitIndex = earliest else { return nil }
        var lineNumber = 1
        for scalar in upper[..<hitIndex].unicodeScalars where scalar == "\n" {
            lineNumber += 1
        }
        return lineNumber
    }

    // MARK: - 构建 LyricLine（主句 + 背景和声 + 双轨译文/注音合并）

    private struct VocalBuildContext {
        var isBackground: Bool
        var parentLineId: UUID?
        var inheritedStartMs: Int64?
        var inheritedEndMs: Int64?
        var inheritedAgentId: String?
        var sidecarTranslations: [TTMLSidecarEntry]
        var sidecarTransliterations: [TTMLSidecarEntry]
        var documentLanguage: String?
    }

    private static func buildLines(
        from collector: TTMLXMLCollector,
        options: LyricParseOptions,
        diagnostics: inout [LyricDiagnostic]
    ) throws -> [LyricLine] {
        var output: [LyricLine] = []
        var totalWordSpans = 0
        var maxMainStartSoFar: Int64?

        for paragraph in collector.paragraphs {
            let sidecarTrans = paragraph.itunesKey.flatMap { collector.sidecarTranslations[$0] } ?? []
            let sidecarTranslit = paragraph.itunesKey.flatMap { collector.sidecarTransliterations[$0] } ?? []

            let mainContext = VocalBuildContext(
                isBackground: false,
                parentLineId: nil,
                inheritedStartMs: nil,
                inheritedEndMs: nil,
                inheritedAgentId: nil,
                sidecarTranslations: sidecarTrans,
                sidecarTransliterations: sidecarTranslit,
                documentLanguage: collector.documentLanguage
            )
            let mainLine = buildVocalLine(builder: paragraph.main, context: mainContext, diagnostics: &diagnostics)

            if let mainLine {
                if let start = mainLine.startMs {
                    if let maxSeen = maxMainStartSoFar, start < maxSeen {
                        diagnostics.append(
                            LyricDiagnostic(
                                severity: .warning,
                                code: .outOfOrderTimestamps,
                                message: "TTML 段落时间戳乱序，已按时间稳定排序，不丢行。",
                                position: DiagnosticPosition(line: paragraph.main.lineNumber)
                            )
                        )
                    }
                    maxMainStartSoFar = max(maxMainStartSoFar ?? start, start)
                }
                try recordLineLimits(mainLine, linesCount: output.count + 1, totalWordSpans: &totalWordSpans, options: options)
                output.append(mainLine)
            }

            let bgContext = VocalBuildContext(
                isBackground: true,
                parentLineId: mainLine?.id,
                inheritedStartMs: mainLine?.startMs,
                inheritedEndMs: mainLine?.endMs,
                inheritedAgentId: mainLine?.agentId,
                sidecarTranslations: sidecarTrans,
                sidecarTransliterations: sidecarTranslit,
                documentLanguage: collector.documentLanguage
            )
            for bgBuilder in paragraph.backgrounds {
                guard let bgLine = buildVocalLine(builder: bgBuilder, context: bgContext, diagnostics: &diagnostics) else {
                    continue
                }
                try recordLineLimits(bgLine, linesCount: output.count + 1, totalWordSpans: &totalWordSpans, options: options)
                output.append(bgLine)
            }
        }
        return output
    }

    private static func recordLineLimits(
        _ line: LyricLine,
        linesCount: Int,
        totalWordSpans: inout Int,
        options: LyricParseOptions
    ) throws {
        if linesCount > options.maxLines {
            throw LyricParseError.tooManyLines(limit: options.maxLines, actual: linesCount)
        }
        if let spans = line.wordSpans {
            if spans.count > options.maxWordSpansPerLine {
                throw LyricParseError.tooManyWordSpans(limit: options.maxWordSpansPerLine, actual: spans.count)
            }
            totalWordSpans += spans.count
            if totalWordSpans > options.maxTotalWordSpans {
                throw LyricParseError.tooManyWordSpans(limit: options.maxTotalWordSpans, actual: totalWordSpans)
            }
        }
    }

    private static func buildVocalLine(
        builder: TTMLVocalBuilder,
        context: VocalBuildContext,
        diagnostics: inout [LyricDiagnostic]
    ) -> LyricLine? {
        guard !builder.hasError else { return nil }

        let rawSpans = builder.spans.isEmpty ? nil : builder.spans
        let normalized = context.isBackground
            ? LyricRichFormatSupport.stripOuterParentheses(builder.text, spans: rawSpans)
            : LyricRichFormatSupport.trimTextAndSpans(builder.text, spans: rawSpans)
        let spans = normalized.spans

        // 背景和声未写 begin 时：若有逐字 spans，优先由 spans 回填，避免被主句 startMs 拉早；
        // 仅无逐字时间片的纯行级背景和声才回退继承主句起止时间。
        let shouldInheritBackgroundTiming = context.isBackground && builder.beginMs == nil && spans == nil
        var startMs = builder.beginMs ?? (shouldInheritBackgroundTiming ? context.inheritedStartMs : nil)
        var endMs = builder.endMs ?? (shouldInheritBackgroundTiming ? context.inheritedEndMs : nil)

        if let spans,
           let minWordStart = spans.map(\.startMs).min(),
           let maxWordEnd = spans.map(\.endMs).max() {
            startMs = startMs.map { min($0, minWordStart) } ?? minWordStart
            if let existingEnd = endMs {
                if maxWordEnd > existingEnd {
                    diagnostics.append(
                        LyricDiagnostic(
                            severity: .warning,
                            code: .lineEndAdjustedToWordSpan,
                            message: "TTML 末词结束时间晚于段落结束时间，已扩展行 endMs。",
                            position: DiagnosticPosition(line: builder.lineNumber)
                        )
                    )
                    endMs = maxWordEnd
                }
            } else {
                endMs = maxWordEnd
            }
        }

        if let start = startMs, let end = endMs, end < start {
            endMs = start
        }

        // 无时间且无正文的空段落丢弃；带时间的空段落保留为间奏/清屏边界。
        if startMs == nil && normalized.text.isEmpty {
            return nil
        }

        let translations = mergeTranslations(
            inline: builder.translations,
            sidecar: context.sidecarTranslations,
            isBackground: context.isBackground
        )
        let pronunciation = mergePronunciation(
            inline: builder.roman,
            sidecar: context.sidecarTransliterations,
            isBackground: context.isBackground,
            sourceText: normalized.text,
            documentLanguage: context.documentLanguage
        )

        return LyricLine(
            startMs: startMs,
            text: normalized.text,
            translations: translations,
            pronunciation: pronunciation,
            endMs: startMs != nil ? endMs : nil,
            wordSpans: startMs != nil ? spans : nil,
            agentId: builder.agentId ?? context.inheritedAgentId,
            isBackground: context.isBackground ? true : nil,
            parentLineId: context.isBackground ? context.parentLineId : nil
        )
    }

    private static func mergeTranslations(
        inline: [TTMLInlineTranslation],
        sidecar: [TTMLSidecarEntry],
        isBackground: Bool
    ) -> [String: Translation] {
        var result: [String: Translation] = [:]
        for entry in inline {
            let text = isBackground
                ? LyricRichFormatSupport.stripOuterParentheses(entry.text, spans: nil).text
                : entry.text.trimmed()
            guard !text.isEmpty else { continue }
            let key = LyricRichFormatSupport.normalizeTranslationLanguageKey(entry.lang, fallbackText: text)
            if result[key] == nil {
                result[key] = Translation(text: text, source: .imported, needsReview: false)
            }
        }
        for entry in sidecar {
            let rawText = isBackground ? (entry.backgroundText ?? "") : entry.mainText
            let text = isBackground
                ? LyricRichFormatSupport.stripOuterParentheses(rawText, spans: nil).text
                : rawText.trimmed()
            guard !text.isEmpty else { continue }
            let key = LyricRichFormatSupport.normalizeTranslationLanguageKey(entry.lang, fallbackText: text)
            if result[key] == nil {
                result[key] = Translation(text: text, source: .imported, needsReview: false)
            }
        }
        return result
    }

    private static func mergePronunciation(
        inline: TTMLInlineRoman?,
        sidecar: [TTMLSidecarEntry],
        isBackground: Bool,
        sourceText: String,
        documentLanguage: String?
    ) -> LinePronunciation? {
        if let inline {
            let text = isBackground
                ? LyricRichFormatSupport.stripOuterParentheses(inline.text, spans: nil).text
                : inline.text.trimmed()
            if !text.isEmpty {
                let style = LyricRichFormatSupport.inferPronunciationStyle(
                    lang: inline.lang,
                    romanText: text,
                    sourceText: sourceText,
                    documentLanguage: documentLanguage
                )
                return LinePronunciation(style: style, text: text, source: .imported(), needsReview: false)
            }
        }
        for entry in sidecar {
            let rawText = isBackground ? (entry.backgroundText ?? "") : entry.mainText
            let text = isBackground
                ? LyricRichFormatSupport.stripOuterParentheses(rawText, spans: nil).text
                : rawText.trimmed()
            guard !text.isEmpty else { continue }
            let style = LyricRichFormatSupport.inferPronunciationStyle(
                lang: entry.lang,
                romanText: text,
                sourceText: sourceText,
                documentLanguage: documentLanguage
            )
            return LinePronunciation(style: style, text: text, source: .imported(), needsReview: false)
        }
        return nil
    }
}
