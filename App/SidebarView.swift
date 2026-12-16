import SwiftUI
import ShinAppleKit

/// 歌曲资料库、学习资料与设置共用导航；完整播放器属于展示模式，不替代浏览位置。
enum SidebarPage: Hashable {
    case music(MusicLibraryDestination)
    case library
    case vocabulary
    case audioLinkImport
    case settings
}

struct SidebarView: View {
    static let width: CGFloat = 216
    @Binding var selection: SidebarPage
    @ObservedObject var browser: MusicLibraryBrowserModel
    @EnvironmentObject private var model: AppModel
    let onEditLyrics: () -> Void
    var topContentInset: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: topContentInset + 12).accessibilityHidden(true)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    musicRow(.search)
                    sectionTitle("资料库")
                    musicRow(.recent)
                    musicRow(.artists)
                    musicRow(.albums)
                    musicRow(.songs)
                    sectionTitle("播放列表")
                    if browser.playlists.isEmpty {
                        Text(browser.isLoading ? "正在读取播放列表……" : "暂无可读取的播放列表")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                    }
                    ForEach(browser.playlists) { playlist in
                        row(.music(.playlist(playlist.id)), title: playlist.name,
                            symbol: playlist.isFolder ? "folder" : "music.note.list")
                    }
                    sectionTitle("学习")
                    row(.vocabulary, title: "单词本与笔记", symbol: "character.book.closed")
                    row(.library, title: "学习歌曲与备份", symbol: "text.book.closed")
                    actionRow("编辑当前歌词", symbol: "square.and.pencil", action: onEditLyrics)
                        .disabled(!model.canBeginLyricsEditing)
                    sectionTitle("导入")
                    row(.audioLinkImport, title: "从链接导入音频", symbol: "link.badge.plus")
                        .help("从音频或视频链接下载并导入歌曲")
                    Divider().padding(.vertical, 10)
                    row(.settings, title: "设置", symbol: "gearshape")
                    if model.isMock {
                        Label("模拟模式", systemImage: "ladybug")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .padding(12)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            Divider().opacity(0.6)
            SidebarVersionFooter(updateModel: model.appUpdate)
        }
        .background {
            VisualEffectBackground(material: .sidebar)
                .overlay {
                    LinearGradient(colors: [.blue.opacity(0.035), .teal.opacity(0.07)],
                                   startPoint: .top, endPoint: .bottom)
                }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.10), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .padding(8)
        .frame(width: Self.width)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 18)
            .padding(.bottom, 5)
    }

    private func musicRow(_ destination: MusicLibraryDestination) -> some View {
        row(.music(destination), title: destination.title, symbol: destination.symbol)
    }

    private func actionRow(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            rowLabel(title: title, symbol: symbol, isSelected: false)
        }
        .buttonStyle(.plain)
    }

    private func row(_ page: SidebarPage, title: String, symbol: String) -> some View {
        let isSelected = selection == page
        return Button { selection = page } label: {
            rowLabel(title: title, symbol: symbol, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .help(title)
    }

    private func rowLabel(title: String, symbol: String, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.title3).frame(width: 20)
            Text(title).lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.body.weight(isSelected ? .semibold : .regular))
        .foregroundStyle(isSelected ? Color.appleMusicPink : Color.primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(isSelected ? Color.primary.opacity(0.09) : .clear,
                    in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
    }
}

/// 侧栏底部固定版本条：展示当前版本号与更新状态徽标，点击打开更新弹窗或跳转到「关于与更新」。
private struct SidebarVersionFooter: View {
    @ObservedObject var updateModel: AppUpdateModel
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button {
            if updateModel.hasSidebarBadge {
                updateModel.openUpdateModal()
            } else {
                NotificationCenter.default.post(name: .shinSelectSettingsPage, object: SettingsCategory.about)
            }
        } label: {
            HStack(spacing: 8) {
                Text(updateModel.bundleInfo.displayVersion)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let badgeText = updateModel.sidebarBadgeLabel {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(badgeTint)
                            .frame(width: 6, height: 6)
                        Text(badgeText)
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(badgeTint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(badgeTint.opacity(0.14), in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(isHovered ? Color.primary.opacity(0.06) : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .help(updateModel.hasSidebarBadge ? "查看可用更新" : "查看版本信息与更新设置")
    }

    private var badgeTint: Color {
        if case .readyToInstall = updateModel.phase {
            return .green
        }
        if updateModel.isBusyDownloadingOrInstalling {
            return .indigo
        }
        return Color.appleMusicPink
    }
}
