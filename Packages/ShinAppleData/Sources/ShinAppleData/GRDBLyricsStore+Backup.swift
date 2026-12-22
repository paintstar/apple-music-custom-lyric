import Foundation
import GRDB
import ShinAppleKit

// MARK: - 完整备份导出、解析、冲突预览与导入
//
// 从 GRDBLyricsStore.swift 拆出，保持存储主文件职责清晰且在 SwiftLint 长度上限内。
// 关键保证：
// - 导出与恢复共用 `backupConfiguration.limits.maxBytes`，超限时以一致的类型化错误拒绝，
//   不静默产出无法恢复的超限备份；
// - 用户手动导出的 `exportBackup()` 保留 `.prettyPrinted` + `.sortedKeys` 方便审阅；
//   启动前快照 `exportPreOpenBackup` 经 `encodeBackupData(prettyPrinted: false)` 输出紧凑
//   JSON（仅 `.sortedKeys`），减小磁盘占用与启动 I/O，同时可由 `BackupParser.parse` 无损解析；
// - `parseBackup` / `BackupParser.parse` 为纯同步线程安全调用，可置于非 `@MainActor` 后台执行。

public extension GRDBLyricsStore {

    /// 导出完整备份（权威无损出口）。同一 Date 参数下输出字节确定
    /// （`.prettyPrinted` + `.sortedKeys` + 确定性排序），便于审阅、diff 与测试。
    /// 当序列化后的字节数超过 `backupConfiguration.limits.maxBytes` 时，
    /// 抛出 `ShinAppleDataError.invalidBackup(.tooLarge(bytes:limit:))`。
    func exportBackup(at date: Date = Date()) async throws -> Data {
        try await encodeBackupData(at: date, prettyPrinted: true)
    }

    /// 当前库的纯值快照（冲突预览的输入）。
    func currentSnapshot() async throws -> BackupStoreSnapshot {
        try await performRead { db in
            var documents: [UUID: LyricDocument] = [:]
            for row in try LyricDocumentRow.fetchAll(db) {
                guard let id = row.documentId else {
                    throw CorruptRowError(reason: "lyricDocument.id 不是合法 UUID：\(row.id)")
                }
                documents[id] = try row.decodeDocument()
            }
            var bindings: [String: SongBinding] = [:]
            for row in try SongBindingRow.fetchAll(db) {
                bindings[row.trackKey] = try row.songBinding()
            }
            let settings = try SettingRow.fetchAll(db)
            let vocabulary = try Self.fetchVocabularySnapshot(in: db)
            return BackupStoreSnapshot(
                documents: documents,
                bindings: bindings,
                settings: Dictionary(uniqueKeysWithValues: settings.map { ($0.key, $0.value) }),
                vocabularyEntries: vocabulary.entries,
                vocabularyOccurrences: vocabulary.occurrences
            )
        }
    }

    /// 解析备份字节（不写库，线程安全）。抛 invalidBackup（类型化拒绝原因）。
    func parseBackup(
        _ data: Data,
        configuration: BackupConfiguration? = nil
    ) throws -> BackupParseResult {
        try BackupParser.parse(data, configuration: configuration ?? backupConfiguration)
    }

    /// 冲突预览：读取当前快照 + 纯函数计算。
    func backupConflictPreview(
        for parsed: BackupParseResult
    ) async throws -> BackupConflictPreview {
        let snapshot = try await currentSnapshot()
        return BackupPlanner.conflictPreview(parsed: parsed, currentState: snapshot)
    }

    /// 重新导入同一首歌的预览（确认界面数据源）。
    func reimportPreview(
        incomingDocument: LyricDocument,
        binding: SongBinding
    ) async throws -> ReimportPreview {
        try Self.validateBindingShape(binding, referencedDocument: incomingDocument.id)
        let trackKey = binding.trackKey
        return try await performRead { db in
            let currentRow = try SongBindingRow.fetchOne(db, key: trackKey)
            let currentBinding = try currentRow?.songBinding()
            var replacedDocument: LyricDocument?
            var otherBindings: [SongBinding] = []
            if let current = currentBinding {
                let oldId = current.lyricDocumentId.uuidString
                replacedDocument = try LyricDocumentRow.fetchOne(db, key: oldId)?.decodeDocument()
                let rows = try SongBindingRow
                    .filter(Column("lyricDocumentId") == oldId)
                    .fetchAll(db)
                otherBindings = try rows
                    .filter { $0.trackKey != trackKey }
                    .map { try $0.songBinding() }
            }
            return BackupPlanner.reimportPreview(
                incomingDocument: incomingDocument,
                incomingBinding: binding,
                currentBinding: currentBinding,
                replacedDocument: replacedDocument,
                otherBindingsForReplacedDocument: otherBindings
            )
        }
    }

