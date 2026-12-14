import Foundation
import os
import Testing
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

// MARK: - 同步服务单元测试（临时 GRDBLyricsStore + MockPlaybackController）

@Suite("Apple Music 歌词同步服务")
struct AppleMusicLyricsSyncServiceTests {
    private static func makeLyricsDocument(
        original: String = "窗边的纸船轻轻飘过",
        translation: String? = "Paper boat drifts softly"
    ) -> LyricDocument {
        let translations = translation.map { ["zh-Hans": Translation(text: $0, source: .manual)] } ?? [:]
        return LyricDocument(
            sourceFormat: .lrc,
            metadata: ["ti": ["测试曲目"]],
            lines: [LyricLine(startMs: 1_000, text: original, translations: translations)]
        )
    }

    private static func saveDoc(
        _ doc: LyricDocument,
        for track: MusicLibraryTrack,
        in store: GRDBLyricsStore
    ) async throws {
        let binding = SongBinding(
            persistentID: track.persistentID,
            lyricDocumentId: doc.id,
            titleHint: track.title,
            artistHint: track.artist
        )
        try await store.save(document: doc, binding: binding)
    }

    @Test("单文档同步：正常写入、重复同步返回 alreadyUpToDate、已有冲突保护与强制覆盖")
    func documentSyncWriteIdempotenceAndOverwrite() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let track = MockMusicLibrary.tracks[0]
        let doc = Self.makeLyricsDocument(original: "雨后的长街泛起微光", translation: "雨后长街闪耀微光")
        try await Self.saveDoc(doc, for: track, in: store)

        let service = AppleMusicLyricsSyncService(store: store, writer: controller)
        let first = await service.syncDocument(
            documentId: doc.id, format: .originalAndTranslation, overwriteExisting: false
        )
        #expect(first.failureReason == nil)
        #expect(first.writtenCount == 1)
        #expect(first.items.first?.outcome == .written(cloudStatus: .uploaded))
        #expect(controller.mockCustomLyricsByPersistentID[track.persistentID] == "雨后的长街泛起微光\n雨后长街闪耀微光")

        let second = await service.syncDocument(
            documentId: doc.id, format: .originalAndTranslation, overwriteExisting: false
        )
        #expect(second.alreadyUpToDateCount == 1)
        #expect(second.writtenCount == 0)

        controller.mockCustomLyricsByPersistentID[track.persistentID] = "手工预设的旧歌词"
        let conflicted = await service.syncDocument(
            documentId: doc.id, format: .originalOnly, overwriteExisting: false
        )
        #expect(conflicted.skippedExistingCount == 1)
        #expect(conflicted.firstExistingConflict?.trackKey == track.trackRef)
        #expect(controller.mockCustomLyricsByPersistentID[track.persistentID] == "手工预设的旧歌词")

