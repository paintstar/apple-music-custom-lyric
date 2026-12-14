import SwiftUI
import ShinAppServices

// 导入预览页的核心状态概览与学习快速补全卡片。
// 从 ImportFlowView 拆分以保持单文件精简、层次清晰。

/// 歌词状态胶囊概览条：横向直观展示行数、时间轴、译文与注音就绪情况。
struct ImportStatusPillBar: View {
    let preview: ImportPreview

    private enum Tone {
        case neutral
        case positive
        case warning
        case muted

        var foreground: Color {
            switch self {
            case .neutral: return .primary
            case .positive: return .green
            case .warning: return .orange
            case .muted: return .secondary
            }
        }

        var background: Color {
            switch self {
            case .neutral: return Color.secondary.opacity(0.11)
            case .positive: return Color.green.opacity(0.13)
            case .warning: return Color.orange.opacity(0.14)
            case .muted: return Color.secondary.opacity(0.10)
            }
        }
    }

    private var hasTranslation: Bool {
        (preview.bilingual?.translatedLineCount ?? 0) > 0 || preview.aiTranslationLineCount > 0
    }

    private var hasPronunciation: Bool {
        preview.pronunciationLineCount > 0
    }

    private var timingBadge: (text: String, tone: Tone) {
        if preview.totalLineCount > 0 && preview.untimedLineCount == 0 {
            return ("含时间轴", .positive)
        }
        if preview.timedLineCount > 0 && preview.untimedLineCount > 0 {
            return ("\(preview.untimedLineCount) 行未打轴", .warning)
        }
        return ("无时间轴", .warning)
    }

    var body: some View {
        let timing = timingBadge
        HStack(spacing: 6) {
            pill("共 \(preview.totalLineCount) 行", tone: .neutral)
            pill(timing.text, tone: timing.tone)
            pill(hasTranslation ? "含译文" : "无译文", tone: hasTranslation ? .positive : .muted)
            pill(hasPronunciation ? "含注音" : "无注音", tone: hasPronunciation ? .positive : .muted)
            Spacer(minLength: 0)
        }
    }

    private func pill(_ text: String, tone: Tone) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(tone.foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tone.background, in: Capsule())
            .fixedSize()
    }
}

/// 一站式「快速补全」卡片：按当前缺失状态提供直达 AI 译文 / 注音按钮，并在无时间轴时给出打轴指引。
struct ImportQuickEnhanceCard: View {
    let preview: ImportPreview
    let isBusy: Bool
    let onOpenAIStudy: (AIStudyPreviewModel.TaskOption) -> Void

    private var bilingualTranslatedCount: Int {
        preview.bilingual?.translatedLineCount ?? 0
    }

    private var aiTranslatedCount: Int {
        preview.aiTranslationLineCount
    }

    private var hasTranslation: Bool {
        bilingualTranslatedCount > 0 || aiTranslatedCount > 0
    }

    private var hasPronunciation: Bool {
        preview.pronunciationLineCount > 0
    }

    private var actionsDisabled: Bool {
        !preview.isImportable || isBusy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("快速补全", systemImage: "sparkles")
                    .font(.callout.weight(.semibold))
                Spacer(minLength: 0)
                translationActionButton
                Button("AI 生成注音") {
                    onOpenAIStudy(.pronunciation)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(actionsDisabled)
            }

            if let progressSummary = completionSummaryText {
                Label(progressSummary, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("确认导入前可一键生成译文或逐行注音，预览满意后随歌词一并保存到本机。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let untimedGuide = untimedGuideText {
                Label(untimedGuide, systemImage: "keyboard")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private var translationActionButton: some View {
        if hasTranslation {
            Button("✨ AI 生成译文") {
                onOpenAIStudy(.translation)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(actionsDisabled)
        } else {
            Button("✨ AI 生成译文") {
                onOpenAIStudy(.translation)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(actionsDisabled)
        }
    }

    private var completionSummaryText: String? {
        var parts: [String] = []
        if bilingualTranslatedCount > 0 && aiTranslatedCount > 0 {
            parts.append("译文（来源 \(bilingualTranslatedCount) 行 + AI \(aiTranslatedCount) 行）")
        } else if aiTranslatedCount > 0 {
            parts.append("译文 \(aiTranslatedCount) 行")
        } else if bilingualTranslatedCount > 0 {
            parts.append("译文 \(bilingualTranslatedCount) 行")
        }
        if hasPronunciation {
            parts.append("注音 \(preview.pronunciationLineCount) 行")
        }
        guard !parts.isEmpty else { return nil }
        return "已附带\(parts.joined(separator: " · "))，确认后一并保存"
    }

    private var untimedGuideText: String? {
        guard preview.untimedLineCount > 0 else { return nil }
        if preview.timedLineCount == 0 {
            return "当前歌词尚无时间轴，可直接点右下角「保存并开始打轴」随播放敲空格打轴。"
        }
        return "当前还有 \(preview.untimedLineCount) 行未打轴，可直接点右下角「保存并开始打轴」随播放敲空格补齐。"
    }
}
