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
            Picker("歌词来源", selection: searchScopeBinding) {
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
        case .netease:
            return "输入歌名（可加歌手）优先搜索网易云歌词库。\n若未找到或需要欧美同步词，可切换至 LRCLIB 备选或 DeepSeek 网页搜索。"
        case .lrclib:
            return "当前使用 LRCLIB 备选歌词库，候选会展示正文首句预览。\n若遇到罗马音歌词，建议切回网易云或使用 DeepSeek 网页搜索。"
        case .all:
            return "同时搜索网易云与 LRCLIB 歌词库（同分优先网易云，疑似罗马音自动降权）。\n同名歌曲较多，请按来源、歌手、时长与正文预览核对候选。"
        }
    }

    private var searchingStatusText: String {
        switch model.searchScope {
        case .netease: return "正在搜索网易云音乐……"
        case .lrclib: return "正在搜索 LRCLIB 歌词库……"
        case .all: return "正在搜索网易云与 LRCLIB 歌词库……"
        }
    }

    private var fallbackActionButtons: some View {
        HStack(spacing: 8) {
            if model.searchScope == .netease {
                lrclibFallbackButton
            }
            webSearchFallbackButton
        }
    }

    private var lrclibFallbackButton: some View {
        Button {
            Task { await model.switchToLRCLibAndSearch() }
        } label: {
            Label("试试 LRCLIB 备选", systemImage: "text.quote")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(!canSearch || isActiveModeSearching)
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
}

private extension NeteaseLyricsFetchView {

    // MARK: - 候选列表

    func candidateList(_ ranked: [RankedOnlineCandidate]) -> some View {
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
            Text("候选（按匹配度排序，请核对来源、歌手、时长与正文预览）")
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
            candidateFooter(ranked)
        }
    }

    func candidateFooter(_ ranked: [RankedOnlineCandidate]) -> some View {
        HStack {
            if model.searchScope == .netease {
                HStack(spacing: 4) {
                    Text("没找到？")
                        .foregroundStyle(.secondary)
                    Button("试试 LRCLIB") {
                        Task { await model.switchToLRCLibAndSearch() }
                    }
                    .buttonStyle(.link)
                    .disabled(!canSearch || isActiveModeSearching)
                    Text("·")
                        .foregroundStyle(.secondary)
                    Button("DeepSeek 网页搜索 →") {
                        model.switchToWebSearchAndSearch()
                    }
                    .buttonStyle(.link)
                    .disabled(!canSearch)
                }
                .font(.caption)
            } else {
                Button("没找到？试试 DeepSeek 网页搜索 →") {
                    model.switchToWebSearchAndSearch()
                }
                .buttonStyle(.link)
                .font(.caption)
                .disabled(!canSearch)
            }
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
            Text("正在从 \(candidate.source.displayName) 获取《\(candidate.title)》的歌词……")
                .foregroundStyle(.secondary)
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
