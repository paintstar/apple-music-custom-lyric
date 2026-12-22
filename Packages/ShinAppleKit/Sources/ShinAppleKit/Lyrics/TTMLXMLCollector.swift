import Foundation

// domain/lyrics：TTML XML 显式帧栈采集器的数据结构与 XMLParserDelegate 入口。
// 仅在 TTMLParser.parse 同步执行期间存活，不跨线程逃逸。

struct TTMLInlineTranslation {
    var lang: String?
    var text: String
}

struct TTMLInlineRoman {
    var lang: String?
    var text: String
}

struct TTMLVocalBuilder {
    var beginMs: Int64?
    var endMs: Int64?
    var agentId: String?
    var lineNumber: Int
    var text: String = ""
    var spans: [LyricWordSpan] = []
    var pendingInlineGap: String = ""
    var directChunkBuffer: String = ""
    var translations: [TTMLInlineTranslation] = []
    var roman: TTMLInlineRoman?
    var hasError: Bool = false

    mutating func flushDirectChunk() {
        guard !directChunkBuffer.isEmpty else { return }
        let chunk = directChunkBuffer
        directChunkBuffer = ""

        if chunk.allSatisfy({ $0.isWhitespace }) {
            if chunk.contains("\n") || chunk.contains("\r") {
                return
            }
            if !text.isEmpty {
                pendingInlineGap.append(chunk)
            }
            return
        }

        let cleaned = normalizeMultilineDirectText(chunk)
        guard !cleaned.isEmpty else { return }
        if !text.isEmpty, !pendingInlineGap.isEmpty {
            text.append(pendingInlineGap)
            pendingInlineGap = ""
        }
        text.append(cleaned)
    }

    mutating func appendWord(_ wordText: String, startMs: Int64, endMs: Int64) {
        flushDirectChunk()
        let cleaned = normalizeWordText(wordText)
        guard !cleaned.isEmpty else { return }
        if !text.isEmpty, !pendingInlineGap.isEmpty {
            text.append(pendingInlineGap)
            pendingInlineGap = ""
        }
        let location = text.utf16.count
        text.append(cleaned)
        let length = cleaned.utf16.count
        if length > 0 && !cleaned.trimmed().isEmpty {
            spans.append(
                LyricWordSpan(
                    utf16Location: location,
                    utf16Length: length,
                    startMs: startMs,
                    endMs: endMs
                )
            )
        }
    }

    mutating func appendInlineGap(_ gap: String) {
        if !text.isEmpty {
            pendingInlineGap = gap
        }
    }

    private func normalizeMultilineDirectText(_ chunk: String) -> String {
        guard chunk.contains("\n") || chunk.contains("\r") else { return chunk }
        let lines = LyricInputDecoding.splitLines(chunk)
            .map { $0.trimmed() }
            .filter { !$0.isEmpty }
        return lines.joined(separator: " ")
    }

    private func normalizeWordText(_ chunk: String) -> String {
        guard chunk.contains("\n") || chunk.contains("\r") else { return chunk }
        return chunk.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}

struct TTMLCollectedParagraph {
    var itunesKey: String?
    var main: TTMLVocalBuilder
    var backgrounds: [TTMLVocalBuilder] = []
}

struct TTMLSidecarEntry {
    var lang: String?
    var mainText: String
    var backgroundText: String?
}

struct TTMLSidecarBuffer {
    enum Kind {
        case translation
        case transliteration
    }

    var kind: Kind
    var forKey: String
    var lang: String?
    var mainText: String = ""
    var bgText: String = ""
    var pendingMainGap: String = ""
    var pendingBgGap: String = ""
    var directBuffer: String = ""
}

final class TTMLXMLCollector: NSObject, XMLParserDelegate {

    enum Frame {
        case root
        case head
        case metadata
        case iTunesMetadata
        case translations
        case translation(lang: String?)
        case transliterations
        case transliteration(lang: String?)
        case sidecarText(TTMLSidecarBuffer)
        case sidecarSpan(isBackground: Bool, text: String)
        case body
        case div
        case paragraph(TTMLCollectedParagraph)
        case backgroundSpan(TTMLVocalBuilder)
        case wordSpan(startMs: Int64?, endMs: Int64?, hasError: Bool, text: String)
        case inlineTranslation(lang: String?, forBackground: Bool, text: String)
        case inlineRoman(lang: String?, forBackground: Bool, text: String)
        case rubyAnnotation
        case passthrough
    }

    let options: LyricParseOptions
    var documentLanguage: String?
    var metadata: [String: [String]] = [:]
    var paragraphs: [TTMLCollectedParagraph] = []
    var sidecarTranslations: [String: [TTMLSidecarEntry]] = [:]
    var sidecarTransliterations: [String: [TTMLSidecarEntry]] = [:]
    var diagnostics: [LyricDiagnostic] = []
    var limitError: LyricParseError?
    var xmlSyntaxError: LyricDiagnostic?

    var stack: [Frame] = []
    var estimatedLineCount = 0
    var totalWordSpanCount = 0

    init(options: LyricParseOptions) {
        self.options = options
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        guard limitError == nil else {
            parser.abortParsing()
            return
        }
        flushTopDirectBuffer()

        let local = Self.localName(of: elementName)
        let lineNumber = parser.lineNumber > 0 ? parser.lineNumber : 1
        let columnNumber = parser.columnNumber > 0 ? parser.columnNumber : nil

        if isInsideRubyAnnotation {
            stack.append(.rubyAnnotation)
            return
        }
        dispatchStartElement(
            local: local,
            attrs: attributeDict,
            lineNumber: lineNumber,
            columnNumber: columnNumber,
            parser: parser
        )
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard limitError == nil, !string.isEmpty, !stack.isEmpty, !isInsideRubyAnnotation else { return }
        handleFoundCharacters(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        guard !stack.isEmpty else { return }
        flushTopDirectBuffer()
        let popped = stack.removeLast()
        handleEndFrame(popped, parser: parser)
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        guard limitError == nil, xmlSyntaxError == nil else { return }
        let line = parser.lineNumber > 0 ? parser.lineNumber : nil
        let col = parser.columnNumber > 0 ? parser.columnNumber : nil
        xmlSyntaxError = LyricDiagnostic(
            severity: .error,
            code: .xmlParseError,
            message: "TTML XML 语法错误：\(parseError.localizedDescription)",
            position: DiagnosticPosition(line: line, column: col, snippet: nil)
        )
    }
}
