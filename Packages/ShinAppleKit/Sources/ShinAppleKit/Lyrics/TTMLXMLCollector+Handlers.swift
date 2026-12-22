import Foundation

// domain/lyrics：TTMLXMLCollector 的开始元素分发与头部/正文节点入栈处理。

extension TTMLXMLCollector {

    func dispatchStartElement(
        local: String,
        attrs: [String: String],
        lineNumber: Int,
        columnNumber: Int?,
        parser: XMLParser
    ) {
        if handleHeaderMetadataStart(local: local, attrs: attrs, lineNumber: lineNumber)
            || handleSidecarContainerStart(local: local, attrs: attrs) {
            return
        }
        switch local {
        case "body":
            stack.append(.body)
        case "div":
            stack.append(.div)
        case "p":
            handleParagraphStart(attrs, lineNumber: lineNumber, columnNumber: columnNumber, parser: parser)
        case "span":
            handleSpanStart(attrs, lineNumber: lineNumber, columnNumber: columnNumber)
        case "br":
            appendBreakGapToActiveVocal()
            stack.append(.passthrough)
        default:
            stack.append(.passthrough)
        }
    }

    private func handleHeaderMetadataStart(
        local: String,
        attrs: [String: String],
        lineNumber: Int
    ) -> Bool {
        switch local {
        case "tt":
            if let lang = Self.attr(attrs, local: "lang", preferred: ["xml:lang", "lang"]),
               !lang.trimmed().isEmpty {
                documentLanguage = lang.trimmed()
            }
            stack.append(.root)
        case "head":
            stack.append(.head)
        case "metadata":
            stack.append(.metadata)
        case "agent":
            handleAgentStart(attrs)
            stack.append(.passthrough)
        case "meta":
            handleAMLLMetaStart(attrs, lineNumber: lineNumber)
            stack.append(.passthrough)
        default:
            return false
        }
        return true
    }

    private func handleSidecarContainerStart(local: String, attrs: [String: String]) -> Bool {
        switch local {
        case "iTunesMetadata":
            stack.append(.iTunesMetadata)
        case "translations":
            stack.append(.translations)
        case "translation":
            stack.append(.translation(lang: Self.attr(attrs, local: "lang", preferred: ["xml:lang", "lang"])))
        case "transliterations":
            stack.append(.transliterations)
        case "transliteration":
            stack.append(.transliteration(lang: Self.attr(attrs, local: "lang", preferred: ["xml:lang", "lang"])))
        case "text":
            handleSidecarTextStart(attrs)
        default:
            return false
        }
        return true
    }

    private func handleAgentStart(_ attrs: [String: String]) {
        guard let agentId = Self.attr(attrs, local: "id", preferred: ["xml:id", "id"])?.trimmed(),
              !agentId.isEmpty else { return }
        let typeValue = Self.attr(attrs, local: "type", preferred: ["type"])?.trimmed()
        let storedType = (typeValue?.isEmpty == false) ? typeValue! : "person"
        metadata["agent:\(agentId)", default: []].append(storedType)
    }

    private func handleAMLLMetaStart(_ attrs: [String: String], lineNumber: Int) {
        guard let rawKey = Self.attr(attrs, local: "key", preferred: ["key"])?.trimmed(),
              !rawKey.isEmpty,
              let rawValue = Self.attr(attrs, local: "value", preferred: ["value"]) else { return }
        let trimmedValue = rawValue.trimmed()
        guard !trimmedValue.isEmpty else { return }

        let knownMapping: [String: String] = [
            "musicName": "ti",
            "artists": "ar",
            "album": "al",
            "ttmlAuthorGithubLogin": "by"
        ]
        if let mappedKey = knownMapping[rawKey] {
            metadata[mappedKey, default: []].append(trimmedValue)
            return
        }
        let truncated = LyricRichFormatSupport.truncateUTF8(
            trimmedValue,
            maxBytes: LyricRichFormatSupport.unknownMetadataMaxUTF8Bytes
        )
        if truncated.truncated {
            diagnostics.append(
                LyricDiagnostic(
                    severity: .warning,
                    code: .metadataValueTruncated,
                    message: "未知自定义元信息「\(rawKey)」长度超过 1 KiB，已截断保留。",
                    position: DiagnosticPosition(line: lineNumber)
                )
            )
        }
        metadata[rawKey, default: []].append(truncated.text)
    }

