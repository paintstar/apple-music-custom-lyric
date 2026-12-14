import Foundation
import ShinAppleKit
import ShinAppleData
import ShinAppServices

// 歌词编辑器状态机：包裹应用服务层的 LyricsEditingService。
// - 所有编辑只发生在服务层草稿上；本模型只做快照投递与行内错误定位；
// - 时间输入框的原始文本按行 id 暂存（timeInputs）：解析成功即推送服务层，
//   解析失败只在该行内联显示错误，不触碰草稿（不静默归零）；
// - 保存成功后经 onDidCommit 通知宿主刷新歌词面板，译文/待复核即时生效；
// - shouldConfirmClose 透传服务层守卫：有未保存修改时 App 层弹「放弃修改？」。

@MainActor
final class LyricsEditorModel: ObservableObject {

    enum Phase: Equatable {
        case closed
        case loading
        case editing
    }

    /// 译文输入使用的语言（v1 固定简体中文）。
    static let translationLanguage = "zh-Hans"

    @Published private(set) var phase: Phase = .closed
    @Published private(set) var snapshot: LyricsEditingSnapshot?
    /// 指向本文档的绑定数量（> 1 时 UI 提示「保存会影响所有相关歌曲」）。
    @Published private(set) var sharedBindingCount = 0
    @Published private(set) var isSaving = false
    /// 顶层错误/提示（中文）；nil 表示无。
    @Published var alertMessage: String?
    /// 行内联错误（key = line.id）：时间非法等定位到行的消息。
    @Published var lineMessages: [UUID: String] = [:]
    /// 时间输入框的原始文本（key = line.id）；正在编辑的行保留用户原文。
    @Published private(set) var timeInputs: [UUID: String] = [:]
    /// 随播放敲空格打轴状态（普通编辑模式下保持关闭，绝不干扰输入）。
    @Published var tapSync = LyricsTapSyncState()

    /// 保存成功后的回调（宿主用于刷新歌词面板）。
    var onDidCommit: (() -> Void)?
    /// 保存成功后的文档 ID 回调（宿主用于按设置触发可选自动同步）。
    var onDidCommitDocument: ((UUID) -> Void)?
    /// 打轴模式读取宿主权威播放时钟与控制的桥接（由宿主打开编辑器时安装）。
    var playbackBridge: LyricsTapSyncPlaybackBridge?
    /// 当前编辑文档的源文件偏移（毫秒）；用于打轴与试听跳转的统一换算。
    var documentSourceOffsetMs: Int64 = 0
    /// 当前编辑文档的元信息（供非歌词行识别与首行标题署名判断复用）。
    private(set) var documentMetadata: [String: [String]] = [:]
    /// 编辑会话代际与串行打轴写入链，确保快速连敲空格顺序一致且关闭/重开不污染新会话。
    var editSessionEpoch: UInt64 = 0
    var tapSyncSerialTask: Task<Void, Never>?
    var pendingTapSyncStartMs: [UUID: Int64?] = [:]

    let store: GRDBLyricsStore
    let isMock: Bool
    private(set) var aiStudyDraftCache = AIStudyPreviewCache()
    let service: LyricsEditingService
    /// 最近一次打开的文档 id（冲突后「重新载入」复用）。
    private var lastOpenedDocumentId: UUID?

    init(store: GRDBLyricsStore, isMock: Bool = false) {
        self.store = store
        self.isMock = isMock
        service = LyricsEditingService(store: store)
    }

    // MARK: - 只读视图状态

    var isEditing: Bool { phase == .editing }
    var documentId: UUID? { snapshot?.documentId }
    var lineCount: Int { snapshot?.lines.count ?? 0 }
    var canUndo: Bool { snapshot?.canUndo ?? false }
    var canRedo: Bool { snapshot?.canRedo ?? false }
    var hasUnsavedChanges: Bool { snapshot?.hasUnsavedChanges ?? false }

