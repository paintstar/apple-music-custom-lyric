import Foundation
import os
import Testing
import ShinAppleData
import ShinAppleKit
@testable import ShinAppServices

@Suite("Apple Music 歌词同步防覆盖官方歌词保护")
struct AppleMusicLyricsSyncProtectionTests {
    private static func makeLyricsDocument(original: String) -> LyricDocument {
        LyricDocument(
            sourceFormat: .lrc,
            metadata: ["ti": ["保护测试曲目"]],
            lines: [LyricLine(startMs: 1_000, text: original)]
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

    @Test("单曲同步：本地/已上传直写，订阅/匹配/已购/未知默认跳过保护并在确认覆盖后写入")
    func singleTrackSyncProtectsCatalogTracksUntilConfirmed() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let service = AppleMusicLyricsSyncService(store: store, writer: controller)

        let safeTrack = MockMusicLibrary.tracks[0]
        let safeDoc = Self.makeLyricsDocument(original: "晴日手记本地上传正文")
        try await Self.saveDoc(safeDoc, for: safeTrack, in: store)
        for safeStatus in [MusicTrackCloudStatus.uploaded, .notUploaded, .ineligible] {
            controller.mockCustomLyricsByPersistentID[safeTrack.persistentID] = nil
            controller.setMockCloudStatus(safeStatus, forPersistentID: safeTrack.persistentID)
            let report = await service.syncDocument(
                documentId: safeDoc.id,
                format: .originalOnly,
                overwriteExisting: false
            )
            #expect(report.writtenCount == 1)
            #expect(report.skippedPotentialAppleLyricsCount == 0)
            #expect(report.confirmationConflicts.isEmpty)
            #expect(controller.mockCustomLyricsByPersistentID[safeTrack.persistentID] == "晴日手记本地上传正文")
        }

        let catalogTrack = MockMusicLibrary.tracks[1]
        let catalogDoc = Self.makeLyricsDocument(original: "雨后长街官方歌词保护测试")
        try await Self.saveDoc(catalogDoc, for: catalogTrack, in: store)
        for guardedStatus in [MusicTrackCloudStatus.subscription, .matched, .purchased, .unknown] {
            controller.mockCustomLyricsByPersistentID[catalogTrack.persistentID] = nil
            controller.setMockCloudStatus(guardedStatus, forPersistentID: catalogTrack.persistentID)

            let blocked = await service.syncDocument(
                documentId: catalogDoc.id,
                format: .originalOnly,
                overwriteExisting: false
            )
            #expect(blocked.writtenCount == 0)
            #expect(blocked.skippedExistingCount == 0)
            #expect(blocked.skippedPotentialAppleLyricsCount == 1)
            #expect(blocked.potentialAppleLyricsConflicts.count == 1)
            #expect(blocked.confirmationConflicts.count == 1)
            #expect(blocked.conflictTrackKeys == [catalogTrack.trackRef])
            #expect(blocked.items.first?.outcome == .skippedPotentialAppleLyrics(cloudStatus: guardedStatus))
            #expect(controller.mockCustomLyricsByPersistentID[catalogTrack.persistentID] == nil)

            let confirmed = await service.syncDocument(
                documentId: catalogDoc.id,
                targetTrackKeys: blocked.conflictTrackKeys,
                expectedRevision: blocked.documentRevision,
                format: .originalOnly,
                overwriteExisting: true
            )
            #expect(confirmed.writtenCount == 1)
            #expect(confirmed.skippedPotentialAppleLyricsCount == 0)
            #expect(confirmed.items.first?.outcome == .written(cloudStatus: guardedStatus))
            #expect(controller.mockCustomLyricsByPersistentID[catalogTrack.persistentID] == "雨后长街官方歌词保护测试")
        }
    }

    @Test("多曲共享文档混合冲突：confirmationConflicts 合并两类冲突并支持定向二次确认提交")
    func sharedDocumentMixedConflictsAndTargetedSecondRound() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let spy = ProtectionRecordingWriter(wrapping: controller)
        let t0 = MockMusicLibrary.tracks[0]
        let t1 = MockMusicLibrary.tracks[1]
        let t2 = MockMusicLibrary.tracks[2]
        let t3 = MockMusicLibrary.tracks[3]

        controller.setMockCloudStatus(.notUploaded, forPersistentID: t0.persistentID)
        controller.setMockCloudStatus(.uploaded, forPersistentID: t1.persistentID)
        controller.mockCustomLyricsByPersistentID[t1.persistentID] = "手工旧自定义歌词"
        controller.setMockCloudStatus(.matched, forPersistentID: t2.persistentID)
        controller.setMockCloudStatus(.subscription, forPersistentID: t3.persistentID)

        let doc = Self.makeLyricsDocument(original: "混合冲突多曲共享正文")
        try await Self.saveDoc(doc, for: t0, in: store)
        try await store.updateBinding(SongBinding(persistentID: t1.persistentID, lyricDocumentId: doc.id, titleHint: t1.title))
        try await store.updateBinding(SongBinding(persistentID: t2.persistentID, lyricDocumentId: doc.id, titleHint: t2.title))
        try await store.updateBinding(SongBinding(persistentID: t3.persistentID, lyricDocumentId: doc.id, titleHint: t3.title))

        let service = AppleMusicLyricsSyncService(store: store, writer: spy)
        let first = await service.syncDocument(
            documentId: doc.id,
            format: .originalOnly,
            overwriteExisting: false
        )
        #expect(first.writtenCount == 1)
        #expect(first.skippedExistingCount == 1)
        #expect(first.skippedPotentialAppleLyricsCount == 2)
        #expect(first.existingConflicts.map(\.trackKey) == [t1.trackRef])
        #expect(Set(first.potentialAppleLyricsConflicts.map(\.trackKey)) == Set([t2.trackRef, t3.trackRef]))
        #expect(first.confirmationConflicts.count == 3)
        #expect(Set(first.conflictTrackKeys) == Set([t1.trackRef, t2.trackRef, t3.trackRef]))
        #expect(controller.mockCustomLyricsByPersistentID[t0.persistentID] == "混合冲突多曲共享正文")
        #expect(controller.mockCustomLyricsByPersistentID[t1.persistentID] == "手工旧自定义歌词")
        #expect(controller.mockCustomLyricsByPersistentID[t2.persistentID] == nil)
        #expect(controller.mockCustomLyricsByPersistentID[t3.persistentID] == nil)

        spy.clear()
        let second = await service.syncDocument(
            documentId: doc.id,
            targetTrackKeys: first.conflictTrackKeys,
            expectedRevision: first.documentRevision,
            format: .originalOnly,
            overwriteExisting: true
        )
        #expect(second.failureReason == nil)
        #expect(second.writtenCount == 3)
        #expect(Set(spy.recordedTrackRefs()) == Set([t1.trackRef, t2.trackRef, t3.trackRef]))
        #expect(!spy.recordedTrackRefs().contains(t0.trackRef))
        #expect(controller.mockCustomLyricsByPersistentID[t1.persistentID] == "混合冲突多曲共享正文")
        #expect(controller.mockCustomLyricsByPersistentID[t2.persistentID] == "混合冲突多曲共享正文")
        #expect(controller.mockCustomLyricsByPersistentID[t3.persistentID] == "混合冲突多曲共享正文")
    }

