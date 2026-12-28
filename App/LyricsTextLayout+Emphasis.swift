import AppKit

/// 歌词行的亮度和焦点过渡与滚动共用 displayLink，保留原有排版。
@MainActor
extension LyricsTextLayout {
    func highlight(lineIds: Set<UUID>, focusDistance: CGFloat?, karaokeScrollAnchor: UUID? = nil) -> Bool {
        let preview = karaokeScrollAnchor.flatMap { id -> UUID? in
            guard !lineIds.isEmpty, !lineIds.contains(id), let index = rowIndices[id], rows[index].hasWordSpans,
                  advancesToNearbyGroup(from: lineIds, to: [id], within: textView.visibleRect.height) else { return nil }
            return id
        }
        guard lineIds != activeIds || preview != karaokePreviewId else { return false }
        // 间奏等待槽有滚动目标，但已没有演唱行，也应及时淡掉上一句。
        let scrollsAway = karaokeScrollAnchor.map { lineIds.isEmpty || (lineIds.contains($0) && !activeIds.contains($0)) } ?? false
        seedExitingKaraokeMotions(for: activeIds.subtracting(lineIds), fadesDuringScroll: scrollsAway)
        let advances = focusDistance.map { advancesToNearbyGroup(from: activeIds, to: lineIds, within: $0) } ?? false
        let changesPreview = preview != karaokePreviewId
        if changesPreview {
            karaokePreviewId = preview
            karaokePreviewStartMs = nil
        }
        activeIds = lineIds
        refreshEmphasis(animatingFocus: advances || (changesPreview && focusDistance != nil))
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
        var currentIndices = activeIds.compactMap { rowIndices[$0] }
        if let karaokePreviewId, let index = rowIndices[karaokePreviewId] { currentIndices.append(index) }
        let focusAnchors = currentIndices.filter { !rows[$0].isBlank }
        var next: Set<Int> = []
        if let minAnchor = currentIndices.min(), let maxAnchor = currentIndices.max() {
            // 超过四行的远端维持底色；只更新前后少量范围，不重建整首文本。
            next = Set(max(0, minAnchor - 4)...min(rows.count - 1, maxAnchor + 4))
        }
        next.formUnion(currentIndices)
        if let hoveredId, let index = rowIndices[hoveredId] { next.insert(index) }

        let hasSelection = textView.hasTextSelection
        let usesKaraokePalette = karaokeHighlightEnabled && !hasSelection && hasWordTimedRows
        if manager.usesKaraokePalette != usesKaraokePalette {
            manager.usesKaraokePalette = usesKaraokePalette
            syncInactiveBaselineForPaletteChange(usesKaraokePalette: usesKaraokePalette)
        }
        let blurAnchors = focusAnchors.isEmpty ? currentIndices : focusAnchors
        // 移出邻近范围的行回到底色；保留正在呈现的亮度和速度以接续快速换句。
        for index in emphasizedIndices.union(next).union(emphasisMotions.keys) {
            let row = rows[index]
            let karaoke = usesKaraokePalette && row.hasWordSpans
            let current = activeIds.contains(row.id) || row.id == karaokePreviewId
            let leaving = karaoke && current && !row.isBackground && karaokePreviewId != nil && row.id != karaokePreviewId
            let hovered = row.id == hoveredId
            let distance = currentIndices.map { abs(index - $0) }.min() ?? Int.max
            let blurDistance = blurAnchors.map { abs(index - $0) }.min() ?? Int.max
            let targetBlurScale = LyricsFocusDepthStyle.targetBlurScale(forDistance: blurDistance)
            let inactiveBase = inactiveBaselineOpacity(for: row, usesKaraokePalette: usesKaraokePalette)
            let inactiveNear = usesKaraokePalette
                ? Self.karaokeInactiveOpacity(distance: distance)
                : LyricsTypography.opacity(distance: distance)
            // 预滚只降低上一句的底色，仍在唱的词由叠加层按原时间轴扫完。
            let currentOriginal = karaoke
                ? (leaving ? Self.karaokeInactiveOpacity(distance: 1) : Self.karaokeUnplayedOpacity(isBackground: row.isBackground))
                : (row.isBackground ? 0.82 : 1.0)
            let original: Double = next.contains(index)
                ? (current ? currentOriginal : max(hovered ? 0.88 : 0, inactiveNear))
                : inactiveBase
            // 译注没有逐字时间，保持易读的中间亮度，让已唱字成为最亮的一层。
            let currentPronunciation = karaoke ? (row.isBackground ? 0.62 : 0.68) : (row.isBackground ? 0.82 : 0.96)
            let pronunciation = current && !leaving ? currentPronunciation : (hovered ? 0.78 : 0.60)
            let currentTranslation = karaoke ? (row.isBackground ? 0.52 : 0.56) : (row.isBackground ? 0.78 : 0.92)
            let translation = next.contains(index) ? (current && !leaving ? currentTranslation : (hovered ? 0.75 : 0.5)) : 0.45
            var motion = emphasisMotions[index] ?? EmphasisMotion(
                original: LyricsScalarMotion(position: inactiveBase),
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
        // 预滚时先让目标句可读。按双倍响应推进，常规起唱前即可收敛，不等位移过半才开始提亮。
        let focusStep = karaokePreviewId == nil ? focusStep : nil
        let delta = karaokePreviewId == nil ? delta : delta * 2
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

    private func inactiveBaselineOpacity(for row: Row, usesKaraokePalette: Bool) -> Double {
        if usesKaraokePalette { return Self.karaokeInactiveOpacity(distance: 5) }
        return row.timed ? 0.35 : 0.3
    }

    private func syncInactiveBaselineForPaletteChange(usesKaraokePalette: Bool) {
        for (index, row) in rows.enumerated() where row.originalRange.length > 0 && emphasisMotions[index] == nil {
            let opacity = inactiveBaselineOpacity(for: row, usesKaraokePalette: usesKaraokePalette)
            manager.addTemporaryAttribute(
                .foregroundColor,
                value: NSColor.white.withAlphaComponent(opacity),
                forCharacterRange: row.originalRange
            )
            if clozeEnabled, row.id != hoveredId, let clozeRanges = clozeRangesByLine[row.id] {
                for range in clozeRanges where NSMaxRange(range) <= storage.length {
                    manager.addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: range)
                }
            }
        }
    }
}

private extension LyricsScalarMotion {
    mutating func advanceEmphasis(by delta: TimeInterval, focusStep: Double?) {
        if let focusStep { blend(by: focusStep) } else { advance(by: delta, omega: LyricsMotionStyle.omega, tolerance: 0.002) }
    }
}
