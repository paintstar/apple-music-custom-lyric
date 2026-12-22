import SwiftUI
import ShinAppleKit

/// Apple Music 自定义歌词同步偏好（持久化于 UserDefaults，不写入本地歌词库备份）。
enum AppleMusicLyricsSyncSettings {
    /// 保存或导入歌词后是否自动同步到「音乐」自定义歌词（默认关闭，仅写入纯本地/已上传且无自定义歌词的曲目，绝不静默覆盖已有内容或 Apple Music 曲库曲目）。
    static let autoSyncPreferenceKey = "lyrics.appleMusicAutoSync"
    /// 写入「音乐」自定义歌词时的纯文本排版格式（默认原文 + 译文）。
    static let formatPreferenceKey = "lyrics.appleMusicFormat"

    static func currentAutoSyncEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: autoSyncPreferenceKey)
    }

    static func currentFormat(in defaults: UserDefaults = .standard) -> AppleMusicLyricsFormat {
        normalizedFormat(rawValue: defaults.string(forKey: formatPreferenceKey) ?? "")
    }

    static func normalizedFormat(rawValue: String) -> AppleMusicLyricsFormat {
        AppleMusicLyricsFormat(rawValue: rawValue) ?? .originalAndTranslation
    }
}

/// 设置页「播放与来源」分类下的 Apple Music 自定义歌词同步卡片。
struct AppleMusicLyricsSyncSettingsCard: View {
    @AppStorage(AppleMusicLyricsSyncSettings.autoSyncPreferenceKey)
    private var autoSyncEnabled = false
    @AppStorage(AppleMusicLyricsSyncSettings.formatPreferenceKey)
    private var formatRawValue = AppleMusicLyricsFormat.originalAndTranslation.rawValue

    private var formatBinding: Binding<AppleMusicLyricsFormat> {
        Binding(
            get: { AppleMusicLyricsSyncSettings.normalizedFormat(rawValue: formatRawValue) },
            set: { formatRawValue = $0.rawValue }
        )
    }

    var body: some View {
        SettingsSectionCard(title: "同步到 Apple Music 自定义歌词") {
            Toggle("保存或导入歌词时自动同步到「音乐」", isOn: $autoSyncEnabled)
            HStack(spacing: 10) {
                Text("写入排版格式：")
                Picker("写入排版格式", selection: formatBinding) {
                    ForEach(AppleMusicLyricsFormat.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 196, alignment: .leading)
                .accessibilityLabel("写入排版格式")
                .help("选择写入「音乐」自定义歌词时的纯文本排版格式（自动去除时间轴）")
            }
            Text("自动同步默认关闭；开启后仅对纯本地或已上传且在「音乐」中尚无自定义歌词的曲目自动写入，绝不静默覆盖已有自定义歌词或可能自带官方歌词的 Apple Music 订阅 / 匹配 / 已购曲目。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("写入为纯文本（自动去除时间轴），Mac 与 iPhone 均开启「同步资料库」后可同步至手机查看；Apple Music 曲库曲目需手动触发同步并确认后才可写入，部分订阅流媒体曲目仍可能受曲库限制无法写入。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