    @Test("全库批量同步：默认写入本地/已上传并跳过曲库曲目，勾选覆盖后全部写入")
    func batchSyncSkipsCatalogTracksByDefaultAndWritesWhenOverwriteEnabled() async throws {
        let (store, dir) = try TestEnv.makeTempStore()
        defer { TestEnv.cleanup(dir) }

        let controller = MockPlaybackController()
        let t0 = MockMusicLibrary.tracks[0]
        let t1 = MockMusicLibrary.tracks[1]
        let t2 = MockMusicLibrary.tracks[2]
        let t3 = MockMusicLibrary.tracks[3]

        controller.setMockCloudStatus(.uploaded, forPersistentID: t0.persistentID)
        controller.setMockCloudStatus(.notUploaded, forPersistentID: t1.persistentID)
        controller.setMockCloudStatus(.subscription, forPersistentID: t2.persistentID)
        controller.setMockCloudStatus(.purchased, forPersistentID: t3.persistentID)

        try await Self.saveDoc(Self.makeLyricsDocument(original: "批量已上传曲目正文"), for: t0, in: store)
        try await Self.saveDoc(Self.makeLyricsDocument(original: "批量纯本地曲目正文"), for: t1, in: store)
        try await Self.saveDoc(Self.makeLyricsDocument(original: "批量订阅曲目正文"), for: t2, in: store)
        try await Self.saveDoc(Self.makeLyricsDocument(original: "批量已购曲目正文"), for: t3, in: store)

        let service = AppleMusicLyricsSyncService(store: store, writer: controller)
        let defaultReport = await service.syncAllEligibleDocuments(
            format: .originalOnly,
            overwriteExisting: false
        )
        #expect(!defaultReport.cancelled)
        #expect(defaultReport.totalProcessedCount == 4)
        #expect(defaultReport.writtenCount == 2)
        #expect(defaultReport.skippedExistingCount == 0)
        #expect(defaultReport.skippedPotentialAppleLyricsCount == 2)
        #expect(controller.mockCustomLyricsByPersistentID[t0.persistentID] == "批量已上传曲目正文")
        #expect(controller.mockCustomLyricsByPersistentID[t1.persistentID] == "批量纯本地曲目正文")
        #expect(controller.mockCustomLyricsByPersistentID[t2.persistentID] == nil)
        #expect(controller.mockCustomLyricsByPersistentID[t3.persistentID] == nil)

        let overwriteReport = await service.syncAllEligibleDocuments(
            format: .originalOnly,
            overwriteExisting: true
        )
        #expect(!overwriteReport.cancelled)
        #expect(overwriteReport.totalProcessedCount == 4)
        #expect(overwriteReport.writtenCount == 4)
        #expect(overwriteReport.skippedPotentialAppleLyricsCount == 0)
        #expect(controller.mockCustomLyricsByPersistentID[t2.persistentID] == "批量订阅曲目正文")
        #expect(controller.mockCustomLyricsByPersistentID[t3.persistentID] == "批量已购曲目正文")
    }
}

private final class ProtectionRecordingWriter: MusicLibraryBrowsing, Sendable {
    private let wrapped: any MusicLibraryBrowsing
    private let writtenRefs = OSAllocatedUnfairLock<[String]>(initialState: [])

    init(wrapping wrapped: any MusicLibraryBrowsing) {
        self.wrapped = wrapped
    }

    func clear() {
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
