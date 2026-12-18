import Combine
import Foundation

/// One search: the keyword, which sources are on, the streamed results and the paging state.
@MainActor
final class SearchModel: ObservableObject {
    @Published var query = ""
    @Published var enabled: Set<String> {
        didSet {
            Prefs.defaults.set(Array(enabled).sorted(), forKey: "search.sources")
            if oldValue != enabled, hasSearched, !enabled.isEmpty { run() }
        }
    }
    @Published private(set) var sources: [MusicSource] = []
    @Published private(set) var results: [Track] = []
    @Published private(set) var active = 0            // streams still open
    @Published private(set) var pageReady = false     // the newest page has been handed over
    @Published private(set) var hasSearched = false
    @Published private(set) var finished = false      // no further pages
    @Published private(set) var lastQuery = ""
    @Published private(set) var history: [String] = [] // 最近搜索, newest first
    @Published var sentinelVisible = false            // the list's bottom marker is on screen

    weak var model: AppModel?
    private var gen = 0
    private var page = 0
    private var keys: Set<String> = []
    private var exhausted: Set<String> = []          // sources with nothing more to give
    private var strikes: [String: Int] = [:]
    private var stalls = 0

    static let historyLimit = 12

    init() {
        enabled = []
        if let saved = Prefs.defaults.array(forKey: "search.sources") as? [String], !saved.isEmpty {
            enabled = Set(saved)
        }
        history = Prefs.defaults.stringArray(forKey: "search.history") ?? []
    }

    var status: String {
        guard hasSearched else { return "" }
        var text = "已找到 \(results.count) 首"
        if active > 0 {
            text += pageReady ? " · 正在加载更多…" : " · 搜索中…"
        } else if !finished {
            text += " · 滚动到底自动加载更多"
        }
        return text
    }

    var allOn: Bool { !sources.isEmpty && enabled.count == sources.count }

    func loadSources() async {
        guard let api = model?.api else { return }
        guard let list = try? await api.sources() else { return }
        sources = list
        let valid = Set(list.map(\.id))
        enabled = enabled.intersection(valid)
        if enabled.isEmpty { enabled = Set(list.filter(\.isDefault).map(\.id)) }
    }

    func toggle(_ id: String) {
        if enabled.contains(id) { enabled.remove(id) } else { enabled.insert(id) }
        if enabled.isEmpty { model?.toast("已关闭所有音乐源，至少开一个才能搜索") }
    }

    func setAll(_ on: Bool) {
        enabled = on ? Set(sources.map(\.id)) : Set(sources.filter(\.isDefault).map(\.id))
    }

    /// Remember a keyword as the most recent search.
    func noteSearched(_ keyword: String) {
        history.removeAll { $0.caseInsensitiveCompare(keyword) == .orderedSame }
        history.insert(keyword, at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
        Prefs.defaults.set(history, forKey: "search.history")
    }

    func clearHistory() {
        history = []
        Prefs.defaults.removeObject(forKey: "search.history")
    }

    func run() {
        let keyword = query.trimmed
        guard !keyword.isEmpty else { return }
        guard !enabled.isEmpty else { model?.toast("请至少选择一个音乐源"); return }
        model?.selection = .search
        lastQuery = keyword
        noteSearched(keyword)
        hasSearched = true
        gen += 1
        results = []
        keys = []
        exhausted = []
        strikes = [:]
        stalls = 0
        page = 0
        finished = false
        pageReady = false
        active = 0
        loadPage()
    }

    func maybeLoadMore() {
        guard hasSearched, sentinelVisible, !finished, pageReady, active <= 1 else { return }
        loadPage()
    }

    private func loadPage() {
        guard let api = model?.api, !finished, page < 50 else { return }
        let live = enabled.subtracting(exhausted).sorted()
        guard !live.isEmpty else { finished = true; return }
        page += 1
        let pageNumber = page
        let generation = gen
        pageReady = false
        active += 1
        Task {
            var added = 0
            do {
                let stream = api.events("/api/search", query: [
                    URLQueryItem(name: "q", value: lastQuery),
                    URLQueryItem(name: "sources", value: live.joined(separator: ",")),
                    URLQueryItem(name: "page", value: String(pageNumber))
                ])
                for try await (event, data) in stream {
                    guard generation == self.gen else { break }
                    handle(event, data, added: &added)
                }
            } catch {
            }
            guard generation == self.gen else { return }
            active -= 1
            if added == 0 {
                stalls += 1
            } else {
                stalls = 0
            }
            if stalls >= 2 || exhausted.count >= enabled.count { finished = true }
        }
    }

    private func handle(_ event: String, _ data: String, added: inout Int) {
        guard let api = model?.api else { return }
        switch event {
        case "result":
            if let payload = try? api.decode(Data(data.utf8)) as OnlinePayload {
                let track = payload.track
                if !keys.contains(track.key) {
                    keys.insert(track.key)
                    results.append(track)
                    added += 1
                }
            }
        case "page_ready":
            pageReady = true
        case "source_done":
            if let done = try? api.decode(Data(data.utf8)) as SourceDonePayload {
                if done.count > 0 {
                    strikes[done.source] = nil
                } else if done.timedOut {
                    strikes[done.source, default: 0] += 1
                    if strikes[done.source, default: 0] >= 2 { exhausted.insert(done.source) }
                } else {
                    exhausted.insert(done.source)
                }
            }
        case "source_error":
            if let failure = try? api.decode(Data(data.utf8)) as SourceErrorPayload {
                exhausted.insert(failure.source)
            }
        default:
            break
        }
    }
}

/// 本地音乐: the music folder (one folder = one album) plus the songs this player downloaded.
@MainActor
final class LibraryModel: ObservableObject {
    enum Section: String, CaseIterable {
        case albums = "专辑", songs = "歌曲", artists = "歌手"
    }

