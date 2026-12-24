import AppKit

/// 歌词行的亮度和焦点过渡与滚动共用 displayLink，保留原有排版。
@MainActor
extension LyricsTextLayout {
    func highlight(lineIds: Set<UUID>, focusDistance: CGFloat?) -> Bool {
        guard lineIds != activeIds else { return false }
        seedExitingKaraokeMotions(for: activeIds.subtracting(lineIds))
        let advances = focusDistance.map { advancesToNearbyGroup(from: activeIds, to: lineIds, within: $0) } ?? false
        activeIds = lineIds
        refreshEmphasis(animatingFocus: advances)
        return advances
    }

    func hover(lineId: UUID?) {
        guard hoveredId != lineId else { return }
        let previousHoveredId = hoveredId
        hoveredId = lineId
        refreshEmphasis()
        if clozeEnabled {
            refreshClozeVisibility(forLineIds: [previousHoveredId, lineId].compactMap { $0 })
            refreshKaraokeClozeOverlays()
        }
    }

    private func paintFocus() {
        guard focusesPlayback, activeIds.contains(where: { id in rowIndices[id].map { !rows[$0].isBlank } == true }) else {
            manager.focusedRanges = nil
            manager.distanceBlurBands = nil
            return
        }
        var focused: [LyricsFocusLayoutManager.FocusedRange] = []
        var bands: [LyricsFocusLayoutManager.DistanceBlurBand] = []
        for index in emphasisMotions.keys.sorted() where index < rows.count {
            let row = rows[index]
            let range = NSUnionRange(
                row.originalRange,
                row.translationRange ?? row.pronunciationRange ?? row.originalRange
            )
            guard range.length > 0 else { continue }
            let sharpness = row.id == hoveredId ? 1 : (emphasisMotions[index]?.sharpness.position ?? 0)
            let blurScale = manager.distanceBlurMotions[index]?.position ?? LyricsFocusDepthStyle.farBlurScale
            let rendersContent = !row.isBlank || row.pronunciationRange != nil || row.translationRange != nil
            if sharpness > 0 {
                focused.append(LyricsFocusLayoutManager.FocusedRange(
                    characters: range,
                    sharpness: sharpness,
                    blurScale: blurScale
                ))
            } else if rendersContent,
                      abs(blurScale - LyricsFocusDepthStyle.farBlurScale) > LyricsFocusDepthStyle.farSettlementTolerance {
                bands.append(LyricsFocusLayoutManager.DistanceBlurBand(
                    characters: range,
                    blurScale: blurScale
                ))
            }
        }
        manager.focusedRanges = focused
        manager.distanceBlurBands = bands
    }

    func finishFocus() {
        for index in Array(emphasisMotions.keys) { emphasisMotions[index]?.sharpness.finish() }
        for index in Array(manager.distanceBlurMotions.keys) { manager.distanceBlurMotions[index]?.finish() }
        paintFocus()
    }

    /// 计算目标亮度并启动过渡（或直接应用终值）。
    func refreshEmphasis(animatingFocus: Bool? = nil) {
        let currentIndices = activeIds.compactMap { rowIndices[$0] }
        let focusAnchors = currentIndices.filter { !rows[$0].isBlank }
        var next: Set<Int> = []
        if let minAnchor = currentIndices.min(), let maxAnchor = currentIndices.max() {
            // 超过四行的远端维持底色；只更新前后少量范围，不重建整首文本。
            next = Set(max(0, minAnchor - 4)...min(rows.count - 1, maxAnchor + 4))
        }
        next.formUnion(currentIndices)
        if let hoveredId, let index = rowIndices[hoveredId] { next.insert(index) }

        let canUseKaraokeBase = karaokeHighlightEnabled && hasKaraokeProgressData && !textView.hasTextSelection
        let blurAnchors = focusAnchors.isEmpty ? currentIndices : focusAnchors
        // 移出邻近范围的行回到底色；保留正在呈现的亮度和速度以接续快速换句。
        for index in emphasizedIndices.union(next).union(emphasisMotions.keys) {
            let row = rows[index]
            let current = activeIds.contains(row.id)
            let hovered = row.id == hoveredId
            let distance = currentIndices.map { abs(index - $0) }.min() ?? Int.max
            let blurDistance = blurAnchors.map { abs(index - $0) }.min() ?? Int.max
            let targetBlurScale = LyricsFocusDepthStyle.targetBlurScale(forDistance: blurDistance)
            let currentOriginal = (canUseKaraokeBase && row.hasWordSpans)
                ? Self.karaokeUnplayedOpacity(isBackground: row.isBackground)
                : (row.isBackground ? 0.82 : 1.0)
            let original: Double = next.contains(index)
                ? (current ? currentOriginal : max(hovered ? 0.88 : 0, LyricsTypography.opacity(distance: distance)))
                : (row.timed ? 0.35 : 0.3)
            let currentPronunciation = row.isBackground ? 0.82 : 0.96
            let pronunciation = current ? currentPronunciation : (hovered ? 0.78 : 0.60)
            let currentTranslation = row.isBackground ? 0.78 : 0.92
            let translation = next.contains(index) ? (current ? currentTranslation : (hovered ? 0.75 : 0.5)) : 0.45
            var motion = emphasisMotions[index] ?? EmphasisMotion(
                original: LyricsScalarMotion(position: row.timed ? 0.35 : 0.3),
                pronunciation: row.pronunciationRange == nil ? nil : LyricsScalarMotion(position: 0.60),
                translation: row.translationRange == nil ? nil : LyricsScalarMotion(position: 0.45)
            )
            var blurMotion = manager.distanceBlurMotions[index] ?? LyricsScalarMotion(
                position: animatingFocus == true ? LyricsFocusDepthStyle.farBlurScale : targetBlurScale
            )
            motion.original.retarget(original, omega: LyricsMotionStyle.omega)
            motion.pronunciation?.retarget(pronunciation, omega: LyricsMotionStyle.omega)
            motion.translation?.retarget(translation, omega: LyricsMotionStyle.omega)
            if let animatingFocus {
                motion.sharpness.retarget(current && !row.isBlank ? 1 : 0, omega: LyricsMotionStyle.omega)
                blurMotion.retarget(targetBlurScale, omega: LyricsMotionStyle.omega)
                if !animatingFocus {
                    motion.sharpness.finish()
                    blurMotion.finish()
                }
            }
            emphasisMotions[index] = motion
            manager.distanceBlurMotions[index] = blurMotion
        }
        emphasizedIndices = next
        if animatesEmphasis {
            paintFocus()
            hasActiveEmphasis = true
            onNeedsAnimation?()
        } else {
            finishEmphasis()
        }
    }