    /// 关闭守卫：编辑器打开且有未保存修改（透传服务层，App 层据此弹确认）。
    var shouldConfirmClose: Bool {
        isEditing && hasUnsavedChanges
    }

    /// 保存影响面提示（该歌词被多首歌曲共享时）。
    var sharedNotice: String? {
        guard sharedBindingCount > 1 else { return nil }
        return "这份歌词还被另外 \(sharedBindingCount - 1) 首歌曲共享；保存后所有相关歌曲都会使用新版本。"
    }

    // MARK: - 打开 / 关闭 / 放弃

    /// 打开编辑器（读取库内文档生成草稿）。
    func open(documentId: UUID, enterTapSyncOnOpen: Bool = false) async {
        let sessionEpoch = resetTapSyncSession(exitMode: true)
        aiStudyDraftCache = AIStudyPreviewCache()
        isSaving = false
        phase = .loading
        alertMessage = nil
        lineMessages = [:]
        sharedBindingCount = 0
        documentSourceOffsetMs = 0
        documentMetadata = [:]
        lastOpenedDocumentId = documentId
        do {
            let opened = try await service.openEditor(documentId: documentId)
            guard editSessionEpoch == sessionEpoch else { return }
            let working = await service.currentWorkingDocument()
            guard editSessionEpoch == sessionEpoch else { return }
            documentSourceOffsetMs = working?.sourceOffsetMs ?? 0
            documentMetadata = working?.metadata ?? [:]
            snapshot = opened
            timeInputs = Self.initialTimeInputs(for: opened)
            phase = .editing
            if enterTapSyncOnOpen {
                enterTapSyncMode()
            }
            await refreshSharedBindingCount(expectedEpoch: sessionEpoch)
        } catch {
            guard editSessionEpoch == sessionEpoch else { return }
            snapshot = nil
            phase = .closed
            alertMessage = "无法打开歌词编辑器：\(ErrorText.describe(error))"
        }
    }

    /// 结束编辑会话（放弃未保存修改——调用方必须已通过确认或无修改）。
    /// 幂等。先同步推进会话代际并清空 UI 状态，再释放服务层草稿，防止覆盖后续新会话。
    func close() async {
        _ = resetTapSyncSession(exitMode: true)
        aiStudyDraftCache = AIStudyPreviewCache()
        isSaving = false
        snapshot = nil
        timeInputs = [:]
        lineMessages = [:]
        sharedBindingCount = 0
        documentSourceOffsetMs = 0
        documentMetadata = [:]
        phase = .closed
        await service.closeEditor()
    }

    /// 放弃未保存修改（不关闭编辑器）：回到打开时（或上次保存后）的状态。
    func discardEdits() async {
        let sessionEpoch = resetTapSyncSession(exitMode: false)
        aiStudyDraftCache = AIStudyPreviewCache()
        await service.discard()
        guard editSessionEpoch == sessionEpoch else { return }
        guard let restored = await service.currentSnapshot(),
              editSessionEpoch == sessionEpoch else { return }
        snapshot = restored
        timeInputs = Self.initialTimeInputs(for: restored)
        lineMessages = [:]
        alertMessage = nil
        reconcileTapSyncCursor()
    }

    /// 冲突等场景下的「载入库中最新版本」：关闭会话后按原文档重新打开
    /// （本地未保存修改被放弃）。
    func reloadFromStore() async {
        guard let documentId = lastOpenedDocumentId else { return }
        await close()
        await open(documentId: documentId)
    }

    // MARK: - 行编辑（全部按 line.id）

    func setLineText(lineId: UUID, to text: String) {
        Task {
            await perform(preserveTimeInputOf: lineId) {
                try await self.service.setLineText(lineId: lineId, text: text)
            }
        }
    }

    func setTranslation(lineId: UUID, to text: String) {
        Task {
            await perform(preserveTimeInputOf: lineId) {
                try await self.service.setTranslation(
                    lineId: lineId, language: Self.translationLanguage, text: text
                )
            }
        }
    }