    private func handleSidecarTextStart(_ attrs: [String: String]) {
        guard let forKey = Self.attr(attrs, local: "for", preferred: ["for"])?.trimmed(),
              !forKey.isEmpty,
              let container = nearestSidecarContainer() else {
            stack.append(.passthrough)
            return
        }
        let overrideLang = Self.attr(attrs, local: "lang", preferred: ["xml:lang", "lang"])
        stack.append(
            .sidecarText(TTMLSidecarBuffer(kind: container.kind, forKey: forKey, lang: overrideLang ?? container.lang))
        )
    }

    private func nearestSidecarContainer() -> (kind: TTMLSidecarBuffer.Kind, lang: String?)? {
        for frame in stack.reversed() {
            switch frame {
            case .translation(let lang): return (.translation, lang)
            case .transliteration(let lang): return (.transliteration, lang)
            case .translations: return (.translation, nil)
            case .transliterations: return (.transliteration, nil)
            default: continue
            }
        }
        return nil
    }

    private func handleParagraphStart(
        _ attrs: [String: String],
        lineNumber: Int,
        columnNumber: Int?,
        parser: XMLParser
    ) {
        estimatedLineCount += 1
        if estimatedLineCount > options.maxLines {
            limitError = .tooManyLines(limit: options.maxLines, actual: estimatedLineCount)
            parser.abortParsing()
            return
        }
        let timing = parseTimingAttributes(attrs, lineNumber: lineNumber, columnNumber: columnNumber)
        let agent = Self.attr(attrs, local: "agent", preferred: ["ttm:agent", "agent"])?.trimmed()
        let key = Self.attr(attrs, local: "key", preferred: ["itunes:key", "key"])?.trimmed()
        var main = TTMLVocalBuilder(
            beginMs: timing.beginMs,
            endMs: timing.endMs,
            agentId: agent?.isEmpty == false ? agent : nil,
            lineNumber: lineNumber
        )
        main.hasError = timing.hasError
        stack.append(.paragraph(TTMLCollectedParagraph(itunesKey: key?.isEmpty == false ? key : nil, main: main)))
    }

    private func handleSpanStart(_ attrs: [String: String], lineNumber: Int, columnNumber: Int?) {
        let ruby = Self.attr(attrs, local: "ruby", preferred: ["tts:ruby", "ruby"])?.trimmed().lowercased()
        if ruby == "text" || ruby == "textcontainer" || ruby == "delimiter" {
            stack.append(.rubyAnnotation)
            return
        }
        let role = Self.attr(attrs, local: "role", preferred: ["ttm:role", "role"])?.trimmed().lowercased()

        if isInsideSidecarText {
            let isBg = role == "x-bg" || isInsideSidecarBackgroundSpan
            stack.append(.sidecarSpan(isBackground: isBg, text: ""))
            return
        }
        if isInsideInlineAnnotation || !isInsideParagraph {
            stack.append(.passthrough)
            return
        }
        if role == "x-bg" {
            let timing = parseTimingAttributes(attrs, lineNumber: lineNumber, columnNumber: columnNumber)
            let agent = Self.attr(attrs, local: "agent", preferred: ["ttm:agent", "agent"])?.trimmed()
            var builder = TTMLVocalBuilder(
                beginMs: timing.beginMs,
                endMs: timing.endMs,
                agentId: agent?.isEmpty == false ? agent : nil,
                lineNumber: lineNumber
            )
            builder.hasError = timing.hasError
            stack.append(.backgroundSpan(builder))
            return
        }
        if role == "x-translation" {
            let lang = Self.attr(attrs, local: "lang", preferred: ["xml:lang", "lang"])
            stack.append(.inlineTranslation(lang: lang, forBackground: isInsideBackgroundSpan, text: ""))
            return
        }
        if role == "x-roman" {
            let lang = Self.attr(attrs, local: "lang", preferred: ["xml:lang", "lang"])
            stack.append(.inlineRoman(lang: lang, forBackground: isInsideBackgroundSpan, text: ""))
            return
        }
        if attrs["begin"] != nil || attrs["end"] != nil || attrs["dur"] != nil {
            let timing = parseTimingAttributes(attrs, lineNumber: lineNumber, columnNumber: columnNumber)
            stack.append(.wordSpan(startMs: timing.beginMs, endMs: timing.endMs, hasError: timing.hasError, text: ""))
        } else {
            stack.append(.passthrough)
        }
    }
}
