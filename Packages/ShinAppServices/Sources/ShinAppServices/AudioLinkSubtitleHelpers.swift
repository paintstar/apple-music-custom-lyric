import Foundation

/// 链接导入过程中顺带提取字幕的内部结果（永不阻断音频导入）。
struct AudioLinkSubtitleOutcome: Equatable, Sendable {
    var subtitles: [AudioLinkExtractedSubtitle]
    var notice: String?

    static let skipped = AudioLinkSubtitleOutcome(subtitles: [], notice: nil)
}

// MARK: - 视频人工 CC 字幕提取与扫描辅助（不含子进程原语）

extension LiveAudioLinkImportService {
    static let maxExtractedSubtitleCount = 12
    static let maxSubtitleFileBytes = 2 * 1_024 * 1_024

    static func buildYtdlpSubtitleArguments(
        url: URL,
        cookieSource: AudioCookieSource,
        outputTemplate: String,
        proxy: String? = nil
    ) -> [String] {
        var args: [String] = [
            "--skip-download",
            "--write-subs",
            "--sub-format", "vtt/srt/best",
            "--sub-langs", "all,-live_chat",
            "--no-playlist",
            "--newline"
        ]
        if let proxy, !proxy.isEmpty {
            args.append(contentsOf: ["--proxy", proxy])
        }
        switch cookieSource {
        case .none:
            break
        case .browser(let browser):
            args.append(contentsOf: ["--cookies-from-browser", browser.rawValue])
        case .cookiesFile(let cookieURL):
            args.append(contentsOf: ["--cookies", cookieURL.standardizedFileURL.path])
        }
        args.append(contentsOf: ["-o", outputTemplate, "--", url.absoluteString])
        return args
    }

    func extractSubtitlesIfRequested(
        context: DownloadContext,
        trimStart: String?,
        trimEnd: String?,
        onStage: @escaping @Sendable (AudioLinkImportStage) -> Void
    ) async throws -> AudioLinkSubtitleOutcome {
        guard context.request.extractSubtitles else {
            return .skipped
        }
        try checkNotCancelled()
        onStage(.extractingSubtitles)

        let subtitlesDir = context.tempDir.appendingPathComponent("subtitles", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: subtitlesDir, withIntermediateDirectories: true)
        } catch {
            return AudioLinkSubtitleOutcome(subtitles: [], notice: "字幕提取未成功，不影响音频导入")
        }

        let outputTemplate = subtitlesDir.appendingPathComponent("sub.%(ext)s").path
        let args = Self.buildYtdlpSubtitleArguments(
            url: context.url,
            cookieSource: context.request.cookieSource,
            outputTemplate: outputTemplate,
            proxy: context.normalizedProxy
        )

        let output: AudioProcessOutput
        do {
            output = try await processRunner.run(
                executableURL: context.ytdlpURL,
                arguments: args,
                environment: context.environment
            ) { _ in }
        } catch AudioLinkImportError.cancelled, is CancellationError {
            throw AudioLinkImportError.cancelled
        } catch {
            return AudioLinkSubtitleOutcome(subtitles: [], notice: "字幕提取未成功，不影响音频导入")
        }

