import SwiftUI
import ShinAppleKit
import ShinAppServices

// 歌词编辑器单行编辑视图：包含行号、时间输入框、待复核状态、行操作按钮，
// 以及原文、注音与简体中文译文输入框。

struct EditorLineRow: View {
    @ObservedObject var model: LyricsEditorModel
    let index: Int
    let line: LyricLine
    let canMoveUp: Bool
    let canMoveDown: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            controlsLine
            TextField("原文", text: bindingForOriginal, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
                .font(.body)
            HStack(spacing: 6) {
                TextField("注音（留空表示无注音）", text: bindingForPronunciation)
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                if let style = model.pronunciationStyle(of: line.id) {
                    Text(style.displayName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            TextField(
                "译文（简体中文，留空表示无译文）",
                text: bindingForTranslation
            )
            .textFieldStyle(.roundedBorder)
            .font(.body)
            if let message = model.lineMessages[line.id] {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    }

    private var controlsLine: some View {
        HStack(spacing: 6) {
            Text("\(index)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 22, alignment: .leading)
            TextField("mm:ss.fff", text: bindingForTime)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospacedDigit())
                .frame(width: 104)
                .help("支持 [mm:ss.fff]、秒（12.5）或毫秒（1250ms）；留空 = 未打轴")
            if line.startMs == nil {
                Text("未打轴")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .help("该行没有起始时间，只静态显示，不参与同步高亮")
            }
            if line.pronunciation?.needsReview == true {
                Text("注音待复核")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .help("原文已修改，请核对注音后重新保存")
            }
            if line.translations[LyricsEditorModel.translationLanguage]?.needsReview == true {
                Text("待复核")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .help("原文已修改，请核对译文后重新保存")
            }
            Spacer()
            rowOperationButtons
        }
    }

    private var rowOperationButtons: some View {
        HStack(spacing: 4) {
            Button {
                model.moveLine(lineId: line.id, direction: .up)
            } label: {
                Image(systemName: "arrow.up")
            }
            .disabled(!canMoveUp)
            .accessibilityLabel("上移该行")
            .help("上移（译文随行走，不受影响）")
            Button {
                model.moveLine(lineId: line.id, direction: .down)
            } label: {
                Image(systemName: "arrow.down")
            }
            .disabled(!canMoveDown)
            .accessibilityLabel("下移该行")
            .help("下移（译文随行走，不受影响）")
            Button {
                model.addLine(after: line.id)
            } label: {
                Image(systemName: "plus.rectangle.on.rectangle")
            }
            .accessibilityLabel("在此行下方插入新行")
            .help("在此行下方插入新行（默认未打轴）")
            Button {
                model.deleteLine(lineId: line.id)
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("删除该行")
            .help("删除该行（其译文一并删除；可用撤销恢复）")
        }
        .controlSize(.small)
    }

    // MARK: - 输入绑定

    private var bindingForOriginal: Binding<String> {
        Binding(
            get: { model.text(of: line.id) },
            set: { model.setLineText(lineId: line.id, to: $0) }
        )
    }

    private var bindingForPronunciation: Binding<String> {
        Binding(
            get: { model.pronunciation(of: line.id) },
            set: {
                model.setPronunciation(
                    lineId: line.id,
                    style: model.pronunciationStyle(of: line.id),
                    to: $0
                )
            }
        )
    }

    private var bindingForTranslation: Binding<String> {
        Binding(
            get: { model.translation(of: line.id) },
            set: { model.setTranslation(lineId: line.id, to: $0) }
        )
    }

    private var bindingForTime: Binding<String> {
        Binding(
            get: {
                model.timeInputs[line.id]
                    ?? LyricTimeInputParser.displayString(from: line.startMs)
            },
            set: { model.updateTimeRaw(lineId: line.id, raw: $0) }
        )
    }
}
