import Foundation
import ShinAppleData
import ShinAppleKit

// MARK: - Apple Music 自定义歌词单曲与批量同步服务
//
// 职责：
// - 从本地歌词库读取权威文档与歌曲绑定，经 `AppleMusicLyricsFormatter` 排版为纯文本；
// - 通过 `MusicLibraryBrowsing` 协议（实际执行层在 `ShinMusicScript`）串行写入「音乐」App；
// - 支持单文档单曲/多绑定同步与全库符合条件的批量同步（批量编排见 `+Batch.swift`）；
// - 全程支持 `Task` 取消检查与类型化中文错误映射，绝不吞错或崩溃。

/// Apple Music 自定义歌词单曲与全库批量同步服务。
public final class AppleMusicLyricsSyncService: Sendable {
    static let cancelledMessage = "已取消同步。"

    enum SingleWriteResult {
        case completed(AppleMusicTrackSyncItemResult)
        case cancelled
    }

    private enum LoadOutcome<Value> {
        case success(Value)
        case failure(String)
    }

    let store: any AppleMusicLyricsSyncStore
    let writer: any MusicLibraryBrowsing

    public init(store: any AppleMusicLyricsSyncStore, writer: any MusicLibraryBrowsing) {
        self.store = store
        self.writer = writer
    }

    /// 将指定本地歌词文档同步到关联曲目（或指定的单首/精确目标曲目子集）。
    public func syncDocument(
        documentId: UUID,
        preferredTrackKey: String? = nil,
        targetTrackKeys: [String]? = nil,
        expectedRevision: Int? = nil,
        format: AppleMusicLyricsFormat,
        overwriteExisting: Bool,
        translationLanguage: String = AppleMusicLyricsFormatter.defaultTranslationLanguage
    ) async -> AppleMusicDocumentSyncReport {
        if Task.isCancelled {
            return makeDocumentFailure(documentId: documentId, format: format, reason: Self.cancelledMessage)
        }

        let document: LyricDocument
        switch await loadDocument(id: documentId) {
        case .success(let loaded):
            document = loaded
        case .failure(let reason):
            return makeDocumentFailure(documentId: documentId, format: format, reason: reason)
        }

        if let expectedRevision, document.revision != expectedRevision {
            return makeDocumentFailure(
                documentId: documentId,
                documentRevision: document.revision,
                format: format,
                reason: "歌词内容已更新，请重新触发同步。"
            )
        }

        let formatted = AppleMusicLyricsFormatter.format(
            document: document,
            format: format,
            translationLanguage: translationLanguage
        )
        guard !formatted.text.isEmpty else {
            return AppleMusicDocumentSyncReport(
                documentId: documentId,
                documentRevision: document.revision,
                format: format,
                formatResult: formatted,
                items: [],
                failureReason: "当前歌词没有可写入的正文内容。"
            )
        }

        let targetBindings: [SongBinding]
        switch await resolveTargetBindings(
            documentId: documentId,
            preferredTrackKey: preferredTrackKey,
            targetTrackKeys: targetTrackKeys
        ) {
        case .success(let resolved):
            targetBindings = resolved
        case .failure(let reason):
            return AppleMusicDocumentSyncReport(
                documentId: documentId,
                documentRevision: document.revision,
                format: format,
                formatResult: formatted,
                items: [],
                failureReason: reason
            )
        }

        let (items, cancelled) = await executeDocumentSync(
            bindings: targetBindings,
            formattedText: formatted.text,
            overwriteExisting: overwriteExisting
        )
        return AppleMusicDocumentSyncReport(
            documentId: documentId,
            documentRevision: document.revision,
            format: format,
            formatResult: formatted,
            items: items,
            failureReason: cancelled ? Self.cancelledMessage : nil
        )
    }

    // MARK: - 单文档加载与目标解析

    private func loadDocument(id: UUID) async -> LoadOutcome<LyricDocument> {
        do {
            guard let loaded = try await store.document(id: id) else {
                return .failure("未找到对应的本地歌词文档。")
            }
            return .success(loaded)
        } catch {
            let reason = (error is CancellationError || Task.isCancelled)
                ? Self.cancelledMessage
                : AppleMusicLyricsSyncMapper.describeError(error)
            return .failure(reason)
        }
    }

