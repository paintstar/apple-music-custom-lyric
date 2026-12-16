import Foundation

extension GitHubReleaseUpdateClient {
    struct ResolvedWebReleaseTag {
        let tagName: String
        let version: AppSemanticVersion
        let htmlURL: URL
    }

    struct WebAtomReleaseMetadata {
        let title: String?
        let notes: String
        let publishedAt: Date?
    }

    typealias AssetSelectionResult = (preferred: AppReleaseAsset?, hasUnsupportedArchitectureAssets: Bool)

    struct ReleaseAssetCandidate {
        let name: String
        let downloadURL: URL
        let sizeBytes: Int64
        let rawDigest: String?
    }

    private struct RankedAssetCandidate {
        let hasDigestRank, formatRank: Int
        let asset: AppReleaseAsset
    }

    // MARK: - URL 构造与标签校验

    static func makeHTTPSURL(host: String, percentEncodedPath: String, allowedHosts: Set<String>) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.percentEncodedPath = percentEncodedPath
        guard let url = components.url else { throw AppUpdateError.insecureURL("无法构造 GitHub Releases 请求地址。") }
        try validateURL(url, allowedHosts: allowedHosts)
        return url
    }

    static func makeGitHubWebURL(percentEncodedPath: String) throws -> URL {
        try makeHTTPSURL(host: githubHost, percentEncodedPath: percentEncodedPath, allowedHosts: [githubHost])
    }

    static func percentEncodePathSegment(_ segment: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]@+")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }

    static func extractWebReleaseTag(from finalURL: URL?) throws -> ResolvedWebReleaseTag {
        try validateURL(finalURL, allowedHosts: [githubHost])
        guard let finalURL else { throw AppUpdateError.insecureURL("空链接") }
        guard finalURL.path.hasPrefix(webReleaseTagPathPrefix) else {
            throw AppUpdateError.invalidReleasePayload("未能从 GitHub 发布页解析最新正式版标签。")
        }
        let rawTag = String(finalURL.path.dropFirst(webReleaseTagPathPrefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawTag.isEmpty, !rawTag.contains("/"), !rawTag.contains("\\"), !rawTag.contains(".."),
              rawTag.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw AppUpdateError.invalidReleasePayload("GitHub 发布页返回的版本标签格式不合法。")
        }
        guard let version = AppSemanticVersion(parsing: rawTag) else {
            throw AppUpdateError.invalidReleasePayload("无法解析发行版版本号：\(rawTag)")
        }
        let cleanPath = webReleaseTagPathPrefix + percentEncodePathSegment(rawTag)
        let cleanHTMLURL = (try? makeGitHubWebURL(percentEncodedPath: cleanPath)) ?? releasesPageURL
        return ResolvedWebReleaseTag(tagName: rawTag, version: version, htmlURL: cleanHTMLURL)
    }

    // MARK: - JSON 与 Web HTML / Atom 解析

    static func parseReleasePayload(_ data: Data, architecture: String) throws -> AppReleaseInfo {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let dto = try? decoder.decode(GitHubReleaseDTO.self, from: data) else {
            throw AppUpdateError.invalidReleasePayload("GitHub Releases JSON 结构不符合预期。")
        }
        if dto.draft == true { throw AppUpdateError.invalidReleasePayload("当前返回的发行版仍处于草稿状态。") }
        guard let version = AppSemanticVersion(parsing: dto.tagName) else {
            throw AppUpdateError.invalidReleasePayload("无法解析发行版版本号：\(dto.tagName)")
        }
        let htmlURL = URL(string: dto.htmlUrl).flatMap { url in
            (try? validateURL(url, allowedHosts: [githubHost])) != nil ? url : nil
        } ?? releasesPageURL

        let candidates: [ReleaseAssetCandidate] = dto.assets.compactMap { item in
            guard AppReleaseAsset.isSafeArchiveFileName(item.name),
                  let downloadURL = URL(string: item.browserDownloadUrl),
                  (try? validateURL(downloadURL, allowedHosts: allowedDownloadHosts)) != nil else {
                return nil
            }
            return ReleaseAssetCandidate(name: item.name, downloadURL: downloadURL, sizeBytes: item.size, rawDigest: item.digest)
        }
        let selection = selectPreferredAsset(from: candidates, version: version, architecture: architecture)
        let title = dto.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return AppReleaseInfo(
            tagName: dto.tagName, version: version, title: (title?.isEmpty == false) ? title! : dto.tagName,
            notes: dto.body ?? "", publishedAt: dto.publishedAt.flatMap(parseISO8601Date), htmlURL: htmlURL,
            preferredAsset: selection.preferred, hasUnsupportedArchitectureAssets: selection.hasUnsupportedArchitectureAssets
        )
    }

    static func parseExpandedAssetsHTML(_ data: Data, version: AppSemanticVersion, architecture: String) throws -> AssetSelectionResult {
        guard let html = String(data: data, encoding: .utf8) else {
            throw AppUpdateError.invalidReleasePayload("GitHub 发行版资产列表 HTML 编码无效。")
        }
        return selectPreferredAsset(from: WebReleaseHTMLParser.parseAssetCandidates(in: html), version: version, architecture: architecture)
    }

    static func parseReleasesAtomEntry(_ data: Data, matchingTag tagName: String) -> WebAtomReleaseMetadata? {
        guard !data.isEmpty else { return nil }
        let delegate = ReleasesAtomXMLDelegate(targetTag: tagName)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.delegate = delegate
        _ = parser.parse()

        guard let entry = delegate.matchedEntry else { return nil }
        let cleanedNotes = WebReleaseHTMLParser.convertHTMLToPlainText(entry.content)
        let publishedAt = entry.updated.flatMap { parseISO8601Date($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let trimmedTitle = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        return WebAtomReleaseMetadata(
            title: (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil,
            notes: cleanedNotes,
            publishedAt: publishedAt
        )
    }

    // MARK: - 统一资产优选

    private static func selectPreferredAsset(
        from candidates: [ReleaseAssetCandidate], version: AppSemanticVersion, architecture: String
    ) -> AssetSelectionResult {
        let archLower = architecture.lowercased()
        let verToken = "\(version.major).\(version.minor).\(version.patch)"
        var best: RankedAssetCandidate?
        var hasOtherArchAsset = false

        for item in candidates where AppReleaseAsset.isSafeArchiveFileName(item.name) {
            let lowerName = item.name.lowercased()
            let kind: AppReleaseArchiveKind = lowerName.hasSuffix(".zip") ? .zip : .dmg
            let digestHex = AppReleaseAsset.parseGitHubDigest(item.rawDigest)
            let asset = AppReleaseAsset(
                name: item.name, kind: kind, downloadURL: item.downloadURL, sizeBytes: item.sizeBytes, sha256Hex: digestHex
            )
            if let formatRank = assetPriority(lowerName: lowerName, kind: kind, verToken: verToken, archLower: archLower) {
                let hasDigestRank = asset.sha256Hex != nil ? 0 : 1
                let isBetter = best == nil ||
                    hasDigestRank < best!.hasDigestRank ||
                    (hasDigestRank == best!.hasDigestRank && formatRank < best!.formatRank)
                if isBetter {
                    best = RankedAssetCandidate(hasDigestRank: hasDigestRank, formatRank: formatRank, asset: asset)
                }
            } else if lowerName.contains("macos-") {
                hasOtherArchAsset = true
            }
        }
        return (best?.asset, best == nil && hasOtherArchAsset)
    }

    private static func assetPriority(lowerName: String, kind: AppReleaseArchiveKind, verToken: String, archLower: String) -> Int? {
        let isArchMatch = lowerName.contains("macos-\(archLower)")
        let isUniversal = lowerName.contains("macos-universal")
        let hasVersion = lowerName.contains("\(verToken)-macos-\(archLower)") || lowerName.contains("v\(verToken)-macos-\(archLower)")
        switch (kind, isArchMatch, isUniversal, hasVersion) {
        case (.zip, true, _, true): return 1
        case (.zip, true, _, false): return 2
        case (.zip, false, true, _): return 3
        case (.dmg, true, _, true): return 4
        case (.dmg, true, _, false): return 5
        case (.dmg, false, true, _): return 6
        default: return nil
        }
    }

    static func parseISO8601Date(_ raw: String) -> Date? {
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = frac.date(from: raw) { return date }
        let std = ISO8601DateFormatter()
        std.formatOptions = [.withInternetDateTime]
        return std.date(from: raw)
    }
}

// MARK: - GitHub Web HTML 与 Atom 解析辅助

private enum WebReleaseHTMLParser {
    private static func ciRegex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }
    private static let liBlockRegex = ciRegex("<li\\b[^>]*>([\\s\\S]*?)</li>")
    private static let hrefAttrRegex = ciRegex("href\\s*=\\s*(?:\"([^\"]+)\"|'([^']+)')")
    private static let sha256Regex = ciRegex("(?<![0-9a-fA-F])(sha256:[0-9a-fA-F]{64})(?![0-9a-fA-F])")
    private static let sizeRegex = ciRegex("(?:^|\\s)(\\d+(?:\\.\\d+)?)\\s*(Bytes|Byte|KiB|KB|MiB|MB|GiB|GB|B)(?=\\s|$)")
    private static let numericEntityRegex = ciRegex("&#(?:(x)([0-9a-fA-F]{1,6})|(\\d{1,7}));")
    private static let unitMultipliers: [String: Double] = [
        "b": 1, "byte": 1, "bytes": 1, "kb": 1024, "kib": 1024,
        "mb": 1_048_576, "mib": 1_048_576, "gb": 1_073_741_824, "gib": 1_073_741_824
    ]

    static func parseAssetCandidates(in html: String) -> [GitHubReleaseUpdateClient.ReleaseAssetCandidate] {
        guard let liBlockRegex else { return [] }
        let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
        return liBlockRegex.matches(in: html, options: [], range: fullRange).compactMap { match in
            guard let bodyRange = Range(match.range(at: 1), in: html) else { return nil }
            let liBody = String(html[bodyRange])
            guard let resolved = extractSafeAssetLink(in: liBody) else { return nil }
            return GitHubReleaseUpdateClient.ReleaseAssetCandidate(
                name: resolved.name, downloadURL: resolved.url,
                sizeBytes: extractApproximateByteSize(in: liBody), rawDigest: extractFirstGroup(sha256Regex, in: liBody)
            )
        }
    }

    private static func extractSafeAssetLink(in liBody: String) -> (name: String, url: URL)? {
        guard let hrefAttrRegex else { return nil }
        let nsRange = NSRange(liBody.startIndex..<liBody.endIndex, in: liBody)
        for match in hrefAttrRegex.matches(in: liBody, options: [], range: nsRange) {
            let groupRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard let swiftRange = Range(groupRange, in: liBody) else { continue }
            let rawHref = liBody[swiftRange].replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let valid = validateDownloadHref(rawHref) { return valid }
        }
        return nil
    }

    private static func validateDownloadHref(_ rawHref: String) -> (name: String, url: URL)? {
        guard !rawHref.contains("/archive/refs/tags/"),
              let parsed = URLComponents(string: rawHref),
              parsed.user == nil && parsed.password == nil,
              parsed.query == nil && parsed.fragment == nil else {
            return nil
        }
        if let host = parsed.host, !host.isEmpty {
            guard parsed.scheme?.lowercased() == "https", host.lowercased() == GitHubReleaseUpdateClient.githubHost else {
                return nil
            }
        } else if parsed.scheme != nil {
            return nil
        }

        let encodedPath = parsed.percentEncodedPath
        let prefix = GitHubReleaseUpdateClient.webAssetDownloadPathPrefix
        guard encodedPath.hasPrefix(prefix) else { return nil }

        let segments = encodedPath.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 2, !segments[0].isEmpty, !segments[1].isEmpty,
              let decodedTag = String(segments[0]).removingPercentEncoding,
              !decodedTag.isEmpty, decodedTag != ".", decodedTag != "..",
              !decodedTag.contains("/"), !decodedTag.contains("\\"),
              let decodedName = String(segments[1]).removingPercentEncoding,
              AppReleaseAsset.isSafeArchiveFileName(decodedName) else {
            return nil
        }

        var out = URLComponents()
        out.scheme = "https"
        out.host = GitHubReleaseUpdateClient.githubHost
        out.percentEncodedPath = encodedPath
        let allowedHosts = GitHubReleaseUpdateClient.allowedDownloadHosts
        guard let downloadURL = out.url,
              (try? GitHubReleaseUpdateClient.validateURL(downloadURL, allowedHosts: allowedHosts)) != nil else {
            return nil
        }
        return (decodedName, downloadURL)
    }

    private static func extractApproximateByteSize(in liBody: String) -> Int64 {
        guard let sizeRegex else { return 0 }
        let plain = liBody
            .replacingOccurrences(of: "&nbsp;", with: " ", options: .caseInsensitive)
            .replacingOccurrences(of: "&#160;", with: " ")
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        let plainRange = NSRange(plain.startIndex..<plain.endIndex, in: plain)
        guard let match = sizeRegex.firstMatch(in: plain, options: [], range: plainRange),
              let numRange = Range(match.range(at: 1), in: plain),
              let unitRange = Range(match.range(at: 2), in: plain),
              let value = Double(plain[numRange]), value >= 0,
              let multiplier = unitMultipliers[plain[unitRange].lowercased()] else {
            return 0
        }
        let product = value * multiplier
        guard product.isFinite, product < Double(Int64.max) else { return 0 }
        return Int64(product.rounded())
    }

    static func convertHTMLToPlainText(_ rawHTML: String) -> String {
        guard !rawHTML.isEmpty else { return "" }
        let ciOpts: String.CompareOptions = [.regularExpression, .caseInsensitive]
        var text = rawHTML.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        text = text.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: ciOpts)
        text = text.replacingOccurrences(of: "</li\\s*>", with: "\n", options: ciOpts)
        text = text.replacingOccurrences(of: "(?:[ \\t]*\\n)*[ \\t]*<li\\b[^>]*>[ \\t]*", with: "\n- ", options: ciOpts)
        text = text.replacingOccurrences(of: "</(?:p|h[1-6]|div|ul|ol|blockquote|pre|table|tr)\\s*>", with: "\n\n", options: ciOpts)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = unescapeHTMLEntities(text)

        var cleanedLines: [String] = []
        var blankRun = 0
        let hSpace = CharacterSet(charactersIn: " \t")
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: hSpace)
            if line.isEmpty {
                blankRun += 1
                if blankRun <= 1 && !cleanedLines.isEmpty { cleanedLines.append("") }
            } else {
                blankRun = 0
                cleanedLines.append(line)
            }
        }
        while cleanedLines.last?.isEmpty == true { cleanedLines.removeLast() }
        return cleanedLines.joined(separator: "\n")
    }

    private static func unescapeHTMLEntities(_ input: String) -> String {
        var result = input
        for (entity, replacement) in [
            ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'")
        ] {
            result = result.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
        }
        if let numericEntityRegex {
            let nsRange = NSRange(result.startIndex..<result.endIndex, in: result)
            for match in numericEntityRegex.matches(in: result, options: [], range: nsRange).reversed() {
                guard let fullRange = Range(match.range, in: result),
                      let scalar = decodeNumericScalar(match: match, in: result) else {
                    continue
                }
                result.replaceSubrange(fullRange, with: scalar.value == 0xA0 ? " " : String(Character(scalar)))
            }
        }
        return result.replacingOccurrences(of: "&amp;", with: "&", options: .caseInsensitive)
    }

    private static func decodeNumericScalar(match: NSTextCheckingResult, in text: String) -> UnicodeScalar? {
        let codePoint: UInt32?
        if match.range(at: 1).location != NSNotFound, let hexRange = Range(match.range(at: 2), in: text) {
            codePoint = UInt32(text[hexRange], radix: 16)
        } else if let decRange = Range(match.range(at: 3), in: text) {
            codePoint = UInt32(text[decRange], radix: 10)
        } else {
            codePoint = nil
        }
        guard let codePoint, let scalar = UnicodeScalar(codePoint),
              scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar) else {
            return nil
        }
        return scalar
    }

    private static func extractFirstGroup(_ regex: NSRegularExpression?, in text: String) -> String? {
        guard let regex,
              let match = regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..<text.endIndex, in: text)),
              let groupRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[groupRange])
    }
}

