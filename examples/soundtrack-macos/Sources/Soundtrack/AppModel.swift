import AppKit
import Combine
import Foundation
import SwiftUI

extension Notification.Name {
    static let openLyrics = Notification.Name("Soundtrack.openLyrics")
}

/// Everything the UI needs in one object: the backend process, the API, the player and the stores.
@MainActor
final class AppModel: ObservableObject {
    /// The model of the running app (the Dock menu reaches it through here).
    weak static var shared: AppModel?

    @Published var config: BackendConfig
    @Published var selection: SidebarItem? = .search
    @Published var libraryPath: [LibraryRoute] = []
    @Published var toastMessage: String?
    @Published var queueShown = false
    @Published var prompt: TextPrompt?

    let backend = BackendManager()
    let api = APIClient()
    let images = ImageStore()
    let store = Store()
    let player = PlayerCenter()
    let search = SearchModel()
    let library = LibraryModel()
    let downloads = DownloadModel()
    let nowPlaying = NowPlayingManager()
    let desktopLyrics = DesktopLyricsController()

    private var cancellables = Set<AnyCancellable>()
    private var toastTask: Task<Void, Never>?
    private var artworkKey = ""
    private var artwork: NSImage?
    private var started = false

    init() {
        config = BackendConfig.load()
        Self.shared = self
        search.model = self
        library.model = self
        downloads.model = self
        // Views that only observe `model` re-render when a child changes.
        let children = [backend.objectWillChange, store.objectWillChange, player.objectWillChange,
                        search.objectWillChange, library.objectWillChange, downloads.objectWillChange,
                        desktopLyrics.objectWillChange]
        for child in children {
            child.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        }
        backend.onReady = { [weak self] url in self?.backendReady(url) }
        player.resolveTrack = { [weak self] track in
            guard let self else { throw APIError.noBackend }
            return try await self.api.resolve(track)
        }
        player.fetchLyrics = { [weak self] track in
            guard let self else { return nil }
            return try? await self.api.lyric(track.lyricPath)
        }
        player.onFailure = { [weak self] message in self?.toast(message) }
        player.onTrackStart = { [weak self] track in self?.store.recordPlayed(track) }
        player.onProgress = { [weak self] track, position, duration, playing in
            self?.reportNowPlaying(track, position: position, duration: duration, playing: playing)
        }
    }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true
        player.restore()
        installKeys()
        nowPlaying.onToggle = { [weak self] in self?.player.toggle() }
        nowPlaying.onNext = { [weak self] in self?.player.next() }
        nowPlaying.onPrevious = { [weak self] in self?.player.previous() }
        nowPlaying.onSeek = { [weak self] seconds in self?.player.seek(to: seconds) }
        nowPlaying.install()
        desktopLyrics.attach(player)
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
        }
        backend.start(config)
        if let page = Prefs.startPage { applyStartPage(page) }
    }

    /// `--open <page>`: show one page straight away (handy for screenshots and scripts).
    private func applyStartPage(_ page: String) {
        switch page {
        case "liked": selection = .liked
        case "recent": selection = .recent
        case "library": selection = .library
        case "downloads": selection = .downloads
        case "artist":
            selection = .library
            Task {
                _ = await waitUntil(90) { [weak self] in
                    guard let self else { return false }
                    return self.library.library.isComplete && !self.library.albums.isEmpty
                }
                if let artist = library.artistGroups.first(where: { $0.tracks.count >= 8 }) ?? library.artistGroups.first {
                    libraryPath = [.artist(artist.name)]
                }
            }
        case "album":
            selection = .library
            Task {
                _ = await waitUntil(90) { [weak self] in
                    guard let self else { return false }
                    return self.library.library.isComplete && !self.library.albums.isEmpty
                }
                if let album = library.albums.first(where: { $0.hasCover && $0.tracks.count >= 8 }) ?? library.albums.first {
                    libraryPath = [.album(album.id)]
                }
            }
        default: selection = .search
        }
    }

    func shutdown() {
        backend.stop()
    }

    func restartBackend() {
        config.save()
        backend.start(config)
    }

    private func backendReady(_ url: URL) {
        api.baseURL = url
        images.baseURL = url
        player.baseURL = url
        Task {
            await search.loadSources()
            await library.refresh()
        }
    }

    // MARK: Keyboard (media keys live in NowPlayingManager)

    private func installKeys() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let swallowed = MainActor.assumeIsolated { self?.handleKey(event) ?? false }
            return swallowed ? nil : event
        }
    }

    /// Space plays/pauses, ⌘→ / ⌘← change track, ⌘L opens the lyrics window. Returns true when the key was used.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard let window = NSApp.keyWindow else { return false }
        let responder = window.firstResponder
        let editing = responder is NSTextView || responder is NSTextField
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty, !editing, event.keyCode == 49 {          // space
            player.toggle()
            return true
        }
        if event.modifierFlags.contains(.command), !event.modifierFlags.contains([.shift, .option, .control]) {
            switch event.keyCode {
            case 124:                                                   // →
                player.next()
                return true
            case 123:                                                   // ←
                player.previous()
                return true
            case 37:                                                    // L
                NotificationCenter.default.post(name: .openLyrics, object: nil)
                return true
            default:
                break
            }
        }
        return false
    }

    // MARK: Actions

    func toast(_ text: String) {
        toastMessage = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if !Task.isCancelled { toastMessage = nil }
        }
    }

    func play(_ tracks: [Track], at index: Int = 0, title: String, shuffle: Bool = false) {
        player.play(tracks, at: index, title: title, shuffle: shuffle)
    }

    func toggleLike(_ track: Track) { store.toggleLike(track) }

    func addToQueue(_ tracks: [Track]) {
        player.addToQueue(tracks)
        toast("已加入队列")
    }

    func playNext(_ track: Track) {
        player.playNext([track])
        toast("下一首播放《\(track.songName)》")
    }

    func toggleDesktopLyrics() {
        desktopLyrics.toggle()
    }

    /// 定时停止播放：after `minutes` the music fades out and pauses; nil cancels.
    func setSleepTimer(minutes: Double?) {
        player.setSleepTimer(minutes: minutes)
        if let minutes {
            let text = minutes >= 60 && minutes.truncatingRemainder(dividingBy: 60) == 0
                ? "\(Int(minutes / 60)) 小时" : "\(Int(minutes)) 分钟"
            toast("将在 \(text) 后停止播放")
        } else {
            toast("已取消定时停止")
        }
    }

    func createPlaylist(with tracks: [Track] = []) {
        prompt = TextPrompt(title: "新建歌单", initial: "", confirm: "创建") { [weak self] name in
            guard let self else { return }
            let playlist = self.store.createPlaylist(named: name, tracks: tracks)
            self.selection = .playlist(playlist.id)
        }
    }

    func renamePlaylist(_ playlist: Playlist) {
        prompt = TextPrompt(title: "重命名歌单", initial: playlist.name, confirm: "保存") { [weak self] name in
            guard let self, let i = self.store.playlists.firstIndex(where: { $0.id == playlist.id }) else { return }
            self.store.playlists[i].name = name
        }
    }

    func deletePlaylist(_ playlist: Playlist) {
        store.playlists.removeAll { $0.id == playlist.id }
        if case .playlist(let id)? = selection, id == playlist.id { selection = .liked }
    }

    func add(_ tracks: [Track], to playlist: Playlist) {
        store.add(tracks, to: playlist.id)
        toast("已收藏到「\(playlist.name)」")
    }

    func download(_ track: Track) {
        Task { await downloads.download(track) }
    }

    func revealInFinder(_ track: Track) {
        guard let url = library.library.fileURL(for: track) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func revealDownload(_ record: DownloadRecord) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.path)])
    }

    /// The downloads made in this app plus the files that were already in the downloads folder,
    /// each with the library entry that plays the saved file (newest first, then the older ones by name).
    var downloadRecords: [DownloadRecord] {
        let local = Dictionary(library.library.allTracks.filter { $0.isLocal && $0.sourceId.hasPrefix(".downloads/") }.compactMap { track in
            library.library.fileURL(for: track).map { ($0.path, track) }
        }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var records: [DownloadRecord] = []
        for saved in store.downloads {
            var record = saved
            if let track = local[record.path] { record.track = track }
            seen.insert(record.path)
            records.append(record)
        }
        records += local.filter { !seen.contains($0.key) }
            .sorted { $0.value.songName < $1.value.songName }
            .map { DownloadRecord(id: "file:" + $0.key, track: $0.value, path: $0.key, date: .distantPast) }
        return records
    }

    func openLogs() {
        NSWorkspace.shared.open(URL(fileURLWithPath: backend.logPath).deletingLastPathComponent())
    }

    /// Point at a checkout of musicdl and start over.
    func adoptRepoFolder(_ url: URL) {
        config = BackendConfig.fromRepo(url)
        config.save()
        backend.start(config)
    }

    func resetConfig() {
        config = BackendConfig.bundled ?? config
        for key in ["python", "backend", "library", "downloads"] {
            Prefs.defaults.removeObject(forKey: "cfg." + key)
        }
        backend.start(config)
    }

    // MARK: Now Playing

    private func reportNowPlaying(_ track: Track?, position: Double, duration: Double, playing: Bool) {
        if let track {
            let key = track.coverPath
            if key != artworkKey {
                artworkKey = key
                artwork = nil
                if !key.isEmpty {
                    Task {
                        if let image = await images.image(key), artworkKey == key {
                            artwork = image
                            nowPlaying.update(track: track, position: position, duration: duration, playing: playing, artwork: image)
                        }
                    }
                }
            }
        } else {
            artworkKey = ""
            artwork = nil
        }
        nowPlaying.update(track: track, position: position, duration: duration, playing: playing, artwork: artwork)
    }
}
