import Foundation
import ShinAppleKit
import ShinAppServices

// MARK: - Apple Music 同步报告中文反馈汇总

enum AppleMusicSyncReportFormatter {
    static func trackLabel(for item: AppleMusicTrackSyncItemResult) -> String {
        let title = item.titleHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artist = item.artistHint?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty && !artist.isEmpty {
            return "\(title) · \(artist)"
        }
        if !title.isEmpty {
            return title
        }
        return "当前曲目"
    }

    static func containsSubscriptionWrite(_ items: [AppleMusicTrackSyncItemResult]) -> Bool {
        items.contains { item in
            if case .written(cloudStatus: .subscription) = item.outcome {
                return true
            }
            return false
        }
    }

    static func conflictSummaryLabel(for conflicts: [AppleMusicTrackSyncItemResult]) -> String {
        guard let first = conflicts.first else {
            return "当前曲目"
        }
        if conflicts.count == 1 {
            return trackLabel(for: first)
        }
        let maxListed = 3
        let listedNames = conflicts
            .prefix(maxListed)
            .map { "「\(trackLabel(for: $0))」" }
            .joined(separator: "、")
        let suffix = conflicts.count > maxListed ? "等" : ""
        return "\(conflicts.count) 首关联曲目（\(listedNames)\(suffix)）"
    }

    static func priorSummaryNote(for priorItems: [AppleMusicTrackSyncItemResult]) -> String? {
        guard let clause = itemsSummaryClause(for: priorItems) else {
            return nil
        }
        return "其余 \(clause)。"
    }

    private struct SummaryBucket {
        var written = 0
        var alreadyUpToDate = 0
        var trackNotInLibrary = 0
        var skippedNoPersistentID = 0
        var rejected = 0
        var failed = 0

        mutating func record(_ outcome: AppleMusicTrackSyncItemResult.Outcome) {
            switch outcome {
            case .written: written += 1
            case .alreadyUpToDate: alreadyUpToDate += 1
            case .trackNotInLibrary: trackNotInLibrary += 1
            case .skippedNoPersistentID: skippedNoPersistentID += 1
            case .rejectedByMusic: rejected += 1
            case .failed: failed += 1
            case .skippedExistingLyrics, .skippedPotentialAppleLyrics: break
            }
        }

        var parts: [String] {
            let pairs: [(Int, String)] = [
                (written, "已写入"),
                (alreadyUpToDate, "已是最新"),
                (trackNotInLibrary, "未在资料库"),
                (skippedNoPersistentID, "缺少曲目标识"),
                (rejected, "写入受限"),
                (failed, "写入失败")
            ]
            return pairs.compactMap { count, label in
                count > 0 ? "\(count) 首\(label)" : nil
            }
        }
    }

    static func itemsSummaryClause(for items: [AppleMusicTrackSyncItemResult]) -> String? {
        guard !items.isEmpty else { return nil }
        var bucket = SummaryBucket()
        for item in items {
            bucket.record(item.outcome)
        }
        let parts = bucket.parts
        return parts.isEmpty ? nil : parts.joined(separator: "、")
    }

    static func overwriteFailureFeedback(
        reason: String,
        priorItems: [AppleMusicTrackSyncItemResult]
    ) -> AppleMusicSyncFeedback {
        guard let clause = itemsSummaryClause(for: priorItems) else {
            return AppleMusicSyncFeedback(
                tone: .error,
                title: "写入「音乐」自定义歌词失败",
                detail: reason
            )
        }
        let hasWritten = priorItems.contains { item in
            if case .written = item.outcome { return true }
            return false
        }
        return AppleMusicSyncFeedback(
            tone: hasWritten ? .warning : .error,
            title: "覆盖写入「音乐」自定义歌词未完成",
            detail: "\(reason)（首轮：\(clause)）"
        )
    }

