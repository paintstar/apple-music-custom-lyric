import Foundation
import Testing
import ShinAppleData
import ShinAppleKit
import ShinLyricsEngine
@testable import ShinAppServices

// v0.2.0 LRC 导出损失提示、协调器只读插值/逐字查询与后台解析备份并发测试（全部为原创虚构歌词）。

@Suite("富歌词导出、协调器插值查询与后台备份解析")
struct RichExportAndCoordinatorTests {

    private static func makeRichDocument(sourceOffsetMs: Int64 = 0) -> LyricDocument {
        let lead1 = LyricLine(
            startMs: 2_000,
            text: "白帆滑过晴朗海港",
            translations: ["zh-Hans": Translation(text: "白帆滑过晴朗的港口", source: .imported)],
            pronunciation: LinePronunciation(style: .custom, text: "bai fan hua guo", source: .imported()),
            studyNote: LineStudyNote(grammarSummary: "虚构修辞说明", source: .manual()),
            endMs: 6_000,
            wordSpans: [
                LyricWordSpan(utf16Location: 0, utf16Length: 2, startMs: 2_000, endMs: 4_000),
                LyricWordSpan(utf16Location: 2, utf16Length: 6, startMs: 4_000, endMs: 6_000)
            ],
            agentId: "v1"
        )
        let bg1 = LyricLine(
            startMs: 4_500,
            text: "（海鸥轻鸣）",
            endMs: 6_500,
            agentId: "v1",
            isBackground: true,
            parentLineId: lead1.id
        )
        let lead2 = LyricLine(
            startMs: 11_000,
            text: "灯塔守望远航",
            endMs: 14_000,
            agentId: "v2"
        )
        return LyricDocument(
            sourceLanguage: "zh",
            sourceFormat: .ttml,
            sourceOffsetMs: sourceOffsetMs,
            originalFilename: "harbor-rich.ttml",
            lines: [lead1, bg1, lead2]
        )
    }

    // MARK: - LRCExporter 损失说明

