import SwiftUI
import ShinLyricsProvider

// 在线获取歌词弹窗：支持「歌词库（全部来源 / AMLL 逐字库 / 网易云 / LRCLIB）」与「DeepSeek 网页搜索」两模式。
// 取词完成后不直接写库：文本交回既有导入流程（预览 → 用户确认），
// 用户在这里看到的承诺是「选一首对的歌」，不是「歌词已保存」。

struct NeteaseLyricsFetchView: View {
    @ObservedObject var model: NeteaseLyricsFetchModel
    var isMock: Bool
    var onClose: () -> Void

    @State private var selectedCandidateId: String?
    @State private var hasManualSelection = false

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
        .task {
            model.startInitialSearchIfNeeded()
        }
        .onChange(of: model.phase, initial: true) { _, newPhase in
            if case let .candidates(ranked) = newPhase {
                if !hasManualSelection {
                    selectedCandidateId = ranked.first?.candidate.id
                } else {
                    let keepsSelection = selectedCandidateId.map { current in
                        ranked.contains(where: { $0.candidate.id == current })
                    } ?? false
                    if !keepsSelection {
                        selectedCandidateId = ranked.first?.candidate.id
                        hasManualSelection = false
                    }
                }
            } else if case .searching = newPhase {
                selectedCandidateId = nil
                hasManualSelection = false
            } else if case .idle = newPhase {
                selectedCandidateId = nil
                hasManualSelection = false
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
            return model.phase == .searching || model.isRefreshingAMLLIndex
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
            if shouldShowSearchFallbackNote, let note = model.searchFallbackNote {
                searchFallbackBanner(note)
            }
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
            Picker("歌词来源", selection: searchScopeBinding) {
                ForEach(LyricsSearchScope.allCases) { scope in
                    Text(scope.displayName).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(maxWidth: 360)
            .disabled(!canSearch)
            Spacer(minLength: 0)
            if model.searchScope == .amllTtmlDb {
                refreshAMLLIndexButton
            }
        }
    }

    private var refreshAMLLIndexButton: some View {
        Button {
            model.refreshAMLLIndexAndSearch()
        } label: {
            HStack(spacing: 4) {
                if model.isRefreshingAMLLIndex {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
                Text("刷新索引")
            }
            .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .help(amllIndexTooltip)
        .disabled(!canSearch || isActiveModeSearching)
    }

    private var amllIndexTooltip: String {
        guard let status = model.amllIndexStatus else {
            return "刷新本机 AMLL 逐字库索引缓存（ETag 304 轻量检查）"
        }
        let prefix = model.amllUsedOfflineFallback ? "离线缓存复用 · " : ""
        let countText = "已缓存 \(status.entryCount) 首"
        if let updatedAt = status.updatedAt {
            let formatted = Self.amllUpdatedAtFormatter.string(from: updatedAt)
            return "\(prefix)\(countText) · 更新于 \(formatted)（点击按 ETag 检查更新）"
        }
        return "\(prefix)\(countText)（点击按 ETag 检查更新）"
    }

    private var searchScopeBinding: Binding<LyricsSearchScope> {
        Binding(
            get: { model.searchScope },
            set: { scope in
                Task { await model.selectSearchScope(scope) }
            }
        )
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
                Text(idleGuidanceText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if model.alertMessage != nil && model.hasAttemptedLibrarySearch {
                    fallbackActionButtons
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var idleGuidanceText: String {
        switch model.searchScope {
        case .all:
            return "自动检索全部歌词库来源，有逐字歌词时优先置顶展示。\n请按标签、歌手与时长核对候选，点击获取后可预览正文并校验逐字完整度。"
        case .amllTtmlDb:
            return "当前仅搜索 AMLL 逐字库本机缓存索引，点击获取后可预览正文并校验逐字完整度。\n可点击右侧「刷新索引」检查更新，或切换至「全部来源」。"
        case .netease:
            return "当前仅搜索网易云歌词库。\n若未找到，可切换至「全部来源」或使用 DeepSeek 网页搜索。"
        case .lrclib:
            return "当前仅搜索 LRCLIB 歌词库，点击获取后可在导入页预览正文。\n若遇到罗马音歌词，建议切回「全部来源」或使用 DeepSeek 网页搜索。"
        }
    }

    private var searchingStatusText: String {
        switch model.searchScope {
        case .all: return "正在搜索歌词库……"
        case .amllTtmlDb: return "正在检索 AMLL 逐字库……"
        case .netease: return "正在搜索网易云音乐……"
        case .lrclib: return "正在搜索 LRCLIB 歌词库……"
        }
    }

    private var fallbackActionButtons: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Text("没找到？")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button {
                    model.switchToWebSearchAndSearch()
                } label: {
                    Label("试试 DeepSeek 网页搜索（需要配置 API KEY）", systemImage: "globe")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canSearch)
            }
            if model.searchScope != .all {
                Button {
                    Task { await model.switchToAllSourcesAndSearch() }
                } label: {
                    Label("搜索全部来源", systemImage: "magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!canSearch || isActiveModeSearching)
            }
        }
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
}

private extension NeteaseLyricsFetchView {

    static let amllUpdatedAtFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    // MARK: - 候选列表

    var shouldShowSearchFallbackNote: Bool {
        switch model.phase {
        case .idle, .searching, .candidates:
            return true
        case .fetching, .delivered:
            return false
        }
    }

    func searchFallbackBanner(_ note: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "info.circle")
            Text(note)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    func candidateList(_ ranked: [RankedOnlineCandidate]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("候选（按匹配度排序，点击获取后可预览正文并校验逐字完整度）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
                if model.isProbingCandidateQuality {
                    HStack(spacing: 4) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("正在核验打轴质量…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(ranked) { item in
                        OnlineLyricsCandidateRow(
                            item: item,
                            localDurationMs: model.matchQuery.durationMs,
                            isExactNeteaseMatch: model.isExactNeteaseMatch(item.candidate),
                            quality: model.candidateQualities[item.candidate.id],
                            isSelected: selectedCandidateId == item.candidate.id,
                            onSelect: {
                                selectedCandidateId = item.candidate.id
                                hasManualSelection = true
                            },
                            onDoubleClick: {
                                guard canSearch else { return }
                                Task { await model.deliver(item) }
                            }
                        )
                    }
                }
            }
            .frame(maxHeight: .infinity)
            candidateFooter(ranked)
        }
    }

    func candidateFooter(_ ranked: [RankedOnlineCandidate]) -> some View {
        HStack {
            HStack(spacing: 4) {
                Text("没找到？")
                    .foregroundStyle(.secondary)
                Button("试试 DeepSeek 网页搜索（需要配置 API KEY） →") {
                    model.switchToWebSearchAndSearch()
                }
                .buttonStyle(.link)
                .disabled(!canSearch)
            }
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

    // MARK: - 取词与完成态

    func fetchingContent(_ candidate: OnlineLyricsCandidate) -> some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.regular)
            if candidate.source == .amllTtmlDb {
                Text("正在获取《\(candidate.title)》的逐字歌词……")
                    .foregroundStyle(.secondary)
            } else {
                Text("正在从 \(candidate.source.displayName) 获取《\(candidate.title)》的歌词……")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var deliveredContent: some View {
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
