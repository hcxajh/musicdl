import SwiftUI

/// 本地音乐: 专辑 (one folder = one album), 歌曲 (every track) or 歌手 (grouped by artist tag),
/// plus a filter and play-all / shuffle / refresh.
struct LibraryView: View {
    @ObservedObject var library: LibraryModel
    @EnvironmentObject var model: AppModel

    init(library: LibraryModel) {
        self.library = library
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("本地音乐", selection: $library.section) {
                    ForEach(LibraryModel.Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 172)
                Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .help("音乐文件夹：\(library.library.root)" + (library.library.downloads.isEmpty ? "" : "\n播放器下载：\(library.library.downloads)"))
                Spacer()
                TextField("筛选歌曲、歌手、专辑", text: $library.filter)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            Divider()
            if !library.filter.trimmed.isEmpty {
                SongList(tracks: library.filteredTracks, title: "本地音乐")
            } else if library.section == .songs {
                SongList(tracks: library.allTracks, title: "本地音乐")
            } else if library.section == .artists {
                artistList
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 190), spacing: 18, alignment: .leading)],
                              alignment: .leading, spacing: 22) {
                        ForEach(library.albums) { album in
                            NavigationLink(value: LibraryRoute.album(album.id)) { AlbumCard(album: album) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(20)
                    if !library.library.isComplete, !library.albums.isEmpty {
                        ProgressView("正在读取歌手和时长…").padding(.bottom, 16)
                    }
                    if library.albums.isEmpty, !library.isLoading {
                        ContentUnavailableView {
                            Label("音乐文件夹里还没有歌", systemImage: "music.note")
                        } description: {
                            Text("用 musicdl 或这个播放器下载的歌曲会出现在这里。\n也可以把自己的歌按「歌手 / 专辑」放进文件夹，再点「刷新」。\n\(library.library.root)")
                        }
                    }
                    if let error = library.error {
                        Text(error).foregroundStyle(.secondary).padding(.bottom, 16)
                    }
                }
            }
        }
        .navigationTitle("本地音乐")
        .navigationSubtitle(library.section == .artists
                            ? "\(library.artistGroups.count) 位歌手 · \(library.allTracks.count) 首"
                            : "\(library.albums.count) 张专辑 · \(library.allTracks.count) 首")
        .toolbar {
            ToolbarItemGroup {
                Button { model.player.play(library.allTracks, title: "本地音乐") } label: { Label("播放全部", systemImage: "play.fill") }
                    .disabled(library.allTracks.isEmpty)
                    .help("播放全部")
                Button { model.player.play(library.allTracks, title: "本地音乐", shuffle: true) } label: { Label("随机播放", systemImage: "shuffle") }
                    .disabled(library.allTracks.isEmpty)
                    .help("随机播放")
                Button { Task { await library.refresh(reload: true) } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .help("刷新")
            }
        }
        .task { if library.isStale() { await library.refresh() } }
    }

    /// One row per artist tag; a tap leads to the artist's songs.
    private var artistList: some View {
        List {
            if !library.library.isComplete, !library.artistGroups.isEmpty {
                Text("正在读取歌手和时长…").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(library.artistGroups) { artist in
                NavigationLink(value: LibraryRoute.artist(artist.name)) {
                    HStack(spacing: 12) {
                        CoverImage(path: artist.coverPath, corner: 15).frame(width: 32, height: 32)
                        Text(artist.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        Spacer()
                        Text("\(artist.tracks.count) 首").font(.caption).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("播放") { model.player.play(artist.tracks, title: artist.name) }
                    Button("随机播放") { model.player.play(artist.tracks, title: artist.name, shuffle: true) }
                }
            }
            if library.artistGroups.isEmpty, !library.isLoading {
                Text("音乐文件夹里还没有歌：\(library.library.root)").foregroundStyle(.secondary)
            }
        }
        .listStyle(.inset)
    }

    private var summary: String {
        let hours = Int(library.totalDuration / 3600)
        var text = "\(library.albums.count) 张专辑 · \(library.allTracks.count) 首"
        if hours > 0 { text += " · 约 \(hours) 小时" }
        return text
    }
}

struct AlbumCard: View {
    let album: LibraryAlbum
    @EnvironmentObject var model: AppModel
    @State var hover = false

    init(album: LibraryAlbum) {
        self.album = album
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                CoverImage(path: album.coverPath, corner: 8)
                    .aspectRatio(1, contentMode: .fit)
                    .shadow(color: .black.opacity(hover ? 0.22 : 0.12), radius: hover ? 8 : 4, y: 3)
                if !album.kind.isEmpty {
                    TagView(text: album.kind, color: .white)
                        .background(Capsule().fill(Color.black.opacity(0.45)))
                        .padding(6)
                }
                if hover {
                    Button { model.player.play(album.tracks, title: album.title) } label: {
                        Circle().fill(Theme.gradient).frame(width: 36, height: 36)
                            .overlay(Image(systemName: "play.fill").foregroundStyle(.white))
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                }
            }
            Text(album.title).font(.callout.weight(.medium)).lineLimit(1)
            Text(album.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .onHover { hover = $0 }
    }
}

/// One album: big header, then its songs.
struct AlbumView: View {
    let album: LibraryAlbum
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ListHeader(title: album.title, subtitle: album.subtitle, systemImage: "opticaldisc", tracks: album.tracks,
                       tint: album.kind == "下载" ? .indigo : Theme.accent, coverPath: album.coverPath)
            SongList(tracks: album.tracks, title: album.title, showAlbum: false)
        }
        .navigationTitle(album.title)
    }
}

/// One artist (by the artist tag): every local song of theirs.
struct ArtistView: View {
    let artist: ArtistGroup
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ListHeader(title: artist.name, subtitle: "\(artist.tracks.count) 首", systemImage: "person.crop.circle",
                       tracks: artist.tracks, tint: .teal, coverPath: artist.coverPath)
            SongList(tracks: artist.tracks, title: artist.name)
        }
        .navigationTitle(artist.name)
    }
}