    private func resolveTargetBindings(
        documentId: UUID,
        preferredTrackKey: String?,
        targetTrackKeys: [String]?
    ) async -> LoadOutcome<[SongBinding]> {
        let allBindings: [SongBinding]
        do {
            allBindings = try await store.bindings(referencing: documentId)
        } catch {
            let reason = (error is CancellationError || Task.isCancelled)
                ? Self.cancelledMessage
                : AppleMusicLyricsSyncMapper.describeError(error)
            return .failure(reason)
        }

        guard !allBindings.isEmpty else {
            return .failure("此歌词尚未关联任何歌曲。")
        }

        if let targetTrackKeys {
            guard !targetTrackKeys.isEmpty else {
                return .failure("没有可同步的目标曲目。")
            }
            let allowedKeys = Set(targetTrackKeys)
            let matched = allBindings.filter { allowedKeys.contains($0.trackKey) }
            guard !matched.isEmpty else {
                return .failure("指定歌曲未关联到当前歌词文档。")
            }
            return .success(matched)
        }

        guard let preferredTrackKey else {
            return .success(allBindings)
        }

        let matched = allBindings.filter { $0.trackKey == preferredTrackKey }
        guard !matched.isEmpty else {
            return .failure("指定歌曲未关联到当前歌词文档。")
        }
        return .success(matched)
    }

    private func executeDocumentSync(
        bindings: [SongBinding],
        formattedText: String,
        overwriteExisting: Bool
    ) async -> (items: [AppleMusicTrackSyncItemResult], cancelled: Bool) {
        var items: [AppleMusicTrackSyncItemResult] = []
        items.reserveCapacity(bindings.count)
        var seenPersistentIDs: Set<String> = []

        for binding in bindings {
            if Task.isCancelled {
                return (items, true)
            }
            guard let persistentID = SongBinding.parsePersistentID(from: binding.trackKey) else {
                items.append(AppleMusicTrackSyncItemResult(
                    trackKey: binding.trackKey,
                    persistentID: nil,
                    titleHint: binding.titleHint,
                    artistHint: binding.artistHint,
                    outcome: .skippedNoPersistentID
                ))
                continue
            }
            guard seenPersistentIDs.insert(persistentID.uppercased()).inserted else {
                continue
            }

            switch await writeSingleTrack(
                binding: binding,
                persistentID: persistentID,
                lyricsText: formattedText,
                overwriteExisting: overwriteExisting
            ) {
            case .cancelled:
                return (items, true)
            case .completed(let item):
                items.append(item)
            }
        }
        return (items, false)
    }

    func writeSingleTrack(
        binding: SongBinding,
        persistentID: String,
        lyricsText: String,
        overwriteExisting: Bool
    ) async -> SingleWriteResult {
        if Task.isCancelled {
            return .cancelled
        }
        do {
            let outcome = try await writer.writeCustomLyrics(
                lyricsText,
                for: binding.trackKey,
                overwriteExisting: overwriteExisting
            )
            return .completed(AppleMusicTrackSyncItemResult(
                trackKey: binding.trackKey,
                persistentID: persistentID,
                titleHint: binding.titleHint,
                artistHint: binding.artistHint,
                outcome: AppleMusicLyricsSyncMapper.mapWriteOutcome(outcome.status)
            ))
        } catch {
            if error is CancellationError || Task.isCancelled {
                return .cancelled
            }
            return .completed(AppleMusicTrackSyncItemResult(
                trackKey: binding.trackKey,
                persistentID: persistentID,
                titleHint: binding.titleHint,
                artistHint: binding.artistHint,
                outcome: .failed(message: AppleMusicLyricsSyncMapper.describeError(error))
            ))
        }
    }

    private func makeDocumentFailure(
        documentId: UUID,
        documentRevision: Int? = nil,
        format: AppleMusicLyricsFormat,
        reason: String
    ) -> AppleMusicDocumentSyncReport {
        AppleMusicDocumentSyncReport(
            documentId: documentId,
            documentRevision: documentRevision,
            format: format,
            formatResult: nil,
            items: [],
            failureReason: reason
        )
    }
}