    func setPronunciation(lineId: UUID, style: PronunciationStyle?, to text: String) {
        Task {
            await perform(preserveTimeInputOf: lineId) {
                try await self.service.setPronunciation(
                    lineId: lineId, style: style, text: text
                )
            }
        }
    }

    /// 时间输入框变化：先本地解析；失败只标行内错误（草稿不动），成功才推送。
    func updateTimeRaw(lineId: UUID, raw: String) {
        timeInputs[lineId] = raw
        switch LyricTimeInputParser.parse(raw) {
        case .success:
            lineMessages[lineId] = nil
            Task {
                await perform(preserveTimeInputOf: lineId) {
                    try await self.service.setLineTime(lineId: lineId, rawTimeString: raw)
                }
            }
        case .failure(let failure):
            lineMessages[lineId] = "时间「\(raw)」无法识别：\(Self.failureHint(failure))"
        }
    }

    func addLine(after lineId: UUID?) {
        Task {
            await perform {
                try await self.service.addLine(after: lineId, text: "", startMs: nil)
            }
        }
    }

    func deleteLine(lineId: UUID) {
        Task {
            await perform {
                try await self.service.deleteLine(lineId: lineId)
            }
        }
    }

    func moveLine(lineId: UUID, direction: LyricsEditingMoveDirection) {
        Task {
            await perform {
                try await self.service.moveLine(lineId: lineId, direction: direction)
            }
        }
    }

    func undo() {
        Task {
            await perform {
                try await self.service.undo()
            }
        }
    }

    func redo() {
        Task {
            await perform {
                try await self.service.redo()
            }
        }
    }

    // MARK: - 保存

    /// 显式保存（唯一写库提交点）。成功后通知宿主刷新面板。
    func save() async {
        guard isEditing, !isSaving else { return }
        let sessionEpoch = editSessionEpoch
        isSaving = true
        alertMessage = nil
        defer {
            if editSessionEpoch == sessionEpoch {
                isSaving = false
            }
        }
        await waitForPendingTapSyncWork()
        guard editSessionEpoch == sessionEpoch, isEditing else { return }
        do {
            let committed = try await service.commitChanges()
            guard editSessionEpoch == sessionEpoch else { return }
            snapshot = committed
            timeInputs = Self.initialTimeInputs(for: committed)
            lineMessages = [:]
            tapSync.feedbackMessage = nil
            reconcileTapSyncCursor()
            await refreshSharedBindingCount(expectedEpoch: sessionEpoch)
            guard editSessionEpoch == sessionEpoch else { return }
            onDidCommit?()
            onDidCommitDocument?(committed.documentId)
        } catch {
            guard editSessionEpoch == sessionEpoch else { return }
            // 冲突/失败：草稿保留；冲突提示用户可重新载入或重试。
            alertMessage = ErrorText.describe(error)
        }
    }

    // MARK: - 行内联字段读取（供视图绑定）

    func text(of lineId: UUID) -> String {
        snapshot?.lines.first { $0.id == lineId }?.text ?? ""
    }

    func pronunciation(of lineId: UUID) -> String {
        snapshot?.lines.first { $0.id == lineId }?.pronunciation?.text ?? ""
    }

    func pronunciationStyle(of lineId: UUID) -> PronunciationStyle? {
        snapshot?.lines.first { $0.id == lineId }?.pronunciation?.style
    }

    func translation(of lineId: UUID) -> String {
        snapshot?.lines.first { $0.id == lineId }?
            .translations[Self.translationLanguage]?.text ?? ""
    }

    // MARK: - 内部

