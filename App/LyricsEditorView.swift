import SwiftUI
import ShinAppleKit
import ShinAppServices

// 歌词编辑器（全中文）：行式编辑表。
// 每行 = 原文输入框 + 时间输入框 + 译文输入框（简体中文）+ 行操作
// （上移/下移/删除/在下方插入）；时间等错误定位到对应行内联显示；
// 未打轴行明确标识；脏标记 + 关闭/放弃确认（接 shouldConfirmClose）。
// 本视图只读写 LyricsEditorModel（服务层草稿），不直接触碰数据库。
//
// 键盘约定（普通编辑模式不注册窗口级空格/Return 热键）：
// - ⌘Return = 保存；普通 Return 在原文多行输入框内换行，在时间/译文
//   单行输入框内仅结束该行输入——都不触发保存或其他全局动作；
// - Esc = 请求关闭（有未保存修改时先弹确认，不直接丢弃）；
// - 普通编辑模式撤销/重做只用按钮：不挂 ⌘Z/⇧⌘Z 快捷键，避免劫持输入框自身撤销；
//   仅在用户显式切入「空格打轴模式」且无文本输入焦点/子弹窗时，
//   由 LyricsTapSyncKeyMonitor 临时拦截 Space / ↑ / ↓ / ⌫ / ← / → / ⌘Z / ⇧⌘Z。

struct LyricsEditorView: View {
    @ObservedObject var model: LyricsEditorModel
    /// 关闭请求（宿主收起 sheet；sheet onDismiss 统一收尾编辑会话）。
    let onClose: () -> Void

    @State private var showCloseConfirm = false
    @State private var showDiscardConfirm = false
    @State private var aiStudyPreviewModel: AIStudyPreviewModel?
    @State private var isAIStudyPresented = false
    @State private var isPreparingAIStudy = false
    @StateObject private var tapSyncKeyMonitor = LyricsTapSyncKeyMonitor()

