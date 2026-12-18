import SwiftUI

/// The lyrics window (⌘L): synced lines, the current one highlighted, click a line to jump.
struct LyricsView: View {
    @ObservedObject var player: PlayerCenter
    @EnvironmentObject var model: AppModel

    init(player: PlayerCenter) {
        self.player = player
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if player.lyrics.lines.isEmpty {
                ContentUnavailableView("暂无歌词", systemImage: "music.note",
                                       description: Text(player.current == nil ? "还没有在播放的歌" : "这首歌没有配套的歌词"))
            } else {
                lines
            }
        }
        .frame(minWidth: 400, minHeight: 520)
    }

    private var header: some View {
        HStack(spacing: 12) {
            CoverImage(path: player.current?.coverPath ?? "", corner: 8).frame(width: 60, height: 60)
            VStack(alignment: .leading, spacing: 3) {
                Text(player.current?.songName ?? "声轨").font(.headline).lineLimit(1)
                Text(player.current?.singers ?? "").foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { model.toggleDesktopLyrics() } label: {
                Image(systemName: "macwindow").font(.system(size: 13))
                    .foregroundStyle(model.desktopLyrics.isShown ? Theme.accent : Color.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(model.desktopLyrics.isShown ? "关闭桌面歌词（⌘⇧L）" : "桌面歌词：悬浮在所有窗口之上（⌘⇧L）")
            Button { player.previous() } label: { Image(systemName: "backward.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).disabled(!player.hasNext)
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 15, weight: .semibold))
            }
            .buttonStyle(.plain).foregroundStyle(.primary)
            Button { player.next() } label: { Image(systemName: "forward.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).disabled(!player.hasNext)
        }
        .padding(16)
    }

    private var lines: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 16) {
                    ForEach(player.lyrics.lines) { line in
                        let current = player.lyricLine == line.id
                        VStack(spacing: 5) {
                            Text(line.text.isEmpty ? "♪" : line.text)
                                .font(.system(size: current ? 22 : 18, weight: current ? .bold : .regular))
                                .foregroundStyle(current ? Theme.accent : Color.secondary)
                            if !line.translation.isEmpty {
                                Text(line.translation)
                                    .font(.system(size: current ? 15 : 13))
                                    .foregroundStyle(current ? Theme.accent.opacity(0.85) : Color.secondary.opacity(0.85))
                            }
                        }
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .id(line.id)
                        .onTapGesture { player.seek(to: line.time) }
                        .animation(.easeInOut(duration: 0.25), value: current)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 220)
            }
            .onChange(of: player.lyricLine, initial: true) { _, line in
                guard player.lyrics.synced, let line else { return }
                withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(line, anchor: .center) }
            }
        }
    }
}

/// The queue popover: what plays next; click to jump, remove rows, clear.
struct QueueView: View {
    @ObservedObject var player: PlayerCenter
    @EnvironmentObject var model: AppModel

    init(player: PlayerCenter) {
        self.player = player
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("播放队列").font(.headline)
                Text("\(player.queue.count) 首").foregroundStyle(.secondary)
                Spacer()
                Button("清空") { player.clearQueue() }.disabled(player.queue.count <= 1)
            }
            .padding(14)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(player.queue.enumerated()), id: \.element.id) { i, track in
                            row(index: i, track: track)
                                .id(track.id)
                        }
                    }
                    .padding(8)
                }
                .onAppear {
                    if let current = player.current { proxy.scrollTo(current.id, anchor: .center) }
                }
            }
        }
        .frame(width: 380, height: 480)
    }

    private func row(index: Int, track: Track) -> some View {
        let isCurrent = index == player.index
        return HStack(spacing: 10) {
            Text("\(index + 1)").monospacedDigit().font(.caption)
                .foregroundStyle(isCurrent ? Theme.accent : Color.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.songName).font(.system(size: 13, weight: isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Theme.accent : Color.primary).lineLimit(1)
                Text(track.singers).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            IconHoverButton(icon: "xmark", help: "移除") { player.removeFromQueue(index) }
                .opacity(isCurrent ? 0 : 1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 6).fill(isCurrent ? Theme.accent.opacity(0.1) : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { player.jump(to: index) }
        .contextMenu {
            Button("移除") { player.removeFromQueue(index) }
            Button("清空其它") { clearOthers(keeping: index) }
        }
    }

    private func clearOthers(keeping index: Int) {
        for i in stride(from: player.queue.count - 1, through: 0, by: -1) where i != index {
            player.removeFromQueue(i)
        }
    }
}