    /// 用户确认后单事务提交。提交前对每个文档做防御性 schema 校验；
    /// 绑定直接按备份内容 upsert（备份对同 id 文档/同键绑定是权威替换，
    /// 预览已展示将替换的内容）。备份中不存在的本地数据不受影响。
    func importBackup(_ parsed: BackupParseResult) async throws {
        for document in parsed.file.documents {
            let issues = LyricSchemaValidator.issues(in: document)
            guard issues.isEmpty else {
                throw ShinAppleDataError.invalidDocument(issues)
            }
        }
        let documents = parsed.file.documents
        let bindings = parsed.file.bindings.map { $0.songBinding }
        let settings = parsed.file.settings.sorted(by: { $0.key < $1.key })
        let vocabularyEntries = parsed.file.vocabularyEntries ?? []
        let vocabularyOccurrences = parsed.file.vocabularyOccurrences ?? []
        try await performWrite { db in
            for document in documents {
                var documentRow = try LyricDocumentRow(from: document)
                try documentRow.save(db)
            }
            for binding in bindings {
                guard try LyricDocumentRow.fetchOne(db, key: binding.lyricDocumentId.uuidString) != nil else {
                    // 防御：手工构造的 ParseResult 绕过了导入前校验。
                    throw ShinAppleDataError.invalidBackup(
                        .danglingBinding(documentId: binding.lyricDocumentId)
                    )
                }
                var bindingRow = SongBindingRow(from: binding)
                try bindingRow.save(db)
            }
            for (key, value) in settings {
                var settingRow = SettingRow(key: key, value: value)
                try settingRow.save(db)
            }
            try Self.writeVocabularyBackup(
                entries: vocabularyEntries,
                occurrences: vocabularyOccurrences,
                in: db
            )
        }
    }
}

// MARK: - 内部序列化路径（导出与启动前快照共用容量约束）

extension GRDBLyricsStore {

    /// 序列化完整备份并执行与 `BackupParser` 一致的 `maxBytes` 上限检查。
    /// - `prettyPrinted == true`：用于用户手动 `exportBackup()`，保留可读缩进；
    /// - `prettyPrinted == false`：用于启动前 `exportPreOpenBackup`，仅 `.sortedKeys`。
    func encodeBackupData(
        at date: Date = Date(),
        prettyPrinted: Bool
    ) async throws -> Data {
        let snapshot = try await currentSnapshot()
        let documents = snapshot.documents.values
            .sorted { $0.id.uuidString < $1.id.uuidString }
        let bindings = snapshot.bindings.values
            .sorted { $0.trackKey < $1.trackKey }
            .map { BackupBinding(from: $0) }
        let settings = snapshot.settings
            .filter { backupConfiguration.settingAllowlist.contains($0.key) }
        let vocabularyEntries = snapshot.vocabularyEntries.values
            .sorted { $0.id.uuidString < $1.id.uuidString }
        let vocabularyOccurrences = snapshot.vocabularyOccurrences.values
            .sorted { $0.id.uuidString < $1.id.uuidString }
        let file = BackupFile(
            exportedAt: LyricTimestamp.string(from: date),
            documents: Array(documents),
            bindings: bindings,
            settings: settings,
            vocabularyEntries: vocabularyEntries.isEmpty ? nil : vocabularyEntries,
            vocabularyOccurrences: vocabularyOccurrences.isEmpty ? nil : vocabularyOccurrences
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = prettyPrinted
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys]
        let data = try encoder.encode(file)
        let maxBytes = backupConfiguration.limits.maxBytes
        guard data.count <= maxBytes else {
            throw ShinAppleDataError.invalidBackup(
                .tooLarge(bytes: data.count, limit: maxBytes)
            )
        }
        return data
    }
}
