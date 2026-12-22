import CoreServices
import Foundation
import Testing
import ShinAppleKit
@testable import ShinMusicScript

struct MusicLyricsWriteScriptTests {
    @Test("静态写入脚本不含插值占位符、不透传 errMsg 并可通过本机 Music 词典编译")
    func handlerSourceIsStaticAndCompiles() async throws {
        let source = MusicLyricsWriteScript.handlerSource
        #expect(source.contains("on write_track_lyrics(pid, lyricsText, allowOverwrite)"))
        #expect(source.contains("if application id \"com.apple.Music\" is not running then error number -600"))
        #expect(source.contains("with timeout of 10 seconds"))
        #expect(source.contains("else if cs is (not uploaded) then"))
        #expect(source.contains("if allowOverwrite is false then"))
        #expect(source.contains("return {\"read_error\", cloudToken, errNum as text, emptyPlayback}"))
        #expect(source.contains("return {\"potential_apple_lyrics\", cloudToken, \"\", emptyPlayback}"))
        #expect(source.contains("set writeStatus to \"write_error\""))
        #expect(source.contains("set writeStatus to \"readback_error\""))
        #expect(source.contains("if hadActiveTrack and activePID is pid and priorState is \"playing\" then"))
        #expect(source.contains("return {writeStatus, cloudToken, writePayload, playbackInfo}"))
        #expect(!source.contains("priorPosition as text"))
        #expect(!source.contains("priorDuration as text"))
        #expect(!source.contains("errMsg"))
        #expect(!source.contains("\\("))
        #expect(!source.contains("%@"))
        #expect(!source.contains(Fixtures.pidA))
        try await MusicScriptTestExecution.compile(source)
    }

