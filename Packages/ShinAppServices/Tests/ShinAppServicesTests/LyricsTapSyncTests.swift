import Foundation
import ShinAppleData
import ShinAppleKit
import Testing
@testable import ShinAppServices

@Suite("LyricsTapSync & FetchProvenanceDisplay")
struct LyricsTapSyncTests {

    // MARK: - setLineStartMs 打轴写入与独立撤销

    @Test("setLineStartMs：默认不合并产生独立撤销记录，同值 no-op，支持清空与负值拒绝")
    func setLineStartMsUndoAndValidation() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let line1 = LyricLine(startMs: nil, text: "打轴测试第一句")
        let line2 = LyricLine(startMs: nil, text: "打轴测试第二句")
        let document = LyricDocument(sourceFormat: .text, lines: [line1, line2])
        try await store.save(
            document: document,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: document.id)
        )

        let service = LyricsEditingService(store: store)
        _ = try await service.openEditor(documentId: document.id)

        // 连续对同一行打轴两次（默认 coalesce = false），每次应独立入撤销栈。
        var snapshot = try await service.setLineStartMs(lineId: line1.id, startMs: 1_200)
        #expect(snapshot.line(id: line1.id)?.startMs == 1_200)

        snapshot = try await service.setLineStartMs(lineId: line1.id, startMs: 1_500)
        #expect(snapshot.line(id: line1.id)?.startMs == 1_500)

        // 同值写入：保持 no-op，不产生多余撤销点。
        let noop = try await service.setLineStartMs(lineId: line1.id, startMs: 1_500)
        #expect(noop.line(id: line1.id)?.startMs == 1_500)

        snapshot = try await service.setLineStartMs(lineId: line2.id, startMs: 4_800)
        #expect(snapshot.line(id: line2.id)?.startMs == 4_800)

        // 撤销 1 次 → 仅回退第二句。
        snapshot = try await service.undo()
        #expect(snapshot.line(id: line2.id)?.startMs == nil)
        #expect(snapshot.line(id: line1.id)?.startMs == 1_500)

        // 再撤销 1 次 → 精准退回到第一句前一次打轴值 1_200（证明未合并）。
        snapshot = try await service.undo()
        #expect(snapshot.line(id: line1.id)?.startMs == 1_200)

        // 再撤销 1 次 → 回到打开时的 nil。
        snapshot = try await service.undo()
        #expect(snapshot.line(id: line1.id)?.startMs == nil)
        #expect(!snapshot.canUndo)
        #expect(!snapshot.hasUnsavedChanges)

        // coalesce = true 时，同一行连续修改合并为一条撤销记录。
        _ = try await service.setLineStartMs(lineId: line1.id, startMs: 2_000, coalesce: true)
        _ = try await service.setLineStartMs(lineId: line1.id, startMs: 2_300, coalesce: true)
        snapshot = try await service.undo()
        #expect(snapshot.line(id: line1.id)?.startMs == nil)
        #expect(!snapshot.canUndo)

        // 传 nil 可清除已有时间戳。
        _ = try await service.setLineStartMs(lineId: line1.id, startMs: 3_000)
        snapshot = try await service.setLineStartMs(lineId: line1.id, startMs: nil)
        #expect(snapshot.line(id: line1.id)?.startMs == nil)

        // 负值拒绝。
        await expectEditingError(
            .invalidTimeInput(lineId: line1.id, rawInput: "-50ms", reason: .negativeNotAllowed)
        ) {
            _ = try await service.setLineStartMs(lineId: line1.id, startMs: -50)
        }

        // 不存在的行 id 抛 lineNotFound。
        let ghostId = UUID()
        await expectEditingError(.lineNotFound(lineId: ghostId)) {
            _ = try await service.setLineStartMs(lineId: ghostId, startMs: 1_000)
        }
    }

    // MARK: - LyricsTapSyncCalculator 公式与导航

    @Test("LyricsTapSyncCalculator：正反向偏移换算一致，反应补偿按预期生效且下限钳位为 0")
    func offsetRoundTripAndCompensationClamping() {
        let offsets: [(sourceOffsetMs: Int64, userDelayMs: Int64)] = [
            (0, 0),
            (500, 0),
            (-300, 200),
            (400, -150),
            (-250, -400)
        ]

        for (sourceOffsetMs, userDelayMs) in offsets {
            let playbackMs: Int64 = 12_345
            let storedStartMs = LyricsTapSyncCalculator.lineStartMs(
                playbackPositionMs: playbackMs,
                sourceOffsetMs: sourceOffsetMs,
                userDelayMs: userDelayMs
            )
            let seekTargetMs = LyricsTapSyncCalculator.playbackTargetMs(
                lineStartMs: storedStartMs,
                sourceOffsetMs: sourceOffsetMs,
                userDelayMs: userDelayMs
            )
            #expect(seekTargetMs == playbackMs)
        }

        // 反应补偿提前 150ms：playback 10_000 + offset 300 - delay 200 - comp 150 = 9_950
        let compensated = LyricsTapSyncCalculator.lineStartMs(
            playbackPositionMs: 10_000,
            sourceOffsetMs: 300,
            userDelayMs: 200,
            reactionCompensationMs: 150
        )
        #expect(compensated == 9_950)

        // 补偿或延迟导致结果为负时钳位到 0
        let clampedStart = LyricsTapSyncCalculator.lineStartMs(
            playbackPositionMs: 100,
            sourceOffsetMs: 0,
            userDelayMs: 500,
            reactionCompensationMs: 150
        )
        #expect(clampedStart == 0)

        let clampedTarget = LyricsTapSyncCalculator.playbackTargetMs(
            lineStartMs: 200,
            sourceOffsetMs: 500,
            userDelayMs: 0
        )
        #expect(clampedTarget == 0)
    }

    @Test("LyricsTapSyncCalculator：空行跳过推进与回退、初始光标选择及打轴进度统计")
    func lineNavigationInitialTargetAndProgress() {
        let emptyHead = LyricLine(startMs: nil, text: "   ")
        let firstTimed = LyricLine(startMs: 1_000, text: "第一句已打轴")
        let emptyMiddle = LyricLine(startMs: nil, text: "\t\n")
        let secondUntimed = LyricLine(startMs: nil, text: "第二句未打轴")
        let thirdUntimed = LyricLine(startMs: nil, text: "第三句未打轴")
        let lines = [emptyHead, firstTimed, emptyMiddle, secondUntimed, thirdUntimed]

        // 跳过空行推进与回退
        #expect(LyricsTapSyncCalculator.nextLineId(after: firstTimed.id, in: lines, skipEmptyLines: true) == secondUntimed.id)
        #expect(LyricsTapSyncCalculator.nextLineId(after: thirdUntimed.id, in: lines, skipEmptyLines: true) == nil)
        #expect(LyricsTapSyncCalculator.previousLineId(before: secondUntimed.id, in: lines, skipEmptyLines: true) == firstTimed.id)
        #expect(LyricsTapSyncCalculator.previousLineId(before: firstTimed.id, in: lines, skipEmptyLines: true) == nil)

        // 不跳过空行推进与回退
        #expect(LyricsTapSyncCalculator.nextLineId(after: firstTimed.id, in: lines, skipEmptyLines: false) == emptyMiddle.id)
        #expect(LyricsTapSyncCalculator.previousLineId(before: firstTimed.id, in: lines, skipEmptyLines: false) == emptyHead.id)
        #expect(LyricsTapSyncCalculator.nextLineId(after: UUID(), in: lines, skipEmptyLines: true) == nil)
        #expect(LyricsTapSyncCalculator.previousLineId(before: UUID(), in: lines, skipEmptyLines: true) == nil)

        // 初始行选择：优先第一条未打轴的非空行
        #expect(LyricsTapSyncCalculator.initialTargetLineId(in: lines, skipEmptyLines: true) == secondUntimed.id)
        #expect(LyricsTapSyncCalculator.initialTargetLineId(in: lines, skipEmptyLines: false) == emptyHead.id)

        // 全部非空行均已打轴 → 返回第一条非空行
        let allTimed = [
            emptyHead,
            LyricLine(id: firstTimed.id, startMs: 1_000, text: "第一句"),
            LyricLine(id: secondUntimed.id, startMs: 3_000, text: "第二句")
        ]
        #expect(LyricsTapSyncCalculator.initialTargetLineId(in: allTimed, skipEmptyLines: true) == firstTimed.id)

        // 全是空行 → 回退首行；空数组 → nil
        let onlyEmpty = [emptyHead, emptyMiddle]
        #expect(LyricsTapSyncCalculator.initialTargetLineId(in: onlyEmpty, skipEmptyLines: true) == emptyHead.id)
        #expect(LyricsTapSyncCalculator.initialTargetLineId(in: [], skipEmptyLines: true) == nil)

        // 打轴进度统计
        let skipProgress = LyricsTapSyncCalculator.syncProgress(in: lines, skipEmptyLines: true)
        #expect(skipProgress.synced == 1)
        #expect(skipProgress.total == 3)

        let fullProgress = LyricsTapSyncCalculator.syncProgress(in: lines, skipEmptyLines: false)
        #expect(fullProgress.synced == 1)
        #expect(fullProgress.total == 5)
    }

    // MARK: - FetchProvenance 多来源展示名

    @Test("FetchProvenance.displayName 与 LyricDocument.fetchProviderDisplayName 覆盖所有已知与未知来源")
    func fetchProvenanceDisplayNames() {
        #expect(FetchProvenance.displayName(for: "netease") == "网易云")
        #expect(FetchProvenance.displayName(for: "lrclib") == "LRCLIB")
        #expect(FetchProvenance.displayName(for: "deepseek-web") == "DeepSeek 网页搜索")
        #expect(FetchProvenance.displayName(for: "video-subtitle") == "视频 CC 字幕")
        #expect(FetchProvenance.displayName(for: "custom-source") == "custom-source")

        let subtitleProvenance = FetchProvenance(
            provider: "video-subtitle",
            externalRef: "video-subtitle:ja:sub.ja.vtt",
            matchKind: .userConfirmed,
            queryTitle: "测试曲目"
        )
        #expect(subtitleProvenance.providerDisplayName == "视频 CC 字幕")

        let fetchedDoc = LyricDocument(
            sourceFormat: .lrc,
            metadata: subtitleProvenance.metadataFields(fetchedAt: "2026-01-01T00:00:00Z", revisionAtFetch: 1),
            lines: [LyricLine(startMs: 1_000, text: "来源展示测试句")]
        )
        #expect(fetchedDoc.fetchProviderDisplayName == "视频 CC 字幕")

        let manualDoc = LyricDocument(
            sourceFormat: .lrc,
            lines: [LyricLine(startMs: 1_000, text: "手动导入句")]
        )
        #expect(manualDoc.fetchProviderDisplayName == nil)
    }
}
