import AppKit
import QuartzCore

// 歌词的显示帧、有限运动与等待提示；文本坐标/浏览交互保留在 LyricsScrollView。
@MainActor
extension LyricsScrollView {
    func scroll(
        to lineId: UUID,
        animated: Bool,
        previousLineId: UUID?,
        transfersFocus: Bool,
        prefersWaitingSlot: Bool = true
    ) {
        guard let destination = offset(for: lineId, prefersWaitingSlot: prefersWaitingSlot) else { return }
        let current = contentView.bounds.minY
        let distance = abs(destination - current)
        guard animated, window != nil else {
            cancelAnimation()
            setScrollOffset(destination)
            textLayout.finishEmphasis()
            return
        }
        // 视口/播放采样会重发同一锚点；沿用当前运动，不能重新起步或重播淡出。
        if let motion = scrollMotion {
            if motion.target == destination { return }
        } else if jump?.destination == destination { return }
        if let active = jump, !active.positioned {
            // 远距淡出尚未落位时，新组继续改写终点，不能突然恢复全亮并扫过几屏。
            jump = LyricsJumpTransition(destination: destination, elapsed: active.elapsed, initialAlpha: active.initialAlpha)
            ensureDisplayLink()
            return
        }
        guard distance > 0.5 else {
            finishMinimalScroll(to: destination)
            return
        }
        // 大幅 seek 不把中间几屏推过眼前。布局保持原位，短淡出后准确落位再淡入。
        let neighboring = textLayout.areNeighboringAnchors(previousLineId, lineId)
        if !neighboring, !transfersFocus, distance > contentSize.height * LyricsMotionStyle.jumpViewportFraction {
            scrollMotion = nil
            clearRowCascade()
            jump = LyricsJumpTransition(destination: destination, initialAlpha: canvas.alphaValue)
        } else {
            startSpringScroll(
                for: lineId, from: current, to: destination, distance: distance, transfersFocus: transfersFocus
            )
        }
        ensureDisplayLink()
    }

    private func finishMinimalScroll(to destination: CGFloat) {
        scrollMotion = nil
        clearRowCascade()
        setScrollOffset(destination)
        if jump == nil { canvas.alphaValue = 1 }
        ensureDisplayLink()
    }

    private func startSpringScroll(
        for lineId: UUID,
        from current: CGFloat,
        to destination: CGFloat,
        distance: CGFloat,
        transfersFocus: Bool
    ) {
        // 远距落位后的首个相邻组可一边完成淡入、一边接续位移，避免亮度突跳。
        if jump?.positioned != true { canvas.alphaValue = 1 }
        var motion = scrollMotion ?? LyricsScrollMotion(position: current)
        let omega = LyricsMotionStyle.response(forDistance: distance, viewport: contentSize.height)
        motion.retarget(destination, from: current, omega: omega, transfersFocus: transfersFocus)
        scrollMotion = motion
        if textLayout.textView.hasTextSelection {
            clearRowCascade()
        } else {
            triggerRowCascade(for: lineId, from: current, to: destination, omega: omega)
        }
    }