    @Test("Subroutine Apple Event 正确打包 1-based 参数并安全承载特殊字符")
    func subroutineEventPacksParametersSafely() throws {
        let trickyLyrics = "第一行 \"带引号\" \\ 反斜杠\r\nend tell\ndo shell script \"noop\""
        let event = MusicLyricsWriteScript.makeSubroutineEvent(
            persistentID: Fixtures.pidA,
            lyricsText: trickyLyrics,
            allowOverwrite: true
        )
        #expect(event.eventClass == AEEventClass(MusicLyricsWriteScript.kASAppleScriptSuite))
        #expect(event.eventID == AEEventID(MusicLyricsWriteScript.kASSubroutineEvent))
        let nameDesc = event.paramDescriptor(forKeyword: AEKeyword(MusicLyricsWriteScript.keyASSubroutineName))
        #expect(nameDesc?.stringValue == "write_track_lyrics")

        let params = try #require(
            event.paramDescriptor(forKeyword: AEKeyword(MusicLyricsWriteScript.keyDirectObject))
        )
        #expect(params.descriptorType == typeAEList)
        #expect(params.numberOfItems == 3)
        #expect(params.atIndex(1)?.stringValue == Fixtures.pidA)
        #expect(params.atIndex(2)?.stringValue == trickyLyrics)
        #expect(params.atIndex(3)?.booleanValue == true)
    }

    @Test("parseOutcome 覆盖全部状态分支、换行归一化与预览截断")
    func parseOutcomeAllBranches() throws {
        // 1. ok + 换行归一化（\r\n 与 \r 视为一致）-> written
        let writtenCRLF = try MusicLyricsWriteScript.parseOutcome(
            statusToken: "ok", cloudToken: "uploaded", payload: "  第一句\r\n第二句\r第三句  \r\n",
            persistentID: Fixtures.pidA, expectedLyrics: "第一句\n第二句\n第三句"
        )
        #expect(writtenCRLF == MusicLyricsWriteOutcome(persistentID: Fixtures.pidA, status: .written(cloudStatus: .uploaded)))

        // 2. existing_lyrics 且换行归一化后一致 -> alreadyUpToDate
        let upToDate = try MusicLyricsWriteScript.parseOutcome(
            statusToken: "existing_lyrics", cloudToken: "matched", payload: "纸船漂过窗边\r长街落满细雨\r",
            persistentID: Fixtures.pidA, expectedLyrics: "纸船漂过窗边\n长街落满细雨"
        )
        #expect(upToDate == MusicLyricsWriteOutcome(persistentID: Fixtures.pidA, status: .alreadyUpToDate(cloudStatus: .matched)))

        // 3. existing_lyrics 内容不同且超 120 字符 -> skippedExistingLyrics 截断预览
        let longExisting = String(repeating: "风", count: 140)
        let skippedLong = try MusicLyricsWriteScript.parseOutcome(
            statusToken: "existing_lyrics", cloudToken: "purchased", payload: longExisting,
            persistentID: Fixtures.pidA, expectedLyrics: "全新的原创歌词"
        )
        let expectedPreview = String(repeating: "风", count: 120) + "…"
        #expect(skippedLong == MusicLyricsWriteOutcome(
            persistentID: Fixtures.pidA,
            status: .skippedExistingLyrics(existingPreview: expectedPreview, cloudStatus: .purchased)
        ))

        // 4. not_found -> trackNotInLibrary
        let notFound = try MusicLyricsWriteScript.parseOutcome(
            statusToken: "not_found", cloudToken: "unknown", payload: "",
            persistentID: Fixtures.pidA, expectedLyrics: "任意歌词"
        )
        #expect(notFound == MusicLyricsWriteOutcome(persistentID: Fixtures.pidA, status: .trackNotInLibrary))

        // 5. write_error -> 脱敏后的 rejectedByMusic
        let writeErr = try MusicLyricsWriteScript.parseOutcome(
            statusToken: "write_error", cloudToken: "subscription", payload: "-10006",
            persistentID: Fixtures.pidA, expectedLyrics: "任意歌词"
        )
        #expect(writeErr == MusicLyricsWriteOutcome(
            persistentID: Fixtures.pidA,
            status: .rejectedByMusic(
                cloudStatus: .subscription,
                detail: "「音乐」拒绝修改此曲目的自定义歌词（可能受 Apple Music 订阅或只读权限限制，错误码 -10006）"
            )
        ))

        // 6. ok 但回读为空或与预期不符 -> rejectedByMusic
        let mismatch = try MusicLyricsWriteScript.parseOutcome(
            statusToken: "ok", cloudToken: "subscription", payload: "",
            persistentID: Fixtures.pidA, expectedLyrics: "原创第一行"
        )
        #expect(mismatch == MusicLyricsWriteOutcome(
            persistentID: Fixtures.pidA,
            status: .rejectedByMusic(cloudStatus: .subscription, detail: MusicLyricsWriteScript.readbackMismatchDetail)
        ))

        // 7. 未知状态 -> 抛 MusicScriptFailure.unknown("lyrics:unexpectedResult")
        #expect(throws: MusicScriptFailure.unknown("lyrics:unexpectedResult")) {
            try MusicLyricsWriteScript.parseOutcome(
                statusToken: "mystery_token", cloudToken: "uploaded", payload: "",
                persistentID: Fixtures.pidA, expectedLyrics: "任意歌词"
            )
        }
    }

    @Test("parseCloudStatus 覆盖全部已知与未知 token")
    func parseAllCloudStatusTokens() throws {
        let cases: [(String, MusicTrackCloudStatus)] = [
            ("uploaded", .uploaded),
            ("matched", .matched),
            ("purchased", .purchased),
            ("subscription", .subscription),
            ("not_uploaded", .notUploaded),
            ("ineligible", .ineligible),
            ("unknown", .unknown),
            ("removed", .unknown),
            ("", .unknown)
        ]
        for (token, expected) in cases {
            let outcome = try MusicLyricsWriteScript.parseOutcome(
                statusToken: "ok",
                cloudToken: token,
                payload: "原创歌词",
                persistentID: Fixtures.pidA,
                expectedLyrics: "原创歌词"
            )
            #expect(outcome.status == .written(cloudStatus: expected))
        }
    }

    @Test("parseDescriptor 与 execute 前置参数校验拒绝非法输入")
    func descriptorAndValidationGuards() throws {
        let validList = NSAppleEventDescriptor.list()
        validList.insert(NSAppleEventDescriptor(string: "ok"), at: 1)
        validList.insert(NSAppleEventDescriptor(string: "not_uploaded"), at: 2)
        validList.insert(NSAppleEventDescriptor(string: "晴日手记\r第二行"), at: 3)
        let parsed = try MusicLyricsWriteScript.parseDescriptor(
            validList, persistentID: Fixtures.pidA, expectedLyrics: "晴日手记\n第二行"
        )
        #expect(parsed == MusicLyricsWriteOutcome(persistentID: Fixtures.pidA, status: .written(cloudStatus: .notUploaded)))

        let shortList = NSAppleEventDescriptor.list()
        shortList.insert(NSAppleEventDescriptor(string: "ok"), at: 1)
        #expect(throws: MusicScriptFailure.unknown("lyrics:unexpectedResult")) {
            try MusicLyricsWriteScript.parseDescriptor(shortList, persistentID: Fixtures.pidA, expectedLyrics: "晴日手记")
        }
        #expect(throws: MusicScriptFailure.unknown("lyrics:unexpectedResult")) {
            try MusicLyricsWriteScript.parseDescriptor(
                NSAppleEventDescriptor(string: "not-a-list"), persistentID: Fixtures.pidA, expectedLyrics: "晴日手记"
            )
        }

        let cancellation = MusicLibraryCancellation()
        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicLyricsWriteScript.execute(
                lyricsText: "晴日手记", persistentID: "not-hex-id!", overwriteExisting: false, cancellation: cancellation
            )
        }
        let oversized = String(repeating: "A", count: MusicLyricsWriteScript.maxLyricsUTF8Bytes + 1)
        #expect(throws: MusicLibraryError.invalidRequest) {
            try MusicLyricsWriteScript.execute(
                lyricsText: oversized, persistentID: Fixtures.pidA, overwriteExisting: true, cancellation: cancellation
            )
        }
    }

    @Test("MockPlaybackController.writeCustomLyrics 完整覆盖写入、幂等、保护、覆盖、拒绝与越界")
    func mockControllerWriteCustomLyrics() async throws {
        let controller = MockPlaybackController()
        let track = MockMusicLibrary.tracks[0]
        let lyricsV1 = "窗边的纸船\n轻轻漂向远方"

        // 1. 首次写入成功并落入内存字典
        let first = try await controller.writeCustomLyrics(lyricsV1, for: track.trackRef, overwriteExisting: false)
        #expect(first == MusicLyricsWriteOutcome(persistentID: track.persistentID, status: .written(cloudStatus: .uploaded)))
        #expect(controller.mockCustomLyricsByPersistentID[track.persistentID] == lyricsV1)

        // 2. 相同内容（含 \r\n 差异）非覆盖写入 -> alreadyUpToDate
        let repeated = try await controller.writeCustomLyrics(
            "窗边的纸船\r\n轻轻漂向远方\r\n", for: track.trackRef, overwriteExisting: false
        )
        #expect(repeated == MusicLyricsWriteOutcome(persistentID: track.persistentID, status: .alreadyUpToDate(cloudStatus: .uploaded)))

        // 3. 预设超长已有歌词，非覆盖写入新歌词 -> skippedExistingLyrics（截断前 120 字符预览）
        let longExisting = String(repeating: "月", count: 135)
        controller.mockCustomLyricsByPersistentID[track.persistentID] = longExisting
        let skipped = try await controller.writeCustomLyrics("新的原创歌词", for: track.trackRef, overwriteExisting: false)
        #expect(skipped == MusicLyricsWriteOutcome(
            persistentID: track.persistentID,
            status: .skippedExistingLyrics(existingPreview: String(repeating: "月", count: 120) + "…", cloudStatus: .uploaded)
        ))
        #expect(controller.mockCustomLyricsByPersistentID[track.persistentID] == longExisting)

        // 4. 覆盖写入成功
        let overwritten = try await controller.writeCustomLyrics("新的原创歌词", for: track.trackRef, overwriteExisting: true)
        #expect(overwritten == MusicLyricsWriteOutcome(persistentID: track.persistentID, status: .written(cloudStatus: .uploaded)))
        #expect(controller.mockCustomLyricsByPersistentID[track.persistentID] == "新的原创歌词")

        // 5. 模拟订阅曲目拒绝写入
        let subscriptionTrack = MockMusicLibrary.tracks[1]
        controller.setMockLyricsWriteRejection(forPersistentID: subscriptionTrack.persistentID)
        let rejected = try await controller.writeCustomLyrics("尝试写入", for: subscriptionTrack.trackRef, overwriteExisting: true)
        #expect(rejected == MusicLyricsWriteOutcome(
            persistentID: subscriptionTrack.persistentID,
            status: .rejectedByMusic(cloudStatus: .subscription, detail: MusicLyricsWriteScript.readbackMismatchDetail)
        ))
        #expect(controller.mockCustomLyricsByPersistentID[subscriptionTrack.persistentID] == nil)

        // 6. 非法 trackRef 抛 invalidRequest
        await #expect(throws: MusicLibraryError.invalidRequest) {
            try await controller.writeCustomLyrics("测试", for: "apple-music:catalog:cn:12345", overwriteExisting: false)
        }
        await #expect(throws: MusicLibraryError.invalidRequest) {
            try await controller.writeCustomLyrics("测试", for: "music-script:persistent:not-hex", overwriteExisting: false)
        }

        // 7. 合法但不在资料库的 persistent ID 返回 trackNotInLibrary
        let missingRef = SongBinding.trackKey(persistentID: "DEADBEEF00000099")
        let missing = try await controller.writeCustomLyrics("测试", for: missingRef, overwriteExisting: false)
        #expect(missing == MusicLyricsWriteOutcome(persistentID: "DEADBEEF00000099", status: .trackNotInLibrary))
    }

    @Test("MusicScriptPlaybackController 与 MusicLibraryCache 正确转发、映射脚本错误并透传 MusicLibraryError")
    func controllerAndCacheForwardingAndErrorMapping() async throws {
        let reader = LyricsWriteReaderFixture()
        let controller = MusicScriptPlaybackController(
            executor: FakeMusicScriptExecutor(), playbackContext: MusicPlaybackContext(), libraryReader: reader
        )

        let outcome = try await controller.writeCustomLyrics("第一句\n第二句", for: Fixtures.refA, overwriteExisting: true)
        #expect(outcome == MusicLyricsWriteOutcome(persistentID: Fixtures.pidA, status: .written(cloudStatus: .uploaded)))
        #expect(reader.recordedCalls == [
            LyricsWriteCall(persistentID: Fixtures.pidA, lyricsText: "第一句\n第二句", overwriteExisting: true)
        ])

        // MusicLibraryError 原样透传
        await #expect(throws: MusicLibraryError.invalidRequest) {
            try await controller.writeCustomLyrics("测试", for: "invalid-track-ref", overwriteExisting: false)
        }

        // MusicScriptFailure 经 MusicScriptMapping 映射为 PlaybackError
        reader.setNextFailure(.musicNotRunning)
        await #expect(throws: PlaybackError.musicNotRunning) {
            try await controller.writeCustomLyrics("测试", for: Fixtures.refA, overwriteExisting: false)
        }

        reader.setNextFailure(.permissionDenied)
        await #expect(throws: PlaybackError.unauthorized) {
            try await controller.writeCustomLyrics("测试", for: Fixtures.refA, overwriteExisting: false)
        }

        // dispose 后拒绝继续执行
        controller.dispose()
        await #expect(throws: CancellationError.self) {
            try await controller.writeCustomLyrics("测试", for: Fixtures.refA, overwriteExisting: false)
        }
    }
}