    static func manualFeedback(for report: AppleMusicDocumentSyncReport) -> AppleMusicSyncFeedback {
        let total = report.items.count
        guard total > 0 else {
            return AppleMusicSyncFeedback(
                tone: .warning,
                title: "没有可同步的曲目",
                detail: "当前歌词尚未关联本机「音乐」曲目。"
            )
        }
        if report.writtenCount == total {
            let detail = containsSubscriptionWrite(report.items)
                ? "已回读确认写入；订阅曲目是否同步到手机取决于 Apple Music 资料库策略。"
                : "开启「同步资料库」后可在手机查看。"
            return AppleMusicSyncFeedback(tone: .success, title: "已写入「音乐」自定义歌词", detail: detail)
        }
        if report.alreadyUpToDateCount == total {
            return AppleMusicSyncFeedback(tone: .info, title: "「音乐」自定义歌词已是最新，无需重复写入")
        }
        if report.skippedNoPersistentIDCount == total {
            return AppleMusicSyncFeedback(
                tone: .warning,
                title: "当前歌词缺少本机「音乐」曲目标识，无法写入",
                detail: "仅支持已关联本机「音乐」资料库曲目的歌词。"
            )
        }
        if report.trackNotInLibraryCount == total {
            return AppleMusicSyncFeedback(
                tone: .warning,
                title: "未在「音乐」资料库找到此曲目（请先加入资料库）"
            )
        }
        if report.skippedPotentialAppleLyricsCount == total {
            return AppleMusicSyncFeedback(
                tone: .warning,
                title: "已跳过可能自带官方歌词的 Apple Music 曲目",
                detail: "为防止覆盖 Apple 官方同步歌词，需显式确认后才会写入。"
            )
        }
        if report.rejectedOrFailedCount == total {
            return allFailedFeedback(for: report.items)
        }
        return mixedFeedback(for: report)
    }

    private static func allFailedFeedback(for items: [AppleMusicTrackSyncItemResult]) -> AppleMusicSyncFeedback {
        if items.count == 1, let first = items.first {
            switch first.outcome {
            case let .rejectedByMusic(cloudStatus, detail):
                let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = "曲目状态（\(cloudStatus.displayName)）可能受曲库限制，无法写入自定义歌词。"
                return AppleMusicSyncFeedback(
                    tone: .error,
                    title: "「音乐」拒绝写入自定义歌词",
                    detail: trimmed.isEmpty ? fallback : trimmed
                )
            case let .failed(message):
                return AppleMusicSyncFeedback(
                    tone: .error,
                    title: "写入「音乐」自定义歌词失败",
                    detail: message
                )
            default:
                break
            }
        }
        let firstDetail = firstFailureDetail(in: items)
        return AppleMusicSyncFeedback(
            tone: .error,
            title: "写入失败或受限（共 \(items.count) 首）",
            detail: firstDetail
        )
    }

    private static func mixedFeedback(for report: AppleMusicDocumentSyncReport) -> AppleMusicSyncFeedback {
        var parts: [String] = []
        if report.writtenCount > 0 { parts.append("已写入 \(report.writtenCount) 首") }
        if report.alreadyUpToDateCount > 0 { parts.append("已最新 \(report.alreadyUpToDateCount) 首") }
        if report.skippedExistingCount > 0 { parts.append("跳过已有 \(report.skippedExistingCount) 首") }
        if report.skippedPotentialAppleLyricsCount > 0 {
            parts.append("可能含官词跳过 \(report.skippedPotentialAppleLyricsCount) 首")
        }
        if report.trackNotInLibraryCount > 0 { parts.append("未在资料库 \(report.trackNotInLibraryCount) 首") }
        if report.skippedNoPersistentIDCount > 0 { parts.append("无曲目标识 \(report.skippedNoPersistentIDCount) 首") }
        if report.rejectedOrFailedCount > 0 { parts.append("失败/受限 \(report.rejectedOrFailedCount) 首") }

        let hasProblem = report.rejectedOrFailedCount > 0
            || report.trackNotInLibraryCount > 0
            || report.skippedNoPersistentIDCount > 0
            || report.skippedExistingCount > 0
            || report.skippedPotentialAppleLyricsCount > 0
        let tone: AppleMusicSyncFeedback.Tone = hasProblem ? .warning : .success
        let detail: String?
        if let firstDetail = firstFailureDetail(in: report.items) {
            detail = firstDetail
        } else if containsSubscriptionWrite(report.items) {
            detail = "部分为订阅曲目，是否同步到手机取决于 Apple Music 资料库策略。"
        } else if report.skippedPotentialAppleLyricsCount > 0 {
            detail = "已跳过可能自带 Apple 官方歌词的曲库曲目以防误覆盖。"
        } else {
            detail = nil
        }
        return AppleMusicSyncFeedback(tone: tone, title: parts.joined(separator: " · "), detail: detail)
    }

    private static func firstFailureDetail(in items: [AppleMusicTrackSyncItemResult]) -> String? {
        for item in items {
            switch item.outcome {
            case let .rejectedByMusic(cloudStatus, detail):
                let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "\(trackLabel(for: item))（\(cloudStatus.displayName)）受曲库限制。" : trimmed
            case let .failed(message):
                return message
            default:
                continue
            }
        }
        return nil
    }
}
