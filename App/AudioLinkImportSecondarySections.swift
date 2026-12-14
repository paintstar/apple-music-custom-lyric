import SwiftUI
import ShinAppleKit
import ShinAppServices

// MARK: - 前置工具安装引导卡片

struct AudioToolInstallGuideCard: View {
    @ObservedObject var model: AudioLinkImportModel

    var body: some View {
        if model.isCheckingTools && model.toolAvailability == nil {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在检测本机 yt-dlp 与 ffmpeg 工具……")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        } else if let tools = model.toolAvailability, !tools.isReady {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("需要先安装本机命令行依赖工具", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("安装完成后重新检测") { model.startToolCheck() }
                        .controlSize(.regular)
                        .disabled(model.isCheckingTools)
                }
                HStack(spacing: 14) {
                    toolBadge(name: "yt-dlp", role: "解析链接并提取音频", url: tools.ytdlpURL)
                    toolBadge(name: "ffmpeg", role: "封装 M4A 与写入封面标签", url: tools.ffmpegURL)
                }
                if let command = model.installCommand {
                    HStack(spacing: 10) {
                        Text(command)
                            .font(.system(size: 13, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                        Button(model.copiedInstallCommand ? "已复制" : "复制命令") { model.copyInstallCommand() }
                            .controlSize(.regular)
                        Button("打开终端") { model.openTerminalApp() }
                            .controlSize(.regular)
                    }
                }
                Text("已扫描路径：/opt/homebrew/bin、/usr/local/bin、~/.local/bin 及环境变量 PATH")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
            .padding(18)
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.orange.opacity(0.25), lineWidth: 1))
        }
    }

    private func toolBadge(name: String, role: String, url: URL?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: url != nil ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(url != nil ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 13, weight: .semibold))
                Text(url != nil ? "已就绪" : "未检测到 · \(role)")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - 进度、错误与成功反馈

struct AudioLinkRunningOrErrorSection: View {
    let phase: AudioLinkImportModel.Phase

    var body: some View {
        switch phase {
        case .idle, .succeeded:
            EmptyView()
        case let .running(stage, logTail):
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(stage.statusTitle)
                        .font(.system(size: 14.5, weight: .semibold))
                    Spacer()
                    if case let .downloading(progress, _) = stage, let progress {
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 13).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if case let .downloading(progress, _) = stage, let progress {
                    ProgressView(value: progress)
                } else {
                    ProgressView()
                }
                if let logTail, !logTail.isEmpty {
                    Text(logTail)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            .padding(18)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
        }
    }
}

struct AudioLinkSuccessSection: View {
    @ObservedObject var model: AudioLinkImportModel
    let result: AudioLinkImportResult

    @State private var selectedSubtitleID: String?

    private var selectedSubtitle: AudioLinkExtractedSubtitle? {
        if let selectedSubtitleID,
           let matched = result.extractedSubtitles.first(where: { $0.id == selectedSubtitleID }) {
            return matched
        }
        return defaultSubtitle(in: result.extractedSubtitles)
    }

    var body: some View {
        let track = result.importedTrack.track
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Label("已导入「音乐」资料库", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.green)
                Text(track.title)
                    .font(.system(size: 18, weight: .bold))
                if let artist = track.artist, !artist.isEmpty {
                    Text(artist)
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                }
                Divider().padding(.vertical, 4)
                Text(result.storageSummary)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let copyURL = result.savedCopyURL {
                    Text("本地副本：\(copyURL.path)")
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))

            lyricsNextStepSection
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { syncSelectedSubtitle(for: result.extractedSubtitles) }
        .onChange(of: result.extractedSubtitles) { _, updated in
            syncSelectedSubtitle(for: updated)
        }
    }

    private var lyricsNextStepSection: some View {
        let hasSubtitles = !result.extractedSubtitles.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            Text("继续为这首歌配歌词")
                .font(.system(size: 14.5, weight: .semibold))

            if hasSubtitles {
                extractedSubtitlesCard(result.extractedSubtitles)
            } else if let notice = result.subtitleExtractionNotice, !notice.isEmpty {
                Label(notice, systemImage: "info.circle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 12) {
                if hasSubtitles {
                    Button("在线搜歌词") { model.fetchOnlineLyrics() }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                } else {
                    Button("在线搜歌词") { model.fetchOnlineLyrics() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
                Button("导入本地歌词文件") { model.importManualLyrics() }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                Spacer()
                Button("再导一首") { model.resetForAnotherImport() }
                    .controlSize(.large)
            }
        }
    }

    private func extractedSubtitlesCard(_ subtitles: [AudioLinkExtractedSubtitle]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(
                "已提取到 \(subtitles.count) 条视频 CC 字幕（已转为 LRC）",
                systemImage: "captions.bubble.fill"
            )
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(Color.accentColor)

            if subtitles.count == 1, let subtitle = subtitles.first {
                Button {
                    model.importExtractedSubtitle(subtitle)
                } label: {
                    Label(
                        "导入视频字幕（\(subtitle.displayName) · \(subtitle.lineCount) 行）",
                        systemImage: "square.and.arrow.down"
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(subtitles) { subtitle in
                        subtitleTrackRow(subtitle, isSelected: subtitle.id == selectedSubtitle?.id)
                    }
                }
                if let selected = selectedSubtitle {
                    Button {
                        model.importExtractedSubtitle(selected)
                    } label: {
                        Label("导入所选视频字幕为歌词", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.accentColor.opacity(0.24), lineWidth: 1)
        )
    }

    private func subtitleTrackRow(_ subtitle: AudioLinkExtractedSubtitle, isSelected: Bool) -> some View {
        Button {
            selectedSubtitleID = subtitle.id
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                Text(subtitle.displayName)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                Text("\(subtitle.lineCount) 行")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text(subtitle.format.uppercased())
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                isSelected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.03),
                in: RoundedRectangle(cornerRadius: 9)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9).stroke(
                    isSelected ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
        .contentShape(RoundedRectangle(cornerRadius: 9))
    }

    private func defaultSubtitle(in subtitles: [AudioLinkExtractedSubtitle]) -> AudioLinkExtractedSubtitle? {
        subtitles.first { !$0.lrcText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            ?? subtitles.first
    }

    private func syncSelectedSubtitle(for subtitles: [AudioLinkExtractedSubtitle]) {
        if let currentID = selectedSubtitleID, subtitles.contains(where: { $0.id == currentID }) {
            return
        }
        selectedSubtitleID = defaultSubtitle(in: subtitles)?.id
    }
}
