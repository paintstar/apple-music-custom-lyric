import SwiftUI
import ShinAIProvider

/// DeepSeek 网页搜索视图：先挑选可信网页来源，再提取歌词正文并进入导入预览。
struct WebLyricsSearchSectionView: View {
    @ObservedObject var model: NeteaseLyricsFetchModel
    var canInteract: Bool
    var onClose: () -> Void

    @State private var selectedResultURL: String?

    private var isBusy: Bool {
        switch model.webSearchPhase {
        case .searching, .fetching: return true
        case .idle, .results: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            guidanceBanner
            contentSection
            if let error = model.webSearchError {
                errorBanner(error)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: model.webSearchPhase, initial: true) { _, newPhase in
            syncSelection(for: newPhase)
        }
    }

    private func syncSelection(for phase: NeteaseLyricsFetchModel.WebLyricsSearchPhase) {
        switch phase {
        case .searching:
            selectedResultURL = nil
        case let .results(items):
            let keepsSelection = selectedResultURL.map { current in
                items.contains(where: { $0.url == current })
            } ?? false
            if !keepsSelection {
                selectedResultURL = items.first?.url
            }
        case .idle, .fetching:
            break
        }
    }

    // MARK: - 引导提示

    private var guidanceBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "globe")
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            Text("使用 DeepSeek 搜索全网歌词页面，选定来源后提取正文（不含时间轴），保存后可直接开始空格打轴或补齐译文。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    // MARK: - 主体区域

    @ViewBuilder
    private var contentSection: some View {
        switch model.webSearchPhase {
        case .idle:
            VStack(spacing: 6) {
                Text("输入歌名后点击右上角「搜索」查找歌词网页")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("先由你挑选可信页面，再自动提取歌词正文。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

        case .searching:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在搜索歌词网页……")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

        case let .results(items):
            resultsList(items)

        case let .fetching(result):
            VStack(spacing: 8) {
                ProgressView().controlSize(.regular)
                Text("正在提取《\(result.title)》的歌词……")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(result.host)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    private func resultsList(_ items: [AIWebLyricsSearchResult]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("找到 \(items.count) 个网页，请挑选可信来源")
                .font(.caption)
                .foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(items) { item in
                        resultRow(item)
                    }
                }
            }
            .frame(maxHeight: .infinity)

            HStack {
                Text("选中可信页面后点「提取歌词」（或双击条目）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("提取歌词") {
                    guard let url = selectedResultURL,
                          let chosen = items.first(where: { $0.url == url }) else { return }
                    model.fetchAndCleanWebLyrics(chosen)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canInteract || isBusy || selectedResultURL == nil)
            }
        }
    }

    private func resultRow(_ item: AIWebLyricsSearchResult) -> some View {
        let isSelected = selectedResultURL == item.url
        let previewText = !item.snippet.isEmpty ? item.snippet : item.summary
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    hostBadge(item.host)
                    if let scoreLabel = formattedScore(item.rerankScore) {
                        scoreBadge(scoreLabel)
                    }
                }
                if !previewText.isEmpty {
                    Text(previewText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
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
            selectedResultURL = item.url
            guard canInteract && !isBusy else { return }
            model.fetchAndCleanWebLyrics(item)
        }
        .onTapGesture {
            selectedResultURL = item.url
        }
    }

    private func hostBadge(_ host: String) -> some View {
        Text(host)
            .font(.caption2)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.indigo.opacity(0.14)))
            .foregroundStyle(.indigo)
    }

    private func scoreBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Color.secondary.opacity(0.14)))
            .foregroundStyle(.secondary)
    }

    private func formattedScore(_ score: Double) -> String? {
        guard score.isFinite, score > 0 else { return nil }
        if score <= 1.0 {
            return "相关 \(Int((score * 100).rounded()))%"
        }
        return String(format: "相关 %.2f", score)
    }

    // MARK: - 错误与设置引导

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(message)
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
            if model.webSearchNeedsSettings {
                Spacer(minLength: 4)
                Button("前往 AI 设置") {
                    onClose()
                    NotificationCenter.default.post(
                        name: .shinSelectSettingsPage,
                        object: SettingsCategory.aiStudy
                    )
                }
                .buttonStyle(.link)
                .font(.callout)
            }
        }
    }
}
