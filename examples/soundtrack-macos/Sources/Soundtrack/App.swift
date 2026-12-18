import AppKit
import SwiftUI

struct SoundtrackApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView(backend: model.backend)
                .environmentObject(model)
                .tint(Theme.accent)
                .frame(minWidth: 980, minHeight: 620)
                .task { model.start() }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .sidebar) {
                Button("歌词窗口") { NotificationCenter.default.post(name: .openLyrics, object: nil) }
                    .keyboardShortcut("l", modifiers: .command)
                Button("桌面歌词") { model.desktopLyrics.toggle() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Button(model.desktopLyrics.isLocked ? "解锁桌面歌词" : "锁定桌面歌词") {
                    model.desktopLyrics.isLocked.toggle()
                }
                .disabled(!model.desktopLyrics.isShown)
                Divider()
                Menu(timerTitle) {
                    ForEach([15.0, 30, 60, 90], id: \.self) { minutes in
                        Button("\(Int(minutes)) 分钟后停止") { model.setSleepTimer(minutes: minutes) }
                    }
                    Divider()
                    Button("取消定时") { model.setSleepTimer(minutes: nil) }
                        .disabled(model.player.sleepDeadline == nil)
                }
            }
        }
        Window("歌词", id: "lyrics") {
            LyricsView(player: model.player)
                .environmentObject(model)
                .tint(Theme.accent)
        }
        .windowResizability(.contentSize)
        Settings {
            SettingsView()
                .environmentObject(model)
                .tint(Theme.accent)
        }
    }

    private var timerTitle: String {
        guard let deadline = model.player.sleepDeadline else { return "定时停止播放" }
        return "定时停止播放 · 还剩 \(fmtClock(max(0, deadline.timeIntervalSinceNow)))"
    }
}

/// Right-clicking the Dock icon offers the transport controls and desktop lyrics.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        guard let model = AppModel.shared else { return menu }
        let player = model.player
        if let track = player.current {
            let title = menu.addItem(withTitle: "\(track.songName) — \(track.singers)", action: nil, keyEquivalent: "")
            title.isEnabled = false
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: player.isPlaying ? "暂停" : "播放", action: #selector(toggle), keyEquivalent: "")
        let previous = menu.addItem(withTitle: "上一首", action: #selector(previous), keyEquivalent: "")
        previous.isEnabled = player.hasNext
        let next = menu.addItem(withTitle: "下一首", action: #selector(next), keyEquivalent: "")
        next.isEnabled = player.hasNext
        menu.addItem(.separator())
        menu.addItem(withTitle: model.desktopLyrics.isShown ? "关闭桌面歌词" : "桌面歌词",
                     action: #selector(desktopLyrics), keyEquivalent: "")
        return menu
    }

    @objc private func toggle() { AppModel.shared?.player.toggle() }
    @objc private func previous() { AppModel.shared?.player.previous() }
    @objc private func next() { AppModel.shared?.player.next() }
    @objc private func desktopLyrics() { AppModel.shared?.desktopLyrics.toggle() }
}

// MARK: - Root

struct RootView: View {
    @ObservedObject var backend: BackendManager
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    init(backend: BackendManager) {
        self.backend = backend
    }

    var body: some View {
        Group {
            switch backend.state {
            case .ready:
                MainView()
            case .failed(let message):
                SetupView(message: message)
            default:
                VStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    Text("正在启动音乐服务…").foregroundStyle(.secondary)
                    if backend.slowStart {
                        Text("第一次启动时，macOS 可能会询问是否允许访问「文稿」文件夹——请点「允许」。")
                            .font(.callout).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.2), value: model.toastMessage)
        .overlay(alignment: .top) { ToastView() }
        .sheet(item: $model.prompt) { prompt in PromptSheet(prompt: prompt) }
        .onReceive(NotificationCenter.default.publisher(for: .openLyrics)) { _ in openWindow(id: "lyrics") }
    }
}

struct MainView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        // The player bar sits below the split view instead of floating over it: the sidebar column does not
        // take over such an inset, so it would run on under the bar and hide its last rows behind it.
        VStack(spacing: 0) {
            NavigationSplitView {
                SidebarView(store: model.store, library: model.library)
                    .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 280)
            } detail: {
                DetailView()
            }
            .navigationSplitViewStyle(.balanced)
            PlayerBar(player: model.player)
        }
    }
}

struct DetailView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationStack(path: $model.libraryPath) {
            Group {
                switch model.selection ?? .search {
                case .search:
                    SearchView(search: model.search)
                case .liked:
                    LikedView(store: model.store)
                case .recent:
                    RecentView(store: model.store)
                case .library:
                    LibraryView(library: model.library)
                case .downloads:
                    DownloadsView(downloads: model.downloads, store: model.store)
                case .playlist(let id):
                    if let playlist = model.store.playlist(id) {
                        PlaylistView(playlist: playlist, store: model.store)
                    } else {
                        ContentUnavailableView("歌单不存在", systemImage: "music.note.list")
                    }
                }
            }
            .navigationDestination(for: LibraryRoute.self) { route in
                switch route {
                case .album(let id):
                    if let album = model.library.album(id) {
                        AlbumView(album: album)
                    } else {
                        ContentUnavailableView("没有这张专辑", systemImage: "opticaldisc", description: Text("刷新本地音乐后再试"))
                    }
                case .artist(let name):
                    if let artist = model.library.artist(name) {
                        ArtistView(artist: artist)
                    } else {
                        ContentUnavailableView("没有这位歌手", systemImage: "person.crop.circle", description: Text("刷新本地音乐后再试"))
                    }
                }
            }
        }
        .onChange(of: model.selection) { model.libraryPath = [] }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @ObservedObject var store: Store
    @ObservedObject var library: LibraryModel
    @EnvironmentObject var model: AppModel

    init(store: Store, library: LibraryModel) {
        self.store = store
        self.library = library
    }

    var body: some View {
        List(selection: $model.selection) {
            Section {
                Label("发现音乐", systemImage: "magnifyingglass").tag(SidebarItem.search)
            }
            // `.tag` has to come last: a row whose tag is wrapped by `.badge` or `.contextMenu` cannot be selected.
            Section("我的音乐") {
                Label("我喜欢", systemImage: "heart").badge(store.liked.count).tag(SidebarItem.liked)
                Label("最近播放", systemImage: "clock").badge(store.recent.count).tag(SidebarItem.recent)
                Label("本地音乐", systemImage: "music.note").badge(library.allTracks.count).tag(SidebarItem.library)
                Label("下载", systemImage: "arrow.down.circle").badge(model.downloadRecords.count).tag(SidebarItem.downloads)
            }
            Section("创建的歌单") {
                ForEach(store.playlists) { playlist in
                    Label(playlist.name, systemImage: "music.note.list")
                        .badge(playlist.tracks.count)
                        .contextMenu {
                            Button("重命名…") { model.renamePlaylist(playlist) }
                            Button("删除歌单", role: .destructive) { model.deletePlaylist(playlist) }
                        }
                        .tag(SidebarItem.playlist(playlist.id))
                }
                Button { model.createPlaylist() } label: {
                    Label("新建歌单", systemImage: "plus").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("声轨")
        .safeAreaInset(edge: .bottom) {
            if case .ready(let port) = model.backend.state {
                Text("音乐服务 · 127.0.0.1:\(port)")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 6)
            }
        }
    }
}
