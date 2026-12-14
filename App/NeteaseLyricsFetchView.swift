import SwiftUI
import ShinLyricsProvider

// 在线获取歌词弹窗：支持「歌词库（网易云 + LRCLIB）」与「DeepSeek 网页搜索」双模式。
// 取词完成后不直接写库：文本交回既有导入流程（预览 → 用户确认），
// 用户在这里看到的承诺是「选一首对的歌」，不是「歌词已保存」。

struct NeteaseLyricsFetchView: View {
    @ObservedObject var model: NeteaseLyricsFetchModel
    var isMock: Bool
    var onClose: () -> Void

    @State private var selectedCandidateId: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            modePicker
            searchFields
            if case .delivered = model.phase {
                deliveredContent
            } else {
                switch model.activeMode {
                case .library:
                    librarySection
                case .webSearch:
                    WebLyricsSearchSectionView(
                        model: model,
                        canInteract: canSearch,
                        onClose: onClose
                    )
                }
            }
        }
        .padding(20)
        .frame(width: 580, height: 560)
        .onChange(of: model.phase, initial: true) { _, newPhase in
            if case let .candidates(ranked) = newPhase {
                let keepsSelection = selectedCandidateId.map { current in
                    ranked.contains(where: { $0.candidate.id == current })
                } ?? false
                if !keepsSelection {
                    selectedCandidateId = ranked.first?.candidate.id
                }
            } else if case .searching = newPhase {
                selectedCandidateId = nil
            }
        }
        .onChange(of: model.searchScope) { _, _ in
            guard model.activeMode == .library, canSearch else { return }
            let hasSearchedBefore: Bool
            if case .candidates = model.phase {
                hasSearchedBefore = true
            } else {
                hasSearchedBefore = model.alertMessage != nil
            }
            let hasTitle = !model.queryTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hasSearchedBefore && hasTitle {
                Task { await model.search() }
            }
        }
        .onDisappear { model.cancel() }
    }

    // MARK: - 头部、模式切换与搜索栏

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("在线获取歌词")
                    .font(.headline)
                Spacer()
                if isMock {
                    Text("模拟模式：虚构候选")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Button("取消") { onClose() }
                    .keyboardShortcut(.cancelAction)
            }
            Text(targetSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var targetSubtitle: String {
        let title = model.target.titleHint ?? "当前曲目"
        let artistSuffix = model.target.artistHint.map { " — \($0)" } ?? ""
        return "目标：\(title)\(artistSuffix) · 预览确认后才会保存"
    }

    private var modePicker: some View {
        Picker("获取方式", selection: $model.activeMode) {
            ForEach(NeteaseLyricsFetchModel.SheetMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(model.isFetchingAnyLyrics || model.phase == .delivered)
    }

    private var searchFields: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("歌名").font(.caption).foregroundStyle(.secondary)
                TextField("歌名", text: $model.queryTitle)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { triggerSearchForActiveMode() }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("歌手（可选）").font(.caption).foregroundStyle(.secondary)
                TextField("歌手", text: $model.queryArtist)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { triggerSearchForActiveMode() }
            }
            Button {
                triggerSearchForActiveMode()
            } label: {
                ZStack {
                    Text("搜索")
                        .opacity(isActiveModeSearching ? 0 : 1)
                    if isActiveModeSearching {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                .frame(width: 48)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canSearch || isActiveModeSearching)
            .padding(.top, 16)
        }
    }

    private var isActiveModeSearching: Bool {
        switch model.activeMode {
        case .library:
            return model.phase == .searching
        case .webSearch:
            return model.webSearchPhase == .searching
        }
    }

    private func triggerSearchForActiveMode() {
        guard canSearch else { return }
        switch model.activeMode {
        case .library:
            Task { await model.search() }
        case .webSearch:
            guard !model.isWebSearchBusy else { return }
            model.searchWebLyrics()
        }
    }

    private var canSearch: Bool {
        guard model.phase != .delivered else { return false }
        switch model.activeMode {
        case .library:
            if case .fetching = model.phase { return false }
            return true
        case .webSearch:
            return !model.isWebSearchBusy
        }
    }

    // MARK: - 歌词库模式

    private var librarySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            scopeSelector
            NeteaseLyricsFetchSuggestionsView(
                model: model,
                canSearch: canSearch,
                onClose: onClose
            )
            switch model.phase {
            case .idle, .searching:
                idleContent
            case let .candidates(ranked):
                candidateList(ranked)
            case let .fetching(candidate):
                fetchingContent(candidate)
            case .delivered:
                deliveredContent
            }
            if let message = model.alertMessage {
                alertBar(message)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var scopeSelector: some View {
        HStack(spacing: 8) {
            Text("来源")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("歌词来源", selection: $model.searchScope) {
                ForEach(LyricsSearchScope.allCases) { scope in
                    Text(scope.displayName).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: 260)
            .disabled(!canSearch)
            Spacer(minLength: 0)
        }
    }

    private var idleContent: some View {
        VStack(spacing: 10) {
            if case .searching = model.phase {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(searchingStatusText)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("输入歌名（可加歌手）同时搜索网易云与 LRCLIB 歌词库。\n同名歌曲较多，请按来源、歌手和时长核对候选。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if model.alertMessage != nil {
                    webSearchFallbackButton
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var searchingStatusText: String {
        switch model.searchScope {
        case .all: return "正在搜索网易云与 LRCLIB 歌词库……"
        case .netease: return "正在搜索网易云音乐……"
        case .lrclib: return "正在搜索 LRCLIB 歌词库……"
        }
    }

    private var webSearchFallbackButton: some View {
        Button {
            model.switchToWebSearchAndSearch()
        } label: {
            Label("用 DeepSeek 网页搜索", systemImage: "globe")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!canSearch)
    }

    private func alertBar(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 候选列表

    private func candidateList(_ ranked: [RankedOnlineCandidate]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let note = model.searchFallbackNote {
                HStack(spacing: 4) {
                    Image(systemName: "info.circle")
                    Text(note)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            if ranked.isEmpty {
                VStack(spacing: 10) {
                    Text("没有搜到匹配的歌词候选。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    webSearchFallbackButton
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                Text("候选（按匹配度排序，请核对来源、歌手与时长）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(ranked) { item in
                            OnlineLyricsCandidateRow(
                                item: item,
                                localDurationMs: model.matchQuery.durationMs,
                                isSelected: selectedCandidateId == item.candidate.id,
                                onSelect: { selectedCandidateId = item.candidate.id },
                                onDoubleClick: {
                                    guard canSearch else { return }
                                    Task { await model.deliver(item) }
                                }
                            )
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                HStack {
                    Button("没找到？试试 DeepSeek 网页搜索 →") {
                        model.switchToWebSearchAndSearch()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    Spacer()
                    Button("获取歌词") {
                        guard let id = selectedCandidateId,
                              let item = ranked.first(where: { $0.candidate.id == id }) else { return }
                        Task { await model.deliver(item) }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedCandidateId == nil)
                }
            }
        }
    }

    // MARK: - 取词与完成态

    private func fetchingContent(_ candidate: OnlineLyricsCandidate) -> some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.regular)
            Text("正在从 \(candidate.source.displayName) 获取《\(candidate.title)》的歌词……")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var deliveredContent: some View {
        VStack(spacing: 10) {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 32))
                .foregroundStyle(.green)
            Text("歌词已获取，正在打开导入预览……")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 歌词库单条候选行（含来源胶囊、同步状态标识、匹配置信度与时长对照）。
private struct OnlineLyricsCandidateRow: View {
    let item: RankedOnlineCandidate
    let localDurationMs: Int64?
    let isSelected: Bool
    let onSelect: () -> Void
    let onDoubleClick: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.candidate.title)
                        .lineLimit(1)
                    sourceBadge(item.candidate.source)
                    if let syncState = item.candidate.hasSyncedLyrics {
                        syncStatusBadge(isSynced: syncState)
                    }
                    confidenceBadge(item.score.confidence)
                }
                HStack(spacing: 8) {
                    Text(item.candidate.artistLine.isEmpty ? "（无歌手信息）" : item.candidate.artistLine)
                    if let album = item.candidate.album {
                        Text("· \(album)")
                    }
                    if let text = durationLine {
                        Text("· \(text)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                if let aliasLine = item.candidate.aliasLine {
                    Text(aliasLine)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            onSelect()
            onDoubleClick()
        }
        .onTapGesture { onSelect() }
    }

    private func sourceBadge(_ source: LyricsProviderSource) -> some View {
        let tint: Color = source == .netease ? .blue : .teal
        return Text(source.displayName)
            .font(.caption2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.16)))
            .foregroundStyle(tint)
    }

    private func syncStatusBadge(isSynced: Bool) -> some View {
        let tint: Color = isSynced ? .mint : .secondary
        return Text(isSynced ? "同步" : "纯文本")
            .font(.caption2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.16)))
            .foregroundStyle(tint)
    }

    private func confidenceBadge(_ confidence: MatchConfidence) -> some View {
        let tint = badgeColor(confidence)
        return Text(confidence.displayName)
            .font(.caption2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.16)))
            .foregroundStyle(tint)
    }

    private func badgeColor(_ confidence: MatchConfidence) -> Color {
        switch confidence {
        case .high: return .green
        case .medium: return .orange
        case .low: return .secondary
        }
    }

    /// 时长对照行：本地已知时长时显示差值，否则显示候选自身时长。
    private var durationLine: String? {
        guard let remote = item.candidate.durationMs else { return nil }
        if let local = localDurationMs {
            let delta = abs(local - remote)
            return "时长差 \(String(format: "%.1f", Double(delta) / 1000))s"
        }
        return "时长 \(String(format: "%.1f", Double(remote) / 1000))s"
    }
}
