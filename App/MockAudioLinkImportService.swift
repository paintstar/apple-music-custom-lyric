import Foundation
import ShinAppleKit
import ShinAppServices

/// Mock 模式使用的离线链接导入服务，避免测试或演示时启动真实下载器或访问网络。
struct MockAudioLinkImportService: AudioLinkImporting {
    private let importer: @Sendable (URL) async throws -> MusicLibraryImportedTrack

    init(importer: @escaping @Sendable (URL) async throws -> MusicLibraryImportedTrack) {
        self.importer = importer
    }

    func detectTools() async -> AudioToolAvailability {
        AudioToolAvailability(
            ytdlpURL: URL(fileURLWithPath: "/mock/bin/yt-dlp"),
            ffmpegURL: URL(fileURLWithPath: "/mock/bin/ffmpeg"),
            searchedPaths: ["/mock/bin"]
        )
    }

    func importFromLink(
        _ request: AudioLinkImportRequest,
        onStage: @escaping @Sendable (AudioLinkImportStage) -> Void
    ) async throws -> AudioLinkImportResult {
        try checkNotCancelled()
        onStage(.validating)
        try validateRequest(request)

        onStage(.downloading(progress: 0.45, detail: "[download]  45.0% (模拟模式)"))
        try await Task.sleep(for: .milliseconds(30))
        try checkNotCancelled()

        let extractedSubtitles = try await extractMockSubtitlesIfRequested(request, onStage: onStage)

        onStage(.tagging)
        let (tempDir, stagedURL) = try createStagedMockAudio()

        onStage(.importingToMusic)
        var imported = try await importStagedAudio(stagedURL, cleanupDir: tempDir)
        applyMetadataOverrides(request.metadata, to: &imported.track)

        let savedCopyURL = try saveLocalCopyIfRequested(
            stagedURL: stagedURL,
            request: request,
            fallbackTitle: imported.track.title,
            onStage: onStage
        )

        return AudioLinkImportResult(
            importedTrack: imported,
            savedCopyURL: savedCopyURL,
            keptInStaging: true,
            stagedFileURL: stagedURL,
            extractedSubtitles: extractedSubtitles,
            subtitleExtractionNotice: nil
        )
    }

    private func validateRequest(_ request: AudioLinkImportRequest) throws {
        let trimmed = request.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("-"),
              let inspection = AudioLinkURLNormalizer.inspect(trimmed) else {
            throw AudioLinkImportError.invalidURL
        }
        if let warning = inspection.formatWarning {
            throw AudioLinkImportError.unsupportedPlatformURL(detail: warning)
        }
        _ = try AudioLinkURLNormalizer.validateTrimRange(start: request.trimStart, end: request.trimEnd)
        _ = try AudioLinkURLNormalizer.normalizeProxy(request.proxy)

        if case let .cookiesFile(cookieURL) = request.cookieSource {
            guard cookieURL.isFileURL, FileManager.default.fileExists(atPath: cookieURL.path) else {
                throw AudioLinkImportError.invalidCookiesFile
            }
        }
    }

    private func extractMockSubtitlesIfRequested(
        _ request: AudioLinkImportRequest,
        onStage: @escaping @Sendable (AudioLinkImportStage) -> Void
    ) async throws -> [AudioLinkExtractedSubtitle] {
        guard request.extractSubtitles else { return [] }
        try checkNotCancelled()
        onStage(.extractingSubtitles)
        try await Task.sleep(for: .milliseconds(25))
        try checkNotCancelled()
        return Self.makeMockSubtitles()
    }

    private func createStagedMockAudio() throws -> (tempDir: URL, stagedURL: URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("shin-mock-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let stagedURL = tempDir.appendingPathComponent("shin-import-\(UUID().uuidString).m4a")
        try Data("mock-m4a-audio".utf8).write(to: stagedURL)
        return (tempDir, stagedURL)
    }

    private func importStagedAudio(
        _ stagedURL: URL,
        cleanupDir: URL
    ) async throws -> MusicLibraryImportedTrack {
        do {
            return try await importer(stagedURL)
        } catch {
            try? FileManager.default.removeItem(at: cleanupDir)
            throw AudioLinkImportError.musicImportFailed(
                detail: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
        }
    }

    private func applyMetadataOverrides(_ metadata: AudioLinkMetadata, to track: inout MusicLibraryTrack) {
        let trimmedTitle = metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = metadata.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAlbum = metadata.album.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty { track.title = trimmedTitle }
        if !trimmedArtist.isEmpty { track.artist = trimmedArtist }
        if !trimmedAlbum.isEmpty { track.album = trimmedAlbum }
    }

    private func saveLocalCopyIfRequested(
        stagedURL: URL,
        request: AudioLinkImportRequest,
        fallbackTitle: String,
        onStage: @escaping @Sendable (AudioLinkImportStage) -> Void
    ) throws -> URL? {
        guard let copyDir = request.keepCopyDirectory else { return nil }
        onStage(.savingCopy)
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)
        let trimmedTitle = request.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmedTitle.isEmpty ? fallbackTitle : trimmedTitle
        let cleaned = String(base.unicodeScalars.filter {
            $0 != "/" && $0 != ":" && !CharacterSet.controlCharacters.contains($0)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = cleaned.isEmpty ? "导入音频" : cleaned
        let target = copyDir.appendingPathComponent("\(safeName).m4a")
        if !FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.copyItem(at: stagedURL, to: target)
        }
        return target.standardizedFileURL
    }

    private func checkNotCancelled() throws {
        if Task.isCancelled {
            throw AudioLinkImportError.cancelled
        }
    }

    /// 原创虚构演示字幕（用于 `--mock` 模式体验视频 CC 字幕直导歌词）。
    private static func makeMockSubtitles() -> [AudioLinkExtractedSubtitle] {
        let jaLines = [
            "[00:04.200]窓辺の風がページの端をそっとめくる",
            "[00:10.800]遠い港の灯りが静かに揺れている",
            "[00:17.500]小さなメロディを胸の奥で繰り返す",
            "[00:24.100]まだ見ぬ朝へ紙飛行機を飛ばそう"
        ]
        let zhLines = [
            "[00:04.200]窗边的微风轻轻翻动书页的一角",
            "[00:10.800]远处港湾的灯火正在静静摇曳",
            "[00:17.500]把小小的旋律在心底反复哼唱",
            "[00:24.100]朝着未见的清晨放飞纸飞机吧"
        ]
        return [
            AudioLinkExtractedSubtitle(
                languageCode: "ja",
                displayName: "日语 (ja)",
                format: "vtt",
                lineCount: jaLines.count,
                lrcText: jaLines.joined(separator: "\n"),
                sourceFilename: "mock-video.ja.vtt"
            ),
            AudioLinkExtractedSubtitle(
                languageCode: "zh-Hans",
                displayName: "简体中文 (zh-Hans)",
                format: "vtt",
                lineCount: zhLines.count,
                lrcText: zhLines.joined(separator: "\n"),
                sourceFilename: "mock-video.zh-Hans.vtt"
            )
        ]
    }
}