    @Test("LRCExporter：保留标准行级导出与偏移公式，完整报告五类富歌词/学习字段损失")
    func lrcExporterReportsRichFieldLossNotes() {
        let richDoc = Self.makeRichDocument(sourceOffsetMs: 200)
        let exported = LRCExporter.export(document: richDoc, mode: .appliedOffset, userDelayMs: 500)

        // 标准行级导出文本不变（2000 - 200 + 500 = 2300ms → [00:02.30]）。
        let lines = exported.text.split(separator: "\n").map(String.init)
        #expect(lines == [
            "[00:02.30]白帆滑过晴朗海港",
            "[00:04.80]（海鸥轻鸣）",
            "[00:11.30]灯塔守望远航"
        ])
        #expect(!exported.text.contains("[offset:"))

        let notes = exported.lossNotes
        #expect(notes.contains { $0.contains("1 行逐字时间轴") && $0.contains("JSON 备份") })
        #expect(notes.contains { $0.contains("3 行显式行结束时间") && $0.contains("JSON 备份") })
        #expect(notes.contains { $0.contains("3 行多声部/背景和声") && $0.contains("JSON 备份") })
        #expect(notes.contains { $0.contains("1 行逐行注音") && $0.contains("JSON 备份") })
        #expect(notes.contains { $0.contains("1 行学习笔记") && $0.contains("JSON 备份") })

        // 普通 LRC 不含上述字段时不出现多余损失提示。
        let plainDoc = LyricDocument(
            sourceFormat: .lrc,
            lines: [LyricLine(startMs: 1_000, text: "普通行级测试句")]
        )
        let plainExport = LRCExporter.export(document: plainDoc, mode: .originalTimes)
        #expect(!plainExport.lossNotes.contains { $0.contains("逐字时间轴") })
        #expect(!plainExport.lossNotes.contains { $0.contains("行结束时间") })
        #expect(!plainExport.lossNotes.contains { $0.contains("多声部/背景和声") })
        #expect(!plainExport.lossNotes.contains { $0.contains("逐行注音") })
        #expect(!plainExport.lossNotes.contains { $0.contains("学习笔记") })
    }

    // MARK: - PlaybackLyricsCoordinator 只读插值与逐字查询

    @Test("PlaybackLyricsCoordinator：只读插值 display、逐字进度与 hasWordSpans 零副作用查询")
    func coordinatorReadOnlyInterpolatedDisplayAndWordProgress() {
        let (coordinator, collector) = PlaybackLyricsCoordinatorTests.makeCollector()
        let richDoc = Self.makeRichDocument(sourceOffsetMs: 200)
        let lead1 = richDoc.lines[0]
        let bg1 = richDoc.lines[1]
        let lead2 = richDoc.lines[2]

        // 未装载索引：display 返回 .empty，逐字查询返回 nil / false。
        #expect(coordinator.display(atPlaybackMs: 3_000, durationMs: 30_000) == .empty)
        #expect(coordinator.wordProgresses(forLineId: lead1.id, atPlaybackMs: 3_000) == nil)
        #expect(!coordinator.hasAnyWordSpans())
        #expect(!coordinator.hasWordSpans(forLineId: lead1.id))
        #expect(collector.isEmpty)

        // 装载快照与富歌词（sourceOffsetMs = 200，userDelayMs = 200 → 净偏移 0）。
        coordinator.update(snapshot: PlaybackLyricsCoordinatorTests.snapshot(
            track: Fixture.trackA, epoch: 1, positionMs: 2_500, durationMs: 30_000
        ))
        coordinator.applyLyrics(
            trackKey: SongBinding.trackKey(for: Fixture.trackA),
            trackEpoch: 1,
            document: richDoc,
            userDelayMs: 200
        )
        let notifiedCountBeforeQueries = collector.count
        let canonicalDisplayBeforeQueries = coordinator.currentDisplay()

        #expect(coordinator.hasAnyWordSpans())
        #expect(coordinator.hasWordSpans(forLineId: lead1.id))
        #expect(!coordinator.hasWordSpans(forLineId: lead2.id))
        #expect(!coordinator.hasWordSpans(forLineId: UUID()))

        // 插值位置 5_000ms：主句与背景和声同时活跃（重叠多行）。
        let overlapping = coordinator.display(atPlaybackMs: 5_000, durationMs: 30_000)
        #expect(overlapping.content == .current(lineIds: [lead1.id, bg1.id]))
        #expect(overlapping.userDelayMs == 200)
        #expect(overlapping.waitingInterval == nil)

        // 插值位置 8_000ms：主句/和声已于 6_500ms 结束，距下一句 11_000ms 为 4_500ms 间奏清屏 + 等待区间。
        let interlude = coordinator.display(atPlaybackMs: 8_000, durationMs: 30_000)
        #expect(interlude.content == .cleared(startMs: 6_500))
        #expect(interlude.waitingInterval?.kind == .interlude)
        #expect(interlude.waitingInterval?.nextLineId == lead2.id)
        #expect(interlude.waitingInterval?.shouldShowIndicator == true)

        // 逐字进度查询（lead1 净偏移 0：词 1 为 2000...4000，词 2 为 4000...6000）。
        let midWord = coordinator.wordProgresses(forLineId: lead1.id, atPlaybackMs: 3_000)
        #expect(midWord?.count == 2)
        #expect(midWord?[0].progress == 0.5)
        #expect(midWord?[1].progress == 0.0)
        #expect(coordinator.wordProgresses(forLineId: lead2.id, atPlaybackMs: 12_000) == nil)
        #expect(coordinator.wordProgresses(forLineId: lead1.id, atPlaybackMs: nil) == nil)
        #expect(coordinator.display(atPlaybackMs: nil, durationMs: 30_000).content == .noCurrentLine)
        #expect(coordinator.display(atPlaybackMs: -100, durationMs: 30_000).content == .noCurrentLine)

        // 只读查询绝不触发通知、绝不改写权威快照对应的 currentDisplay()。
        #expect(collector.count == notifiedCountBeforeQueries)
        #expect(coordinator.currentDisplay() == canonicalDisplayBeforeQueries)

        // 调整 userDelayMs（200 → 700，净偏移 +500ms）：插值查询与逐字进度立即同步反映新偏移。
        _ = coordinator.setDelay(700)
        let delayedDisplay = coordinator.display(atPlaybackMs: 2_600, durationMs: 30_000)
        #expect(delayedDisplay.content == .current(lineIds: [lead1.id]))
        #expect(delayedDisplay.userDelayMs == 700)
        let delayedWords = coordinator.wordProgresses(forLineId: lead1.id, atPlaybackMs: 3_500)
        #expect(delayedWords?[0].effectiveStartMs == 2_500)
        #expect(delayedWords?[0].progress == 0.5)

        // 切歌后旧索引立即丢弃：只读查询安全回到 .empty / nil / false。
        coordinator.update(snapshot: PlaybackLyricsCoordinatorTests.snapshot(
            track: Fixture.trackB, epoch: 2, positionMs: 3_000, durationMs: 30_000
        ))
        #expect(coordinator.display(atPlaybackMs: 3_000, durationMs: 30_000) == .empty)
        #expect(coordinator.wordProgresses(forLineId: lead1.id, atPlaybackMs: 3_000) == nil)
        #expect(!coordinator.hasAnyWordSpans())
        #expect(!coordinator.hasWordSpans(forLineId: lead1.id))
    }

    // MARK: - 备份后台解析（Swift 6 @MainActor -> Task.detached 并发安全核查）

    @Test("LyricsLibraryService.parseBackup 可在 @MainActor 下经 Task.detached 安全移出主线程解析 v4 备份")
    @MainActor
    func parseBackupRunsSafelyOffMainThreadInDetachedTask() async throws {
        let (source, sourceDir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(sourceDir) }
        let richDoc = Self.makeRichDocument(sourceOffsetMs: 150)
        try await source.save(
            document: richDoc,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: richDoc.id, userDelayMs: 300)
        )
        let backupData = try await source.exportBackup()

        let (target, targetDir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(targetDir) }
        let service = LyricsLibraryService(store: target)

        let parsed = try await Task.detached(priority: .userInitiated) {
            try service.parseBackup(backupData)
        }.value

        #expect(parsed.file.schemaVersion == BackupFile.currentSchemaVersion)
        #expect(parsed.warnings.isEmpty)
        #expect(parsed.file.documents.count == 1)
        let restoredDoc = try #require(parsed.file.documents.first)
        #expect(restoredDoc == richDoc)
        #expect(restoredDoc.lines[0].wordSpans == richDoc.lines[0].wordSpans)
        #expect(restoredDoc.lines[1].parentLineId == richDoc.lines[0].id)
    }
}
