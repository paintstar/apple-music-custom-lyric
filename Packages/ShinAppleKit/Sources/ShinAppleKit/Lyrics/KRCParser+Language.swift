import Foundation

// domain/lyrics：KRC 元信息标签与 `[language:<base64>]` 内嵌译文/逐词音译解码。

extension KRCParser {

    private struct WordTagMatch {
        var offset: SignedInt64ParseResult
        var duration: SignedInt64ParseResult
        var endIndex: Int
    }

    static func scanKRCBody(
        _ body: String,
        lineStartMs: Int64,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> (text: String, wordSpans: [LyricWordSpan]?)? {
        if body.isEmpty { return ("", nil) }
        let chars = Array(body)
        var lineText = ""
        var spans: [LyricWordSpan] = []
        var activeSpanStart: Int64?
        var activeSpanEnd: Int64?
        var activeWord = ""
        var hasWordTag = false
        var pos = 0

        func flushActiveWord() {
            guard !activeWord.isEmpty else { return }
            let location = lineText.utf16.count
            lineText.append(activeWord)
            let length = activeWord.utf16.count
            if let start = activeSpanStart, let end = activeSpanEnd,
               length > 0, !activeWord.trimmed().isEmpty {
                spans.append(
                    LyricWordSpan(utf16Location: location, utf16Length: length, startMs: start, endMs: end)
                )
            }
            activeWord = ""
        }

        while pos < chars.count {
            if chars[pos] == "<", let match = matchKRCWordTag(in: chars, from: pos) {
                hasWordTag = true
                flushActiveWord()
                guard let resolved = resolveWordTiming(
                    match: match,
                    lineStartMs: lineStartMs,
                    position: position,
                    diagnostics: &diagnostics
                ) else {
                    return nil
                }
                activeSpanStart = resolved.startMs
                activeSpanEnd = resolved.endMs
                pos = match.endIndex + 1
                continue
            }
            activeWord.append(chars[pos])
            pos += 1
        }
        flushActiveWord()
        return hasWordTag ? (lineText, spans.isEmpty ? nil : spans) : (body.trimmed(), nil)
    }

    static func containsKRCWordTag(in body: String) -> Bool {
        let chars = Array(body)
        var pos = 0
        while pos < chars.count {
            if chars[pos] == "<", matchKRCWordTag(in: chars, from: pos) != nil {
                return true
            }
            pos += 1
        }
        return false
    }

    private static func resolveWordTiming(
        match: WordTagMatch,
        lineStartMs: Int64,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> (startMs: Int64, endMs: Int64)? {
        guard let offset = clampWordComponent(
            match.offset, label: "词偏移", position: position, diagnostics: &diagnostics
        ),
        let duration = clampWordComponent(
            match.duration, label: "词持续时长", position: position, diagnostics: &diagnostics
        ) else {
            return nil
        }
        guard let startMs = LRCTagScanner.checkedAdd(lineStartMs, offset),
              let endMs = LRCTagScanner.checkedAdd(startMs, duration) else {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .error,
                    code: .wordTimestampOutOfRange,
                    message: "KRC 词起止时间之和超出 Int64 毫秒范围。",
                    position: position
                )
            )
            return nil
        }
        return (startMs, endMs)
    }

