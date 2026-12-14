import Foundation

extension AIPromptBuilder {
    /// DeepSeek Search API 允许的最大查询词长度（1...128 Unicode 字符）。
    static let maxWebLyricsSearchQueryLength = 128
    /// 送入歌词清洗模型的网页 Markdown 最大字符上限，避免超长页面撑爆上下文。
    static let maxFetchedMarkdownLength = 24_000

    /// 构造仅包含歌名、歌手与 `"lyrics 歌词"` 关键词的安全检索词，清理换行并严格截断至 ≤ 128 Unicode 字符。
    static func buildWebLyricsSearchQuery(title: String, artist: String?) -> String {
        let cleanTitle = normalizeSingleLine(title)
        guard !cleanTitle.isEmpty else { return "" }
        let cleanArtist = normalizeSingleLine(artist)
        let subject = cleanArtist.isEmpty ? cleanTitle : "\(cleanTitle) \(cleanArtist)"
        let keywords = "lyrics 歌词"
        let full = "\(subject) \(keywords)"
        if full.unicodeScalars.count <= maxWebLyricsSearchQueryLength {
            return full
        }

        // 超长曲目名截断时保留尾部搜索关键词，同时保证不拆断字素簇且标量数 ≤ 128。
        let subjectBudget = maxWebLyricsSearchQueryLength - keywords.unicodeScalars.count - 1
        let truncatedSubject = truncateUnicode(subject, maxScalars: subjectBudget)
        return truncatedSubject.isEmpty ? keywords : "\(truncatedSubject) \(keywords)"
    }

    /// 构造网页歌词防幻觉清洗消息：仅做去噪与可选双语拆分，严禁补全缺失歌词或捏造时间戳。
    static func cleanWebLyricsMessages(
        pageTitle: String,
        pageURL: String,
        markdownContent: String,
        songTitle: String,
        artist: String?
    ) -> [AIChatMessage] {
        let system = """
        你是严谨的歌词文本清洗助手。请仅基于下方提供的「网页抓取正文（Markdown）」提取目标歌曲的歌词，并严格遵守以下规则：
        1. 只能从下方提供的网页抓取内容中提取歌词正文，去除网页导航、菜单、广告、评论、作词作曲页脚、分享按钮、推荐歌单等噪声。
        2. 严禁凭自身记忆编造、补全或改写网页中缺失的歌词段落；即使网页仅含部分段落，也只能输出网页中真实存在的段落，并在 warnings 中注明。
        3. 严禁捏造任何 LRC 时间戳（如 [00:12.34]）。除非网页原文里本身就带有效 [mm:ss] 时间戳，否则一律输出按行分隔的纯文本歌词。
        4. 若网页原文里本身同时提供原文歌词和对应译文，可分别输出 originalText 与 translatedText；若无对应译文，translatedText 必须为 null，严禁擅自翻译。
        5. 若网页内容为空、被反爬或登录墙拦截、或是无关页面导致不含该歌曲歌词，必须返回 "hasLyrics": false，将 originalText 置为空字符串，并在 reason 中说明原因。
        请严格仅返回一个 JSON 对象（不要输出额外说明文字），字段格式如下：
        {
          "hasLyrics": true,
          "originalText": "按行分隔的纯净歌词原文",
          "translatedText": "网页原本附带的对应译文，无则为 null",
          "warnings": ["可选风险提示，如网页仅含片段或包含双语对照"],
          "reason": "当 hasLyrics 为 false 时说明原因，否则为 null"
        }
        """

        let trimmedContent = markdownContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedContent: String
        if trimmedContent.count > maxFetchedMarkdownLength {
            let prefix = String(trimmedContent.prefix(maxFetchedMarkdownLength))
            boundedContent = "\(prefix)\n\n[正文已截断至前 \(maxFetchedMarkdownLength) 字符，严禁补全被截断的后续歌词]"
        } else {
            boundedContent = trimmedContent
        }

        let artistLine = OpenAICompatibleCodec.trimmedNilIfEmpty(artist) ?? "（未提供）"
        let cleanPageTitle = OpenAICompatibleCodec.trimmedNilIfEmpty(pageTitle) ?? "（无标题）"
        let user = """
        目标歌曲名称：\(songTitle)
        歌手名：\(artistLine)
        网页标题：\(cleanPageTitle)
        网页地址：\(pageURL)
        网页抓取正文（Markdown）：
        \(boundedContent)
        """
        return [
            AIChatMessage(role: "system", content: system),
            AIChatMessage(role: "user", content: user)
        ]
    }

    private static func normalizeSingleLine(_ value: String?) -> String {
        guard let value else { return "" }
        return value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func truncateUnicode(_ text: String, maxScalars: Int) -> String {
        guard maxScalars > 0 else { return "" }
        if text.unicodeScalars.count <= maxScalars {
            return text
        }
        var result = ""
        var scalarCount = 0
        for character in text {
            let nextCount = scalarCount + character.unicodeScalars.count
            if nextCount > maxScalars {
                break
            }
            result.append(character)
            scalarCount = nextCount
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
