import Foundation
import ShinAppleKit
@testable import ShinAppleData

// Backup v4 测试夹具与辅助函数（全部采用原创虚构文本）。

enum BackupV4Fixture {

    static let scriptPidTTML = "1122334455667788"
    static let scriptPidQRC = "AABBCCDDEEFF1122"
    static let scriptPidKRC = "8877665544332211"

    /// 构造涵盖 `.ttml` / `.qrc` / `.krc` / `.lrc` 四种格式及全部 v4 字段的文档集。
    static func richDocuments() -> [LyricDocument] {
        [makeTTMLDocument(), makeQRCDocument(), makeKRCDocument(), makeEnhancedLRCDocument()]
    }

    /// `.ttml` 文档：含 Emoji 代理对 UTF-16 wordSpans、多声部 `agentId`、背景和声 `isBackground` + `parentLineId`、
    /// `translations`、`pronunciation`、`studyNote` 及 `metadata["agent:*"]`。
    static func makeTTMLDocument(id: UUID = UUID()) -> LyricDocument {
        // "🎵晴风吹过"：🎵 占 UTF-16 码元 [0, 2)，晴风 [2, 4)，吹过 [4, 6)。
        let leadLineId = UUID()
        let leadSpans = [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_000, endMs: 1_400),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 1_400, endMs: 1_900),
            LyricWordSpan(utf16Location: 4, utf16Length: 2, startMs: 1_900, endMs: 2_500)
        ]
        let leadLine = LyricLine(
            id: leadLineId,
            startMs: 1_000,
            text: "🎵晴风吹过",
            translations: [
                "en": Translation(text: "Clear breeze blows past", source: .manual, needsReview: false)
            ],
            pronunciation: LinePronunciation(
                style: .custom,
                text: "qing feng chui guo",
                source: .manual(),
                needsReview: false
            ),
            studyNote: LineStudyNote(
                grammarSummary: "原创虚构主句示例，检验多字节 UTF-16 逐字锚定。",
                singingTips: "起音轻快。",
                culturalNote: "无特定典故，纯测试夹具。",
                source: .ai(model: "test-local-v1"),
                needsReview: true,
                updatedAt: Fixture.fixedTimestamp
            ),
            endMs: 2_500,
            wordSpans: leadSpans,
            agentId: "v1"
        )
        let bgLine = LyricLine(
            startMs: 2_100,
            text: "轻轻和声",
            endMs: 2_800,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 2_100, endMs: 2_450),
                LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 2_450, endMs: 2_800)
            ],
            agentId: "v2",
            isBackground: true,
            parentLineId: leadLineId
        )
        let chorusLine = LyricLine(
            startMs: 3_000,
            text: "共同望向纸船",
            endMs: 4_200,
            agentId: "v1000"
        )
        return LyricDocument(
            id: id,
            revision: 3,
            sourceLanguage: "zh-Hans",
            sourceFormat: .ttml,
            sourceOffsetMs: 150,
            originalText: "<tt><p begin=\"1s\">🎵晴风吹过</p></tt>",
            originalFilename: "fixture-v4.ttml",
            metadata: [
                "ti": ["虚构对唱曲目"],
                "agent:v1": ["虚构主唱甲"],
                "agent:v2": ["虚构和声乙"],
                "agent:v1000": ["虚构合唱组"]
            ],
            lines: [leadLine, bgLine, chorusLine],
            createdAt: Fixture.fixedTimestamp,
            updatedAt: Fixture.fixedTimestamp
        )
    }

    static func makeQRCDocument(id: UUID = UUID()) -> LyricDocument {
        LyricDocument(
            id: id,
            revision: 2,
            sourceLanguage: "zh-Hans",
            sourceFormat: .qrc,
            sourceOffsetMs: -80,
            originalFilename: "fixture-v4.qrc",
            metadata: ["ti": ["虚构 QRC 曲目"]],
            lines: [
                LyricLine(
                    startMs: 500,
                    text: "微风拂河岸",
                    endMs: 1_900,
                    wordSpans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 500, endMs: 1_100),
                        LyricWordSpan(utf16Location: 2, utf16Length: 3, startMs: 1_100, endMs: 1_900)
                    ]
                )
            ],
            createdAt: Fixture.fixedTimestamp,
            updatedAt: Fixture.fixedTimestamp
        )
    }

    static func makeKRCDocument(id: UUID = UUID()) -> LyricDocument {
        LyricDocument(
            id: id,
            revision: 1,
            sourceLanguage: "ja",
            sourceFormat: .krc,
            sourceOffsetMs: 0,
            originalFilename: "fixture-v4.krc",
            metadata: ["ti": ["虚构 KRC 曲目"]],
            lines: [
                LyricLine(
                    startMs: 2_000,
                    text: "青い雲が流れる",
                    translations: [
                        "zh-Hans": Translation(text: "蓝色的云在飘动", source: .imported, needsReview: false)
                    ],
                    pronunciation: LinePronunciation(
                        style: .romaji,
                        text: "aoi kumo ga nagareru",
                        source: .imported(),
                        needsReview: false
                    ),
                    endMs: 3_600,
                    wordSpans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 2_000, endMs: 2_500),
                        LyricWordSpan(utf16Location: 2, utf16Length: 1, startMs: 2_500, endMs: 2_900),
                        LyricWordSpan(utf16Location: 3, utf16Length: 4, startMs: 2_900, endMs: 3_600)
                    ]
                )
            ],
            createdAt: Fixture.fixedTimestamp,
            updatedAt: Fixture.fixedTimestamp
        )
    }

    static func makeEnhancedLRCDocument(id: UUID = UUID()) -> LyricDocument {
        LyricDocument(
            id: id,
            revision: 4,
            sourceLanguage: "en",
            sourceFormat: .lrc,
            sourceOffsetMs: 40,
            originalFilename: "fixture-enhanced.lrc",
            metadata: ["ti": ["虚构增强 LRC 曲目"]],
            lines: [
                LyricLine(
                    startMs: 800,
                    text: "Paper boat sails",
                    translations: [
                        "zh-Hans": Translation(text: "纸船启航", source: .manual, needsReview: false)
                    ],
                    endMs: 2_200,
                    wordSpans: [
                        LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 800, endMs: 1_200),
                        LyricWordSpan(utf16Location: 6, utf16Length: 4, startMs: 1_200, endMs: 1_700),
                        LyricWordSpan(utf16Location: 11, utf16Length: 5, startMs: 1_700, endMs: 2_200)
                    ]
                ),
                LyricLine(startMs: nil, text: "Untimed chorus note")
            ],
            createdAt: Fixture.fixedTimestamp,
            updatedAt: Fixture.fixedTimestamp
        )
    }

    /// 写入测试库的完整 v4 夹具集合（避免 >2 成员元组）。
    struct SeededRichLibrary {
        let documents: [LyricDocument]
        let entry: VocabularyEntry
        let occurrence: VocabularyOccurrence
    }

    /// 构造全套 v4 数据并写入 store，返回写入的词汇记录便于核验。
    static func seedRichLibrary(
        in store: GRDBLyricsStore
    ) async throws -> SeededRichLibrary {
        let ttml = makeTTMLDocument()
        let qrc = makeQRCDocument()
        let krc = makeKRCDocument()
        let lrc = makeEnhancedLRCDocument()
        let bindings = [
            SongBinding(persistentID: scriptPidTTML, lyricDocumentId: ttml.id, userDelayMs: 120, titleHint: "虚构对唱曲目"),
            SongBinding(persistentID: scriptPidQRC, lyricDocumentId: qrc.id, userDelayMs: -60, titleHint: "虚构 QRC 曲目"),
            SongBinding(persistentID: scriptPidKRC, lyricDocumentId: krc.id, userDelayMs: 0, titleHint: "虚构 KRC 曲目"),
            Fixture.binding(Fixture.trackA, to: lrc, delayMs: 240, title: "虚构增强 LRC 曲目")
        ]
        for (doc, binding) in zip([ttml, qrc, krc, lrc], bindings) {
            try await store.save(document: doc, binding: binding)
        }
        let entry = VocabularyEntry(
            surface: "流れる", lemma: "流れる", reading: "ながれる",
            language: "ja", partOfSpeech: "動詞", generalMeaning: "流动、飘动",
            examples: [VocabularyExample(text: "青い雲が流れる", translation: "蓝色的云在飘动")],
            userNote: "测试生词笔记",
            mastery: .learning,
            createdAt: Fixture.fixedTimestamp, updatedAt: Fixture.fixedTimestamp
        )
        let occurrence = VocabularyOccurrence(
            entryId: entry.id, lyricDocumentId: krc.id, lineId: krc.lines[0].id,
            utf16Location: 4, utf16Length: 3, surfaceInLine: "流れる",
            contextualMeaning: "云朵缓缓飘过", lineTextSnapshot: krc.lines[0].text,
            lineTranslationSnapshot: "蓝色的云在飘动", startMsSnapshot: 2_000,
            trackKeyHint: bindings[2].trackKey, trackTitleHint: "虚构 KRC 曲目",
            artistHint: "虚构测试艺人", createdAt: Fixture.fixedTimestamp
        )
        _ = try await store.saveVocabulary(entry: entry, occurrence: occurrence)
        return SeededRichLibrary(documents: [ttml, qrc, krc, lrc], entry: entry, occurrence: occurrence)
    }

    static func patchJSON(_ data: Data, mutate: (inout [String: Any]) -> Void) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Data()
        }
        mutate(&root)
        return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    static func makeHistoricalBackupJSON(
        schemaVersion: Int,
        documentId: UUID,
        lineId: UUID,
        bindingJSON: String,
        lineExtraJSON: String = "",
        rootExtraJSON: String = ""
    ) -> Data {
        let ts = Fixture.fixedTimestamp
        return Data("""
        {
          "schemaVersion": \(schemaVersion),
          "exportedAt": "\(ts)",
          "documents": [{
            "schemaVersion": 1, "id": "\(documentId)", "revision": 1,
            "sourceFormat": "lrc", "sourceOffsetMs": 0, "metadata": {},
            "lines": [{
              "id": "\(lineId)", "startMs": 1000, "text": "历史版本测试歌词",
              "translations": {}\(lineExtraJSON)
            }],
            "createdAt": "\(ts)", "updatedAt": "\(ts)"
          }],
          "bindings": [\(bindingJSON)],
          "settings": {}\(rootExtraJSON)
        }
        """.utf8)
    }
}
