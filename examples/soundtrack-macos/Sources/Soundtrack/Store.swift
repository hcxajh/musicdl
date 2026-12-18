import Combine
import Foundation

struct Playlist: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var tracks: [Track] = []
}

struct DownloadRecord: Identifiable, Codable, Hashable {
    var id: String
    var track: Track
    var path: String
    var date: Date
}

/// 我喜欢 / 最近播放 / 歌单 / 下载记录, kept in ~/Library/Application Support/Soundtrack/library.json
@MainActor
final class Store: ObservableObject {
    @Published var liked: [Track] = [] { didSet { save() } }
    /// What played, newest first.
    @Published var recent: [Track] = [] { didSet { save() } }
    @Published var playlists: [Playlist] = [] { didSet { save() } }
    @Published var downloads: [DownloadRecord] = [] { didSet { save() } }

    static let recentLimit = 200

    private struct Saved: Codable {
        var liked: [Track]
        var playlists: [Playlist]
        var downloads: [DownloadRecord]
        var recent: [Track]?
    }

    private let fileURL: URL

    init(directory: URL? = nil) {
        fileURL = (directory ?? Prefs.directory).appendingPathComponent("library.json")
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            liked = saved.liked.map(\.forSaving)
            recent = (saved.recent ?? []).map(\.forSaving)
            playlists = saved.playlists.map { p in
                var playlist = p
                playlist.tracks = p.tracks.map(\.forSaving)
                return playlist
            }
            downloads = saved.downloads
        }
    }

    private func save() {
        let saved = Saved(liked: liked, playlists: playlists, downloads: downloads, recent: recent)
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: 我喜欢

    func isLiked(_ track: Track) -> Bool {
        liked.contains { $0.key == track.key }
    }

    func toggleLike(_ track: Track) {
        if let i = liked.firstIndex(where: { $0.key == track.key }) {
            liked.remove(at: i)
        } else {
            liked.insert(track.forSaving, at: 0)
        }
    }

    // MARK: 最近播放

    /// Put a track at the top of 最近播放 (once).
    func recordPlayed(_ track: Track) {
        recent.removeAll { $0.key == track.key }
        recent.insert(track.forSaving, at: 0)
        if recent.count > Self.recentLimit { recent.removeLast(recent.count - Self.recentLimit) }
    }

    // MARK: 歌单

    func playlist(_ id: UUID) -> Playlist? {
        playlists.first { $0.id == id }
    }

    @discardableResult
    func createPlaylist(named name: String, tracks: [Track] = []) -> Playlist {
        let playlist = Playlist(name: name, tracks: tracks.map(\.forSaving))
        playlists.append(playlist)
        return playlist
    }

    func add(_ tracks: [Track], to id: UUID) {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        let existing = Set(playlists[i].tracks.map(\.key))
        for track in tracks where !existing.contains(track.key) {
            playlists[i].tracks.append(track.forSaving)
        }
    }

    func remove(_ track: Track, from id: UUID) {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { return }
        playlists[i].tracks.removeAll { $0.key == track.key }
    }
}
