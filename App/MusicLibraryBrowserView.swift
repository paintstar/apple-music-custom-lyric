import SwiftUI
import ShinAppleKit

struct MusicLibraryTrackReveal {
    let id = UUID()
    let destination: MusicLibraryDestination
    let trackKey: String
}

/// 同步自官方「音乐」App 的资料库浏览；所有行都来自公开脚本读取的记录。
struct MusicLibraryBrowserView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var browser: MusicLibraryBrowserModel
    @Binding var page: SidebarPage
    var bottomContentInset: CGFloat = 24
    var searchFocusRequest: Binding<UUID?>?
    var trackRevealRequest: Binding<MusicLibraryTrackReveal?>?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                toolbar(width: geometry.size.width)
                if let error = browser.errorMessage {
                    recoverableMessage(error)
                }
                if let error = browser.playbackError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                }
                content(width: geometry.size.width)
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .task { browser.startIfNeeded() }
        .onChange(of: searchFocusRequest?.wrappedValue, initial: true) { _, request in
            guard request != nil else { return }
            isSearchFocused = true
            searchFocusRequest?.wrappedValue = nil
        }
    }

    private func toolbar(width: CGFloat) -> some View {
        HStack(spacing: 8) {
            if browser.selectedGroupID != nil {
                Button { browser.selectGroup(nil) } label: {
                    Image(systemName: "chevron.left").frame(width: 32, height: 32)
                }
                .background(.ultraThinMaterial, in: Circle())
                .help("返回\(browser.destination.title)")
                .accessibilityLabel("返回\(browser.destination.title)")
            }
            Spacer(minLength: 8)
            Button { browser.reload() } label: {
                HStack(spacing: 6) {
                    if browser.isLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(browser.isLoading ? "同步中…" : "刷新")
                }
                .font(.callout.weight(.medium))
                .padding(.horizontal, 12)
                .frame(height: 34)
                .contentShape(Capsule())
            }
            .background(.ultraThinMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.75).allowsHitTesting(false) }
            .help("同步「音乐」资料库的新增、删除与变更并更新本地缓存")
            .accessibilityLabel("刷新音乐资料库")
            .disabled(browser.isLoading)
            searchField.frame(width: min(260, width * 0.52))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, width < 500 ? 16 : 24)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(browser.destination == .search ? "搜索资料库" : "在当前列表中查找", text: $browser.searchText)
                .textFieldStyle(.plain)
                .focused($isSearchFocused)
                .accessibilityLabel("搜索已同步音乐资料库")
            if !browser.searchText.isEmpty {
                Button { browser.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("清除搜索")
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(.primary.opacity(0.035), in: Capsule())
        .overlay { Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.75).allowsHitTesting(false) }
    }

    @ViewBuilder
    private func content(width: CGFloat) -> some View {
        if browser.isLoading && browser.tracks.isEmpty && !browser.isFolder {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在同步「音乐」资料库……").foregroundStyle(.secondary)
                Text("加载歌曲和播放列表，不会开始播放。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            scrollContent(width: width)
        }
    }

    private func scrollContent(width: CGFloat) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    libraryHeader(width: width)
                        .id("library-header")
                    if browser.isFolder {
                        folderRows
                    } else if (browser.destination == .artists || browser.destination == .albums)
                                && browser.selectedGroupID == nil {
                        groupGrid(width: width)
                    } else if browser.displayedTracks.isEmpty {
                        emptyState
                    } else {
                        tableHeader
                        // 封面和表头高度不同，不能参与歌曲行的惰性高度估算。
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(browser.displayedTracks) { track in
                                MusicLibraryTrackRow(browser: browser, track: track,
                                                     isSelected: browser.selectedTrackID == track.id,
                                                     isCurrent: model.snapshot.trackKey == track.trackRef,
                                                     isPlaying: model.snapshot.status == .playing,
                                                     onSelect: { browser.selectedTrackID = track.id },
                                                     onPlay: { browser.play(track) })
                                    .id(track.id)
                            }
                        }
                    }
                    syncFooter
                }
                .background(LibraryScrollPositionRecorder(browser: browser).allowsHitTesting(false))
                .padding(.horizontal, width < 500 ? 16 : 28)
                .padding(.bottom, bottomContentInset)
            }
            .onChange(of: trackRevealRequest?.wrappedValue?.id, initial: true) { _, _ in
                guard let request = trackRevealRequest?.wrappedValue, request.destination == browser.destination,
                      request.trackKey == model.snapshot.trackKey, browser.hasTrackRow(request.trackKey) else { return }
                browser.selectedTrackID = request.trackKey
                scroll.scrollTo(request.trackKey, anchor: .center)
                trackRevealRequest?.wrappedValue = nil
            }
        }
    }

    private func libraryHeader(width: CGFloat) -> some View {
        let side = min(220, max(96, width * 0.25))
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: width < 500 ? 18 : 30) {
                MusicLibraryArtworkView(browser: browser, trackRef: browser.displayedTracks.first?.trackRef,
                                        symbol: browser.destination.symbol)
                    .frame(width: side, height: side)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.10), radius: 12, x: 0, y: 5)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 10) {
                    Text(browser.title)
                        .font(width < 500 ? .title2.bold() : .largeTitle.bold())
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(browser.isFolder ? "播放列表文件夹" : "\(browser.displayedTracks.count) 首歌曲")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if case let .playlist(id) = browser.destination, !browser.isFolder {
                        MusicLibraryPlaylistSortMenu(browser: browser, playlistID: id, sort: browser.playlistSort)
                            .equatable()
                    }
                    if browser.destination == .search {
                        Text("搜索已同步的歌曲、艺人和专辑。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !browser.displayedTracks.isEmpty, !browser.isFolder {
                        HStack(spacing: 10) {
                            Button {
                                browser.playFromStart(shuffleEnabled: false, playbackStarted: model.playbackOptions.refreshAfterPlayback)
                            } label: {
                                Label("播放", systemImage: "play.fill")
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 4)
                            }
                            Button {
                                browser.playFromStart(shuffleEnabled: true, playbackStarted: model.playbackOptions.refreshAfterPlayback)
                            } label: {
                                Label("随机播放", systemImage: "shuffle")
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 4)
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(Color.appleMusicPink)
                        .disabled(browser.isPlayingRequest)
                        .padding(.top, 10)
                        if let batchModel = model.playlistBatchLyrics {
                            MusicLibraryBatchLyricsButtons(
                                batchModel: batchModel,
                                tracks: browser.displayedTracks,
                                listTitle: browser.title,
                                isFiltered: !browser.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                isPartialList: browser.isPartial,
                                isDisabled: model.isSwitchingStorage || model.isTerminating
                            )
                        }
                        HStack(spacing: 6) {
                            if browser.isPlayingRequest {
                                ProgressView().controlSize(.mini).accessibilityHidden(true)
                            }
                            Text(browser.isPlayingRequest ? "正在准备播放…" : "播放当前列表中的歌曲。")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                        // 固定说明行高度，准备与完成状态切换时不挤动歌曲列表。
                        .frame(height: 18, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let batchModel = model.playlistBatchLyrics {
                MusicLibraryBatchLyricsStatusView(batchModel: batchModel)
            }
        }
        .padding(.top, 24)
        .padding(.bottom, 32)
    }

    private var tableHeader: some View {
        HStack(spacing: 12) {
            Text("歌曲").frame(maxWidth: .infinity, alignment: .leading)
            Text("时长").frame(width: 44, alignment: .trailing)
            Color.clear.frame(width: 24)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.leading, 38)
        .padding(.trailing, 8)
        .padding(.bottom, 10)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("这里还没有歌曲。")
                .font(.headline)
            Text(emptyExplanation).foregroundStyle(.secondary)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 24)
    }

    private var emptyExplanation: String {
        if !browser.searchText.isEmpty { return "没有找到匹配内容。可以换一个关键词，或继续同步资料库中的其他歌曲。" }
        if browser.isPartial { return "当前分类中暂无已同步歌曲，继续同步可读取更多内容。" }
        return "在「音乐」App 中添加歌曲或播放列表后，点击右上角刷新。"
    }

    private func groupGrid(width: CGFloat) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: width < 500 ? 120 : 150), spacing: 20)], spacing: 24) {
            ForEach(browser.groups) { group in
                Button { browser.selectGroup(group.id) } label: {
                    VStack(alignment: .leading, spacing: 9) {
                        MusicLibraryArtworkView(browser: browser, trackRef: group.tracks.first?.trackRef,
                                                symbol: browser.destination.symbol)
                            .aspectRatio(1, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: browser.destination == .artists ? 80 : 10))
                        Text(group.title).font(.headline).lineLimit(1)
                        Text(group.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .help(group.title)
                .id("group:\(group.id)")
            }
        }
        .scrollTargetLayout()
    }

    private var folderRows: some View {
        VStack(spacing: 0) {
            ForEach(browser.childPlaylists) { playlist in
                Button { page = .music(.playlist(playlist.id)) } label: {
                    Label(playlist.name, systemImage: playlist.isFolder ? "folder" : "music.note.list")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.plain)
                Divider()
            }
            if browser.childPlaylists.isEmpty {
                Text("这个文件夹中没有可读取的播放列表。")
                    .foregroundStyle(.secondary).padding(.vertical, 24)
            }
        }
    }

    private var syncFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !browser.isFolder {
                Text(syncFooterSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let note = browser.syncStatusNote, !note.isEmpty {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if browser.hasMore {
                    Button(browser.isLoading ? "正在同步……" : "继续同步歌曲") { browser.loadMore() }
                        .disabled(browser.isLoading)
                }
            }
        }
        .padding(.top, 24)
    }

    private var syncFooterSummary: String {
        if browser.isPartial {
            return "正在同步 \(browser.tracks.count) / \(browser.totalCount) 首 · 搜索与分类将自动补全"
        }
        if let syncedAt = browser.lastSyncedAt {
            let timeText = syncedAt.formatted(
                Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
            )
            return "已同步 \(browser.tracks.count) 首 · 本地缓存已保存（\(timeText)）"
        }
        return "已同步 \(browser.tracks.count) 首 · 来自「音乐」App"
    }

    private func recoverableMessage(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message).font(.callout)
            HStack {
                Button("重试") { browser.reload() }.disabled(browser.isLoading)
                Button("自动化权限设置") { model.openAutomationSettings() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.orange.opacity(0.10))
    }
}

