import Foundation
import ShinAppleKit
import Testing
@testable import ShinAIProvider

extension OpenAICompatibleClientTests {
    @Test("模型解码：译文与注音条目兼容 null、空字符串与缺省字段")
    func decodeLineItemsSupportsNullAndEmptyStrings() throws {
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        let id4 = UUID()

        let translationJSON = """
        [
          { "lineId": "\(id1.uuidString)", "translation": "穿过夜空的微光" },
          { "lineId": "\(id2.uuidString)", "translation": null },
          { "lineId": "\(id3.uuidString)", "translation": "" },
          { "lineId": "\(id4.uuidString)" }
        ]
        """
        let decodedTranslations = try JSONDecoder().decode(
            [AITranslationLineItem].self,
            from: Data(translationJSON.utf8)
        )
        #expect(decodedTranslations == [
            AITranslationLineItem(lineId: id1, translation: "穿过夜空的微光"),
            AITranslationLineItem(lineId: id2, translation: ""),
            AITranslationLineItem(lineId: id3, translation: ""),
            AITranslationLineItem(lineId: id4, translation: "")
        ])

        let pronunciationJSON = """
        [
          { "lineId": "\(id1.uuidString)", "pronunciation": "yozora wo wataru" },
          { "lineId": "\(id2.uuidString)", "pronunciation": null },
          { "lineId": "\(id3.uuidString)", "pronunciation": "" },
          { "lineId": "\(id4.uuidString)" }
        ]
        """
        let decodedPronunciations = try JSONDecoder().decode(
            [AIPronunciationLineItem].self,
            from: Data(pronunciationJSON.utf8)
        )
        #expect(decodedPronunciations == [
            AIPronunciationLineItem(lineId: id1, pronunciation: "yozora wo wataru"),
            AIPronunciationLineItem(lineId: id2, pronunciation: ""),
            AIPronunciationLineItem(lineId: id3, pronunciation: ""),
            AIPronunciationLineItem(lineId: id4, pronunciation: "")
        ])

        let reencoded = try JSONEncoder().encode(decodedTranslations)
        let roundTripped = try JSONDecoder().decode([AITranslationLineItem].self, from: reencoded)
        #expect(roundTripped == decodedTranslations)
    }

    @Test("Codec 过滤：allowEmptySkipped 区分原有丢弃行为与显式跳过保留")
    func filterLineItemsHonorsAllowEmptySkipped() throws {
        let validID1 = UUID()
        let validID2 = UUID()
        let unknownID = UUID()
        let validIDs: Set<UUID> = [validID1, validID2]

        // 默认 allowEmptySkipped == false：过滤空白并保留有效非空项
        let strictItems = try OpenAICompatibleCodec.filterLineItems(
            [(validID1, "   "), (validID2, " 有效译文 "), (unknownID, "忽略")],
            validIDs: validIDs,
            emptyError: "严格模式为空"
        ) { ($0, $1) }
        #expect(strictItems.count == 1)
        #expect(strictItems[0].0 == validID2)
        #expect(strictItems[0].1 == "有效译文")

        // 默认模式全部空白时仍抛 emptyResult
        #expect(throws: AIProviderError.emptyResult("严格模式为空")) {
            try OpenAICompatibleCodec.filterLineItems(
                [(validID1, "  \n ")],
                validIDs: validIDs,
                emptyError: "严格模式为空"
            ) { ($0, $1) }
        }

        // allowEmptySkipped == true：保留有效 lineId 的空白跳过项并去重
        let skippedItems = try OpenAICompatibleCodec.filterLineItems(
            [
                (validID1, "  \n "),
                (validID1, "重复项应忽略"),
                (unknownID, "未知行应忽略"),
                (validID2, " 有效译文 ")
            ],
            validIDs: validIDs,
            emptyError: "允许跳过但无合法行",
            allowEmptySkipped: true
        ) { ($0, $1) }
        #expect(skippedItems.count == 2)
        #expect(skippedItems[0].0 == validID1)
        #expect(skippedItems[0].1.isEmpty)
        #expect(skippedItems[1].0 == validID2)
        #expect(skippedItems[1].1 == "有效译文")

        // allowEmptySkipped == true 但全为非法 lineId 时仍抛 emptyResult
        #expect(throws: AIProviderError.emptyResult("无合法行")) {
            try OpenAICompatibleCodec.filterLineItems(
                [(unknownID, ""), (unknownID, "内容")],
                validIDs: validIDs,
                emptyError: "无合法行",
                allowEmptySkipped: true
            ) { ($0, $1) }
        }
    }

    @Test("批量翻译混合批次：正文译文与演职员/段落跳过项均按 lineId 保留")
    func generateTranslationsMixedBatchPreservesExplicitSkips() async throws {
        let creditLine1 = LyricLine(startMs: 0, text: "作词 : 林风")
        let markerLine = LyricLine(startMs: 1_000, text: "[Chorus]")
        let lyricLine = LyricLine(startMs: 3_000, text: "夜空を渡る小さな灯")
        let creditLine2 = LyricLine(startMs: 8_000, text: "混音 Mixing Engineer：海潮")
        let unknownID = UUID()

        let json = """
        {
          "items": [
            { "lineId": "\(creditLine1.id.uuidString)", "translation": null },
            { "lineId": "\(markerLine.id.uuidString)", "translation": "   " },
            { "lineId": "\(unknownID.uuidString)", "translation": "不应保留" },
            { "lineId": "\(lyricLine.id.uuidString)", "translation": " 划过夜空的微弱灯火 " },
            { "lineId": "\(creditLine2.id.uuidString)", "translation": "" },
            { "lineId": "\(creditLine1.id.uuidString)", "translation": "重复行忽略" }
          ]
        }
        """
        try MockAIURLProtocol.respondChatContent(json)

        let items = try await MockAIURLProtocol.makeClient().generateTranslations(
            for: [creditLine1, markerLine, lyricLine, creditLine2],
            sourceLanguage: "ja",
            configuration: AIConfiguration(preset: .deepSeek, preferredTargetLanguage: "zh-Hans"),
            apiKey: "test-key"
        )
        #expect(items == [
            AITranslationLineItem(lineId: creditLine1.id, translation: ""),
            AITranslationLineItem(lineId: markerLine.id, translation: ""),
            AITranslationLineItem(lineId: lyricLine.id, translation: "划过夜空的微弱灯火"),
            AITranslationLineItem(lineId: creditLine2.id, translation: "")
        ])
    }

    @Test("批量注音混合批次：正文注音与演职员/段落跳过项均按 lineId 保留")
    func generatePronunciationsMixedBatchPreservesExplicitSkips() async throws {
        let creditLine = LyricLine(startMs: 0, text: "作曲 : 晨雾")
        let markerLine = LyricLine(startMs: 1_000, text: "[Verse 1]")
        let lyricLine = LyricLine(startMs: 3_000, text: "夜空を渡る小さな灯")
        let unknownID = UUID()

        let json = """
        {
          "items": [
            { "lineId": "\(creditLine.id.uuidString)", "pronunciation": null },
            { "lineId": "\(markerLine.id.uuidString)", "pronunciation": "" },
            { "lineId": "\(unknownID.uuidString)", "pronunciation": "ignored" },
            { "lineId": "\(lyricLine.id.uuidString)", "pronunciation": "yozora wo wataru chiisana hi" }
          ]
        }
        """
        try MockAIURLProtocol.respondChatContent(json)

        let items = try await MockAIURLProtocol.makeClient().generatePronunciations(
            for: [creditLine, markerLine, lyricLine],
            style: .romaji,
            sourceLanguage: "ja",
            configuration: AIConfiguration(preset: .deepSeek),
            apiKey: "test-key"
        )
        #expect(items == [
            AIPronunciationLineItem(lineId: creditLine.id, pronunciation: ""),
            AIPronunciationLineItem(lineId: markerLine.id, pronunciation: ""),
            AIPronunciationLineItem(lineId: lyricLine.id, pronunciation: "yozora wo wataru chiisana hi")
        ])
    }

    @Test("全批次显式跳过：合法 lineId 全部为 null/空字符串时正常返回不报错")
    func allSkippedBatchWithValidLineIDsSucceeds() async throws {
        let line1 = LyricLine(startMs: 0, text: "作词 : 林风")
        let line2 = LyricLine(startMs: 1_000, text: "出品 Produced by：星海工坊")
        let client = MockAIURLProtocol.makeClient()
        let config = AIConfiguration(preset: .deepSeek, preferredTargetLanguage: "zh-Hans")

        let translationJSON = """
        {
          "items": [
            { "lineId": "\(line1.id.uuidString)", "translation": null },
            { "lineId": "\(line2.id.uuidString)", "translation": "" }
          ]
        }
        """
        try MockAIURLProtocol.respondChatContent(translationJSON)
        let translations = try await client.generateTranslations(
            for: [line1, line2],
            sourceLanguage: "ja",
            configuration: config,
            apiKey: "test-key"
        )
        #expect(translations == [
            AITranslationLineItem(lineId: line1.id, translation: ""),
            AITranslationLineItem(lineId: line2.id, translation: "")
        ])

        let pronunciationJSON = """
        {
          "items": [
            { "lineId": "\(line1.id.uuidString)", "pronunciation": null },
            { "lineId": "\(line2.id.uuidString)", "pronunciation": "  " }
          ]
        }
        """
        try MockAIURLProtocol.respondChatContent(pronunciationJSON)
        let pronunciations = try await client.generatePronunciations(
            for: [line1, line2],
            style: .romaji,
            sourceLanguage: "ja",
            configuration: config,
            apiKey: "test-key"
        )
        #expect(pronunciations == [
            AIPronunciationLineItem(lineId: line1.id, pronunciation: ""),
            AIPronunciationLineItem(lineId: line2.id, pronunciation: "")
        ])
    }

    @Test("全部为非法或不匹配 lineId 时仍抛出 emptyResult")
    func allInvalidLineIDsStillThrowEmptyResult() async throws {
        let validLine = LyricLine(startMs: 1_000, text: "夜空を渡る小さな灯")
        let unknownID = UUID()
        let client = MockAIURLProtocol.makeClient()
        let config = AIConfiguration(preset: .deepSeek, preferredTargetLanguage: "zh-Hans")

        let badTranslationJSON = """
        {
          "items": [
            { "lineId": "\(unknownID.uuidString)", "translation": null },
            { "lineId": "\(UUID().uuidString)", "translation": "不匹配行译文" }
          ]
        }
        """
        try MockAIURLProtocol.respondChatContent(badTranslationJSON)
        await expectProviderError {
            try await client.generateTranslations(
                for: [validLine],
                sourceLanguage: "ja",
                configuration: config,
                apiKey: "test-key"
            )
        } verify: { error in
            guard case .emptyResult = error else {
                Issue.record("期望 emptyResult，实际：\(error)")
                return
            }
        }

        let badPronunciationJSON = """
        {
          "items": [
            { "lineId": "\(unknownID.uuidString)", "pronunciation": null }
          ]
        }
        """
        try MockAIURLProtocol.respondChatContent(badPronunciationJSON)
        await expectProviderError {
            try await client.generatePronunciations(
                for: [validLine],
                style: .romaji,
                sourceLanguage: "ja",
                configuration: config,
                apiKey: "test-key"
            )
        } verify: { error in
            guard case .emptyResult = error else {
                Issue.record("期望 emptyResult，实际：\(error)")
                return
            }
        }
    }

    @Test("提示词约束：翻译、注音与关键学习点均明确跳过非歌词行与演职员信息")
    func promptsInstructSkippingNonLyricLinesAndCredits() throws {
        let sampleLines = [
            LyricLine(startMs: 0, text: "作词 : 林风"),
            LyricLine(startMs: 2_000, text: "[Chorus]"),
            LyricLine(startMs: 4_000, text: "夜空を渡る小さな灯")
        ]

        let translationSystem = try #require(
            AIPromptBuilder.translationMessages(
                lines: sampleLines,
                sourceLanguage: "ja",
                targetLanguage: "zh-Hans"
            ).first(where: { $0.role == "system" })?.content
        )
        #expect(translationSystem.contains("非歌词正文行"))
        #expect(translationSystem.contains("演职员信息"))
        #expect(translationSystem.contains("[Chorus]"))
        #expect(translationSystem.contains("null"))
        #expect(translationSystem.contains("不要机械复读原文"))

        let pronunciationSystem = try #require(
            AIPromptBuilder.pronunciationMessages(
                lines: sampleLines,
                style: .romaji,
                sourceLanguage: "ja"
            ).first(where: { $0.role == "system" })?.content
        )
        #expect(pronunciationSystem.contains("非歌词正文行"))
        #expect(pronunciationSystem.contains("演职员信息"))
        #expect(pronunciationSystem.contains("[Chorus]"))
        #expect(pronunciationSystem.contains("null"))

        let keyPointsSystem = try #require(
            AIPromptBuilder.keyStudyPointsMessages(
                lines: sampleLines,
                sourceLanguage: "ja",
                targetLanguage: "zh-Hans"
            ).first(where: { $0.role == "system" })?.content
        )
        #expect(keyPointsSystem.contains("忽略"))
        #expect(keyPointsSystem.contains("制作人员信息"))
        #expect(keyPointsSystem.contains("段落结构标记"))
        #expect(keyPointsSystem.contains("歌词正文"))
    }
}