        let overwritten = await service.syncDocument(
            documentId: doc.id, format: .originalOnly, overwriteExisting: true
        )
        #expect(overwritten.writtenCount == 1)
        #expect(controller.mockCustomLyricsByPersistentID[track.persistentID] == "雨后的长街泛起微光")
    }

    @Test("单文档同步：缺失文档、空正文、无绑定、订阅拒绝、不在资料库与 v1 绑定")
    func documentSyncEdgeOutcomesAndValidationFailures() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let service = AppleMusicLyricsSyncService(store: store, writer: controller)

        let missing = await service.syncDocument(documentId: UUID(), format: .originalOnly, overwriteExisting: false)
        #expect(missing.failureReason == "未找到对应的本地歌词文档。")

        let emptyDoc = LyricDocument(lines: [LyricLine(startMs: 500, text: "   ")])
        try await Self.saveDoc(emptyDoc, for: MockMusicLibrary.tracks[0], in: store)
        let emptyReport = await service.syncDocument(
            documentId: emptyDoc.id, format: .originalOnly, overwriteExisting: false
        )
        #expect(emptyReport.failureReason == "当前歌词没有可写入的正文内容。")

        let unboundDoc = Self.makeLyricsDocument(original: "尚未关联任何歌曲的正文", translation: nil)
        try await Self.saveDoc(unboundDoc, for: MockMusicLibrary.tracks[0], in: store)
        try await store.deleteBinding(forTrackKey: MockMusicLibrary.tracks[0].trackRef)
        let unboundReport = await service.syncDocument(
            documentId: unboundDoc.id, format: .originalOnly, overwriteExisting: false
        )
        #expect(unboundReport.failureReason == "此歌词尚未关联任何歌曲。")

        let subTrack = MockMusicLibrary.tracks[1]
        controller.setMockLyricsWriteRejection(
            forPersistentID: subTrack.persistentID, cloudStatus: .subscription, detail: "受订阅策略限制"
        )
        let subDoc = Self.makeLyricsDocument(original: "夜色里的车站灯光温柔", translation: nil)
        try await Self.saveDoc(subDoc, for: subTrack, in: store)
        let subReport = await service.syncDocument(documentId: subDoc.id, format: .originalOnly, overwriteExisting: true)
        #expect(subReport.rejectedOrFailedCount == 1)
        #expect(subReport.items.first?.outcome == .rejectedByMusic(cloudStatus: .subscription, detail: "受订阅策略限制"))

        let missingLibDoc = Self.makeLyricsDocument(original: "远方不存在的曲目歌词", translation: nil)
        try await store.save(
            document: missingLibDoc,
            binding: SongBinding(persistentID: "DEADBEEF00000099", lyricDocumentId: missingLibDoc.id)
        )
        let notInLib = await service.syncDocument(
            documentId: missingLibDoc.id, format: .originalOnly, overwriteExisting: false
        )
        #expect(notInLib.trackNotInLibraryCount == 1)
        #expect(notInLib.items.first?.outcome == .trackNotInLibrary)

        let legacyDoc = Self.makeLyricsDocument(original: "历史目录绑定测试词", translation: nil)
        try await store.save(
            document: legacyDoc,
            binding: SongBinding(track: Fixture.trackA, lyricDocumentId: legacyDoc.id, titleHint: "旧绑定曲目")
        )
        let legacyReport = await service.syncDocument(
            documentId: legacyDoc.id, format: .originalOnly, overwriteExisting: false
        )
        #expect(legacyReport.failureReason == nil)
        #expect(legacyReport.skippedNoPersistentIDCount == 1)
        #expect(legacyReport.items.first?.outcome == .skippedNoPersistentID)
    }

    @Test("多曲共享同一文档：preferredTrackKey 精准定向与全量同步")
    func sharedDocumentPreferredTrackKeyBehavior() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let track1 = MockMusicLibrary.tracks[0]
        let track2 = MockMusicLibrary.tracks[2]
        let doc = Self.makeLyricsDocument(original: "共享同一份歌词的正文", translation: nil)
        try await Self.saveDoc(doc, for: track1, in: store)
        try await store.updateBinding(
            SongBinding(persistentID: track2.persistentID, lyricDocumentId: doc.id, titleHint: track2.title)
        )

        let service = AppleMusicLyricsSyncService(store: store, writer: controller)
        let single = await service.syncDocument(
            documentId: doc.id, preferredTrackKey: track1.trackRef, format: .originalOnly, overwriteExisting: false
        )
        #expect(single.writtenCount == 1)
        #expect(controller.mockCustomLyricsByPersistentID[track1.persistentID] == "共享同一份歌词的正文")
        #expect(controller.mockCustomLyricsByPersistentID[track2.persistentID] == nil)

        let unmatched = await service.syncDocument(
            documentId: doc.id,
            preferredTrackKey: MockMusicLibrary.tracks[3].trackRef,
            format: .originalOnly,
            overwriteExisting: false
        )
        #expect(unmatched.failureReason == "指定歌曲未关联到当前歌词文档。")
        #expect(unmatched.items.isEmpty)

        let all = await service.syncDocument(
            documentId: doc.id, preferredTrackKey: nil, format: .originalOnly, overwriteExisting: false
        )
        #expect(all.items.count == 2)
        #expect(all.alreadyUpToDateCount == 1)
        #expect(all.writtenCount == 1)
        #expect(controller.mockCustomLyricsByPersistentID[track2.persistentID] == "共享同一份歌词的正文")
    }

    @Test("底层 PlaybackError 与 MusicLibraryError 映射为清晰中文 failed 项")
    func mapsPlaybackAndLibraryErrorsToChineseFailures() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let doc = Self.makeLyricsDocument(original: "异常映射测试正文", translation: nil)
        try await Self.saveDoc(doc, for: MockMusicLibrary.tracks[0], in: store)

        let cases: [(any Error, String)] = [
            (PlaybackError.unauthorized, "自动化权限"),
            (PlaybackError.musicNotRunning, "未运行"),
            (PlaybackError.unknown("music:timeout"), "超时"),
            (MusicLibraryError.unsupported, "不支持")
        ]
        for (thrownError, expectedSnippet) in cases {
            let service = AppleMusicLyricsSyncService(store: store, writer: FailingMusicLyricsWriter(error: thrownError))
            let report = await service.syncDocument(
                documentId: doc.id, format: .originalOnly, overwriteExisting: false
            )
            #expect(report.rejectedOrFailedCount == 1)
            if case .failed(let message) = report.items.first?.outcome {
                #expect(message.contains(expectedSnippet))
            } else {
                Issue.record("期望 .failed，实际为 \(String(describing: report.items.first?.outcome))")
            }
        }
    }

    @Test("全库批量同步：进度回调、各结果汇总统计与 Task.cancel 中途取消")
    func batchSyncProgressSummaryAndCancellation() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let t0 = MockMusicLibrary.tracks[0]
        let t1 = MockMusicLibrary.tracks[1]
        let t2 = MockMusicLibrary.tracks[2]

        controller.mockCustomLyricsByPersistentID[t1.persistentID] = "旧的不同歌词"
        controller.setMockLyricsWriteRejection(forPersistentID: t2.persistentID, cloudStatus: .subscription)

        try await Self.saveDoc(Self.makeLyricsDocument(original: "批量第一首正文", translation: nil), for: t0, in: store)
        try await Self.saveDoc(Self.makeLyricsDocument(original: "批量第二首正文", translation: nil), for: t1, in: store)
        try await Self.saveDoc(Self.makeLyricsDocument(original: "批量第三首正文", translation: nil), for: t2, in: store)

        let docNotFound = Self.makeLyricsDocument(original: "资料库缺失曲目正文", translation: nil)
        try await store.save(
            document: docNotFound,
            binding: SongBinding(persistentID: "F000000000000099", lyricDocumentId: docNotFound.id, titleHint: "失联曲目")
        )
        let docLegacy = Self.makeLyricsDocument(original: "旧目录绑定不计入批量", translation: nil)
        try await store.save(document: docLegacy, binding: SongBinding(track: Fixture.trackA, lyricDocumentId: docLegacy.id))

        let service = AppleMusicLyricsSyncService(store: store, writer: controller)
        let recorder = ProgressRecorder()
        let report = await service.syncAllEligibleDocuments(format: .originalOnly, overwriteExisting: false) { progress in
            recorder.append(progress)
        }

        #expect(!report.cancelled)
        #expect(report.totalProcessedCount == 4)
        #expect(report.writtenCount == 1)
        #expect(report.skippedExistingCount == 1)
        #expect(report.rejectedOrFailedCount == 1)
        #expect(report.trackNotInLibraryCount == 1)
        #expect(report.skippedNoPersistentIDCount == 0)

        let events = recorder.snapshot()
        #expect(events.count == 5)
        #expect(events.allSatisfy { $0.totalTracks == 4 })
        #expect(events.map(\.completedTracks) == [0, 1, 2, 3, 4])
        #expect(events.last?.currentTrackTitle == nil)

        let freshController = MockPlaybackController()
        let cancelService = AppleMusicLyricsSyncService(store: store, writer: freshController)
        let taskBox = OSAllocatedUnfairLock<Task<AppleMusicBatchSyncReport, Never>?>(initialState: nil)
        let task = Task {
            await cancelService.syncAllEligibleDocuments(format: .originalOnly, overwriteExisting: true) { progress in
                if progress.completedTracks == 1 {
                    taskBox.withLock { $0?.cancel() }
                }
            }
        }
        taskBox.withLock { $0 = task }

        let cancelledReport = await task.value
        #expect(cancelledReport.cancelled)
        #expect(cancelledReport.totalProcessedCount == 1)
        #expect(freshController.mockCustomLyricsByPersistentID.count <= 1)
    }

    @Test("targetTrackKeys 精准子集覆盖：不重写已写曲目，也不误覆盖确认期间新关联曲目")
    func targetTrackKeysPreciseSubsetOverwriteAndConflictMetadata() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let spy = RecordingMusicLyricsWriter(wrapping: controller)
        let t0 = MockMusicLibrary.tracks[0]
        let t1 = MockMusicLibrary.tracks[1]
        let t2 = MockMusicLibrary.tracks[2]
        let t3 = MockMusicLibrary.tracks[3]

        controller.mockCustomLyricsByPersistentID[t1.persistentID] = "曲目二原有旧歌词"
        controller.mockCustomLyricsByPersistentID[t2.persistentID] = "曲目三原有旧歌词"
        controller.mockCustomLyricsByPersistentID[t3.persistentID] = "曲目四确认期间新关联的旧歌词"

        let doc = Self.makeLyricsDocument(original: "多绑定精准覆盖测试正文", translation: nil)
        try await Self.saveDoc(doc, for: t0, in: store)
        try await store.updateBinding(SongBinding(persistentID: t1.persistentID, lyricDocumentId: doc.id, titleHint: t1.title))
        try await store.updateBinding(SongBinding(persistentID: t2.persistentID, lyricDocumentId: doc.id, titleHint: t2.title))

        let service = AppleMusicLyricsSyncService(store: store, writer: spy)
        let first = await service.syncDocument(
            documentId: doc.id,
            format: .originalOnly,
            overwriteExisting: false
        )
        #expect(first.failureReason == nil)
        #expect(first.documentRevision == doc.revision)
        #expect(first.writtenCount == 1)
        #expect(first.skippedExistingCount == 2)
        #expect(first.existingConflicts.count == 2)
        #expect(Set(first.conflictTrackKeys) == Set([t1.trackRef, t2.trackRef]))
        #expect(controller.mockCustomLyricsByPersistentID[t0.persistentID] == "多绑定精准覆盖测试正文")

        // 模拟用户在覆盖确认弹窗打开期间为该文档新关联了 t3，并清空 spy 调用记录
        try await store.updateBinding(SongBinding(persistentID: t3.persistentID, lyricDocumentId: doc.id, titleHint: t3.title))
        spy.clearRecordedTrackRefs()

        let overwriteReport = await service.syncDocument(
            documentId: doc.id,
            targetTrackKeys: first.conflictTrackKeys,
            expectedRevision: first.documentRevision,
            format: .originalOnly,
            overwriteExisting: true
        )
        #expect(overwriteReport.failureReason == nil)
        #expect(overwriteReport.documentRevision == doc.revision)
        #expect(overwriteReport.items.count == 2)
        #expect(overwriteReport.writtenCount == 2)
        #expect(Set(spy.recordedTrackRefs()) == Set([t1.trackRef, t2.trackRef]))
        #expect(controller.mockCustomLyricsByPersistentID[t1.persistentID] == "多绑定精准覆盖测试正文")
        #expect(controller.mockCustomLyricsByPersistentID[t2.persistentID] == "多绑定精准覆盖测试正文")
        #expect(controller.mockCustomLyricsByPersistentID[t3.persistentID] == "曲目四确认期间新关联的旧歌词")

        // 显式传入空数组 targetTrackKeys: [] 必须直接失败，不得回退为全量绑定误覆盖 t3
        spy.clearRecordedTrackRefs()
        let emptyTargets = await service.syncDocument(
            documentId: doc.id,
            targetTrackKeys: [],
            format: .originalOnly,
            overwriteExisting: true
        )
        #expect(emptyTargets.failureReason == "没有可同步的目标曲目。")
        #expect(emptyTargets.items.isEmpty)
        #expect(spy.recordedTrackRefs().isEmpty)
        #expect(controller.mockCustomLyricsByPersistentID[t3.persistentID] == "曲目四确认期间新关联的旧歌词")
    }

    @Test("expectedRevision 不匹配时立即拒绝写入并返回最新 documentRevision")
    func expectedRevisionMismatchRejectsWrite() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let spy = RecordingMusicLyricsWriter(wrapping: controller)
        let track = MockMusicLibrary.tracks[0]
        controller.mockCustomLyricsByPersistentID[track.persistentID] = "手工保留的旧歌词"

        let initialDoc = Self.makeLyricsDocument(original: "旧版本歌词正文", translation: nil)
        try await Self.saveDoc(initialDoc, for: track, in: store)

        // 模拟文档被用户更新并递增 revision
        var updatedDoc = initialDoc
        updatedDoc.lines = [LyricLine(startMs: 1_000, text: "已编辑的新版本歌词正文")]
        updatedDoc.revision = initialDoc.revision + 1
        try await Self.saveDoc(updatedDoc, for: track, in: store)

        let service = AppleMusicLyricsSyncService(store: store, writer: spy)
        let rejected = await service.syncDocument(
            documentId: initialDoc.id,
            targetTrackKeys: [track.trackRef],
            expectedRevision: initialDoc.revision,
            format: .originalOnly,
            overwriteExisting: true
        )
        #expect(rejected.failureReason == "歌词内容已更新，请重新触发同步。")
        #expect(rejected.documentRevision == updatedDoc.revision)
        #expect(rejected.items.isEmpty)
        #expect(spy.recordedTrackRefs().isEmpty)
        #expect(controller.mockCustomLyricsByPersistentID[track.persistentID] == "手工保留的旧歌词")
    }

    @Test("全库批量同步：空正文文档跳过计数与 totalTracks / 进度回调严丝合缝")
    func batchSyncEmptyDocumentSkippedCountMatchesTotalTracks() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let t0 = MockMusicLibrary.tracks[0]
        let t1 = MockMusicLibrary.tracks[1]
        let t2 = MockMusicLibrary.tracks[2]
        let t3 = MockMusicLibrary.tracks[3]

        try await Self.saveDoc(Self.makeLyricsDocument(original: "第一首有效歌词正文", translation: nil), for: t0, in: store)
        let emptyDoc = LyricDocument(
            sourceFormat: .lrc,
            lines: [
                LyricLine(startMs: 500, text: "   "),
                LyricLine(startMs: 1_000, text: "[00:01.00] \u{0000} ")
            ]
        )
        try await Self.saveDoc(emptyDoc, for: t1, in: store)
        try await store.updateBinding(SongBinding(persistentID: t2.persistentID, lyricDocumentId: emptyDoc.id, titleHint: t2.title))
        try await Self.saveDoc(Self.makeLyricsDocument(original: "第四首有效歌词正文", translation: nil), for: t3, in: store)

        let service = AppleMusicLyricsSyncService(store: store, writer: controller)
        let recorder = ProgressRecorder()
        let report = await service.syncAllEligibleDocuments(format: .originalOnly, overwriteExisting: false) { progress in
            recorder.append(progress)
        }

        #expect(!report.cancelled)
        #expect(report.failureReason == nil)
        #expect(report.totalProcessedCount == 2)
        #expect(report.writtenCount == 2)
        #expect(report.skippedEmptyDocumentCount == 2)

        let events = recorder.snapshot()
        #expect(!events.isEmpty)
        #expect(events.allSatisfy { $0.totalTracks == 4 })
        #expect(events.last?.completedTracks == 4)
        #expect(events.last?.currentTrackTitle == nil)
        let completedCounts = events.map(\.completedTracks)
        #expect(completedCounts == completedCounts.sorted())
        #expect(report.totalProcessedCount + report.skippedEmptyDocumentCount == events.last?.totalTracks)
    }
}

