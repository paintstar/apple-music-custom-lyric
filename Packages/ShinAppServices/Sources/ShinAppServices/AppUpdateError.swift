import Foundation

/// 应用更新流程全中文类型化错误。
public enum AppUpdateError: LocalizedError, Equatable, Sendable {
    case invalidCurrentVersion(String)
    case networkFailed(String)
    case httpStatusError(statusCode: Int, message: String)
    case rateLimited(resetAt: Date?)
    case invalidReleasePayload(String)
    case noCompatibleAsset(architecture: String)
    case disallowedRedirectHost(String)
    case insecureURL(String)
    case downloadCancelled
    case downloadFailed(String)
    case missingSHA256Digest
    case checksumMismatch(expected: String, actual: String)
    case invalidDownloadDirectory(String)
    case extractionFailed(String)
    case invalidAppBundle(String)
    case codeSignatureInvalid(String)
    case installTargetNotWritable(String)
    case developmentBuildBlocked(String)
    case installerLaunchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCurrentVersion(let version):
            return "当前应用版本号格式无效（\(version)），无法比较更新。"
        case .networkFailed(let detail):
            return "检查更新时网络请求失败：\(detail)"
        case .httpStatusError(let statusCode, let message):
            return "更新服务器返回异常状态（HTTP \(statusCode)）：\(message)"
        case .rateLimited(let resetAt):
            if let resetAt, resetAt > Date() {
                let timeText = Self.formatResetTime(resetAt)
                return "当前网络出口 IP 触发 GitHub 匿名请求限流（预计 \(timeText) 恢复），请稍后重试或点击「GitHub 发布页」手动查看。"
            }
            return "当前网络出口 IP 触发 GitHub 匿名请求限流，请稍后重试或点击「GitHub 发布页」手动查看。"
        case .invalidReleasePayload(let detail):
            return "更新信息解析失败：\(detail)"
        case .noCompatibleAsset(let architecture):
            return "该版本暂未提供适用于当前架构（\(architecture)）的安装包。"
        case .disallowedRedirectHost(let host):
            return "已拦截未受信任的重定向域名：\(host)"
        case .insecureURL(let urlString):
            return "已拒绝不安全或格式无效的更新链接：\(urlString)"
        case .downloadCancelled:
            return "已取消安装包下载。"
        case .downloadFailed(let detail):
            return "安装包下载失败：\(detail)"
        case .missingSHA256Digest:
            return "发行版资产缺少有效的 SHA-256 校验摘要，为确保安全已阻止自动安装。"
        case .checksumMismatch(let expected, let actual):
            return "安装包 SHA-256 校验失败（预期 \(expected.prefix(12))…，实际 \(actual.prefix(12))…），已自动删除损坏文件。"
        case .invalidDownloadDirectory(let detail):
            return "下载目录不可用：\(detail)"
        case .extractionFailed(let detail):
            return "安装包解包失败：\(detail)"
        case .invalidAppBundle(let detail):
            return "安装包内应用结构或版本校验未通过：\(detail)"
        case .codeSignatureInvalid(let detail):
            return "新版本应用代码签名校验失败：\(detail)"
        case .installTargetNotWritable(let reason):
            return reason
        case .developmentBuildBlocked(let path):
            return "检测到当前为开发构建目录（\(path)），已阻止自动覆盖以免破坏工程构建产物。"
        case .installerLaunchFailed(let detail):
            return "启动应用替换安装脚本失败：\(detail)"
        }
    }

    // MARK: - GitHub 限流响应识别与回退错误合并

    static func non2xxError(response: HTTPURLResponse, data: Data, now: Date = Date()) -> AppUpdateError {
        if let rateLimit = detectRateLimit(response: response, data: data, now: now) {
            return rateLimit
        }
        let message = HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
        return .httpStatusError(statusCode: response.statusCode, message: message)
    }

    static func detectRateLimit(response: HTTPURLResponse, data: Data, now: Date = Date()) -> AppUpdateError? {
        guard response.statusCode == 403 || response.statusCode == 429 else { return nil }
        let remaining = response.value(forHTTPHeaderField: "X-RateLimit-Remaining")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let retryAfter = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isRateLimited = remaining == "0" ||
            (retryAfter?.isEmpty == false) ||
            response.statusCode == 429 ||
            payloadIndicatesRateLimit(data)
        guard isRateLimited else { return nil }
        return .rateLimited(resetAt: parseRateLimitResetDate(response: response, now: now))
    }

    static func mergeFallbackFailure(fallbackError: AppUpdateError, primaryRateLimit: AppUpdateError?) -> AppUpdateError {
        switch fallbackError {
        case .downloadCancelled, .disallowedRedirectHost, .insecureURL, .invalidReleasePayload:
            return fallbackError
        case let .rateLimited(fallbackReset):
            guard case let .rateLimited(primaryReset) = primaryRateLimit else {
                return .rateLimited(resetAt: fallbackReset)
            }
            if let lhs = primaryReset, let rhs = fallbackReset {
                return .rateLimited(resetAt: min(lhs, rhs))
            }
            return .rateLimited(resetAt: primaryReset ?? fallbackReset)
        default:
            return primaryRateLimit ?? fallbackError
        }
    }

    private static func payloadIndicatesRateLimit(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        if let dto = try? JSONDecoder().decode(RateLimitMessagePayload.self, from: data),
           let lower = dto.message?.lowercased() {
            return lower.contains("rate limit") || lower.contains("secondary rate limit")
        }
        if let snippet = String(data: data.prefix(16_384), encoding: .utf8)?.lowercased() {
            return snippet.contains("rate limit") ||
                snippet.contains("secondary rate limit") ||
                snippet.contains("too many requests")
        }
        return false
    }

    private static func parseRateLimitResetDate(response: HTTPURLResponse, now: Date) -> Date? {
        if let rawRetry = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRetry.isEmpty {
            if let seconds = TimeInterval(rawRetry), seconds > 0 {
                return now.addingTimeInterval(seconds)
            }
            if let httpDate = parseHTTPDate(rawRetry), httpDate > now {
                return httpDate
            }
        }
        if let rawReset = response.value(forHTTPHeaderField: "X-RateLimit-Reset")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let epoch = TimeInterval(rawReset),
           epoch > now.timeIntervalSince1970 {
            return Date(timeIntervalSince1970: epoch)
        }
        return nil
    }

    private static func parseHTTPDate(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: raw)
    }

    private static func formatResetTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

private struct RateLimitMessagePayload: Decodable {
    let message: String?
}
