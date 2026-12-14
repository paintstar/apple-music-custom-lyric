import CoreServices
import Foundation
import ShinAppleKit
import Testing
@testable import ShinMusicScript

struct MusicLyricsPlaybackRecoveryTests {
    private static let playlistPID = "AABBCCDDEEFF0011"

    private struct RawPlaybackFields {
        var action: String
        var activePID: String
        var priorState: String
        var position: Double = -1.0
        var duration: Double = -1.0
        var playlistKind: String = "none"
        var playlistPID: String = ""
        var shuffle: String = "unknown"
    }

    @Test("MusicLyricsPlaybackPreservation 正确解析实数位置时长、歌单来源、状态与合法 ID 过滤")
    func parsePreservationCoversAllFieldsAndValidation() throws {
        // 1. 合法 4 元组（user playlist + playing + 实数 position/duration + shuffle=true）
        let userPlayback = makePlaybackDescriptor(RawPlaybackFields(
            action: "resumed", activePID: Fixtures.pidA, priorState: "playing",
            position: 42.75, duration: 210.5, playlistKind: "user", playlistPID: Self.playlistPID, shuffle: "true"
        ))
        let fullReply = makeFourTupleReply(status: "ok", cloud: "uploaded", payload: "晴日手记", playback: userPlayback)
        let detailed = try MusicLyricsWriteScript.parseExecutionResult(
            fullReply, persistentID: Fixtures.pidA.lowercased(), expectedLyrics: "晴日手记"
        )
        let preservation = try #require(detailed.playbackPreservation)
        #expect(preservation == MusicLyricsPlaybackPreservation(
            action: .resumed, targetPersistentID: Fixtures.pidA.lowercased(), activePersistentID: Fixtures.pidA,
            priorState: .playing, priorPositionSeconds: 42.75, priorDurationSeconds: 210.5,
            priorPlaylist: .playlist(id: Self.playlistPID), priorShuffleEnabled: true
        ))
        #expect(preservation.isTargetActiveTrack && !preservation.isLikelyNaturalEnd)
        #expect(preservation.targetPositionSeconds == 42.75)

        // 2. library 歌单 + paused + 负位置/时长(-1.0) -> nil 数值 + shuffle=false
        let libraryPlayback = makePlaybackDescriptor(RawPlaybackFields(
            action: "dropped", activePID: Fixtures.pidB, priorState: "paused",
            playlistKind: "library", shuffle: "false"
        ))
        let libPreservation = try #require(
            try MusicLyricsPlaybackPreservation.parse(libraryPlayback, targetPersistentID: Fixtures.pidA)
        )
        #expect(libPreservation.priorPlaylist == .library && libPreservation.priorState == .paused)
        #expect(libPreservation.priorPositionSeconds == nil && libPreservation.priorDurationSeconds == nil)
        #expect(libPreservation.priorShuffleEnabled == false && !libPreservation.isTargetActiveTrack)
        #expect(libPreservation.targetPositionSeconds == nil)

        // 3. user 歌单带非法 playlistPID -> 歌单降级为 nil，其余字段保留
        let badPlaylist = makePlaybackDescriptor(RawPlaybackFields(
            action: "intact", activePID: Fixtures.pidA, priorState: "playing",
            position: 10.0, duration: 180.0, playlistKind: "user", playlistPID: "not-hex!"
        ))
        let badPlaylistPres = try #require(
            try MusicLyricsPlaybackPreservation.parse(badPlaylist, targetPersistentID: Fixtures.pidA)
        )
        #expect(badPlaylistPres.priorPlaylist == nil && badPlaylistPres.priorShuffleEnabled == nil)

        // 4. stopped 状态或非法 activePID -> 解析为 nil（不阻断写入结局）
        let stoppedDesc = makePlaybackDescriptor(RawPlaybackFields(
            action: "none", activePID: Fixtures.pidA, priorState: "stopped", position: 0, duration: 100
        ))
        #expect(try MusicLyricsPlaybackPreservation.parse(stoppedDesc, targetPersistentID: Fixtures.pidA) == nil)
        let invalidActivePID = makePlaybackDescriptor(RawPlaybackFields(
            action: "dropped", activePID: "bad-id!", priorState: "playing", position: 15, duration: 100
        ))
        #expect(try MusicLyricsPlaybackPreservation.parse(invalidActivePID, targetPersistentID: Fixtures.pidA) == nil)

        // 5. 损坏的 4 元组（第 4 项不是 8 元列表）抛 unexpectedResult
        let malformedFourth = NSAppleEventDescriptor.list()
        malformedFourth.insert(NSAppleEventDescriptor(string: "dropped"), at: 1)
        let malformedReply = makeFourTupleReply(status: "ok", cloud: "uploaded", payload: "晴日手记", playback: malformedFourth)
        #expect(throws: MusicScriptFailure.unknown("lyrics:unexpectedResult")) {
            try MusicLyricsWriteScript.parseExecutionResult(
                malformedReply, persistentID: Fixtures.pidA, expectedLyrics: "晴日手记"
            )
        }
    }

    @Test("自然播完判定与位置安全夹紧覆盖全部边界")
    func naturalEndAndTargetPositionClamping() {
        let nearEndPlaying = MusicLyricsPlaybackPreservation(
            action: .dropped, targetPersistentID: Fixtures.pidA, activePersistentID: Fixtures.pidA,
            priorState: .playing, priorPositionSeconds: 198.9, priorDurationSeconds: 200.0,
            priorPlaylist: .library, priorShuffleEnabled: false
        )
        #expect(nearEndPlaying.isLikelyNaturalEnd)

        let boundaryPlaying = MusicLyricsPlaybackPreservation(
            action: .dropped, targetPersistentID: Fixtures.pidA, activePersistentID: Fixtures.pidA,
            priorState: .playing, priorPositionSeconds: 198.7, priorDurationSeconds: 200.0,
            priorPlaylist: .library, priorShuffleEnabled: false
        )
        #expect(!boundaryPlaying.isLikelyNaturalEnd)

        // 暂停态即使停在曲末最后 0.2s 也不算自然播完，且位置夹紧到 duration - 0.5
        let nearEndPaused = MusicLyricsPlaybackPreservation(
            action: .dropped, targetPersistentID: Fixtures.pidA, activePersistentID: Fixtures.pidA,
            priorState: .paused, priorPositionSeconds: 199.8, priorDurationSeconds: 200.0,
            priorPlaylist: .library, priorShuffleEnabled: false
        )
        #expect(!nearEndPaused.isLikelyNaturalEnd)
        #expect(nearEndPaused.targetPositionSeconds == 199.5)

        // 小于 0.5 秒不恢复位置，直接从头起播
        let earlyPosition = MusicLyricsPlaybackPreservation(
            action: .dropped, targetPersistentID: Fixtures.pidA, activePersistentID: Fixtures.pidA,
            priorState: .playing, priorPositionSeconds: 0.49, priorDurationSeconds: 200.0,
            priorPlaylist: nil, priorShuffleEnabled: nil
        )
        #expect(earlyPosition.targetPositionSeconds == nil)

        // 极短曲目夹紧后不足 0.5 秒 -> nil
        let ultraShort = MusicLyricsPlaybackPreservation(
            action: .dropped, targetPersistentID: Fixtures.pidA, activePersistentID: Fixtures.pidA,
            priorState: .paused, priorPositionSeconds: 0.6, priorDurationSeconds: 0.8,
            priorPlaylist: nil, priorShuffleEnabled: nil
        )
        #expect(ultraShort.targetPositionSeconds == nil)
    }

    @Test("恢复脚本模板全部通过本机 com.apple.Music 词典编译并拒绝非法 persistent ID")
    func recoveryScriptsCompileAndValidatePersistentIDs() async throws {
        let scripts = [
            try MusicLyricsPlaybackRecoveryScripts.restartIfFirstTrack(
                activePID: Fixtures.pidA, in: .library, priorShuffle: false
            ),
            try MusicLyricsPlaybackRecoveryScripts.restartIfFirstTrack(
                activePID: Fixtures.pidA, in: .playlist(id: Self.playlistPID), priorShuffle: true
            ),
            try MusicLyricsPlaybackRecoveryScripts.restartIfFirstTrack(
                activePID: Fixtures.pidA, in: .playlist(id: Self.playlistPID), priorShuffle: nil
            ),
            try MusicLyricsPlaybackRecoveryScripts.playTrackFallback(
                activePID: Fixtures.pidA, in: .playlist(id: Self.playlistPID)
            ),
            try MusicLyricsPlaybackRecoveryScripts.playTrackFallback(
                activePID: Fixtures.pidA, in: .library
            ),
            try MusicLyricsPlaybackRecoveryScripts.playTrackFallback(
                activePID: Fixtures.pidA, in: nil
            ),
            MusicLyricsPlaybackRecoveryScripts.restoreShuffle(true),
            MusicLyricsPlaybackRecoveryScripts.restoreShuffle(false)
        ]
        for script in scripts {
            #expect(script.contains("if application id \"com.apple.Music\" is not running then error number -600"))
            #expect(!script.contains("errMsg"))
            try await MusicScriptTestExecution.compile(script)
        }
        let fallbackGuard = "if disabledShuffle is false then return {\"not_first\", \"unknown\"}"
        #expect(scripts[1].components(separatedBy: fallbackGuard).count - 1 == 2)
        #expect(scripts[1].contains("if disabledShuffle is true then"))

        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicLyricsPlaybackRecoveryScripts.restartIfFirstTrack(
                activePID: "bad\"pid", in: .library, priorShuffle: nil
            )
        }
        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicLyricsPlaybackRecoveryScripts.restartIfFirstTrack(
                activePID: Fixtures.pidA, in: .playlist(id: "not-hex"), priorShuffle: nil
            )
        }
        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicLyricsPlaybackRecoveryScripts.playTrackFallback(
                activePID: "invalid", in: .library
            )
        }
        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicLyricsPlaybackRecoveryScripts.playTrackFallback(
                activePID: Fixtures.pidA, in: .playlist(id: "invalid\"playlist")
            )
        }

        // parseRestartResult 覆盖 started / not_first / 异常格式
        let startedTrue = makeTwoStringList("started", "true")
        let startedUnknown = makeTwoStringList("started", "unknown")
        let notFirst = makeTwoStringList("not_first", "unknown")
        #expect(try AppleScriptLyricsPlaybackRecoverer.parseRestartResult(startedTrue) == .started(previousShuffle: true))
        #expect(try AppleScriptLyricsPlaybackRecoverer.parseRestartResult(startedUnknown) == .started(previousShuffle: nil))
        #expect(try AppleScriptLyricsPlaybackRecoverer.parseRestartResult(notFirst) == .notFirst)
        #expect(throws: MusicScriptFailure.unknown("lyricsRecovery:unexpectedResult")) {
            try AppleScriptLyricsPlaybackRecoverer.parseRestartResult(makeTwoStringList("mystery", "unknown"))
        }
    }

    @Test("MusicLyricsWriteReadback 抑制掉播闪烁、放行错误与切歌、超时释放且绝不循环触发恢复")
    func readbackStateMachineRules() {
        let previous = PlaybackSnapshot(positionMs: 42_000, status: .playing, trackRef: Fixtures.refA, sampledAtMonotonicMs: 1_000)
        let preservation = MusicLyricsPlaybackPreservation(
            action: .resumed, targetPersistentID: Fixtures.pidA, activePersistentID: Fixtures.pidA,
            priorState: .playing, priorPositionSeconds: 42.0, priorDurationSeconds: 200.0,
            priorPlaylist: .library, priorShuffleEnabled: false
        )

        // 1. inFlight 抑制 noTrack / 同曲 idle；超时 15s 后解除
        var inFlight = MusicLyricsWriteReadback.inFlight(
            token: UUID(), protectedTrackRef: Fixtures.refA, startedAtMs: 1_000, actionEpoch: 3
        )
        let noTrack = PlaybackSnapshot(status: .noTrack, sampledAtMonotonicMs: 1_500)
        #expect(inFlight.evaluate(snapshot: noTrack, after: previous, currentActionEpoch: 3) == .hold(triggerRecovery: nil))

        let sameIdle = PlaybackSnapshot(status: .idle, trackRef: Fixtures.refA, sampledAtMonotonicMs: 1_600)
        #expect(inFlight.evaluate(snapshot: sameIdle, after: previous, currentActionEpoch: 3) == .hold(triggerRecovery: nil))

        let expiredNoTrack = PlaybackSnapshot(status: .noTrack, sampledAtMonotonicMs: 16_000)
        #expect(inFlight.evaluate(snapshot: expiredNoTrack, after: previous, currentActionEpoch: 3) == .passThrough(keepGuard: false))

        // 2. watchingPostWrite 目标曲默认窗口 2_500ms；正常播放保持护航；掉播一次性消费转为 recovering，后续不再重复触发
        var watching = MusicLyricsWriteReadback.watchingPostWrite(
            preservation: preservation, armedAtMs: 2_000, actionEpoch: 3
        )
        if case .watchingPostWrite(_, _, let windowMs, _) = watching.mode {
            #expect(windowMs == 2_500)
        } else {
            Issue.record("预期处于 watchingPostWrite 模式")
        }

        let healthyPlaying = PlaybackSnapshot(
            positionMs: 42_400, status: .playing, trackRef: Fixtures.refA, sampledAtMonotonicMs: 2_400
        )
        #expect(watching.evaluate(snapshot: healthyPlaying, after: previous, currentActionEpoch: 3) == .passThrough(keepGuard: true))

        let asyncDrop = PlaybackSnapshot(status: .noTrack, sampledAtMonotonicMs: 2_600)
        #expect(watching.evaluate(snapshot: asyncDrop, after: previous, currentActionEpoch: 3) == .hold(triggerRecovery: preservation))
        #expect(watching.isRecovering)

        // recovering 期间抑制同曲 playing @ 0:00、paused、seeking 及二次 noTrack 瞬态，不再重复触发
        let zeroPlaying = PlaybackSnapshot(positionMs: 0, status: .playing, trackRef: Fixtures.refA, sampledAtMonotonicMs: 2_700)
        #expect(watching.evaluate(snapshot: zeroPlaying, after: previous, currentActionEpoch: 3) == .hold(triggerRecovery: nil))
        let midPaused = PlaybackSnapshot(positionMs: 0, status: .paused, trackRef: Fixtures.refA, sampledAtMonotonicMs: 2_750)
        #expect(watching.evaluate(snapshot: midPaused, after: previous, currentActionEpoch: 3) == .hold(triggerRecovery: nil))
        let secondDrop = PlaybackSnapshot(status: .noTrack, sampledAtMonotonicMs: 2_800)
        #expect(watching.evaluate(snapshot: secondDrop, after: previous, currentActionEpoch: 3) == .hold(triggerRecovery: nil))

        // recovering 期间遇到切歌 / notRunning / 超时仍立即解除保护并放行
        var recoveringCut = watching
        #expect(recoveringCut.evaluate(
            snapshot: PlaybackSnapshot(positionMs: 0, status: .playing, trackRef: Fixtures.refB, sampledAtMonotonicMs: 2_900),
            after: previous, currentActionEpoch: 3
        ) == .passThrough(keepGuard: false))

        let expiredRecovering = PlaybackSnapshot(status: .noTrack, sampledAtMonotonicMs: 12_600)
        #expect(watching.evaluate(snapshot: expiredRecovering, after: previous, currentActionEpoch: 3) == .passThrough(keepGuard: false))

        // 3. 绝不拦截 notRunning / 带 errorCode 的 error / 切到其他曲目 / actionEpoch 变更
        var guardCheck = MusicLyricsWriteReadback.watchingPostWrite(
            preservation: preservation, armedAtMs: 2_000, actionEpoch: 3
        )
        #expect(guardCheck.evaluate(
            snapshot: PlaybackSnapshot(status: .notRunning, sampledAtMonotonicMs: 2_100),
            after: previous, currentActionEpoch: 3
        ) == .passThrough(keepGuard: false))
        #expect(guardCheck.evaluate(
            snapshot: PlaybackSnapshot(status: .error, errorCode: "music:permissionDenied", sampledAtMonotonicMs: 2_100),
            after: previous, currentActionEpoch: 3
        ) == .passThrough(keepGuard: false))
        #expect(guardCheck.evaluate(
            snapshot: PlaybackSnapshot(positionMs: 0, status: .playing, trackRef: Fixtures.refB, sampledAtMonotonicMs: 2_100),
            after: previous, currentActionEpoch: 3
        ) == .passThrough(keepGuard: false))
        #expect(guardCheck.evaluate(
            snapshot: PlaybackSnapshot(status: .noTrack, sampledAtMonotonicMs: 2_100),
            after: previous, currentActionEpoch: 4
        ) == .passThrough(keepGuard: false))

        // 4. 非目标曲目默认观察窗口 1_500ms
        let otherTrackPreservation = MusicLyricsPlaybackPreservation(
            action: .intact, targetPersistentID: Fixtures.pidB, activePersistentID: Fixtures.pidA,
            priorState: .playing, priorPositionSeconds: 30, priorDurationSeconds: 180,
            priorPlaylist: .library, priorShuffleEnabled: nil
        )
        var otherWatch = MusicLyricsWriteReadback.watchingPostWrite(
            preservation: otherTrackPreservation, armedAtMs: 5_000, actionEpoch: 1
        )
        if case .watchingPostWrite(_, _, let windowMs, _) = otherWatch.mode {
            #expect(windowMs == 1_500)
        } else {
            Issue.record("预期非目标曲目也处于 watchingPostWrite 模式")
        }
        #expect(otherWatch.evaluate(
            snapshot: PlaybackSnapshot(status: .noTrack, sampledAtMonotonicMs: 6_500),
            after: previous, currentActionEpoch: 1
        ) == .passThrough(keepGuard: false))
    }

    @Test("watchingPostWrite 在观察窗口内临近自然播完时放行自然停止，不误触发重播")
    func watchWindowAllowsNaturalEndToPassThrough() {
        let nearWindowPreservation = MusicLyricsPlaybackPreservation(
            action: .resumed, targetPersistentID: Fixtures.pidA, activePersistentID: Fixtures.pidA,
            priorState: .playing, priorPositionSeconds: 197.5, priorDurationSeconds: 200.0,
            priorPlaylist: .library, priorShuffleEnabled: false
        )
        #expect(!nearWindowPreservation.isLikelyNaturalEnd)

        var watching = MusicLyricsWriteReadback.watchingPostWrite(
            preservation: nearWindowPreservation, armedAtMs: 10_000, actionEpoch: 1
        )
        let prevSnap = PlaybackSnapshot(
            positionMs: 198_600, durationMs: 200_000, status: .playing, trackRef: Fixtures.refA, sampledAtMonotonicMs: 11_100
        )
        // 1.8s 后播到 199.3s 播完（余量 0.7s <= 1.2s）-> 放行自然结束
        let endedSnap = PlaybackSnapshot(status: .noTrack, sampledAtMonotonicMs: 11_800)
        #expect(watching.evaluate(snapshot: endedSnap, after: prevSnap, currentActionEpoch: 1) == .passThrough(keepGuard: false))

        // 暂停态即使贴近曲末也不算自然播完，仍触发恢复
        let pausedPres = MusicLyricsPlaybackPreservation(
            action: .intact, targetPersistentID: Fixtures.pidA, activePersistentID: Fixtures.pidA,
            priorState: .paused, priorPositionSeconds: 199.2, priorDurationSeconds: 200.0,
            priorPlaylist: .library, priorShuffleEnabled: false
        )
        var pausedWatch = MusicLyricsWriteReadback.watchingPostWrite(
            preservation: pausedPres, armedAtMs: 10_000, actionEpoch: 1
        )
        #expect(pausedWatch.evaluate(snapshot: endedSnap, after: prevSnap, currentActionEpoch: 1) == .hold(triggerRecovery: pausedPres))
    }

    @Test("Tier 2 歌单 ID 去重保序并强制 <= 256 上限")
    func tier2DeduplicationAndLimit() {
        let deduped = MusicScriptPlaybackController.dedupedPlaylistIDsForTier2(
            [Fixtures.pidB, Fixtures.pidA, Fixtures.pidB.lowercased(), "invalid!", Fixtures.pidA],
            activePID: Fixtures.pidA.lowercased()
        )
        #expect(deduped?.ids == [Fixtures.pidB, Fixtures.pidA])
        #expect(deduped?.matchedActiveID == Fixtures.pidA)

        // 不含目标曲 -> nil
        #expect(MusicScriptPlaybackController.dedupedPlaylistIDsForTier2([Fixtures.pidB], activePID: Fixtures.pidA) == nil)

        // 超过 256 首 -> nil（降级 Tier 3）
        let overLimit = (0..<257).map { String(format: "%016X", $0 + 1) }
        #expect(MusicScriptPlaybackController.dedupedPlaylistIDsForTier2(overLimit, activePID: overLimit[0]) == nil)
    }

    // MARK: - 辅助描述符构造

    private func makePlaybackDescriptor(_ fields: RawPlaybackFields) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(string: fields.action), at: 1)
        list.insert(NSAppleEventDescriptor(string: fields.activePID), at: 2)
        list.insert(NSAppleEventDescriptor(string: fields.priorState), at: 3)
        list.insert(NSAppleEventDescriptor(double: fields.position), at: 4)
        list.insert(NSAppleEventDescriptor(double: fields.duration), at: 5)
        list.insert(NSAppleEventDescriptor(string: fields.playlistKind), at: 6)
        list.insert(NSAppleEventDescriptor(string: fields.playlistPID), at: 7)
        list.insert(NSAppleEventDescriptor(string: fields.shuffle), at: 8)
        return list
    }

    private func makeFourTupleReply(
        status: String, cloud: String, payload: String, playback: NSAppleEventDescriptor
    ) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(string: status), at: 1)
        list.insert(NSAppleEventDescriptor(string: cloud), at: 2)
        list.insert(NSAppleEventDescriptor(string: payload), at: 3)
        list.insert(playback, at: 4)
        return list
    }

    private func makeTwoStringList(_ first: String, _ second: String) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(string: first), at: 1)
        list.insert(NSAppleEventDescriptor(string: second), at: 2)
        return list
    }
}
