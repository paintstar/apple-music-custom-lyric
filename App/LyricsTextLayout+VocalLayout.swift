import AppKit
import ShinAppleKit

/// 多声部对唱左右对齐解析与背景和声紧贴间距/缩进纯规则。
@MainActor
extension LyricsTextLayout {
    struct VocalRowLayout {
        let alignment: NSTextAlignment
        let headIndent: CGFloat
        let tailIndent: CGFloat
        let trailingSpacing: CGFloat
        let hasPronunciation: Bool
        let hasTranslation: Bool
    }

    /// Apple Music / AMLL 常见合唱声部标识（不参与对唱右对齐）。
    private static let chorusAgentIds: Set<String> = ["v1000", "v2000"]

    /// 判断声部标识是否属于合唱（`metadata["agent:<id>"]` 含 `group` 或命中常见合唱 ID）。
    static func isGroupAgent(_ agentId: String, in document: LyricDocument) -> Bool {
        if let declaredTypes = document.metadata["agent:\(agentId)"],
           declaredTypes.contains(where: { $0.lowercased().contains("group") }) {
            return true
        }
        return chorusAgentIds.contains(agentId.lowercased())
    }

    /// 解析整份歌词文档各行的水平对齐方向：
    /// - 仅当非空、非背景、非合唱的个人声部去重数 >= 2 时开启对唱左右对齐；
    /// - 首个出现的个人声部左对齐，其余个人声部右对齐；无声部或合唱保持左对齐；
    /// - 背景和声若自身带有个人声部按同规则对齐，否则若 `parentLineId` 命中主句则继承主句方向。
    static func resolveLineAlignments(for document: LyricDocument) -> [UUID: NSTextAlignment] {
        var orderedSoloAgents: [String] = []
        var seenSoloAgents: Set<String> = []
        for line in document.lines {
            let isBlank = line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard !isBlank, line.isBackground != true,
                  let agentId = normalizedAgentId(line.agentId),
                  !isGroupAgent(agentId, in: document) else {
                continue
            }
            if seenSoloAgents.insert(agentId).inserted {
                orderedSoloAgents.append(agentId)
            }
        }

        guard orderedSoloAgents.count >= 2, let primaryAgent = orderedSoloAgents.first else {
            return Dictionary(uniqueKeysWithValues: document.lines.map { ($0.id, NSTextAlignment.left) })
        }

        func soloAlignment(for rawAgentId: String?) -> NSTextAlignment? {
            guard let agentId = normalizedAgentId(rawAgentId),
                  !isGroupAgent(agentId, in: document) else {
                return nil
            }
            return agentId == primaryAgent ? .left : .right
        }

        var alignments: [UUID: NSTextAlignment] = Dictionary(minimumCapacity: document.lines.count)
        for line in document.lines where line.isBackground != true {
            alignments[line.id] = soloAlignment(for: line.agentId) ?? .left
        }
        for line in document.lines where line.isBackground == true {
            if let explicit = soloAlignment(for: line.agentId) {
                alignments[line.id] = explicit
            } else if let parentId = line.parentLineId, let inherited = alignments[parentId] {
                alignments[line.id] = inherited
            } else {
                alignments[line.id] = .left
            }
        }
        return alignments
    }

    /// 计算背景和声的水平缩进（左对齐走 headIndent，右对齐走负 tailIndent）。
    static func vocalParagraphIndents(
        isBackground: Bool,
        alignment: NSTextAlignment
    ) -> (head: CGFloat, tail: CGFloat) {
        guard isBackground else { return (0, 0) }
        if alignment == .right {
            return (0, -LyricsTypography.backgroundIndent)
        }
        return (LyricsTypography.backgroundIndent, 0)
    }

    /// 计算某行最后一段的段后间距：下一条非空行若是归属当前主句（或同主句续行）的背景和声，
    /// 且中间无可见等待槽间隔，则收紧至 `backgroundAttachmentSpacing`（12pt），否则保持 `groupSpacing`（30pt）。
    static func trailingGroupSpacing(
        at index: Int,
        in lines: [LyricLine],
        waitingSlotLineIds: Set<UUID>,
        syntheticSlotNextLineIds: Set<UUID>,
        showTranslations: Bool
    ) -> CGFloat {
        let line = lines[index]
        guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return LyricsTypography.groupSpacing
        }
        var nextIndex = index + 1
        while nextIndex < lines.count {
            let candidate = lines[nextIndex]
            let candidateBlank = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if candidateBlank {
                let hasTranslation = LyricsDisplayTranslationFilter.visibleTranslation(
                    for: candidate, showsTranslations: showTranslations
                ) != nil
                if waitingSlotLineIds.contains(candidate.id) || candidate.startMs == nil || hasTranslation {
                    return LyricsTypography.groupSpacing
                }
                nextIndex += 1
                continue
            }
            guard !syntheticSlotNextLineIds.contains(candidate.id) else {
                return LyricsTypography.groupSpacing
            }
            let attachesAsChild = candidate.isBackground == true
                && (candidate.parentLineId == line.id || (candidate.parentLineId == nil && line.isBackground != true))
            let attachesAsSibling = line.isBackground == true
                && candidate.isBackground == true
                && line.parentLineId != nil
                && candidate.parentLineId == line.parentLineId
            return (attachesAsChild || attachesAsSibling)
                ? LyricsTypography.backgroundAttachmentSpacing
                : LyricsTypography.groupSpacing
        }
        return LyricsTypography.groupSpacing
    }

    private static func normalizedAgentId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
