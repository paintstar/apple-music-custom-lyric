import Foundation
import Testing
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// v0.2.0 编辑、打轴与双语切分护栏单元测试（全部为原创虚构歌词）。

@Suite("富歌词编辑与双语护栏")
struct RichLyricsEditingGuardsTests {

    private static func seedRichDocument(in store: GRDBLyricsStore) async throws -> LyricDocument {
        let line1 = LyricLine(
            startMs: 2_000,
            text: "海风轻轻吹",
            translations: ["zh-Hans": Translation(text: "微风在海面吹拂", source: .manual, needsReview: false)],
            pronunciation: LinePronunciation(style: .custom, text: "hai feng qing chui", source: .manual(), needsReview: false),
            studyNote: LineStudyNote(grammarSummary: "测试句法说明", source: .manual(), needsReview: false),
            endMs: 5_000,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 1_800, endMs: 3_200),
                LyricWordSpan(utf16Location: 2, utf16Length: 3, startMs: 3_200, endMs: 5_000)
            ],
            agentId: "v1"
        )
        let bgLine = LyricLine(
            startMs: 3_500,
            text: "（远处回声）",
            endMs: 4_800,
            agentId: "v1",
            isBackground: true,
            parentLineId: line1.id
        )
        let line2 = LyricLine(
            startMs: 6_000,
            text: "灯塔照亮白帆",
            endMs: 8_500,
            agentId: "v2"
        )
        let bgLine2 = LyricLine(
            startMs: 7_000,
            text: "（柔和和声）",
            endMs: 8_200,
            agentId: "v2",
            isBackground: true,
            parentLineId: line2.id
        )
        let untimedLine = LyricLine(startMs: nil, text: "未打轴尾注句")
        let document = LyricDocument(
            sourceFormat: .ttml,
            lines: [line1, bgLine, line2, bgLine2, untimedLine]
        )
        try await store.save(
            document: document,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: document.id)
        )
        return document
    }

    @Test("setLineText：正文变更强制清零 wordSpans（保留 startMs/endMs），同文本 no-op，撤销自动恢复")
    func setLineTextClearsWordSpansAndUndoRestores() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let document = try await Self.seedRichDocument(in: store)
        let line1 = document.lines[0]

        let service = LyricsEditingService(store: store)
        _ = try await service.openEditor(documentId: document.id)

        // 相同正文：no-op，不清除 wordSpans，不产生撤销点。
        let noop = try await service.setLineText(lineId: line1.id, text: line1.text)
        #expect(noop.line(id: line1.id)?.wordSpans == line1.wordSpans)
        #expect(!noop.canUndo)

        // 修改正文：强制清零 wordSpans，保留 startMs 与 endMs，且译文/注音/笔记均标待复核。
        let edited = try await service.setLineText(lineId: line1.id, text: "海风缓缓吹过")
        let updated = try #require(edited.line(id: line1.id))
        #expect(updated.text == "海风缓缓吹过")
        #expect(updated.wordSpans == nil)
        #expect(updated.startMs == 2_000)
        #expect(updated.endMs == 5_000)
        #expect(updated.translations["zh-Hans"]?.needsReview == true)
        #expect(updated.pronunciation?.needsReview == true)
        #expect(updated.studyNote?.needsReview == true)

        // 撤销：自动恢复原正文与原 wordSpans。
        let undone = try await service.undo()
        let restored = try #require(undone.line(id: line1.id))
        #expect(restored.text == line1.text)
        #expect(restored.wordSpans == line1.wordSpans)
        #expect(restored.endMs == line1.endMs)
        #expect(restored.translations["zh-Hans"]?.needsReview == false)

        // 重做：再次清零 wordSpans。
        let redone = try await service.redo()
        #expect(redone.line(id: line1.id)?.wordSpans == nil)
    }

    @Test("setLineTime 与 setLineStartMs：刚性平移、负值安全降级、清空与未打轴补打轴")
    func setLineTimeAndTapSyncRigidShiftAndDegradation() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let document = try await Self.seedRichDocument(in: store)
        let line1 = document.lines[0]
        let untimed = document.lines[4]

        let service = LyricsEditingService(store: store)
        _ = try await service.openEditor(documentId: document.id)

        // 1) 正向平移（+1500ms）：endMs 与全部 wordSpans 同步平移。
        var snapshot = try await service.setLineTime(lineId: line1.id, rawTimeString: "3.5")
        var current = try #require(snapshot.line(id: line1.id))
        #expect(current.startMs == 3_500)
        #expect(current.endMs == 6_500)
        #expect(current.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 3_300, endMs: 4_700),
            LyricWordSpan(utf16Location: 2, utf16Length: 3, startMs: 4_700, endMs: 6_500)
        ])

        // 2) 空格打轴负向平移（-1300ms）：所有词起止仍 >= 0，保留平移结果。
        snapshot = try await service.setLineStartMs(lineId: line1.id, startMs: 2_200)
        current = try #require(snapshot.line(id: line1.id))
        #expect(current.startMs == 2_200)
        #expect(current.endMs == 5_200)
        #expect(current.wordSpans == [
            LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 2_000, endMs: 3_400),
            LyricWordSpan(utf16Location: 2, utf16Length: 3, startMs: 3_400, endMs: 5_200)
        ])

        // 3) 负向平移使首词 startMs = 2000 - 2100 = -100 < 0：安全清零降级为行级。
        snapshot = try await service.setLineStartMs(lineId: line1.id, startMs: 100)
        current = try #require(snapshot.line(id: line1.id))
        #expect(current.startMs == 100)
        #expect(current.endMs == nil)
        #expect(current.wordSpans == nil)

        // 撤销后恢复上一步平移结果。
        snapshot = try await service.undo()
        current = try #require(snapshot.line(id: line1.id))
        #expect(current.startMs == 2_200)
        #expect(current.endMs == 5_200)
        #expect(current.wordSpans?.count == 2)

        // 4) setLineTime 传空字符串（newStartMs == nil）：同步清零 endMs 与 wordSpans。
        snapshot = try await service.setLineTime(lineId: line1.id, rawTimeString: "  ")
        current = try #require(snapshot.line(id: line1.id))
        #expect(current.startMs == nil)
        #expect(current.endMs == nil)
        #expect(current.wordSpans == nil)

        // 撤销恢复，再测 setLineStartMs(nil) 清空。
        _ = try await service.undo()
        snapshot = try await service.setLineStartMs(lineId: line1.id, startMs: nil)
        current = try #require(snapshot.line(id: line1.id))
        #expect(current.startMs == nil)
        #expect(current.endMs == nil)
        #expect(current.wordSpans == nil)

        // 5) 未打轴行首次打轴（oldStartMs == nil && newStartMs != nil）：保持 endMs/wordSpans 为 nil。
        snapshot = try await service.setLineStartMs(lineId: untimed.id, startMs: 9_500)
        let timedUntimed = try #require(snapshot.line(id: untimed.id))
        #expect(timedUntimed.startMs == 9_500)
        #expect(timedUntimed.endMs == nil)
        #expect(timedUntimed.wordSpans == nil)
    }

    @Test("setLineStartMs：大偏移 Int64 溢出检查安全降级为行级且可撤销")
    func setLineStartMsOverflowSafelyDegrades() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let lineWithEnd = LyricLine(
            startMs: 1_000,
            text: "溢出测试甲",
            endMs: 3_000,
            wordSpans: [LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 1_000, endMs: 3_000)]
        )
        let lineWordOnly = LyricLine(
            startMs: 1_000,
            text: "溢出测试乙",
            endMs: nil,
            wordSpans: [LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 1_000, endMs: Int64.max - 100)]
        )
        let document = LyricDocument(sourceFormat: .lrc, lines: [lineWithEnd, lineWordOnly])
        try await store.save(
            document: document,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: document.id)
        )

        let service = LyricsEditingService(store: store)
        _ = try await service.openEditor(documentId: document.id)

        // endMs + delta 溢出 → 安全清零 endMs 与 wordSpans。
        let overflowEnd = try await service.setLineStartMs(lineId: lineWithEnd.id, startMs: Int64.max - 500)
        let updatedEnd = try #require(overflowEnd.line(id: lineWithEnd.id))
        #expect(updatedEnd.startMs == Int64.max - 500)
        #expect(updatedEnd.endMs == nil)
        #expect(updatedEnd.wordSpans == nil)

        // wordSpan.endMs + delta 溢出 → 安全清零 wordSpans。
        let overflowWord = try await service.setLineStartMs(lineId: lineWordOnly.id, startMs: 2_000)
        let updatedWord = try #require(overflowWord.line(id: lineWordOnly.id))
        #expect(updatedWord.startMs == 2_000)
        #expect(updatedWord.endMs == nil)
        #expect(updatedWord.wordSpans == nil)

        // 连续撤销恢复原始逐字结构。
        _ = try await service.undo()
        let restored = try await service.undo()
        #expect(restored.line(id: lineWithEnd.id)?.endMs == 3_000)
        #expect(restored.line(id: lineWithEnd.id)?.wordSpans == lineWithEnd.wordSpans)
    }

    @Test("deleteLine：同步清理指向被删主句的 parentLineId，不影响其他主句，撤销自动恢复")
    func deleteLineClearsReferencingParentLineIdAndUndoRestores() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }
        let document = try await Self.seedRichDocument(in: store)
        let parentA = document.lines[0]
        let bgA = document.lines[1]
        let parentB = document.lines[2]
        let bgB = document.lines[3]

        let service = LyricsEditingService(store: store)
        _ = try await service.openEditor(documentId: document.id)

        let afterDelete = try await service.deleteLine(lineId: parentA.id)
        #expect(afterDelete.line(id: parentA.id) == nil)
        #expect(afterDelete.line(id: bgA.id)?.parentLineId == nil)
        #expect(afterDelete.line(id: bgA.id)?.isBackground == true)
        #expect(afterDelete.line(id: bgB.id)?.parentLineId == parentB.id)

        // 撤销：恢复被删主句及 bgA 的 parentLineId。
        let undone = try await service.undo()
        #expect(undone.line(id: parentA.id)?.id == parentA.id)
        #expect(undone.line(id: bgA.id)?.parentLineId == parentA.id)

        // 重做并提交落盘：通过完整性校验。
        _ = try await service.redo()
        _ = try await service.commitChanges()
        let saved = try #require(await store.document(id: document.id))
        #expect(saved.lines.first { $0.id == bgA.id }?.parentLineId == nil)
        #expect(saved.lines.first { $0.id == bgB.id }?.parentLineId == parentB.id)
    }

    @Test("BilingualImportMapper.applyInlineSeparator：切分行同步置 wordSpans = nil，未切分行原样保留")
    func inlineSeparatorClearsWordSpansOnlyOnSplitLines() {
        let splitSpans = [
            LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 1_000, endMs: 2_000),
            LyricWordSpan(utf16Location: 4, utf16Length: 6, startMs: 2_000, endMs: 3_000)
        ]
        let emptyTailSpans = [
            LyricWordSpan(utf16Location: 0, utf16Length: 4, startMs: 4_000, endMs: 5_000)
        ]
        let plainSpans = [
            LyricWordSpan(utf16Location: 0, utf16Length: 5, startMs: 6_000, endMs: 7_500)
        ]
        let emptyHeadSpans = [
            LyricWordSpan(utf16Location: 0, utf16Length: 6, startMs: 8_000, endMs: 9_000)
        ]
        let document = LyricDocument(
            sourceFormat: .lrc,
            lines: [
                LyricLine(startMs: 1_000, text: "晨风轻拂 // 译文甲", endMs: 3_000, wordSpans: splitSpans),
                LyricLine(startMs: 4_000, text: "晴空掠过 //   ", endMs: 5_000, wordSpans: emptyTailSpans),
                LyricLine(startMs: 6_000, text: "无分隔原文", endMs: 7_500, wordSpans: plainSpans),
                LyricLine(startMs: 8_000, text: " // 只有译文", endMs: 9_000, wordSpans: emptyHeadSpans)
            ]
        )

        let outcome = BilingualImportMapper.apply(mode: .inlineSeparator(.doubleSlash), to: document)
        #expect(outcome.document.lines.count == 4)

        // 切分成功：正文改写且 wordSpans 清零。
        #expect(outcome.document.lines[0].text == "晨风轻拂")
        #expect(outcome.document.lines[0].translations["zh-Hans"]?.text == "译文甲")
        #expect(outcome.document.lines[0].wordSpans == nil)

        // 仅保留原文（后段为空）：正文仍被裁切，wordSpans 清零。
        #expect(outcome.document.lines[1].text == "晴空掠过")
        #expect(outcome.document.lines[1].wordSpans == nil)

        // 无分隔符：未改写正文，wordSpans 原样保留。
        #expect(outcome.document.lines[2].text == "无分隔原文")
        #expect(outcome.document.lines[2].wordSpans == plainSpans)

        // 分隔符前为空：整行未拆分，wordSpans 原样保留。
        #expect(outcome.document.lines[3].text == " // 只有译文")
        #expect(outcome.document.lines[3].wordSpans == emptyHeadSpans)
    }
}
