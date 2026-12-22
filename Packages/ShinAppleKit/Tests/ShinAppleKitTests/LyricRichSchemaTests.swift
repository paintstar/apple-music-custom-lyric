import Foundation
import Testing
@testable import ShinAppleKit

/// v0.2.0 领域模型（LyricWordSpan、LyricLine 新字段）编解码规范化与 Schema 校验测试。
/// 全部夹具均为原创虚构文本。
@Suite("LyricSchema 富格式与逐字校验")
struct LyricRichSchemaTests {

    @Test("LyricSourceFormat 新增 ttml / qrc / krc 原始值")
    func newSourceFormatRawValues() {
        #expect(LyricSourceFormat.ttml.rawValue == "ttml")
        #expect(LyricSourceFormat.qrc.rawValue == "qrc")
        #expect(LyricSourceFormat.krc.rawValue == "krc")
    }

    @Test("LyricLine Codable 规范化：空 wordSpans 与 isBackground=false 编码省略、解码归一为 nil")
    func lineCodableNormalization() throws {
        let normalizedLine = LyricLine(
            startMs: 1_000,
            text: "星光纸船",
            wordSpans: [],
            isBackground: false
        )
        let encoded = try JSONEncoder().encode(normalizedLine)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["endMs"] == nil)
        #expect(object["wordSpans"] == nil)
        #expect(object["agentId"] == nil)
        #expect(object["isBackground"] == nil)
        #expect(object["parentLineId"] == nil)