// MARK: - 测试辅助类型

private final class RecordingMusicLyricsWriter: MusicLibraryBrowsing, Sendable {
    private let wrapped: any MusicLibraryBrowsing
    private let writtenRefs = OSAllocatedUnfairLock<[String]>(initialState: [])

    init(wrapping wrapped: any MusicLibraryBrowsing) {
        self.wrapped = wrapped
    }

    func clearRecordedTrackRefs() {
        writtenRefs.withLock { $0.removeAll() }
    }

    func recordedTrackRefs() -> [String] {
        writtenRefs.withLock { $0 }
    }

    func prepareMusicInBackground() async throws { try await wrapped.prepareMusicInBackground() }
    func loadPlaylists() async throws -> [MusicLibraryPlaylist] { try await wrapped.loadPlaylists() }
    func loadTracks(in source: MusicLibrarySource, offset: Int, limit: Int) async throws -> MusicLibraryTrackPage {
        try await wrapped.loadTracks(in: source, offset: offset, limit: limit)
    }
    func playTrack(_ trackRef: String, in source: MusicLibrarySource) async throws {
        try await wrapped.playTrack(trackRef, in: source)
    }
    func writeCustomLyrics(
        _ lyricsText: String,
        for trackRef: String,
        overwriteExisting: Bool
    ) async throws -> MusicLyricsWriteOutcome {
        writtenRefs.withLock { $0.append(trackRef) }
        return try await wrapped.writeCustomLyrics(lyricsText, for: trackRef, overwriteExisting: overwriteExisting)
    }
}

private final class ProgressRecorder: Sendable {
    private let storage = OSAllocatedUnfairLock<[AppleMusicBatchSyncProgress]>(initialState: [])

    func append(_ progress: AppleMusicBatchSyncProgress) {
        storage.withLock { $0.append(progress) }
    }

    func snapshot() -> [AppleMusicBatchSyncProgress] {
        storage.withLock { $0 }
    }
}

private final class FailingMusicLyricsWriter: MusicLibraryBrowsing, Sendable {
    private let error: any Error

    init(error: any Error) {
        self.error = error
    }

    func prepareMusicInBackground() async throws {}
    func loadPlaylists() async throws -> [MusicLibraryPlaylist] { [] }
    func loadTracks(in source: MusicLibrarySource, offset: Int, limit: Int) async throws -> MusicLibraryTrackPage {
        MusicLibraryTrackPage(tracks: [], totalCount: 0, nextOffset: nil)
    }
    func playTrack(_ trackRef: String, in source: MusicLibrarySource) async throws {}
    func writeCustomLyrics(
        _ lyricsText: String,
        for trackRef: String,
        overwriteExisting: Bool
    ) async throws -> MusicLyricsWriteOutcome {
        throw error
    }
}