    /// 跟随位移时共用它的进度，悬停和视口无需移动时单独按时间收敛。
    func advanceEmphasis(by delta: TimeInterval, focusStep: Double?) {
        guard hasActiveEmphasis, focusStep != 0 else { return }
        var running = false
        for index in Array(emphasisMotions.keys) {
            guard var motion = emphasisMotions[index] else { continue }
            motion.original.advanceEmphasis(by: delta, focusStep: focusStep)
            motion.pronunciation?.advanceEmphasis(by: delta, focusStep: focusStep)
            motion.translation?.advanceEmphasis(by: delta, focusStep: focusStep)
            motion.sharpness.advanceEmphasis(by: delta, focusStep: focusStep)
            var blurMotion = manager.distanceBlurMotions[index]
            blurMotion?.advanceEmphasis(by: delta, focusStep: focusStep)
            manager.distanceBlurMotions[index] = blurMotion
            running = running
                || !motion.original.isSettled
                || motion.pronunciation?.isSettled == false
                || motion.translation?.isSettled == false
                || !motion.sharpness.isSettled
                || blurMotion?.isSettled == false
            emphasisMotions[index] = motion
            paint(index: index, motion: motion)
        }
        hasActiveEmphasis = running
        if !running {
            emphasisMotions = emphasisMotions.filter { emphasizedIndices.contains($0.key) }
            manager.distanceBlurMotions = manager.distanceBlurMotions.filter { emphasizedIndices.contains($0.key) }
        }
        paintFocus()
        textView.needsDisplay = true
    }

    func finishEmphasis() {
        for index in Array(emphasisMotions.keys) {
            guard var motion = emphasisMotions[index] else { continue }
            motion.original.finish()
            motion.pronunciation?.finish()
            motion.translation?.finish()
            motion.sharpness.finish()
            manager.distanceBlurMotions[index]?.finish()
            emphasisMotions[index] = motion
            paint(index: index, motion: motion)
        }
        hasActiveEmphasis = false
        emphasisMotions = emphasisMotions.filter { emphasizedIndices.contains($0.key) }
        manager.distanceBlurMotions = manager.distanceBlurMotions.filter { emphasizedIndices.contains($0.key) }
        paintFocus()
        textView.needsDisplay = true
    }

    func paint(index: Int, motion: EmphasisMotion) {
        let row = rows[index]
        manager.addTemporaryAttribute(
            .foregroundColor,
            value: NSColor.white.withAlphaComponent(motion.original.position),
            forCharacterRange: row.originalRange
        )
        if clozeEnabled, row.id != hoveredId, let clozeRanges = clozeRangesByLine[row.id] {
            for range in clozeRanges where NSMaxRange(range) <= storage.length {
                manager.addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: range)
            }
        }
        if let range = row.pronunciationRange, let pronunciation = motion.pronunciation {
            manager.addTemporaryAttribute(
                .foregroundColor,
                value: NSColor.white.withAlphaComponent(pronunciation.position),
                forCharacterRange: range
            )
        }
        if let range = row.translationRange, let translation = motion.translation {
            manager.addTemporaryAttribute(
                .foregroundColor,
                value: NSColor.white.withAlphaComponent(translation.position),
                forCharacterRange: range
            )
        }
    }

    /// 拖选或取消选区时立即同步活跃行底层亮度（选区态恢复均匀全亮，取消选区即刻恢复逐字未唱底色）。
    func refreshEmphasisForSelectionChange() {
        refreshEmphasis()
        for id in activeIds {
            guard let index = rowIndices[id], var motion = emphasisMotions[index] else { continue }
            motion.original.finish()
            emphasisMotions[index] = motion
            paint(index: index, motion: motion)
        }
        textView.needsDisplay = true
    }

    func reapplyEmphasisColors() {
        for (index, motion) in emphasisMotions where index < rows.count {
            paint(index: index, motion: motion)
        }
        textView.needsDisplay = true
    }

    func resetEmphasis() {
        hasActiveEmphasis = false
        manager.removeTemporaryAttribute(
            .foregroundColor, forCharacterRange: NSRange(location: 0, length: storage.length)
        )
        emphasisMotions = [:]
        manager.distanceBlurMotions = [:]
        manager.distanceBlurBands = nil
        emphasizedIndices = []
    }
}

private extension LyricsScalarMotion {
    mutating func advanceEmphasis(by delta: TimeInterval, focusStep: Double?) {
        if let focusStep { blend(by: focusStep) } else { advance(by: delta, omega: LyricsMotionStyle.omega, tolerance: 0.002) }
    }
}