        try checkNotCancelled()
        let trimStartMs = SubtitleToLRCConverter.parseTrimTimestampMs(trimStart)
        let trimEndMs = SubtitleToLRCConverter.parseTrimTimestampMs(trimEnd)
        let scanned = Self.scanAndConvertSubtitles(
            in: subtitlesDir,
            trimStartMs: trimStartMs,
            trimEndMs: trimEndMs
        )
        if output.terminationStatus != 0 {
            if !scanned.subtitles.isEmpty {
                return AudioLinkSubtitleOutcome(
                    subtitles: scanned.subtitles,
                    notice: "部分语种字幕受限，已保留成功提取的字幕轨"
                )
            }
            return AudioLinkSubtitleOutcome(subtitles: [], notice: "字幕提取未成功，不影响音频导入")
        }
        return scanned
    }

    static func scanAndConvertSubtitles(
        in directory: URL,
        trimStartMs: Int64? = nil,
        trimEndMs: Int64? = nil
    ) -> AudioLinkSubtitleOutcome {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        let candidates = items.filter { url in
            let isRegular = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true
            let ext = url.pathExtension.lowercased()
            return isRegular && (ext == "vtt" || ext == "srt")
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !candidates.isEmpty else {
            return AudioLinkSubtitleOutcome(subtitles: [], notice: "该视频未提供人工 CC 字幕")
        }

        var extracted: [AudioLinkExtractedSubtitle] = []
        for fileURL in candidates.prefix(maxExtractedSubtitleCount) {
            if let subtitle = convertSubtitleFile(
                at: fileURL,
                trimStartMs: trimStartMs,
                trimEndMs: trimEndMs
            ) {
                extracted.append(subtitle)
            }
        }

        guard !extracted.isEmpty else {
            return AudioLinkSubtitleOutcome(
                subtitles: [],
                notice: "字幕解析为空或不在裁剪区间内，不影响音频导入"
            )
        }
        return AudioLinkSubtitleOutcome(subtitles: extracted, notice: nil)
    }

    static func subtitleLanguageCode(fromFilename filename: String) -> String {
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        guard let dotIndex = stem.lastIndex(of: ".") else {
            return "und"
        }
        let candidate = String(stem[stem.index(after: dotIndex)...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, isValidSubtitleLanguageTag(candidate) else {
            return "und"
        }
        return candidate
    }

    static func subtitleDisplayName(forLanguageCode rawCode: String) -> String {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return "字幕 (und)" }
        let normalized = code.lowercased().replacingOccurrences(of: "_", with: "-")

        if let exact = exactLanguageDisplayName(for: normalized) {
            return "\(exact) (\(code))"
        }
        let prefix = normalized.split(separator: "-").first.map(String.init) ?? normalized
        if normalized.hasPrefix("zh-hans") || normalized.hasPrefix("zh-cn") || normalized.hasPrefix("zh-sg") {
            return "简体中文 (\(code))"
        }
        if normalized.hasPrefix("zh-hant") || normalized.hasPrefix("zh-tw")
            || normalized.hasPrefix("zh-hk") || normalized.hasPrefix("zh-mo") {
            return "繁体中文 (\(code))"
        }
        if let prefixName = exactLanguageDisplayName(for: prefix) {
            return "\(prefixName) (\(code))"
        }
        return "字幕 (\(code))"
    }

    private static func convertSubtitleFile(
        at fileURL: URL,
        trimStartMs: Int64?,
        trimEndMs: Int64?
    ) -> AudioLinkExtractedSubtitle? {
        if let fileSize = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           fileSize > maxSubtitleFileBytes {
            return nil
        }
        guard let data = try? Data(contentsOf: fileURL),
              data.count <= maxSubtitleFileBytes,
              let rawText = decodeSubtitleData(data) else {
            return nil
        }

        let converted = SubtitleToLRCConverter.convert(
            rawText,
            trimStartMs: trimStartMs,
            trimEndMs: trimEndMs
        )
        guard converted.lineCount > 0, !converted.lrcText.isEmpty else {
            return nil
        }

        let filename = fileURL.lastPathComponent
        let languageCode = subtitleLanguageCode(fromFilename: filename)
        let displayName = subtitleDisplayName(forLanguageCode: languageCode)
        let format = fileURL.pathExtension.lowercased()
        return AudioLinkExtractedSubtitle(
            languageCode: languageCode,
            displayName: displayName,
            format: format,
            lineCount: converted.lineCount,
            lrcText: converted.lrcText,
            sourceFilename: filename
        )
    }

    private static func decodeSubtitleData(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        return nil
    }

    private static func isValidSubtitleLanguageTag(_ tag: String) -> Bool {
        tag.unicodeScalars.allSatisfy { scalar in
            (0x30...0x39).contains(scalar.value)
                || (0x41...0x5A).contains(scalar.value)
                || (0x61...0x7A).contains(scalar.value)
                || scalar == "-"
                || scalar == "_"
        }
    }

    private static let exactLanguageNames: [String: String] = [
        "zh-hans": "简体中文", "zh-cn": "简体中文", "zh-sg": "简体中文", "chs": "简体中文",
        "zh-hant": "繁体中文", "zh-tw": "繁体中文", "zh-hk": "繁体中文", "zh-mo": "繁体中文", "cht": "繁体中文",
        "zh": "中文", "zho": "中文", "chi": "中文",
        "ja": "日语", "ja-jp": "日语", "jp": "日语", "jpn": "日语",
        "en": "英语", "en-us": "英语", "en-gb": "英语", "en-au": "英语", "en-ca": "英语", "eng": "英语",
        "ko": "韩语", "ko-kr": "韩语", "kor": "韩语",
        "fr": "法语", "fr-fr": "法语", "fra": "法语", "fre": "法语",
        "de": "德语", "de-de": "德语", "deu": "德语", "ger": "德语",
        "es": "西班牙语", "es-es": "西班牙语", "es-419": "西班牙语", "spa": "西班牙语",
        "pt": "葡萄牙语", "pt-br": "葡萄牙语", "pt-pt": "葡萄牙语", "por": "葡萄牙语",
        "ru": "俄语", "ru-ru": "俄语", "rus": "俄语",
        "it": "意大利语", "it-it": "意大利语", "ita": "意大利语",
        "vi": "越南语", "vie": "越南语",
        "th": "泰语", "tha": "泰语",
        "id": "印尼语", "ind": "印尼语"
    ]

    private static func exactLanguageDisplayName(for normalized: String) -> String? {
        exactLanguageNames[normalized]
    }
}