private final class ReleasesAtomXMLDelegate: NSObject, XMLParserDelegate {
    struct RawEntry {
        var id, title, updated: String?
        var content = ""
        var linkTags: [String] = []
    }

    private let targetTag: String
    private var elementStack: [String] = []
    private var currentEntry: RawEntry?
    private var fieldBuffer = ""
    private var isCapturingContent = false
    private(set) var matchedEntry: RawEntry?

    private var isDirectEntryField: Bool {
        elementStack.count == 3 && elementStack[0] == "feed" && elementStack[1] == "entry"
    }

    init(targetTag: String) { self.targetTag = targetTag }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String,
        namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
    ) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        elementStack.append(local)
        if elementStack == ["feed", "entry"] {
            currentEntry = RawEntry()
        } else if elementStack == ["feed", "entry", "link"], let href = attributeDict["href"],
                  let tag = Self.extractTagFromHref(href) {
            currentEntry?.linkTags.append(tag)
        } else if isDirectEntryField {
            if local == "content" {
                isCapturingContent = true
                fieldBuffer = ""
            } else if local == "id" || local == "title" || local == "updated" {
                fieldBuffer = ""
            }
        } else if isCapturingContent && elementStack.count > 3 {
            fieldBuffer += "<\(local)>"
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isCapturingContent || isDirectEntryField { fieldBuffer += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if isCapturingContent || isDirectEntryField, let text = String(data: CDATABlock, encoding: .utf8) {
            fieldBuffer += text
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        defer { if !elementStack.isEmpty { elementStack.removeLast() } }

        if isCapturingContent && elementStack.count > 3 {
            fieldBuffer += "</\(local)>"
            return
        }
        if isDirectEntryField {
            switch local {
            case "id": currentEntry?.id = fieldBuffer
            case "title": currentEntry?.title = fieldBuffer
            case "updated": currentEntry?.updated = fieldBuffer
            case "content":
                currentEntry?.content = fieldBuffer
                isCapturingContent = false
            default: break
            }
        } else if elementStack == ["feed", "entry"], let finished = currentEntry {
            currentEntry = nil
            if Self.entryMatches(finished, targetTag: targetTag) {
                matchedEntry = finished
                parser.abortParsing()
            }
        }
    }

    private static func extractTagFromHref(_ href: String) -> String? {
        let prefix = GitHubReleaseUpdateClient.webReleaseTagPathPrefix
        guard let path = URLComponents(string: href)?.path, path.hasPrefix(prefix) else { return nil }
        let tag = String(path.dropFirst(prefix.count))
        return tag.isEmpty ? nil : tag
    }

    private static func entryMatches(_ entry: RawEntry, targetTag: String) -> Bool {
        if !entry.linkTags.isEmpty { return entry.linkTags.contains(targetTag) }
        guard let rawID = entry.id?.trimmingCharacters(in: .whitespacesAndNewlines),
              rawID.hasPrefix("tag:github.com,"), let slashIdx = rawID.lastIndex(of: "/") else { return false }
        return String(rawID[rawID.index(after: slashIdx)...]) == targetTag
    }
}

// MARK: - 离线模拟客户端与 JSON DTO

/// 供 `--mock` 离线模式使用的更新客户端实现，绝不触网，默认返回当前已是最新版本。
public final class OfflineMockUpdateClient: AppUpdateNetworkFetching, Sendable {
    private let releaseInfo: AppReleaseInfo?

    public init(releaseInfo: AppReleaseInfo? = nil) { self.releaseInfo = releaseInfo }

    public func fetchLatestRelease(architecture: String, userAgentVersion: String) async throws -> AppReleaseInfo {
        if let releaseInfo { return releaseInfo }
        let current = AppSemanticVersion(parsing: userAgentVersion) ?? AppSemanticVersion(major: 0, minor: 0, patch: 0)
        return AppReleaseInfo(
            tagName: current.displayString, version: current, title: "ShinApple \(current.displayString)",
            notes: "", publishedAt: nil, htmlURL: GitHubReleaseUpdateClient.releasesPageURL,
            preferredAsset: nil, hasUnsupportedArchitectureAssets: false
        )
    }

    public func downloadAsset(
        _ asset: AppReleaseAsset, to destinationURL: URL, onProgress: @escaping @Sendable (AppUpdateDownloadProgress) -> Void
    ) async throws -> URL {
        throw AppUpdateError.downloadFailed("离线模拟模式下不支持真实下载更新包。")
    }
}

private struct GitHubReleaseDTO: Decodable {
    let tagName: String
    let name, body, publishedAt: String?
    let draft: Bool?
    let htmlUrl: String
    let assets: [GitHubAssetDTO]
}

private struct GitHubAssetDTO: Decodable {
    let name, browserDownloadUrl: String
    let size: Int64
    let digest: String?
}