    func ensureDisplayLink() {
        guard frameLink == nil, window?.isVisible == true, window?.occlusionState.contains(.visible) == true,
              isScrollAnimating || textLayout.hasActiveEmphasis
                  || waitingNeedsFrames || karaokeNeedsFrames else { return }
        let link = displayLink(target: displayLinkTarget, selector: #selector(LyricsDisplayLinkTarget.tick(_:)))
        lastFrameTime = CACurrentMediaTime()
        link.add(to: .main, forMode: .common)
        frameLink = link
    }

    func advanceFrame(_ link: CADisplayLink) {
        // 用显示器计划呈现的时刻，避免主线程处理回调的耗时差变成逐帧速度抖动。
        let now = link.targetTimestamp
        let delta = max(0, now - (lastFrameTime ?? now))
        lastFrameTime = now
        advanceMotion(by: delta)
    }

    func advanceMotion(by elapsed: TimeInterval) {
        // 卡顿后的额外时间不在下一帧补齐，避免一帧跨过明显的正文距离。
        let stepLimit = scrollMotion?.isStarting == true
            ? LyricsMotionStyle.firstFrameStep : LyricsMotionStyle.maximumFrameStep
        let delta = min(max(0, elapsed), stepLimit)
        if var transition = jump {
            transition.elapsed += delta
            if transition.elapsed < LyricsMotionStyle.jumpFadeOut {
                canvas.alphaValue = transition.initialAlpha * max(0, 1 - transition.elapsed / LyricsMotionStyle.jumpFadeOut)
            } else {
                if !transition.positioned {
                    setScrollOffset(transition.destination)
                    textLayout.finishEmphasis()
                    transition.positioned = true
                }
                let progress = min(1, (transition.elapsed - LyricsMotionStyle.jumpFadeOut) / LyricsMotionStyle.jumpFadeIn)
                canvas.alphaValue = progress * progress * (3 - 2 * progress)
            }
            jump = transition.elapsed >= LyricsMotionStyle.jumpFadeOut + LyricsMotionStyle.jumpFadeIn ? nil : transition
            if jump == nil { canvas.alphaValue = 1 }
        }
        var focusStep: Double?
        if var motion = scrollMotion {
            motion.advance(by: delta)
            // 维持整设备像素滚屏网格，同时以连续未取整位置驱动焦点与错峰亚像素补偿。
            setScrollOffset(motion.isSettled ? motion.target : motion.position)
            focusStep = motion.focusStep(at: motion.position)
            scrollMotion = motion.isSettled ? nil : motion
        }
        if !rowCascade.isIdle {
            let offsets = rowCascade.advance(by: delta, baseScrollOffset: contentView.bounds.minY)
            textLayout.applyRowCascadeOffsets(offsets)
            refreshCascadePresentation()
        }
        textLayout.advanceEmphasis(by: delta, focusStep: focusStep)
        updateWaitingIndicator()
        updateKaraokeHighlights()
        if !isScrollAnimating, !textLayout.hasActiveEmphasis,
           !waitingNeedsFrames, !karaokeNeedsFrames {
            stopDisplayLink()
        }
    }

    /// 用户阅读只取消自动位移；文字提亮、等待提示与逐字扫词仍可更新，绝不抢回阅读位置。
    func cancelAnimation() {
        scrollMotion = nil
        jump = nil
        clearRowCascade()
        canvas.alphaValue = 1
        if !textLayout.hasActiveEmphasis, !waitingNeedsFrames, !karaokeNeedsFrames { stopDisplayLink() }
    }

    func triggerRowCascade(for lineId: UUID, from current: CGFloat, to destination: CGFloat, omega: Double) {
        // 两端视口之间的所有行都可能经过屏幕。新目标接续时也保留仍有偏移的边缘行。
        let viewport = contentView.bounds.offsetBy(dx: 0, dy: -textTopInset)
        let sweep = viewport.union(viewport.offsetBy(dx: 0, dy: destination - current))
        guard let rows = textLayout.cascadeRowIndices(around: lineId, in: sweep) else {
            clearRowCascade()
            return
        }
        rowCascade.trigger(
            from: current,
            to: destination,
            omega: omega,
            orderedRowIndices: rows.orderedNonBlankRows,
            anchorRowIndex: rows.anchorRowIndex
        )
    }

    func clearRowCascade() {
        let hadOffsets = !rowCascade.isIdle || !textLayout.manager.rowCascadeOffsets.isEmpty
        rowCascade.clear()
        textLayout.applyRowCascadeOffsets([:])
        if hadOffsets { refreshCascadePresentation() }
    }

    func stopDisplayLink() {
        frameLink?.invalidate()
        frameLink = nil
        lastFrameTime = nil
    }

    func stopAllFrames() {
        cancelAnimation()
        textLayout.finishEmphasis()
        karaokeNeedsFrames = false
        karaokeCursorGuard.setDriverActive(karaokeDriverId, active: false)
        stopDisplayLink()
    }

    func updateWaitingIndicator() {
        guard let value = configuration, let interval = value.waitingInterval, interval.shouldShowIndicator else {
            waitingIndicator.configure(interval: nil, positionMs: nil, reduceMotion: true)
            waitingNeedsFrames = false
            return
        }
        guard let rowFrame = textLayout.waitingSlotFrame(for: interval) else {
            waitingIndicator.isHidden = true
            waitingNeedsFrames = false
            return
        }
        // 独立绘制在已有文字槽，既不改变 document height，也不拦截文本选择事件。
        waitingIndicator.frame = NSRect(
            x: rowFrame.minX, y: rowFrame.minY + textTopInset,
            width: min(contentSize.width, 90), height: LyricsSyncConstants.waitingSlotHeight
        )
        let position = value.waitingPosition?()
        waitingIndicator.configure(interval: interval, positionMs: position, reduceMotion: value.reduceMotion)
        waitingNeedsFrames = !value.reduceMotion && value.waitingIsPlaying && position != nil && position! < interval.endMs
    }

}

struct LyricsJumpTransition {
    let destination: CGFloat
    var elapsed: TimeInterval = 0
    var positioned = false
    let initialAlpha: CGFloat
}

/// displayLink 会持有 target；弱转发避免离开视图后反向保活整个歌词面板。
@MainActor
final class LyricsDisplayLinkTarget: NSObject {
    weak var owner: LyricsScrollView?
    @objc func tick(_ link: CADisplayLink) { owner?.advanceFrame(link) }
}

/// 一组共享的视觉参数；更长的相邻歌词适度放缓，不因更高刷新率改变运动速度。
enum LyricsMotionStyle {
    static let omega = 16.0
    static let jumpViewportFraction: CGFloat = 0.85
    static let jumpFadeOut = 0.085
    static let jumpFadeIn = 0.16
    // 卡顿后的首帧至多推进一个常规刷新周期，后续允许一次跨两个周期。
    static let firstFrameStep = 1.0 / 60.0
    static let maximumFrameStep = 2 * firstFrameStep
    // 焦点交接略晚于位移起步，等新句接近阅读锚点再完整高亮。
    static let focusTravelRange = 0.24...0.92
    static func response(forDistance distance: CGFloat, viewport: CGFloat) -> Double {
        // 常规换句约 120ms 移过一半，260ms 移过九成。超过四分之一屏再放慢长句。
        let fraction = Double(distance / max(1, viewport))
        return max(6.5, 12.8 / (1 + 1.3 * max(0, fraction - 0.25)))
    }
}

/// 视口与每个歌词块共用这一条轨迹。延迟只推迟起步，不改变收尾速度。
struct LyricsScrollMotion: Sendable {
    private var motion: LyricsScalarMotion
    private var start: CGFloat
    private var omega = LyricsMotionStyle.omega
    private var elapsed: TimeInterval = 0
    private var transfersFocus = false
    private var focusProgress = 0.0
    var position: CGFloat { motion.position }
    var target: CGFloat { motion.target }
    var isSettled: Bool { motion.isSettled }
    var isStarting: Bool { elapsed <= 0 && motion.velocity == 0 }

