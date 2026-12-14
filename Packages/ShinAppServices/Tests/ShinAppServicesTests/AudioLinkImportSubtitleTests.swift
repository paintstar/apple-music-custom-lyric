import Foundation
import os
import ShinAppleKit
import Testing
@testable import ShinAppServices

@Suite("AudioLinkImportSubtitle")
struct AudioLinkImportSubtitleTests {

    @Test("extractSubtitles = false：跳过字幕提取阶段与子进程调用")
    func disabledSubtitleExtractionSkipsSubprocess() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let runner = SubtitleMockProcessRunner(mode: .writeSubtitles([:]))
        let service = makeService(runner: runner, root: root)
        let stages = OSAllocatedUnfairLock(initialState: [AudioLinkImportStage]())

        let result = try await service.importFromLink(
            AudioLinkImportRequest(
                urlString: "https://www.bilibili.com/video/BV1subOff01",
                extractSubtitles: false
            )
        ) { stage in
            stages.withLock { $0.append(stage) }
        }

        let calls = runner.recordedCalls
        #expect(calls.count == 2)
        #expect(calls[0].executableURL.lastPathComponent == "yt-dlp")
        #expect(calls[1].executableURL.lastPathComponent == "ffmpeg")
        #expect(!stages.withLock { $0 }.contains(.extractingSubtitles))
        #expect(result.extractedSubtitles.isEmpty)
        #expect(result.subtitleExtractionNotice == nil)
    }

    @Test("extractSubtitles = true：成功提取多语种 VTT/SRT 字幕、应用裁剪偏移并构造正确参数")
    func subtitleExtractionConvertsAndAppliesTrim() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let jaVTT = """
        WEBVTT

        00:02.000 --> 00:04.000
        裁剪前应被滤除

        00:06.500 --> 00:09.000
        朝の風テスト

        00:12.000 --> 00:15.000
        超出终点应滤除
        """
        let zhSRT = """
        1
        00:00:07,250 --> 00:00:09,500
        晨风测试句
        """

        let runner = SubtitleMockProcessRunner(
            mode: .writeSubtitles([
                "sub.ja.vtt": jaVTT,
                "sub.zh-Hans.srt": zhSRT
            ])
        )
        let service = makeService(runner: runner, root: root)
        let stages = OSAllocatedUnfairLock(initialState: [AudioLinkImportStage]())

        let result = try await service.importFromLink(
            AudioLinkImportRequest(
                urlString: "https://www.youtube.com/watch?v=demoSub001",
                cookieSource: .browser(.safari),
                trimStart: "00:05",
                trimEnd: "00:12",
                proxy: "127.0.0.1:7890",
                extractSubtitles: true
            )
        ) { stage in
            stages.withLock { $0.append(stage) }
        }

        #expect(stages.withLock { $0 }.contains(.extractingSubtitles))
        #expect(result.subtitleExtractionNotice == nil)
        #expect(result.extractedSubtitles.count == 2)

        let ja = result.extractedSubtitles[0]
        #expect(ja.id == "ja|sub.ja.vtt")
        #expect(ja.languageCode == "ja")
        #expect(ja.displayName == "日语 (ja)")
        #expect(ja.format == "vtt")
        #expect(ja.lineCount == 1)
        #expect(ja.lrcText == "[00:01.500]朝の風テスト")
        #expect(ja.sourceFilename == "sub.ja.vtt")

        let zh = result.extractedSubtitles[1]
        #expect(zh.id == "zh-Hans|sub.zh-Hans.srt")
        #expect(zh.languageCode == "zh-Hans")
        #expect(zh.displayName == "简体中文 (zh-Hans)")
        #expect(zh.format == "srt")
        #expect(zh.lineCount == 1)
        #expect(zh.lrcText == "[00:02.250]晨风测试句")

        let subtitleCall = runner.recordedCalls[1]
        #expect(subtitleCall.executableURL.lastPathComponent == "yt-dlp")
        #expect(subtitleCall.arguments.contains("--skip-download"))
        #expect(subtitleCall.arguments.contains("--write-subs"))
        #expect(!subtitleCall.arguments.contains("--write-auto-subs"))
        #expect(containsPair(subtitleCall.arguments, "--sub-format", "vtt/srt/best"))
        #expect(containsPair(subtitleCall.arguments, "--sub-langs", "all,-live_chat"))
        #expect(subtitleCall.arguments.contains("--no-playlist"))
        #expect(subtitleCall.arguments.contains("--newline"))
        #expect(containsPair(subtitleCall.arguments, "--proxy", "http://127.0.0.1:7890"))
        #expect(containsPair(subtitleCall.arguments, "--cookies-from-browser", "safari"))
        #expect(subtitleCall.arguments.suffix(2) == ["--", "https://www.youtube.com/watch?v=demoSub001"])
    }

    @Test("字幕命令失败或无字幕文件时不阻断音频导入，记录轻量中文提示")
    func subtitleFailureDoesNotBlockAudioImport() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 字幕提取非零退出码
        let failingRunner = SubtitleMockProcessRunner(mode: .failSubtitle(exitCode: 1))
        let failingService = makeService(runner: failingRunner, root: root)
        let failedSubResult = try await failingService.importFromLink(
            AudioLinkImportRequest(urlString: "https://example.com/no-sub-fail")
        ) { _ in }
        #expect(failedSubResult.importedTrack.track.title == "字幕测试曲目")
        #expect(failedSubResult.extractedSubtitles.isEmpty)
        #expect(failedSubResult.subtitleExtractionNotice == "字幕提取未成功，不影响音频导入")

        // 2. 字幕提取退出码 0，但无人工 CC 字幕文件
        let emptyRunner = SubtitleMockProcessRunner(mode: .writeSubtitles([:]))
        let emptyService = makeService(runner: emptyRunner, root: root)
        let emptySubResult = try await emptyService.importFromLink(
            AudioLinkImportRequest(urlString: "https://example.com/no-sub-empty")
        ) { _ in }
        #expect(emptySubResult.importedTrack.track.title == "字幕测试曲目")
        #expect(emptySubResult.extractedSubtitles.isEmpty)
        #expect(emptySubResult.subtitleExtractionNotice == "该视频未提供人工 CC 字幕")
    }

    @Test("多轨字幕部分失败（非零退出码但已落盘有效字幕）时保留成功轨并附温和提示")
    func partialSubtitleFailureRetainsSuccessfulTracks() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let partialRunner = SubtitleMockProcessRunner(
            mode: .partialSubtitles(
                [
                    "sub.ja.vtt": "WEBVTT\n\n00:01.000 --> 00:03.000\n保留成功的日语字幕句\n"
                ],
                exitCode: 1
            )
        )
        let partialService = makeService(runner: partialRunner, root: root)
        let partialResult = try await partialService.importFromLink(
            AudioLinkImportRequest(urlString: "https://example.com/partial-sub")
        ) { _ in }

        #expect(partialResult.importedTrack.track.title == "字幕测试曲目")
        #expect(partialResult.extractedSubtitles.count == 1)
        #expect(partialResult.extractedSubtitles[0].languageCode == "ja")
        #expect(partialResult.extractedSubtitles[0].lrcText == "[00:01.000]保留成功的日语字幕句")
        #expect(partialResult.subtitleExtractionNotice == "部分语种字幕受限，已保留成功提取的字幕轨")

        // 非零退出码且落盘文件无任何有效字幕时，回退为未成功提示。
        let brokenRunner = SubtitleMockProcessRunner(
            mode: .partialSubtitles(["sub.ja.vtt": "WEBVTT\n\nNOTE 无有效时间轴\n"], exitCode: 1)
        )
        let brokenService = makeService(runner: brokenRunner, root: root)
        let brokenResult = try await brokenService.importFromLink(
            AudioLinkImportRequest(urlString: "https://example.com/partial-sub-empty")
        ) { _ in }

        #expect(brokenResult.extractedSubtitles.isEmpty)
        #expect(brokenResult.subtitleExtractionNotice == "字幕提取未成功，不影响音频导入")
    }

    @Test("字幕提取阶段取消正常向上传播 AudioLinkImportError.cancelled")
    func subtitleExtractionPropagatesCancellation() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let cancelRunner = SubtitleMockProcessRunner(mode: .cancelSubtitle)
        let service = makeService(runner: cancelRunner, root: root)

        await #expect(throws: AudioLinkImportError.cancelled) {
            _ = try await service.importFromLink(
                AudioLinkImportRequest(urlString: "https://example.com/cancel-sub")
            ) { _ in }
        }
    }

    @Test("字幕目录扫描遵守最多 12 条与单文件 2 MiB 上限，以及语言展示名规则")
    func scanLimitsAndLanguageDisplayNames() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        for index in 1...14 {
            let padded = index < 10 ? "0\(index)" : "\(index)"
            let content = "WEBVTT\n\n00:01.000 --> 00:02.000\n第\(padded)轨测试句\n"
            let url = dir.appendingPathComponent("sub-\(padded).en.vtt")
            try Data(content.utf8).write(to: url)
        }
        // 超过 2 MiB 的文件应被跳过（排在最前以验证未计入有效结果）
        let oversized = "WEBVTT\n\n00:01.000 --> 00:02.000\n"
            + String(repeating: "A", count: LiveAudioLinkImportService.maxSubtitleFileBytes + 64)
        try Data(oversized.utf8).write(to: dir.appendingPathComponent("sub-00.xx.vtt"))

        let outcome = LiveAudioLinkImportService.scanAndConvertSubtitles(in: dir)
        // sub-00.xx.vtt 占了前 12 条名额中的第 1 个且超限被跳过，剩余 11 条有效
        #expect(outcome.subtitles.count == 11)
        #expect(outcome.notice == nil)

        #expect(LiveAudioLinkImportService.subtitleLanguageCode(fromFilename: "sub.ja.vtt") == "ja")
        #expect(LiveAudioLinkImportService.subtitleLanguageCode(fromFilename: "sub.zh-Hans.srt") == "zh-Hans")
        #expect(LiveAudioLinkImportService.subtitleLanguageCode(fromFilename: "sub.vtt") == "und")

        #expect(LiveAudioLinkImportService.subtitleDisplayName(forLanguageCode: "ja") == "日语 (ja)")
        #expect(LiveAudioLinkImportService.subtitleDisplayName(forLanguageCode: "zh-Hans") == "简体中文 (zh-Hans)")
        #expect(LiveAudioLinkImportService.subtitleDisplayName(forLanguageCode: "en") == "英语 (en)")
        #expect(LiveAudioLinkImportService.subtitleDisplayName(forLanguageCode: "xx") == "字幕 (xx)")
    }

    // MARK: - 测试辅助

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AudioLinkSubtitleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeService(runner: any AudioProcessRunning, root: URL) -> LiveAudioLinkImportService {
        LiveAudioLinkImportService(
            importer: { stagedURL in
                let track = MusicLibraryTrack(
                    persistentID: "B000000000002001",
                    title: "字幕测试曲目",
                    durationMs: 120_000,
                    isFavorite: false,
                    dateAdded: Date()
                )
                return MusicLibraryImportedTrack(track: track, resolvedFileURL: stagedURL)
            },
            executableResolver: { tool, _ in URL(fileURLWithPath: "/mock/bin/\(tool)") },
            processRunner: runner,
            stagingRootDirectory: root.appendingPathComponent("staging", isDirectory: true),
            temporaryRootDirectory: root.appendingPathComponent("tmp", isDirectory: true)
        )
    }

    private func containsPair(_ args: [String], _ flag: String, _ value: String) -> Bool {
        for index in 0..<max(0, args.count - 1) where args[index] == flag && args[index + 1] == value {
            return true
        }
        return false
    }
}

