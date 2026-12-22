import Foundation
import Testing
import ShinAppleKit
@testable import ShinMusicScript

@Suite("自定义歌词写入防覆盖 Apple 官方歌词保护")
struct MusicLyricsWriteProtectionTests {
    @Test("静态脚本在暂停播放与写入前拦截非本地/自传曲目并返回 potential_apple_lyrics")
    func handlerSourceGuardsPotentialOfficialLyricsBeforeSideEffects() throws {
        let source = MusicLyricsWriteScript.handlerSource
        let existingIndex = try #require(source.range(of: "return {\"existing_lyrics\", cloudToken, existingLyrics, emptyPlayback}"))
        let guardIndex = try #require(
            source.range(
                of: "if cloudToken is not \"uploaded\" and cloudToken is not \"not_uploaded\" and cloudToken is not \"ineligible\" then"
            )
        )
        let potentialReturnIndex = try #require(
            source.range(of: "return {\"potential_apple_lyrics\", cloudToken, \"\", emptyPlayback}")
        )
        let pauseIndex = try #require(source.range(of: "set pausedForWrite to true"))
        let writeIndex = try #require(source.range(of: "set lyrics of targetTrack to lyricsText"))

        #expect(existingIndex.upperBound < guardIndex.lowerBound)
        #expect(guardIndex.upperBound < potentialReturnIndex.lowerBound)
        #expect(potentialReturnIndex.upperBound < pauseIndex.lowerBound)
        #expect(potentialReturnIndex.upperBound < writeIndex.lowerBound)
    }

    @Test("parseOutcome 与 parseDescriptor 正确映射 potential_apple_lyrics")
    func parseOutcomeMapsPotentialAppleLyrics() throws {
        let cases: [(String, MusicTrackCloudStatus)] = [
            ("subscription", .subscription),
            ("matched", .matched),
            ("purchased", .purchased),
            ("unknown", .unknown),
            ("mystery", .unknown)
        ]
        for (token, expectedStatus) in cases {
            let outcome = try MusicLyricsWriteScript.parseOutcome(
                statusToken: "potential_apple_lyrics",
                cloudToken: token,
                payload: "",
                persistentID: Fixtures.pidA,
                expectedLyrics: "晴日手记原创歌词"
            )
            #expect(outcome == MusicLyricsWriteOutcome(
                persistentID: Fixtures.pidA,
                status: .skippedPotentialAppleLyrics(cloudStatus: expectedStatus)
            ))

            let descriptor = Self.makeReply(status: "potential_apple_lyrics", cloud: token, payload: "")
            let exec = try MusicLyricsWriteScript.parseExecutionResult(
                descriptor,
                persistentID: Fixtures.pidA,
                expectedLyrics: "晴日手记原创歌词"
            )
            #expect(exec.outcome == outcome)
            #expect(exec.playbackPreservation == nil)
        }
    }

    @Test("空白已有歌词：仅安全云状态允许自动重试写入，受保护云状态绝不静默二次覆盖")
    func whitespaceExistingLyricsRetryRespectsCloudStatusGuard() throws {
        let cancellation = MusicLibraryCancellation()

        // 1. 纯本地/自传安全云状态（uploaded / not_uploaded / ineligible）允许自动重试写入
        let safeCases: [(String, MusicTrackCloudStatus)] = [
            ("uploaded", .uploaded),
            ("not_uploaded", .notUploaded),
            ("ineligible", .ineligible)
        ]
        for (token, expectedStatus) in safeCases {
            var overwriteFlags: [Bool] = []
            let outcome = try MusicLyricsWriteScript.execute(
                lyricsText: "窗边的纸船",
                persistentID: Fixtures.pidA,
                overwriteExisting: false,
                cancellation: cancellation
            ) { _, lyrics, allowOverwrite, _ in
                overwriteFlags.append(allowOverwrite)
                if !allowOverwrite {
                    return Self.makeReply(status: "existing_lyrics", cloud: token, payload: " \r\n\t ")
                }
                return Self.makeReply(status: "ok", cloud: token, payload: lyrics)
            }
            #expect(overwriteFlags == [false, true])
            #expect(outcome == MusicLyricsWriteOutcome(
                persistentID: Fixtures.pidA,
                status: .written(cloudStatus: expectedStatus)
            ))
        }

        // 2. Apple Music 曲库与未知云状态（subscription / matched / purchased / unknown）绝不二次覆盖
        let guardedCases: [(String, MusicTrackCloudStatus)] = [
            ("subscription", .subscription),
            ("matched", .matched),
            ("purchased", .purchased),
            ("unknown", .unknown)
        ]
        for (token, expectedStatus) in guardedCases {
            var overwriteFlags: [Bool] = []
            let exec = try MusicLyricsWriteScript.executeDetailed(
                lyricsText: "窗边的纸船",
                persistentID: Fixtures.pidA,
                overwriteExisting: false,
                cancellation: cancellation
            ) { _, _, allowOverwrite, _ in
                overwriteFlags.append(allowOverwrite)
                return Self.makeReply(status: "existing_lyrics", cloud: token, payload: " \r\n\t ")
            }
            #expect(overwriteFlags == [false])
            #expect(exec.outcome == MusicLyricsWriteOutcome(
                persistentID: Fixtures.pidA,
                status: .skippedPotentialAppleLyrics(cloudStatus: expectedStatus)
            ))
            #expect(exec.playbackPreservation == nil)
        }
    }

    @Test("Controller 收到 skippedPotentialAppleLyrics 时不干扰播放也不触发恢复")
    func controllerDoesNotInterfereOnSkippedPotentialAppleLyrics() async throws {
        let exec = StatefulLyricsRecoveryExecutor(
            initial: Fixtures.snapshot(state: MusicScriptPlayerState.playing, position: 32.0, pid: Fixtures.pidA, duration: 180.0)
        )
        let recoverer = FakeLyricsPlaybackRecoverer(restartHandler: { _, _, _, _ in .started(previousShuffle: false) })
        let reader = DetailedLyricsWriteReaderFixture { pid, _, _ in
            MusicLyricsWriteExecutionResult(
                outcome: MusicLyricsWriteOutcome(
                    persistentID: pid,
                    status: .skippedPotentialAppleLyrics(cloudStatus: .subscription)
                ),
                playbackPreservation: nil
            )
        }
        let controller = MusicScriptPlaybackController(
            executor: exec,
            libraryReader: reader,
            lyricsRecoverer: recoverer,
            lyricsRecoveryTiming: .fastTest
        )
        controller.refreshOnce()

        let outcome = try await controller.writeCustomLyrics(
            "原创测试歌词",
            for: Fixtures.refA,
            overwriteExisting: false
        )
        #expect(outcome == MusicLyricsWriteOutcome(
            persistentID: Fixtures.pidA,
            status: .skippedPotentialAppleLyrics(cloudStatus: .subscription)
        ))
        #expect(recoverer.restartCallCount == 0)
        #expect(recoverer.fallbackCallCount == 0)
        #expect(exec.recordedCommands.isEmpty)
    }

    private static func makeReply(status: String, cloud: String, payload: String) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(string: status), at: 1)
        list.insert(NSAppleEventDescriptor(string: cloud), at: 2)
        list.insert(NSAppleEventDescriptor(string: payload), at: 3)
        let playback = NSAppleEventDescriptor.list()
        playback.insert(NSAppleEventDescriptor(string: "none"), at: 1)
        playback.insert(NSAppleEventDescriptor(string: ""), at: 2)
        playback.insert(NSAppleEventDescriptor(string: "stopped"), at: 3)
        playback.insert(NSAppleEventDescriptor(double: -1.0), at: 4)
        playback.insert(NSAppleEventDescriptor(double: -1.0), at: 5)
        playback.insert(NSAppleEventDescriptor(string: "none"), at: 6)
        playback.insert(NSAppleEventDescriptor(string: ""), at: 7)
        playback.insert(NSAppleEventDescriptor(string: "unknown"), at: 8)
        list.insert(playback, at: 4)
        return list
    }
}
