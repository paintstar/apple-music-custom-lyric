import Foundation
import Testing
import ShinAppleKit
import ShinLyricsEngine
@testable import ShinAppServices

/// `PlaybackLyricsCoordinator.scrollPresentation` 只读封装单测：
/// 校验零通知副作用、不改写权威显示状态、用户延迟实时生效与无歌词空态。
/// 全部测试文本为原创虚构内容。
@Suite("协调器前瞻呈现只读查询")
struct CoordinatorScrollPresentationTests {

    private final class NotificationCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() {
            lock.withLock { count += 1 }
        }

        var value: Int {
            lock.withLock { count }
        }
    }

    @Test("未装载歌词返回 nil；查询零副作用且 userDelayMs 调整实时生效")
    func scrollPresentationIsReadOnlyAndReflectsDelayImmediately() async throws {
        let counter = NotificationCounter()
        let coordinator = PlaybackLyricsCoordinator(
            onDisplayChange: { _ in counter.increment() },
            delayWriter: { _, _ in }
        )

        // 尚未装载歌词：返回 nil，零通知
        #expect(coordinator.scrollPresentation(atPlaybackMs: 1_000, durationMs: 20_000) == nil)
        #expect(counter.value == 0)

        let line1 = LyricLine(startMs: 1_000, text: "原创孤舟过清江", endMs: 4_000)
        let line2 = LyricLine(startMs: 5_500, text: "原创远山浮微光", endMs: 8_500)
        let doc = LyricDocument(sourceFormat: .ttml, lines: [line1, line2])
        let trackKey = SongBinding.trackKey(for: Fixture.trackA)

        coordinator.update(snapshot: PlaybackSnapshot(
            trackEpoch: 1, track: Fixture.trackA, positionMs: 4_200, durationMs: 20_000, status: .playing
        ))
        coordinator.applyLyrics(trackKey: trackKey, trackEpoch: 1, document: doc, userDelayMs: 0)

        let baselineNotifications = counter.value
        let baselineDisplay = coordinator.currentDisplay()
        // 权威展示仍保持 line1（不改变既有 < 3s 短换气防闪烁契约）
        #expect(baselineDisplay.currentLineIds == [line1.id])

        // 前瞻查询：4_200ms 唱完即滑推进到 line2，但不触发任何通知也不修改 currentDisplay()
        let presentation = try #require(coordinator.scrollPresentation(atPlaybackMs: 4_200, durationMs: 20_000))
        #expect(presentation.scrollAnchorLineId == line2.id)
        #expect(presentation.upcomingActiveStartMs == 5_500)
        if case let .current(lines) = presentation.query {
            #expect(lines.map(\.id) == [line2.id])
        } else {
            Issue.record("短换气应提前聚焦下一句，得到 \(presentation.query)")
        }
        #expect(counter.value == baselineNotifications)
        #expect(coordinator.currentDisplay() == baselineDisplay)

        // 调整 userDelayMs = +500ms：line1 有效区间变为 [1_500, 4_500)，4_200ms 仍在演唱 line1
        await coordinator.setDelay(500).value
        let afterDelayNotifications = counter.value
        let delayedPresentation = try #require(coordinator.scrollPresentation(atPlaybackMs: 4_200, durationMs: 20_000))
        #expect(delayedPresentation.scrollAnchorLineId == line1.id)
        #expect(delayedPresentation.nextTransitionMs == 4_500)
        #expect(delayedPresentation.upcomingActiveStartMs == nil)
        #expect(counter.value == afterDelayNotifications)
    }
}