        let rawJSON = """
        {
          "id": "\(UUID().uuidString)",
          "startMs": 1000,
          "text": "星光纸船",
          "translations": {},
          "wordSpans": [],
          "isBackground": false
        }
        """
        let decoded = try JSONDecoder().decode(LyricLine.self, from: Data(rawJSON.utf8))
        #expect(decoded.wordSpans == nil)
        #expect(decoded.isBackground == nil)
        #expect(decoded.endMs == nil)
        #expect(decoded.agentId == nil)
        #expect(decoded.parentLineId == nil)
    }

    @Test("LyricLine 完整富字段往返编码一致")
    func richLineRoundTrip() throws {
        let parentId = UUID()
        let spans = [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_000, endMs: 1_600),
            LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 1_500, endMs: 2_100)
        ]
        let line = LyricLine(
            startMs: 1_000,
            text: "星光纸船",
            endMs: 2_200,
            wordSpans: spans,
            agentId: "v2",
            isBackground: true,
            parentLineId: parentId
        )
        let data = try JSONEncoder().encode(line)
        let decoded = try JSONDecoder().decode(LyricLine.self, from: data)
        #expect(decoded == line)
    }

    @Test("合法逐字区间（含相邻词时间微重叠、emoji 代理对、弱引用 parentLineId）通过模型与 JSON 校验")
    func validWordSpansWithOverlapAndEmojiPass() throws {
        let line = LyricLine(
            startMs: 1_000,
            text: "🎵星光 纸船",
            endMs: 3_000,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_000, endMs: 1_550),
                LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 1_500, endMs: 2_200),
                LyricWordSpan(utf16Location: 5, utf16Length: 2, startMs: 2_200, endMs: 2_900)
            ],
            agentId: "v1",
            isBackground: true,
            parentLineId: UUID() // 允许悬空弱引用（非强外键）
        )
        let document = LyricDocument(sourceFormat: .ttml, lines: [line])
        #expect(LyricSchemaValidator.issues(in: document).isEmpty)

        let jsonData = try JSONEncoder().encode(document)
        #expect(LyricSchemaValidator.issuesInBackupJSON(jsonData).isEmpty)
    }

    @Test("UTF-16 低代理项边界切分被模型层与 JSON 层拒绝")
    func surrogateBoundarySplitRejected() throws {
        let splitEnd = LyricLine(
            startMs: 1_000,
            text: "🎵星",
            wordSpans: [LyricWordSpan(utf16Location: 0, utf16Length: 1, startMs: 1_000, endMs: 1_500)]
        )
        #expect(LyricSchemaValidator.issues(in: LyricDocument(lines: [splitEnd])).first?.isInvalidStructure == true)

        let splitStart = LyricLine(
            startMs: 1_000,
            text: "🎵星",
            wordSpans: [LyricWordSpan(utf16Location: 1, utf16Length: 2, startMs: 1_000, endMs: 1_500)]
        )
        let doc = LyricDocument(lines: [splitStart])
        #expect(LyricSchemaValidator.issues(in: doc).first?.isInvalidStructure == true)

        let jsonData = try JSONEncoder().encode(doc)
        #expect(LyricSchemaValidator.issuesInBackupJSON(jsonData).first?.isInvalidStructure == true)
    }

    @Test("UTF-16 区间重叠或倒序被拒绝；空 wordSpans 与未打轴 wordSpans 被拒绝")
    func utf16OverlapAndEmptyWordSpansRejected() {
        let overlap = LyricLine(
            startMs: 1_000,
            text: "夜风纸鹤",
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 3, startMs: 1_000, endMs: 1_500),
                LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 1_500, endMs: 2_000)
            ]
        )
        #expect(LyricSchemaValidator.issues(in: LyricDocument(lines: [overlap])).first?.isInvalidStructure == true)

        let outOfOrder = LyricLine(
            startMs: 1_000,
            text: "夜风纸鹤",
            wordSpans: [
                LyricWordSpan(utf16Location: 2, utf16Length: 2, startMs: 1_000, endMs: 1_500),
                LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_500, endMs: 2_000)
            ]
        )
        #expect(LyricSchemaValidator.issues(in: LyricDocument(lines: [outOfOrder])).first?.isInvalidStructure == true)

        let emptySpans = LyricLine(startMs: 1_000, text: "夜风", wordSpans: [])
        #expect(LyricSchemaValidator.issues(in: LyricDocument(lines: [emptySpans])).first?.isInvalidStructure == true)

        let untimedSpans = LyricLine(
            startMs: nil,
            text: "夜风",
            wordSpans: [LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 0, endMs: 500)]
        )
        #expect(LyricSchemaValidator.issues(in: LyricDocument(lines: [untimedSpans])).first?.isInvalidStructure == true)
    }

    @Test("endMs、agentId、isBackground、parentLineId 非法场景在模型层与 JSON 层均被拒绝")
    func endMsAndVoiceFieldsValidation() {
        let badEndLine = LyricLine(startMs: 2_000, text: "灯塔", endMs: 1_500)
        #expect(LyricSchemaValidator.issues(in: LyricDocument(lines: [badEndLine])).first?.isInvalidStructure == true)

        let untimedEndLine = LyricLine(startMs: nil, text: "灯塔", endMs: 1_500)
        #expect(
            LyricSchemaValidator.issues(in: LyricDocument(lines: [untimedEndLine])).first?.isInvalidStructure == true
        )

        let emptyAgent = LyricLine(startMs: 1_000, text: "灯塔", agentId: "  ")
        #expect(LyricSchemaValidator.issues(in: LyricDocument(lines: [emptyAgent])).first?.isInvalidStructure == true)

        let lineId = UUID()
        let badJSON = """
        {
          "schemaVersion": 1,
          "lines": [{
            "id": "\(lineId.uuidString)",
            "startMs": 1000,
            "endMs": 1500.5,
            "text": "灯塔",
            "agentId": "",
            "isBackground": 1,
            "parentLineId": "not-a-uuid"
          }]
        }
        """
        let issues = LyricSchemaValidator.issuesInBackupJSON(Data(badJSON.utf8))
        #expect(issues.contains(.fractionalMilliseconds(lineId: lineId)))
        #expect(issues.count >= 4)
    }

    @Test("JSON 层 wordSpans 小数毫秒与空数组被拒绝")
    func jsonWordSpansFractionalAndEmptyRejected() {
        let lineId = UUID()
        let fractionalJSON = """
        {
          "schemaVersion": 1,
          "lines": [{
            "id": "\(lineId.uuidString)",
            "startMs": 1000,
            "text": "海港",
            "wordSpans": [{"utf16Location": 0, "utf16Length": 2, "startMs": 1000.25, "endMs": 1500}]
          }]
        }
        """
        #expect(
            LyricSchemaValidator.issuesInBackupJSON(Data(fractionalJSON.utf8))
                == [.fractionalMilliseconds(lineId: lineId)]
        )

        let emptyArrayJSON = """
        {
          "schemaVersion": 1,
          "lines": [{
            "id": "\(UUID().uuidString)",
            "startMs": 1000,
            "text": "海港",
            "wordSpans": []
          }]
        }
        """
        #expect(
            LyricSchemaValidator.issuesInBackupJSON(Data(emptyArrayJSON.utf8)).first?.isInvalidStructure == true
        )
    }
}