    var body: some View {
        editorContent
            .padding(16)
            .frame(width: 780, height: 620)
            .background(TapSyncWindowAccessor { window in
                tapSyncKeyMonitor.targetWindow = window
            })
            .interactiveDismissDisabled(model.shouldConfirmClose)
            .onAppear {
                tapSyncKeyMonitor.isSuspended = isTapSyncSuspended
                syncTapSyncKeyMonitor(active: model.isTapSyncMode && model.isEditing)
            }
            .onChange(of: model.isTapSyncMode) { _, active in
                syncTapSyncKeyMonitor(active: active && model.isEditing)
            }
            .onChange(of: model.isEditing) { _, editing in
                syncTapSyncKeyMonitor(active: model.isTapSyncMode && editing)
            }
            .onChange(of: isTapSyncSuspended) { _, suspended in
                tapSyncKeyMonitor.isSuspended = suspended
            }
            .onDisappear {
                tapSyncKeyMonitor.stop()
                model.exitTapSyncMode()
            }
            .confirmationDialog(
                "放弃未保存的修改并关闭编辑器？",
                isPresented: $showCloseConfirm,
                titleVisibility: .visible
            ) {
                Button("放弃修改并关闭", role: .destructive) {
                    Task {
                        await model.discardEdits()
                        onClose()
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("关闭后本次未保存的修改将丢失；已保存过的内容不受影响。")
            }
            .confirmationDialog(
                "放弃未保存的修改？",
                isPresented: $showDiscardConfirm,
                titleVisibility: .visible
            ) {
                Button("放弃修改，恢复到已保存版本", role: .destructive) {
                    Task { await model.discardEdits() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("歌词将恢复为打开编辑器（或上次保存）时的内容；本机歌词库不变。")
            }
            .sheet(isPresented: $isAIStudyPresented, onDismiss: {
                aiStudyPreviewModel?.invalidate()
                aiStudyPreviewModel = nil
            }, content: {
                if let previewModel = aiStudyPreviewModel {
                    AIStudyPreviewView(model: previewModel)
                }
            })
    }

    private var isTapSyncSuspended: Bool {
        isAIStudyPresented || isPreparingAIStudy || showCloseConfirm || showDiscardConfirm
    }

    private var editorContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let message = model.alertMessage {
                alertBanner(message)
            }
            if let snapshot = model.snapshot {
                if model.isTapSyncMode {
                    LyricsTapSyncBarView(
                        model: model,
                        onOpenAIStudy: { task in
                            Task { await openAIStudyPreview(initialTask: task) }
                        },
                        onSave: {
                            Task { await model.save() }
                        },
                        onReleaseSliderFocus: {
                            tapSyncKeyMonitor.releaseSliderFocusIfNeeded()
                        },
                        isPreparingAIStudy: isPreparingAIStudy
                    )
                    LyricsTapSyncListView(model: model, snapshot: snapshot)
                } else {
                    rowsArea(snapshot)
                }
            } else {
                VStack {
                    ProgressView().controlSize(.small)
                    Text("正在载入歌词……")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer
        }
    }

    // MARK: - 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("编辑歌词").font(.title3.weight(.semibold))
                dirtyBadge
                Spacer()
                tapSyncToggleButton
                Button("✨ AI 生成注音 / 译文…") {
                    Task { await openAIStudyPreview() }
                }
                .disabled(!model.isEditing || model.isSaving || isPreparingAIStudy)
                .help("基于当前编辑草稿批量生成注音或译文，预览确认后写入草稿")
                Text("共 \(model.lineCount) 行　·　库内版本 r\(model.snapshot?.baseRevision ?? 0)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let notice = model.sharedNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    @ViewBuilder
    private var tapSyncToggleButton: some View {
        if model.isTapSyncMode {
            Button {
                model.exitTapSyncMode()
            } label: {
                Label("退出打轴", systemImage: "xmark.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isSaving)
            .help("退出空格打轴模式，返回逐行编辑文本与时间戳")
        } else {
            Button {
                model.enterTapSyncMode()
            } label: {
                Label("空格打轴", systemImage: "metronome")
            }
            .buttonStyle(.bordered)
            .disabled(!model.isEditing || model.isSaving || model.lineCount == 0)
            .help(
                model.lineCount == 0
                    ? "当前歌词为空，请先添加歌词行后再打轴"
                    : "随播放敲空格一键为歌词逐行打轴（支持 Apple Music 流媒体与本地音频）"
            )
        }
    }

    private func syncTapSyncKeyMonitor(active: Bool) {
        guard active else {
            tapSyncKeyMonitor.stop()
            return
        }
        tapSyncKeyMonitor.isSuspended = isTapSyncSuspended
        tapSyncKeyMonitor.resignTextInputFocus()
        tapSyncKeyMonitor.start(
            shouldHandle: { [weak model] in
                guard let model else { return false }
                return model.isTapSyncMode && model.isEditing && !model.isSaving
            },
            onAction: { [weak model] action in
                model?.handleTapSyncKeyAction(action)
            }
        )
    }

    private func openAIStudyPreview(
        initialTask: AIStudyPreviewModel.TaskOption = .pronunciation
    ) async {
        guard !isPreparingAIStudy, model.isEditing, !model.isSaving else { return }
        isPreparingAIStudy = true
        defer { isPreparingAIStudy = false }
        let draftCache = model.aiStudyDraftCache
        await model.waitForPendingTapSyncWork()
        guard model.isEditing, !model.isSaving, model.aiStudyDraftCache === draftCache else { return }
        guard let draft = await model.currentWorkingDocument(), model.isEditing, !model.isSaving,
              model.aiStudyDraftCache === draftCache else { return }
        let previewModel = AIStudyPreviewModel(
            store: model.store,
            document: draft,
            songTitle: draft.metadata["ti"]?.first,
            artist: draft.metadata["ar"]?.first,
            commitTarget: .editorDraft { items, task, modelName in
                guard model.aiStudyDraftCache === draftCache else { throw AIStudyWorkflowError.cancelled }
                try await model.applyAIStudyPreview(
                    items: items, task: task, modelName: modelName, expectedDocument: draft
                )
            },
            isMock: model.isMock,
            draftCache: draftCache,
            initialTask: initialTask,
            onApplied: {
                isAIStudyPresented = false
            }
        )
        aiStudyPreviewModel = previewModel
        isAIStudyPresented = true
    }

    @ViewBuilder
    private var dirtyBadge: some View {
        if model.isSaving {
            Text("正在保存……")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if model.hasUnsavedChanges {
            Label("有未保存修改", systemImage: "circle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .labelStyle(.titleAndIcon)
        } else if model.isEditing {
            Text("已保存").font(.caption).foregroundStyle(.green)
        }
    }

    private func alertBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if model.hasUnsavedChanges {
                Button("载入库中最新版本（放弃本地修改）") {
                    Task { await model.reloadFromStore() }
                }
                .font(.caption)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - 行编辑表

    private func rowsArea(_ snapshot: LyricsEditingSnapshot) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(Array(snapshot.lines.enumerated()), id: \.element.id) { index, line in
                    EditorLineRow(
                        model: model,
                        index: index + 1,
                        line: line,
                        canMoveUp: index > 0,
                        canMoveDown: index < snapshot.lines.count - 1
                    )
                }
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: .infinity)
    }

    // MARK: - 底部按钮

    private var footer: some View {
        HStack(spacing: 8) {
            Button("撤销") {
                if model.isTapSyncMode {
                    model.tapSyncUndo()
                } else {
                    model.undo()
                }
            }
                .disabled(!model.canUndo || model.isSaving)
                .help("撤销上一步编辑（只影响未保存的草稿）")
            Button("重做") {
                if model.isTapSyncMode {
                    model.tapSyncRedo()
                } else {
                    model.redo()
                }
            }
                .disabled(!model.canRedo || model.isSaving)
                .help("重做被撤销的编辑")
            Button("放弃修改") { showDiscardConfirm = true }
                .disabled(!model.hasUnsavedChanges || model.isSaving)
                .help("恢复为已保存版本")
            Spacer()
            Button("关闭") {
                if model.shouldConfirmClose {
                    showCloseConfirm = true
                } else {
                    onClose()
                }
            }
            .keyboardShortcut(.cancelAction)
            Button(model.isSaving ? "正在保存……" : "保存") {
                Task { await model.save() }
            }
            // ⌘Return = 保存。不用 .defaultAction（窗口级 Return
            // 热键），否则普通 Return 会被保存抢占，无法在原文框内换行。
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!model.hasUnsavedChanges || model.isSaving)
            .help("保存到本机歌词库（版本 +1），并同步到歌词面板（⌘Return）")
        }
    }
}