    private static func clampWordComponent(
        _ parsed: SignedInt64ParseResult,
        label: String,
        position: DiagnosticPosition,
        diagnostics: inout [LyricDiagnostic]
    ) -> Int64? {
        switch parsed {
        case .valid(let value):
            if value < 0 {
                diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .negativeDurationClamped,
                        message: "KRC \(label)为负值，已按 0 毫秒裁剪。",
                        position: position
                    )
                )
                return 0
            }
            return value
        case .overflow, .invalid:
            diagnostics.append(
                LyricDiagnostic(
                    severity: .error,
                    code: .wordTimestampOutOfRange,
                    message: "KRC \(label)数值溢出，拒绝继续解析该行。",
                    position: position
                )
            )
            return nil
        }
    }

    private static func matchKRCWordTag(in chars: [Character], from start: Int) -> WordTagMatch? {
        guard start < chars.count, chars[start] == "<" else { return nil }
        guard let close = chars[(start + 1)...].firstIndex(of: ">") else { return nil }
        let inner = String(chars[(start + 1)..<close])
        let parts = inner.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 3 || parts.count == 2 else { return nil }
        let offset = LyricRichFormatSupport.parseSignedInt64(String(parts[0]))
        let duration = LyricRichFormatSupport.parseSignedInt64(String(parts[1]))
        guard offset != .invalid, duration != .invalid else { return nil }
        if parts.count == 3, LyricRichFormatSupport.parseSignedInt64(String(parts[2])) == .invalid {
            return nil
        }
        return WordTagMatch(offset: offset, duration: duration, endIndex: close)
    }

    private struct KRCLanguagePayload: Decodable {
        var version: Int?
        var content: [KRCLanguageTrack]
    }

    private struct KRCLanguageTrack: Decodable {
        var type: Int
        var language: Int?
        var lyricContent: [[String]]
    }

    static func applyMetadataTag(
        key: String,
        value: String,
        position: DiagnosticPosition,
        state: inout ParseState
    ) {
        let lowered = key.lowercased()
        if lowered == "offset" {
            if let parsed = LRCTagScanner.parseOffsetMs(value) {
                if state.offsetMs != nil {
                    state.diagnostics.append(
                        LyricDiagnostic(
                            severity: .warning,
                            code: .offsetSuperseded,
                            message: "发现重复 offset 标签：采用最后一个有效值（覆盖第 \(state.lastOffsetLine ?? 0) 行）。",
                            position: position
                        )
                    )
                }
                state.offsetMs = parsed
                state.lastOffsetLine = position.line
            } else {
                state.diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .offsetInvalid,
                        message: "offset 值「\(value)」不是整数毫秒，已忽略。",
                        position: position
                    )
                )
            }
            return
        }
        if lowered == "language" {
            // 巨型 [language:...] 原始 Base64 不写入展示 metadata。
            state.languageRecords.append(LanguageTagRecord(base64: value, position: position))
            return
        }
        state.metadata[key, default: []].append(value)
    }

    static func applyEmbeddedLanguages(state: inout ParseState) {
        guard !state.languageRecords.isEmpty else { return }
        let docSample = state.lines.map(\.text).joined(separator: " ")
        let inferredDocLang: String? = LyricRichFormatSupport.containsKana(docSample)
            ? "ja"
            : (LyricRichFormatSupport.containsHangul(docSample) ? "ko" : nil)

        for record in state.languageRecords {
            guard !record.base64.isEmpty,
                  let data = Data(base64Encoded: record.base64, options: .ignoreUnknownCharacters),
                  let payload = try? JSONDecoder().decode(KRCLanguagePayload.self, from: data) else {
                state.diagnostics.append(
                    LyricDiagnostic(
                        severity: .warning,
                        code: .embeddedLanguageInvalid,
                        message: "KRC 内嵌 [language:...] Base64/JSON 无法解码，已跳过并保留原文歌词。",
                        position: record.position
                    )
                )
                continue
            }

            for track in payload.content {
                applyLanguageTrack(
                    track,
                    position: record.position,
                    inferredDocLang: inferredDocLang,
                    state: &state
                )
            }
        }
    }

    private static func applyLanguageTrack(
        _ track: KRCLanguageTrack,
        position: DiagnosticPosition,
        inferredDocLang: String?,
        state: inout ParseState
    ) {
        guard track.type == 0 || track.type == 1 else { return }
        let timedCount = state.timedLineIndices.count
        if track.lyricContent.count != timedCount {
            state.diagnostics.append(
                LyricDiagnostic(
                    severity: .warning,
                    code: .embeddedLanguageLineCountMismatch,
                    message: "KRC 内嵌译文/音译行数（\(track.lyricContent.count)）与定时歌词行数（\(timedCount)）不一致，已按较短长度安全对齐。",
                    position: position
                )
            )
        }
        let alignedCount = min(track.lyricContent.count, timedCount)
        for offset in 0..<alignedCount {
            let lineIndex = state.timedLineIndices[offset]
            let items = track.lyricContent[offset]
            if track.type == 1 {
                let text = items.joined().trimmed()
                guard !text.isEmpty, state.lines[lineIndex].translations["zh-Hans"] == nil else { continue }
                state.lines[lineIndex].translations["zh-Hans"] = Translation(
                    text: text,
                    source: .imported,
                    needsReview: false
                )
            } else if track.type == 0 {
                let tokens = items.map { $0.trimmed() }.filter { !$0.isEmpty }
                let text = tokens.joined(separator: " ")
                guard !text.isEmpty, state.lines[lineIndex].pronunciation == nil else { continue }
                let style = LyricRichFormatSupport.inferPronunciationStyle(
                    lang: nil,
                    romanText: text,
                    sourceText: state.lines[lineIndex].text,
                    documentLanguage: inferredDocLang
                )
                state.lines[lineIndex].pronunciation = LinePronunciation(
                    style: style,
                    text: text,
                    source: .imported(),
                    needsReview: false
                )
            }
        }
    }
}
