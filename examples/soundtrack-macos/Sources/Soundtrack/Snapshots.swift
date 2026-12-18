import AppKit
import SwiftUI

/// `--snapshot <dir>`: renders the main views offscreen to PNG (light + dark) so the layout can be
/// checked without opening a window on the user's screen.
enum Snapshots {
    private static var model: AppModel!

    @MainActor
    static func run(to directory: String) async {
        setvbuf(stdout, nil, _IONBF, 0)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        model = AppModel()
        model.start()
        let ready = await waitUntil(45) {
            if case .ready = model.backend.state { return true }
            if case .failed = model.backend.state { return true }
            return false
        }
        print("backend \(model.backend.state)")
        let scanStarted = Date()
        let scanned = await waitUntil(90) { model.library.library.isComplete && !model.library.albums.isEmpty }
        print("library \(model.library.albums.count) albums, complete=\(scanned) after \(String(format: "%.1f", Date().timeIntervalSince(scanStarted))) s")

        // A search with results, and a local track with lyrics playing (muted) for the player bar / lyrics window.
        model.search.enabled = Set(model.search.sources.filter { $0.short == "Migu" }.map(\.id))
        if model.search.enabled.isEmpty, let first = model.search.sources.first { model.search.enabled = [first.id] }
        model.search.noteSearched("陈奕迅")
        model.search.noteSearched("邓紫棋")
        model.search.query = "张国荣"
        model.search.run()
        _ = await waitUntil(30) { model.search.results.count >= 8 }
        print("search \(model.search.results.count) results")
        for track in model.search.results.prefix(3) where !model.store.isLiked(track) { model.store.toggleLike(track) }
        if model.store.playlists.isEmpty, let first = model.search.results.first {
            model.store.createPlaylist(named: "深夜歌单", tracks: [first] + Array(model.library.allTracks.prefix(2)))
        }
        model.player.player.isMuted = true
        if let track = model.library.allTracks.first(where: { $0.ext.lowercased() == "flac" && $0.hasLyric }) {
            model.player.play(model.library.allTracks.filter { $0.hasLyric }.prefix(12).map { $0 }, title: "本地音乐")
            model.player.jump(to: 0)
            if model.player.current?.key != track.key, let i = model.player.queue.firstIndex(where: { $0.key == track.key }) {
                model.player.jump(to: i)
            }
            _ = await waitUntil(10) { model.player.position > 2 && model.player.lyrics.lines.count > 5 }
            model.player.seek(to: 62)
            _ = await waitUntil(5) { model.player.position > 61 }
        }

        var warm: [String] = model.search.results.prefix(10).map(\.coverPath)
        warm += model.library.albums.prefix(30).map(\.coverPath)
        warm += model.library.albums.prefix(30).flatMap { $0.tracks.prefix(1).map(\.coverPath) }
        await withTaskGroup(of: Void.self) { group in
            for path in Set(warm) where !path.isEmpty { group.addTask { @MainActor in _ = await model.images.image(path) } }
        }
        print("covers warmed: \(model.images.count)")
        render(to: directory, name: "01-search", size: NSSize(width: 1280, height: 800), dark: false) {
            MainView().environmentObject(model)
        }
        render(to: directory, name: "02-search-dark", size: NSSize(width: 1280, height: 800), dark: true) {
            MainView().environmentObject(model)
        }
        model.selection = .library
        render(to: directory, name: "03-library", size: NSSize(width: 1280, height: 800), dark: false) { MainView().environmentObject(model) }
        if let album = model.library.albums.first(where: { $0.hasCover && $0.tracks.count >= 8 }) {
            model.libraryPath = [.album(album.id)]
            render(to: directory, name: "04-album", size: NSSize(width: 1280, height: 800), dark: false) { MainView().environmentObject(model) }
        }
        model.libraryPath = []
        model.selection = .liked
        render(to: directory, name: "05-liked-dark", size: NSSize(width: 1280, height: 800), dark: true) { MainView().environmentObject(model) }
        model.selection = .downloads
        render(to: directory, name: "06-downloads", size: NSSize(width: 1280, height: 800), dark: false) { MainView().environmentObject(model) }
        model.selection = .search
        render(to: directory, name: "07-lyrics", size: NSSize(width: 440, height: 640), dark: false) {
            LyricsView(player: model.player).environmentObject(model)
        }
        render(to: directory, name: "08-lyrics-dark", size: NSSize(width: 440, height: 640), dark: true) {
            LyricsView(player: model.player).environmentObject(model)
        }
        render(to: directory, name: "09-queue", size: NSSize(width: 380, height: 480), dark: false) {
            QueueView(player: model.player).environmentObject(model)
        }
        render(to: directory, name: "10-settings", size: NSSize(width: 560, height: 500), dark: false) {
            SettingsView().environmentObject(model)
        }
        render(to: directory, name: "11-setup", size: NSSize(width: 980, height: 620), dark: false) {
            SetupView(message: "找不到 musicdl 的运行环境（Python 解释器或 app.py）。请在设置里重新指定 musicdl 所在的文件夹。")
                .environmentObject(model)
        }

        // The pages added later: suggestions with a history, 最近播放, the other 本地音乐 views, 桌面歌词.
        render(to: directory, name: "12-suggestions", size: NSSize(width: 1280, height: 800), dark: false) {
            SuggestionsView().environmentObject(model)
        }
        model.selection = .recent
        render(to: directory, name: "13-recent", size: NSSize(width: 1280, height: 800), dark: false) { MainView().environmentObject(model) }
        model.selection = .library
        model.library.section = .songs
        render(to: directory, name: "14-library-songs", size: NSSize(width: 1280, height: 800), dark: false) { MainView().environmentObject(model) }
        model.library.section = .artists
        render(to: directory, name: "15-library-artists", size: NSSize(width: 1280, height: 800), dark: false) { MainView().environmentObject(model) }
        if let artist = model.library.artistGroups.first(where: { $0.name.contains("张国荣") }) {
            model.libraryPath = [.artist(artist.name)]
            render(to: directory, name: "16-artist", size: NSSize(width: 1280, height: 800), dark: false) { MainView().environmentObject(model) }
        }
        model.libraryPath = []
        model.library.section = .albums
        model.selection = .search
        let (line, next) = model.player.lyrics.current(model.player.lyricLine)
        let song = model.player.current.map { "\($0.songName) — \($0.singers)" } ?? "声轨"
        func strip(_ line: LyricLine?, _ next: LyricLine?) -> DesktopLyricsView {
            DesktopLyricsView(controller: model.desktopLyrics, line: line, next: next, upcoming: nil, title: song)
        }
        // The canvas is the size the panel would get, plus a margin.
        func canvas(_ line: LyricLine?, _ next: LyricLine?) -> NSSize {
            let size = DesktopLyricsController.measure(strip(line, next))
            return NSSize(width: max(size.width, 620) + 24, height: size.height + 24)
        }
        render(to: directory, name: "17-desktop-lyrics", size: canvas(line, next), dark: false, wallpaper: true) {
            strip(line, next)
        }
        render(to: directory, name: "18-desktop-lyrics-dark", size: canvas(line, next), dark: true, wallpaper: true) {
            strip(line, next)
        }
        // A line longer than the cap (760 pt) wraps instead of being cut.
        let long = LyricLine(id: 0, time: 0, text: String(repeating: "生活可以如此完美 ", count: 30), translation: "Life can be so perfect")
        render(to: directory, name: "18-desktop-lyrics-long", size: canvas(long, line), dark: true, wallpaper: true) {
            strip(long, line)
        }
        model.desktopLyrics.isHovering = true
        render(to: directory, name: "19-desktop-lyrics-hover", size: canvas(line, next), dark: false, wallpaper: true) {
            strip(line, next)
        }
        model.desktopLyrics.isHovering = false

        model.player.stop()
        model.backend.stop()
        print("snapshots written to \(directory)")
        Prefs.cleanTestState()
        exit(0)
    }

    @MainActor
    private static func render<V: View>(to directory: String, name: String, size: NSSize, dark: Bool, wallpaper: Bool = false,
                                        @ViewBuilder _ view: () -> V) {
        let background = wallpaper
            ? AnyShapeStyle(LinearGradient(colors: [Color(red: 0.98, green: 0.80, blue: 0.62), Color(red: 0.55, green: 0.62, blue: 0.90)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing))
            : AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
        let root = view().tint(Theme.accent).frame(width: size.width, height: size.height).background(background)
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = hosting.appearance
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.6))
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            print("cannot render \(name)")
            window.contentView = nil
            return
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let path = (directory as NSString).appendingPathComponent(name + ".png")
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
            print("wrote \(path)")
        }
        window.contentView = nil
    }

}
