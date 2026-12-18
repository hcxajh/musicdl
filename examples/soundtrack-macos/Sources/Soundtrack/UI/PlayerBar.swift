import SwiftUI

/// The bar at the bottom of the window: what plays, transport, progress, volume, lyrics, queue.
struct PlayerBar: View {
    /// Fixed, so the layout checks can tell where the columns have to end.
    static let height: CGFloat = 68

    @ObservedObject var player: PlayerCenter
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var scrubbing: Double?

    init(player: PlayerCenter) {
        self.player = player
    }

    var body: some View {
        HStack(spacing: 18) {
            nowPlaying.frame(width: 250, alignment: .leading)
            VStack(spacing: 4) {
                controls
                progress
            }
            .frame(maxWidth: .infinity)
            tools.frame(width: 272, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(height: Self.height)
        .background(.bar)
    }

    // MARK: Left: cover + title

    private var nowPlaying: some View {
        HStack(spacing: 10) {
            Button { openWindow(id: "lyrics") } label: {
                CoverImage(path: player.current?.coverPath ?? "", corner: 6)
                    .frame(width: 46, height: 46)
            }
            .buttonStyle(.plain)
            .help("打开歌词")
            VStack(alignment: .leading, spacing: 2) {
                Text(player.current?.songName ?? "声轨")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if let quality = player.current?.qualityLabel, !quality.isEmpty {
                        TagView(text: quality, color: quality == "SQ" ? .orange : .secondary)
                    }
                    Text(player.current?.singers ?? "选一首歌开始播放")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    // MARK: Middle: buttons + slider

    private var controls: some View {
        HStack(spacing: 18) {
            Button { player.mode = player.mode.next } label: {
                Image(systemName: player.mode.icon).font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(player.mode == .repeatAll ? Color.secondary : Theme.accent)
            .help(player.mode.label)

            Button(action: player.previous) { Image(systemName: "backward.fill").font(.system(size: 14)) }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .help("上一首（⌘←）")
                .disabled(!player.hasNext)

            Button(action: player.toggle) {
                ZStack {
                    Circle().fill(Theme.gradient).frame(width: 34, height: 34)
                    if player.isBuffering || player.isResolving {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .buttonStyle(.plain)
            .help("播放 / 暂停（空格）")

            Button(action: player.next) { Image(systemName: "forward.fill").font(.system(size: 14)) }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .help("下一首（⌘→）")
                .disabled(!player.hasNext)
        }
    }

    private var progress: some View {
        HStack(spacing: 8) {
            Text(fmtClock(scrubbing ?? player.position))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 42, alignment: .trailing)
            Slider(value: Binding(get: { scrubbing ?? player.position }, set: { scrubbing = $0 }),
                   in: 0...max(player.duration, 1)) { editing in
                if !editing, let target = scrubbing {
                    player.seek(to: target)
                    scrubbing = nil
                }
            }
            .controlSize(.small)
            Text(fmtClock(player.duration))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
        }
    }

    // MARK: Right: like, lyrics, queue, volume

    private var tools: some View {
        HStack(spacing: 4) {
            if let track = player.current {
                IconHoverButton(icon: "heart", help: "喜欢", active: model.store.isLiked(track), activeIcon: "heart.fill") {
                    model.toggleLike(track)
                }
                if !track.isLocal {
                    IconHoverButton(icon: "arrow.down.circle", help: "下载") { model.download(track) }
                }
            }
            Button { openWindow(id: "lyrics") } label: {
                Text("词").font(.system(size: 12, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.6), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .help("歌词（⌘L）")

            Button { model.toggleDesktopLyrics() } label: {
                Image(systemName: "macwindow").font(.system(size: 12))
                    .foregroundStyle(model.desktopLyrics.isShown ? Theme.accent : Color.primary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(model.desktopLyrics.isShown ? "关闭桌面歌词（⌘⇧L）" : "桌面歌词：悬浮在所有窗口之上（⌘⇧L）")

            Button { model.queueShown.toggle() } label: {
                Image(systemName: "list.bullet").font(.system(size: 13))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .help("播放队列")
            .popover(isPresented: $model.queueShown, arrowEdge: .top) {
                QueueView(player: player).environmentObject(model)
            }

            if player.sleepDeadline != nil {
                Button { model.setSleepTimer(minutes: nil) } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "moon.zzz.fill").font(.system(size: 10))
                        Text(fmtSleep(player.sleepRemaining)).font(.caption.monospacedDigit())
                    }
                    .foregroundStyle(Theme.accent)
                    .frame(height: 22)
                }
                .buttonStyle(.plain)
                .help("定时停止播放：还剩 \(fmtSleep(player.sleepRemaining))（点击取消）")
            }

            HStack(spacing: 6) {
                Image(systemName: volumeIcon).font(.system(size: 12)).foregroundStyle(.secondary)
                    .onTapGesture { player.volume = player.volume > 0 ? 0 : 0.8 }
                Slider(value: $player.volume, in: 0...1).controlSize(.small).frame(width: 86)
            }
            .help("音量")
        }
    }

    private var volumeIcon: String {
        if player.volume <= 0.001 { return "speaker.slash" }
        if player.volume < 0.4 { return "speaker.wave.1" }
        return "speaker.wave.2"
    }
}

/// "28:15" / "1:02:03" for a countdown.
func fmtSleep(_ seconds: TimeInterval) -> String {
    let total = Int(seconds.rounded(.up))
    if total >= 3600 {
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
    return String(format: "%d:%02d", total / 60, total % 60)
}