    @Published private(set) var library = MusicLibrary.empty
    @Published private(set) var isLoading = false
    @Published private(set) var error: String?
    @Published var filter = ""
    @Published var section: Section {
        didSet { Prefs.defaults.set(section.rawValue, forKey: "library.section") }
    }

    weak var model: AppModel?
    private var pollTask: Task<Void, Never>?
    private var generation = 0
    private var loadedAt = Date.distantPast

    init() {
        section = Section(rawValue: Prefs.defaults.string(forKey: "library.section") ?? "") ?? .albums
    }

    var albums: [LibraryAlbum] { library.albums }
    var allTracks: [Track] { library.allTracks }
    var isComplete: Bool { library.isComplete }
    var root: String { library.root }
    func album(_ id: String) -> LibraryAlbum? { library.album(id) }
    var totalDuration: Double { allTracks.reduce(0) { $0 + $1.durationSeconds } }

    /// Local tracks grouped by their artist tag, alphabetically.
    var artistGroups: [ArtistGroup] {
        Dictionary(grouping: allTracks) { $0.singers.trimmed.isEmpty ? "未知歌手" : $0.singers.trimmed }
            .map { ArtistGroup(name: $0.key, tracks: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func artist(_ name: String) -> ArtistGroup? { artistGroups.first { $0.name == name } }

    var filteredTracks: [Track] {
        let keyword = filter.trimmed
        guard !keyword.isEmpty else { return [] }
        return allTracks.filter {
            ($0.songName + " " + $0.singers + " " + $0.album).localizedCaseInsensitiveContains(keyword)
        }
    }

    /// Reads the library again. The poll task calls `load` directly: cancelling itself here would fail
    /// its own request, and the scan would never finish.
    func refresh(reload: Bool = false) async {
        pollTask?.cancel()
        await load(reload: reload)
    }

    private func load(reload: Bool) async {
        guard let api = model?.api else { return }
        generation += 1
        let gen = generation
        isLoading = reload
        error = nil
        do {
            let fresh = try await api.library()
            guard gen == generation else { return }
            library = fresh
            loadedAt = Date()
            if !fresh.isComplete { schedulePoll() }
        } catch {
            guard gen == generation else { return }
            self.error = "读取本地音乐失败：\(error.localizedDescription)"
        }
        isLoading = false
    }

    /// Tags are read in the background, so the first answer is a sketch; poll until it is complete.
    private func schedulePoll() {
        pollTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.load(reload: false)
        }
    }

    /// Whether a fresh read is due: the library has not been read yet, or files may have changed since.
    func isStale(after seconds: TimeInterval = 30) -> Bool {
        library.albums.isEmpty || Date().timeIntervalSince(loadedAt) > seconds
    }
}

struct ActiveDownload: Identifiable {
    let id: String
    var track: Track
    var status = "starting"
    var downloaded = 0.0
    var total = 0.0
    var speed = 0.0
    var message = ""
    var path = ""

    var fraction: Double { total > 0 ? min(1, downloaded / total) : 0 }
    var isDone: Bool { status == "done" }
    var isError: Bool { status == "error" }
}

@MainActor
final class DownloadModel: ObservableObject {
    @Published private(set) var active: [ActiveDownload] = []

    weak var model: AppModel?

    func download(_ track: Track) async {
        guard let model else { return }
        let api = model.api
        do {
            var resolved = track
            if !track.isLocal, resolved.token.isEmpty {
                resolved = try await api.resolve(track)
            }
            guard !resolved.token.isEmpty else { model.toast("《\(track.songName)》暂时拿不到下载地址"); return }
            if active.contains(where: { $0.track.key == track.key }) { model.toast("《\(track.songName)》已经在下载了"); return }
            let id = try await api.startDownload(token: resolved.token)
            let item = ActiveDownload(id: id, track: track)
            active.append(item)
            let stream = api.events("/api/download/\(id)/progress")
            for try await (_, data) in stream {
                guard let i = active.firstIndex(where: { $0.id == id }) else { break }
                guard let progress = try? api.decode(Data(data.utf8)) as DownloadProgress else { continue }
                active[i].status = progress.status
                active[i].downloaded = progress.downloaded ?? 0
                active[i].total = progress.total ?? 0
                active[i].speed = progress.speed ?? 0
                active[i].message = progress.message ?? ""
                active[i].path = progress.path ?? ""
                if progress.status == "done" {
                    model.store.downloads.insert(DownloadRecord(id: id, track: track.forSaving, path: progress.path ?? "", date: Date()), at: 0)
                    model.toast("已下载《\(track.songName)》")
                    Task { await model.library.refresh(reload: true) }
                    break
                }
                if progress.status == "error" {
                    model.toast("下载失败：\(progress.message ?? "未知错误")")
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            active.removeAll { $0.id == id }
        } catch {
            model.toast("无法下载《\(track.songName)》：\(error.localizedDescription)")
        }
    }
}