struct MusicLibraryStatusBar: View {
    @ObservedObject var browser: MusicLibraryBrowserModel

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(.bar)
        }
    }

    private var status: String {
        if browser.isFolder { return "\(browser.childPlaylists.count) 个播放列表" }
        if browser.isLoading && browser.isPartial {
            return "已同步 \(browser.tracks.count) / \(browser.totalCount) 首歌曲"
        }
        return "\(browser.displayedTracks.count) 首歌曲"
    }
}

/// 播放快照会刷新上层视图。仅在当前歌单或排序变化时更新原生菜单内容。
private struct MusicLibraryPlaylistSortMenu: View, Equatable {
    let browser: MusicLibraryBrowserModel
    let playlistID: String
    let sort: MusicLibraryPlaylistSort

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.browser === rhs.browser && lhs.playlistID == rhs.playlistID && lhs.sort == rhs.sort
    }

    var body: some View {
        let original = sort.field == .returnedOrder
        let ascendingTitle = original ? "正向" : "升序"
        let descendingTitle = original ? "反向" : "降序"
        Menu {
            Picker("排序依据", selection: Binding(get: { sort.field }, set: { field in
                setSort(MusicLibraryPlaylistSort(field: field, ascending: field != .dateAdded))
            })) {
                ForEach(MusicLibraryPlaylistSort.Field.allCases, id: \.self) { field in
                    Text(field.title).tag(field)
                }
            }
            Picker("排列方向", selection: Binding(get: { sort.ascending }, set: { ascending in
                setSort(MusicLibraryPlaylistSort(field: sort.field, ascending: ascending))
            })) {
                Text(ascendingTitle).tag(true)
                Text(descendingTitle).tag(false)
            }
            Divider()
            Text("排序仅作用于本应用，按歌单分别记住。")
            Text("不会自动同步官方界面当前的排序。")
            if sort.field == .dateAdded { Text("Music 提供的添加时间，不保证与官方最近添加显示或收藏时间一致。") }
        } label: {
            Label("\(sort.field.title) · \(sort.ascending ? ascendingTitle : descendingTitle)",
                  systemImage: "arrow.up.arrow.down")
                .font(.callout)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("播放列表排序")
        .help("默认保留脚本返回的歌单顺序；添加时间由 Music 提供，不保证与官方最近添加显示或收藏时间一致。")
    }

    private func setSort(_ newSort: MusicLibraryPlaylistSort) {
        guard browser.destination == .playlist(playlistID) else { return }
        browser.setPlaylistSort(newSort)
    }
}