    /// 统一执行入口：成功则更新快照；失败转中文提示。
    /// preserveTimeInputOf：该行时间输入框保留用户正在输入的原文，
    /// 其余行按快照重算显示文本（撤销/重做/提交后时间框同步）。
    func perform(
        preserveTimeInputOf preserved: UUID? = nil,
        _ operation: () async throws -> LyricsEditingSnapshot
    ) async {
        let epoch = editSessionEpoch
        do {
            let snapshot = try await operation()
            guard editSessionEpoch == epoch else { return }
            apply(snapshot, preservingTimeInputOf: preserved)
        } catch {
            guard editSessionEpoch == epoch else { return }
            alertMessage = ErrorText.describe(error)
        }
    }

    func apply(
        _ snapshot: LyricsEditingSnapshot, preservingTimeInputOf preserved: UUID?
    ) {
        self.snapshot = snapshot
        var updated = timeInputs
        for line in snapshot.lines where line.id != preserved {
            updated[line.id] = LyricTimeInputParser.displayString(from: line.startMs)
        }
        // 只保留仍存在的行，删除已删行的条目。
        updated = updated.filter { id, _ in
            snapshot.lines.contains { $0.id == id }
        }
        if let preserved, updated[preserved] == nil {
            let current = snapshot.lines.first { $0.id == preserved }?.startMs
            updated[preserved] = LyricTimeInputParser.displayString(from: current)
        }
        timeInputs = updated
        if preserved == nil {
            lineMessages = [:]
        }
        reconcileTapSyncCursor()
    }

    private func refreshSharedBindingCount(expectedEpoch: UInt64) async {
        let count = (try? await service.bindingsSharingCurrentDocument())?.count ?? 0
        guard editSessionEpoch == expectedEpoch else { return }
        sharedBindingCount = count
    }
}

// MARK: - 时间输入静态辅助

private extension LyricsEditorModel {
    static func initialTimeInputs(
        for snapshot: LyricsEditingSnapshot
    ) -> [UUID: String] {
        Dictionary(
            uniqueKeysWithValues: snapshot.lines.map {
                ($0.id, LyricTimeInputParser.displayString(from: $0.startMs))
            }
        )
    }

    static func failureHint(_ failure: LyricTimeInputParser.Failure) -> String {
        switch failure {
        case .malformed:
            return "支持 [mm:ss.fff]、秒（12.5）或毫秒（1250ms）；留空表示未打轴"
        case .secondsOutOfRange(let seconds):
            return "秒数 \(seconds) 超出 0–59"
        case .negativeNotAllowed:
            return "时间不能为负"
        case .fractionalMilliseconds:
            return "毫秒不能带小数"
        case .outOfRange:
            return "数值超出可表示范围"
        }
    }
}

// MARK: - 编辑器草稿 AI 学习批处理

extension LyricsEditorModel {
    func currentWorkingDocument() async -> LyricDocument? {
        await service.currentWorkingDocument()
    }

    func applyAIStudyPreview(
        items: [AIStudyPreviewLine],
        task: AIStudyBatchTaskKind,
        modelName: String?,
        expectedDocument: LyricDocument
    ) async throws {
        guard isEditing else { throw AIStudyWorkflowError.cancelled }
        let expectedEpoch = editSessionEpoch
        let snapshot: LyricsEditingSnapshot
        switch task {
        case .pronunciation(let style):
            let updated = AIStudyWorkflowService.mergedPronunciations(
                in: expectedDocument, items: items, style: style, modelName: modelName
            )
            snapshot = try await service.applyBatchPronunciations(updated, expectedDocument: expectedDocument)
        case .translation(let targetLanguage):
            let updated = AIStudyWorkflowService.mergedTranslations(
                in: expectedDocument, items: items, language: targetLanguage
            )
            snapshot = try await service.applyBatchTranslations(
                updated, language: targetLanguage, expectedDocument: expectedDocument
            )
        }
        try Task.checkCancellation()
        guard editSessionEpoch == expectedEpoch, isEditing else {
            throw AIStudyWorkflowError.cancelled
        }
        apply(snapshot, preservingTimeInputOf: nil)
    }
}