    init(position: CGFloat) {
        motion = LyricsScalarMotion(position: position)
        start = position
    }

    mutating func retarget(
        _ destination: CGFloat, from visibleOffset: CGFloat, omega: Double, transfersFocus: Bool,
        delay: TimeInterval = 0
    ) {
        self.omega = omega
        self.transfersFocus = transfersFocus
        focusProgress = 0
        start = visibleOffset
        // 同向接续不再等待；还没出发的行也不因连续短句反复延后。
        let continues = (motion.target - position) * (destination - position) > 0
        let remainingDelay = continues ? min(max(0, -elapsed), delay) : delay
        // 弹簧时间 u = t + t²（秒），保持起步柔和并缩短末尾拖动。改目标时把速度换回实际秒。
        motion.retarget(destination, omega: omega, velocityScale: 1 + 2 * max(0, elapsed))
        elapsed = -remainingDelay
    }

    mutating func advance(by delta: TimeInterval) {
        guard !isSettled, delta > 0 else { return }
        let startTime = max(0, elapsed)
        elapsed += delta
        guard elapsed > 0 else { return }
        let step = (elapsed - startTime) * (1 + elapsed + startTime)
        motion.advance(by: step, omega: omega, tolerance: 0.02)
    }

    mutating func focusStep(at visibleOffset: CGFloat) -> Double? {
        guard transfersFocus else { return nil }
        if isSettled { return 1 }
        let travel = Double((visibleOffset - start) / (target - start))
        let range = LyricsMotionStyle.focusTravelRange
        let phase = min(1, max(0, (travel - range.lowerBound) / (range.upperBound - range.lowerBound)))
        let progress = phase * phase * (3 - 2 * phase)
        // 对已呈现状态混合剩余距离，新目标接续当前亮度和清晰度。
        guard progress > focusProgress else { return 0 }
        defer { focusProgress = progress }
        return (progress - focusProgress) / (1 - focusProgress)
    }
}

/// 临界阻尼解析解，无弹簧回弹；同向改目标保留速度，反向立即停止旧方向。
/// 不用固定步长积分，掉帧或 120Hz 屏幕下仍得到相同轨迹。
struct LyricsScalarMotion: Sendable {
    private(set) var position: Double
    private(set) var velocity = 0.0
    private(set) var target: Double
    var isSettled: Bool { position == target && velocity == 0 }

    init(position: Double) { self.position = position; target = position }

    mutating func retarget(_ destination: Double, omega: Double, velocityScale: Double = 1) {
        target = destination
        let distance = target - position
        if velocity * distance <= 0 { velocity = 0 }
        // 保持单调：当新目标很近，限速以免冲过目标后再拉回来。
        velocity = (distance < 0 ? -1 : 1) * min(abs(velocity) * velocityScale, omega * abs(distance))
    }

    mutating func advance(by delta: TimeInterval, omega: Double, tolerance: Double) {
        guard !isSettled else { return }
        let error = position - target
        let coefficient = velocity + omega * error
        let decay = exp(-omega * delta)
        position = target + (error + coefficient * delta) * decay
        velocity = (velocity - omega * coefficient * delta) * decay
        if abs(position - target) < tolerance, abs(velocity) < tolerance * omega { finish() }
    }

    mutating func finish() { position = target; velocity = 0 }

    mutating func blend(by fraction: Double) {
        guard fraction < 1 else {
            finish()
            return
        }
        position += (target - position) * fraction
        velocity = 0
    }
}
