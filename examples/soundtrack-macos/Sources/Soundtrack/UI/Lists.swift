import SwiftUI

struct LikedView: View {
    @ObservedObject var store: Store
    @EnvironmentObject var model: AppModel

    init(store: Store) {
        self.store = store
    }

    var body: some View {
        VStack(spacing: 0) {
            ListHeader(title: "我喜欢", subtitle: "\(store.liked.count) 首 · 点 ♥ 收藏的歌都在这里",
                       systemImage: "heart", tracks: store.liked, tint: .pink)
            if store.liked.isEmpty {
                ContentUnavailableView {
                    Label("还没有喜欢的歌曲", systemImage: "heart")
                } description: {
                    Text("搜索到喜欢的歌，点行尾的 ♥ 就会出现在这里")
                }
            } else {
                SongList(tracks: store.liked, title: "我喜欢", onRemove: { track in store.toggleLike(track) })
            }
        }
        .navigationTitle("我喜欢")
        .navigationSubtitle("\(store.liked.count) 首")
    }
}

/// 最近播放: what played in this app, newest first.
struct RecentView: View {
    @ObservedObject var store: Store
    @EnvironmentObject var model: AppModel

    init(store: Store) {
        self.store = store
    }

    var body: some View {
        VStack(spacing: 0) {
            ListHeader(title: "最近播放", subtitle: "\(store.recent.count) 首 · 最多记 \(Store.recentLimit) 首",
                       systemImage: "clock", tracks: store.recent, tint: .teal)
            if store.recent.isEmpty {
                ContentUnavailableView {
                    Label("还没有播放记录", systemImage: "clock")
                } description: {
                    Text("播过的歌会按顺序记在这里")
                }
            } else {
                SongList(tracks: store.recent, title: "最近播放",
                         onRemove: { track in store.recent.removeAll { $0.key == track.key } })
            }
        }
        .navigationTitle("最近播放")
        .navigationSubtitle("\(store.recent.count) 首")
        .toolbar {
            ToolbarItemGroup {
                Button(role: .destructive) { store.recent = [] } label: { Label("清空列表", systemImage: "trash") }
                    .disabled(store.recent.isEmpty)
                    .help("清空最近播放")
            }
        }
    }
}

struct PlaylistView: View {
    let playlist: Playlist
    @ObservedObject var store: Store
    @EnvironmentObject var model: AppModel

    init(playlist: Playlist, store: Store) {
        self.playlist = playlist
        self.store = store
    }

    var body: some View {
        VStack(spacing: 0) {
            ListHeader(title: playlist.name, subtitle: "\(playlist.tracks.count) 首", systemImage: "music.note.list",
                       tracks: playlist.tracks, tint: .indigo)
            if playlist.tracks.isEmpty {
                ContentUnavailableView {
                    Label("歌单还是空的", systemImage: "music.note.list")
                } description: {
                    Text("在歌曲上右键 →「收藏到歌单」即可加入")
                }
            } else {
                SongList(tracks: playlist.tracks, title: playlist.name, onRemove: { track in store.remove(track, from: playlist.id) })
            }
        }
        .navigationTitle(playlist.name)
        .navigationSubtitle("\(playlist.tracks.count) 首")
        .toolbar {
            ToolbarItemGroup {
                Button { model.renamePlaylist(playlist) } label: { Label("重命名", systemImage: "pencil") }
                Button(role: .destructive) { model.deletePlaylist(playlist) } label: { Label("删除歌单", systemImage: "trash") }
            }
        }
    }
}

struct DownloadsView: View {
    @ObservedObject var downloads: DownloadModel
    @ObservedObject var store: Store
    @EnvironmentObject var model: AppModel

    init(downloads: DownloadModel, store: Store) {
        self.downloads = downloads
        self.store = store
    }

    private var records: [DownloadRecord] { model.downloadRecords }

    var body: some View {
        List {
            if !downloads.active.isEmpty {
                Section("正在下载") {
                    ForEach(downloads.active) { item in
                        HStack(spacing: 12) {
                            CoverImage(path: item.track.coverPath, corner: 4).frame(width: 40, height: 40)
                            VStack(alignment: .leading, spacing: 6) {
                                Text("\(item.track.songName) — \(item.track.singers)").lineLimit(1)
                                ProgressView(value: item.fraction)
                                    .frame(height: 6)
                                HStack(spacing: 8) {
                                    Text(item.isError ? (item.message.isEmpty ? "下载失败" : item.message) : statusText(item))
                                        .foregroundStyle(item.isError ? Color.red : Color.secondary)
                                }
                                .font(.caption)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            Section("已下载 · \(records.count) 首") {
                if records.isEmpty {
                    Text("还没有下载的歌。搜索后点行尾的 ⭳ 就会下载到这里：\(model.config.downloads)")
                        .foregroundStyle(.secondary)
                }
                ForEach(records) { record in
                    HStack(spacing: 12) {
                        CoverImage(path: record.track.coverPath, corner: 4).frame(width: 40, height: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(record.track.songName).lineLimit(1)
                            HStack(spacing: 6) {
                                Text(record.track.singers).foregroundStyle(.secondary)
                                if !record.track.ext.isEmpty { TagView(text: record.track.ext.uppercased(), color: .secondary) }
                            }
                            .font(.caption)
                        }
                        Spacer()
                        Text((record.path as NSString).lastPathComponent)
                            .font(.caption).foregroundStyle(.tertiary).lineLimit(1).frame(maxWidth: 320, alignment: .trailing)
                            .help(record.path)
                        Button { model.play([record.track], title: "下载") } label: {
                            Image(systemName: "play.fill")
                        }
                        .buttonStyle(.borderless)
                        .help("播放")
                        Button("在 Finder 中显示") { model.revealDownload(record) }
                            .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.play([record.track], title: "下载") }
                }
            }
        }
        .listStyle(.inset)
        .navigationTitle("下载")
        .navigationSubtitle("\(records.count) 首")
    }

    private func statusText(_ item: ActiveDownload) -> String {
        if item.isDone { return "已完成 · \(fmtBytes(item.total))" }
        let percent = item.fraction > 0 ? "\(Int(item.fraction * 100))% · " : ""
        return percent + "\(fmtBytes(item.downloaded)) / \(fmtBytes(item.total)) · \(fmtBytes(item.speed))/s"
    }
}
