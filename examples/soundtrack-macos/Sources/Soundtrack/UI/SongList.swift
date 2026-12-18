import SwiftUI

/// Column widths shared by the header and the rows so they line up.
enum Cols {
    static let index: CGFloat = 40
    static let cover: CGFloat = 34
    static let singer: CGFloat = 128
    static let album: CGFloat = 140
    static let time: CGFloat = 48
    static let size: CGFloat = 66
    static let source: CGFloat = 58
    static let actions: CGFloat = 96
}

struct SongListHeader: View {
    var showAlbum = true
    var showSize = true
    var showSource = true

    var body: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: Cols.index, height: 1)
            Color.clear.frame(width: Cols.cover, height: 1).padding(.trailing, 10)
            Text("歌曲").frame(maxWidth: .infinity, alignment: .leading)
            Text("歌手").frame(width: Cols.singer, alignment: .leading)
            if showAlbum { Text("专辑").frame(width: Cols.album, alignment: .leading) }
            Spacer(minLength: 8)
            Text("时长").frame(width: Cols.time, alignment: .trailing)
            if showSize { Text("大小").frame(width: Cols.size, alignment: .trailing) }
            if showSource { Text("来源").frame(width: Cols.source) }
            Color.clear.frame(width: Cols.actions, height: 1)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.04))
    }
}

/// The song table: a header row, lazy rows, and an optional footer (status / load-more marker).
struct SongList<Footer: View>: View {
    let tracks: [Track]
    var title: String
    var showAlbum = true
    var showSize = true
    var showSource = true
    var onRemove: ((Track) -> Void)?
    @ViewBuilder var footer: () -> Footer
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            SongListHeader(showAlbum: showAlbum, showSize: showSize, showSource: showSource)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { i, track in
                        SongRow(track: track, index: i, showAlbum: showAlbum, showSize: showSize, showSource: showSource,
                                player: model.player,
                                onPlay: { model.player.play(tracks, at: i, title: title) }, onRemove: onRemove)
                    }
                    footer()
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
        }
    }
}

extension SongList where Footer == EmptyView {
    init(tracks: [Track], title: String, showAlbum: Bool = true, showSize: Bool = true,
         showSource: Bool = true, onRemove: ((Track) -> Void)? = nil) {
        self.init(tracks: tracks, title: title, showAlbum: showAlbum, showSize: showSize,
                  showSource: showSource, onRemove: onRemove) { EmptyView() }
    }
}

struct SongRow: View {
    let track: Track
    let index: Int
    var showAlbum = true
    var showSize = true
    var showSource = true
    let onPlay: () -> Void
    let onRemove: ((Track) -> Void)?
    @EnvironmentObject private var model: AppModel
    @ObservedObject var player: PlayerCenter
    @State private var hover = false

    init(track: Track, index: Int, showAlbum: Bool = true, showSize: Bool = true, showSource: Bool = true,
         player: PlayerCenter, onPlay: @escaping () -> Void, onRemove: ((Track) -> Void)?) {
        self.track = track
        self.index = index
        self.showAlbum = showAlbum
        self.showSize = showSize
        self.showSource = showSource
        self.player = player
        self.onPlay = onPlay
        self.onRemove = onRemove
    }

    var isCurrent: Bool { player.current?.key == track.key }

    private var background: Color {
        if isCurrent { return Theme.accent.opacity(0.12) }
        return hover ? Color.primary.opacity(0.06) : .clear
    }