private final class SubtitleMockProcessRunner: AudioProcessRunning, @unchecked Sendable {
    enum Mode: Sendable {
        case writeSubtitles([String: String])
        case partialSubtitles([String: String], exitCode: Int32)
        case failSubtitle(exitCode: Int32)
        case cancelSubtitle
    }

    struct Call: Sendable {
        let executableURL: URL
        let arguments: [String]
    }

    private let mode: Mode
    private let calls = OSAllocatedUnfairLock(initialState: [Call]())

    init(mode: Mode) {
        self.mode = mode
    }

    var recordedCalls: [Call] { calls.withLock { $0 } }

    func run(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        onOutputLine: @escaping @Sendable (String) -> Void
    ) async throws -> AudioProcessOutput {
        calls.withLock { $0.append(Call(executableURL: executableURL, arguments: arguments)) }
        let tool = executableURL.lastPathComponent

        if tool == "yt-dlp", arguments.contains("--write-subs") {
            switch mode {
            case .failSubtitle(let exitCode):
                return AudioProcessOutput(terminationStatus: exitCode, stdout: "", stderr: "subtitle error")
            case .cancelSubtitle:
                throw AudioLinkImportError.cancelled
            case .writeSubtitles(let files):
                try writeSubtitleFiles(files, arguments: arguments)
                return AudioProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
            case .partialSubtitles(let files, let exitCode):
                try writeSubtitleFiles(files, arguments: arguments)
                return AudioProcessOutput(terminationStatus: exitCode, stdout: "", stderr: "partial subtitle failure")
            }
        }

        if tool == "yt-dlp" {
            if let outputIndex = arguments.firstIndex(of: "-o"),
               outputIndex + 1 < arguments.count {
                let path = arguments[outputIndex + 1].replacingOccurrences(of: "%(ext)s", with: "m4a")
                try Data("fake-audio".utf8).write(to: URL(fileURLWithPath: path))
            }
            return AudioProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
        }

        if tool == "ffmpeg", let outputPath = arguments.last {
            try Data("tagged-audio".utf8).write(to: URL(fileURLWithPath: outputPath))
            return AudioProcessOutput(terminationStatus: 0, stdout: "", stderr: "")
        }

        return AudioProcessOutput(terminationStatus: 1, stdout: "", stderr: "unexpected tool")
    }

    private func writeSubtitleFiles(_ files: [String: String], arguments: [String]) throws {
        guard let outputIndex = arguments.firstIndex(of: "-o"),
              outputIndex + 1 < arguments.count else {
            return
        }
        let templateURL = URL(fileURLWithPath: arguments[outputIndex + 1])
        let subtitlesDir = templateURL.deletingLastPathComponent()
        for (name, content) in files {
            try Data(content.utf8).write(to: subtitlesDir.appendingPathComponent(name))
        }
    }
}