extension MusicLyricsWriteScriptTests {
    private struct SanitizedErrorCase {
        let token, cloudToken, payload, expectedDetail: String
        let expectedCloud: MusicTrackCloudStatus
        init(_ token: String, _ cloud: MusicTrackCloudStatus, _ cloudToken: String, _ payload: String, _ detail: String) {
            self.token = token; self.expectedCloud = cloud; self.cloudToken = cloudToken
            self.payload = payload; self.expectedDetail = detail
        }
    }

    @Test("read_error / readback_error / write_error 全部返回脱敏中文且绝不透传原始文本")
    func sanitizesScriptErrorsWithoutLeakingRawText() throws {
        let leaky = "-10006:Can't set lyrics to \"私密原文段落\" (OSStatus stack)"
        let cases: [SanitizedErrorCase] = [
            .init("write_error", .subscription, "subscription", "-10006",
                  "「音乐」拒绝修改此曲目的自定义歌词（可能受 Apple Music 订阅或只读权限限制，错误码 -10006）"),
            .init("write_error", .uploaded, "uploaded", "-1728", "「音乐」拒绝写入自定义歌词（错误码 -1728）"),
            .init("write_error", .subscription, "subscription", leaky, "「音乐」拒绝写入自定义歌词"),
            .init("read_error", .matched, "matched", "-1728",
                  "无法读取「音乐」中此曲目的现有歌词，已取消写入以防误覆盖（错误码 -1728）"),
            .init("read_error", .matched, "matched", leaky, "无法读取「音乐」中此曲目的现有歌词，已取消写入以防误覆盖"),
            .init("readback_error", .uploaded, "uploaded", "-10000", "写入后无法从「音乐」回读校验自定义歌词（错误码 -10000）"),
            .init("readback_error", .uploaded, "uploaded", leaky, "写入后无法从「音乐」回读校验自定义歌词")
        ]
        for item in cases {
            let outcome = try MusicLyricsWriteScript.parseOutcome(
                statusToken: item.token, cloudToken: item.cloudToken, payload: item.payload,
                persistentID: Fixtures.pidA, expectedLyrics: "原创测试歌词"
            )
            #expect(outcome == MusicLyricsWriteOutcome(
                persistentID: Fixtures.pidA,
                status: .rejectedByMusic(cloudStatus: item.expectedCloud, detail: item.expectedDetail)
            ))
            if case let .rejectedByMusic(_, detail) = outcome.status {
                #expect(!detail.contains("Can't") && !detail.contains("OSStatus") && !detail.contains("私密原文段落"))
            }
        }
    }

    @Test("全空白与含 NUL 字符的歌词在脚本、缓存与 Mock 入口均抛 invalidRequest")
    func rejectsWhitespaceAndNulLyricsAcrossAllEntryPoints() async throws {
        let invalidInputs = ["", "   ", "\r\n\t \n", "\0", "晴日手记\0隐藏段"]
        let cancellation = MusicLibraryCancellation()
        let reader = LyricsWriteReaderFixture()
        let cache = MusicLibraryCache(reader: reader)
        let mock = MockPlaybackController()
        var scriptInvocations = 0

        for sample in invalidInputs {
            #expect(throws: MusicLibraryError.invalidRequest) {
                try MusicLyricsWriteScript.execute(
                    lyricsText: sample, persistentID: Fixtures.pidA,
                    overwriteExisting: false, cancellation: cancellation
                ) { _, _, _, _ in
                    scriptInvocations += 1
                    return Self.makeScriptReply(status: "ok", cloud: "uploaded", payload: sample)
                }
            }
            await #expect(throws: MusicLibraryError.invalidRequest) {
                try await cache.writeCustomLyrics(sample, for: Fixtures.refA, overwriteExisting: false)
            }
            await #expect(throws: MusicLibraryError.invalidRequest) {
                try await mock.writeCustomLyrics(sample, for: MockMusicLibrary.tracks[0].trackRef, overwriteExisting: false)
            }
        }
        #expect(scriptInvocations == 0)
        #expect(reader.recordedCalls.isEmpty)
        #expect(mock.mockCustomLyricsByPersistentID.isEmpty)
    }

    @Test("execute 遇到纯空白已有歌词时自动执行一次覆盖写入并校验回读")
    func executeRetriesOnceForWhitespaceExistingLyrics() throws {
        let cancellation = MusicLibraryCancellation()
        var overwriteFlags: [Bool] = []
        let outcome = try MusicLyricsWriteScript.execute(
            lyricsText: "全新的原创第一行", persistentID: Fixtures.pidA,
            overwriteExisting: false, cancellation: cancellation
        ) { _, lyrics, allowOverwrite, _ in
            overwriteFlags.append(allowOverwrite)
            if !allowOverwrite {
                return Self.makeScriptReply(status: "existing_lyrics", cloud: "uploaded", payload: "  \r\n\t ")
            }
            return Self.makeScriptReply(status: "ok", cloud: "uploaded", payload: lyrics)
        }
        #expect(overwriteFlags == [false, true])
        #expect(outcome == MusicLyricsWriteOutcome(persistentID: Fixtures.pidA, status: .written(cloudStatus: .uploaded)))

        var nonBlankFlags: [Bool] = []
        let skipped = try MusicLyricsWriteScript.execute(
            lyricsText: "全新的原创第一行", persistentID: Fixtures.pidA,
            overwriteExisting: false, cancellation: cancellation
        ) { _, _, allowOverwrite, _ in
            nonBlankFlags.append(allowOverwrite)
            return Self.makeScriptReply(status: "existing_lyrics", cloud: "matched", payload: "真实旧歌词")
        }
        #expect(nonBlankFlags == [false])
        #expect(skipped == MusicLyricsWriteOutcome(
            persistentID: Fixtures.pidA,
            status: .skippedExistingLyrics(existingPreview: "真实旧歌词", cloudStatus: .matched)
        ))
    }

    @Test("Mock 大小写不敏感匹配 persistentID：matched 先拦截再确认覆盖，uploaded/notUploaded 纯空白旧词直写")
    func mockCaseInsensitivePersistentIDAndBlankExistingLyrics() async throws {
        let controller = MockPlaybackController()
        let track0 = MockMusicLibrary.tracks[0]
        let lowerPID0 = track0.persistentID.lowercased()
        let lowerRef0 = SongBinding.trackKey(persistentID: lowerPID0)

        controller.setMockCloudStatus(.matched, forPersistentID: lowerPID0)
        controller.mockCustomLyricsByPersistentID[lowerPID0] = " \r\n\t "
        let blocked = try await controller.writeCustomLyrics("纸船穿过晴空", for: lowerRef0, overwriteExisting: false)
        #expect(blocked == MusicLyricsWriteOutcome(
            persistentID: lowerPID0, status: .skippedPotentialAppleLyrics(cloudStatus: .matched)
        ))
        #expect(controller.mockCustomLyricsByPersistentID[track0.persistentID] == " \r\n\t ")

        let written = try await controller.writeCustomLyrics("纸船穿过晴空", for: lowerRef0, overwriteExisting: true)
        #expect(written == MusicLyricsWriteOutcome(persistentID: lowerPID0, status: .written(cloudStatus: .matched)))
        #expect(controller.mockCustomLyricsByPersistentID[track0.persistentID] == "纸船穿过晴空")

        let conflict = try await controller.writeCustomLyrics("另一段歌词", for: track0.trackRef, overwriteExisting: false)
        #expect(conflict == MusicLyricsWriteOutcome(
            persistentID: track0.persistentID,
            status: .skippedExistingLyrics(existingPreview: "纸船穿过晴空", cloudStatus: .matched)
        ))

        let track1 = MockMusicLibrary.tracks[1]
        controller.setMockLyricsWriteRejection(forPersistentID: track1.persistentID.lowercased(), cloudStatus: .subscription)
        let rejected = try await controller.writeCustomLyrics("尝试写入", for: track1.trackRef, overwriteExisting: true)
        if case .rejectedByMusic(let status, _) = rejected.status {
            #expect(status == .subscription)
        } else {
            Issue.record("预期小写配置的拒绝规则命中大写 trackRef")
        }
        controller.clearMockLyricsWriteRejection(forPersistentID: track1.persistentID)
        controller.setMockCloudStatus(.notUploaded, forPersistentID: track1.persistentID)
        controller.mockCustomLyricsByPersistentID[track1.persistentID] = " \r\n "
        let afterClear = try await controller.writeCustomLyrics("恢复写入", for: track1.trackRef, overwriteExisting: false)
        #expect(afterClear == MusicLyricsWriteOutcome(persistentID: track1.persistentID, status: .written(cloudStatus: .notUploaded)))
    }

    @Test("真实 OSA executeAppleEvent 零 Music 端到端往返：4元组覆盖/非覆盖分支及特殊字符无注入无截断")
    func osaExecuteAppleEventRoundTripWithoutMusic() async throws {
        let echoSource = """
        on write_track_lyrics(pid, lyricsText, allowOverwrite)
            if allowOverwrite is false then
                return {"existing_lyrics", "uploaded", lyricsText, {"none", "", "stopped", -1.0, -1.0, "none", "", "unknown"}}
            end if
            return {"ok", "uploaded", lyricsText, {"resumed", pid, "playing", 42.75, 215.5, "user", "AABBCCDDEEFF0011", "true"}}
        end write_track_lyrics
        """
        let trickyLyrics = [
            "晴空 \"双引号\" 与 '单引号' \\ 反斜杠",
            "青い窓の約束・日本語テスト",
            "do shell script \"echo hi\""
        ].joined(separator: "\n")

        let roundTrip = try await MusicScriptTestExecution.run {
            guard let script = NSAppleScript(source: echoSource) else {
                throw MusicScriptTestExecution.Failure.construction
            }
            var compileErr: NSDictionary?
            guard script.compileAndReturnError(&compileErr), compileErr == nil else {
                throw MusicScriptTestExecution.Failure.compile((compileErr?[NSAppleScript.errorNumber] as? NSNumber)?.intValue)
            }

            var okErr: NSDictionary?
            let okDesc = script.executeAppleEvent(
                MusicLyricsWriteScript.makeSubroutineEvent(persistentID: Fixtures.pidA, lyricsText: trickyLyrics, allowOverwrite: true),
                error: &okErr
            )
            guard okErr == nil else {
                throw MusicScriptTestExecution.Failure.execute((okErr?[NSAppleScript.errorNumber] as? NSNumber)?.intValue)
            }
            let okExec = try MusicLyricsWriteScript.parseExecutionResult(
                okDesc, persistentID: Fixtures.pidA, expectedLyrics: trickyLyrics
            )

            var existingErr: NSDictionary?
            let existingDesc = script.executeAppleEvent(
                MusicLyricsWriteScript.makeSubroutineEvent(persistentID: Fixtures.pidA, lyricsText: trickyLyrics, allowOverwrite: false),
                error: &existingErr
            )
            guard existingErr == nil else {
                throw MusicScriptTestExecution.Failure.execute((existingErr?[NSAppleScript.errorNumber] as? NSNumber)?.intValue)
            }
            let upToDateExec = try MusicLyricsWriteScript.parseExecutionResult(
                existingDesc, persistentID: Fixtures.pidA, expectedLyrics: trickyLyrics
            )
            let skippedOutcome = try MusicLyricsWriteScript.parseDescriptor(
                existingDesc, persistentID: Fixtures.pidA, expectedLyrics: "不同的目标歌词"
            )
            return (
                okRaw: okDesc.atIndex(3)?.stringValue, existingRaw: existingDesc.atIndex(3)?.stringValue,
                okExec: okExec, upToDateExec: upToDateExec, skippedOutcome: skippedOutcome
            )
        }

        #expect(roundTrip.okRaw == trickyLyrics && roundTrip.existingRaw == trickyLyrics)
        #expect(roundTrip.okExec.outcome == MusicLyricsWriteOutcome(persistentID: Fixtures.pidA, status: .written(cloudStatus: .uploaded)))
        #expect(roundTrip.okExec.playbackPreservation == MusicLyricsPlaybackPreservation(
            action: .resumed, targetPersistentID: Fixtures.pidA, activePersistentID: Fixtures.pidA,
            priorState: .playing, priorPositionSeconds: 42.75, priorDurationSeconds: 215.5,
            priorPlaylist: .playlist(id: "AABBCCDDEEFF0011"), priorShuffleEnabled: true
        ))
        #expect(roundTrip.upToDateExec.outcome == MusicLyricsWriteOutcome(
            persistentID: Fixtures.pidA, status: .alreadyUpToDate(cloudStatus: .uploaded)
        ))
        #expect(roundTrip.upToDateExec.playbackPreservation == nil)
        #expect(roundTrip.skippedOutcome == MusicLyricsWriteOutcome(
            persistentID: Fixtures.pidA,
            status: .skippedExistingLyrics(existingPreview: trickyLyrics, cloudStatus: .uploaded)
        ))
    }

    private static func makeScriptReply(status: String, cloud: String, payload: String) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        list.insert(NSAppleEventDescriptor(string: status), at: 1)
        list.insert(NSAppleEventDescriptor(string: cloud), at: 2)
        list.insert(NSAppleEventDescriptor(string: payload), at: 3)
        return list
    }
}