    var body: some View {
        HStack(spacing: 0) {
            IndexCell(index: index + 1, isCurrent: isCurrent, isPlaying: player.isPlaying, hover: hover, action: onPlay)
                .frame(width: Cols.index)
            CoverImage(path: track.coverPath, corner: 4)
                .frame(width: Cols.cover, height: Cols.cover)
                .padding(.trailing, 10)
            HStack(spacing: 6) {
                Text(track.songName)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .foregroundStyle(isCurrent ? Theme.accent : Color.primary)
                    .lineLimit(1)
                if track.qualityLabel == "SQ" { TagView(text: "SQ", color: .orange) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(track.singers).lineLimit(1).foregroundStyle(.secondary).frame(width: Cols.singer, alignment: .leading)
            if showAlbum {
                Text(track.album).lineLimit(1).foregroundStyle(.secondary).frame(width: Cols.album, alignment: .leading)
            }
            Spacer(minLength: 8)
            Text(fmtTime(track.durationSeconds)).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: Cols.time, alignment: .trailing)
            if showSize {
                Text(prettySize(track.fileSize)).monospacedDigit().foregroundStyle(.secondary).frame(width: Cols.size, alignment: .trailing)
            }
            if showSource { sourceTag.frame(width: Cols.source) }
            RowActions(track: track, onRemove: onRemove).frame(width: Cols.actions)
        }
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(background))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onPlay() }
        .onTapGesture(count: 1) {}
        .onHover { hover = $0 }
        .contextMenu { menu }
        .opacity(track.isPlayable ? 1 : 0.45)
        .help(track.isPlayable ? "" : "\(track.ext.uppercased()) 格式系统播放器无法解码")
    }

    private var sourceTag: some View {
        Group {
            if track.isLocal {
                TagView(text: "本地", color: .secondary)
            } else {
                Text(track.sourceLabel).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    @ViewBuilder private var menu: some View {
        Button("播放") { onPlay() }
        Button("下一首播放") { model.playNext(track) }
        Button("添加到队列") { model.addToQueue([track]) }
        Divider()
        Button(model.store.isLiked(track) ? "取消喜欢" : "喜欢") { model.toggleLike(track) }
        Menu("收藏到歌单") {
            ForEach(model.store.playlists) { playlist in
                Button(playlist.name) { model.add([track], to: playlist) }
            }
            Divider()
            Button("新建歌单…") { model.createPlaylist(with: [track]) }
        }
        if track.isLocal {
            Button("在 Finder 中显示") { model.revealInFinder(track) }
        } else {
            Button("下载") { model.download(track) }
        }
        if let onRemove {
            Divider()
            Button("从列表移除", role: .destructive) { onRemove(track) }
        }
    }
}

/// The leading cell: number, animated bars while this row plays, a play button on hover.
struct IndexCell: View {
    let index: Int
    let isCurrent: Bool
    let isPlaying: Bool
    let hover: Bool
    let action: () -> Void

    var body: some View {
        ZStack {
            if isCurrent {
                if isPlaying {
                    BarsIndicator()
                } else {
                    Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(Theme.accent)
                }
            } else if hover {
                Button(action: action) {
                    Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                        .frame(width: 26, height: 26).contentShape(Circle())
                }
                .buttonStyle(.plain)
            } else {
                Text("\(index)").monospacedDigit().font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(width: 30, height: 30)
    }
}

struct BarsIndicator: View {
    @State private var on = false
    private let heights: [CGFloat] = [10, 16, 7, 13, 9]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(heights.indices, id: \.self) { i in
                Capsule().fill(Theme.accent)
                    .frame(width: 2.5, height: on ? heights[i] : heights[i] * 0.4)
                    .animation(.easeInOut(duration: 0.45).repeatForever(autoreverses: true).delay(Double(i) * 0.12), value: on)
            }
        }
        .onAppear { on = true }
    }
}

struct RowActions: View {
    let track: Track
    let onRemove: ((Track) -> Void)?
    @EnvironmentObject var model: AppModel

    init(track: Track, onRemove: ((Track) -> Void)?) {
        self.track = track
        self.onRemove = onRemove
    }

    var body: some View {
        HStack(spacing: 2) {
            IconHoverButton(icon: "heart", help: "喜欢", active: model.store.isLiked(track), activeIcon: "heart.fill") {
                model.toggleLike(track)
            }
            IconHoverButton(icon: "plus", help: "添加到队列") { model.addToQueue([track]) }
            if !track.isLocal {
                IconHoverButton(icon: "arrow.down.circle", help: "下载") { model.download(track) }
            } else if onRemove == nil {
                IconHoverButton(icon: "folder", help: "在 Finder 中显示") { model.revealInFinder(track) }
            }
            if let onRemove {
                IconHoverButton(icon: "minus.circle", help: "从列表移除") { onRemove(track) }
            }
        }
    }
}
