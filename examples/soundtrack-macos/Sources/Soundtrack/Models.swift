import Foundation
import SwiftUI

// MARK: - Brand

enum Theme {
    static let accent = Color(red: 1.0, green: 0.49, blue: 0.33)
    static let pink = Color(red: 1.0, green: 0.36, blue: 0.5)
    static let gradient = LinearGradient(colors: [Color(red: 1.0, green: 0.56, blue: 0.30),
                                                  Color(red: 1.0, green: 0.33, blue: 0.48)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
}

// MARK: - Small helpers

func urlEncode(_ s: String) -> String {
    var allowed = CharacterSet.alphanumerics
    allowed.insert(charactersIn: "-_.~")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
}

/// "03:42", "1:02:03" or plain seconds → seconds (0 when unknown)
func parseDuration(_ s: String) -> Double {
    let parts = s.trimmingCharacters(in: .whitespaces).split(separator: ":")
    var values: [Double] = []
    for p in parts {
        if let v = Double(p) { values.append(v) } else { return 0 }
    }
    switch values.count {
    case 1: return values[0]
    case 2: return values[0] * 60 + values[1]
    case 3: return values[0] * 3600 + values[1] * 60 + values[2]
    default: return 0
    }
}

func fmtTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "" }
    let total = Int(seconds.rounded(.down))
    if total >= 3600 {
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
    return String(format: "%d:%02d", total / 60, total % 60)
}

func fmtClock(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    if total >= 3600 {
        return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
    return String(format: "%d:%02d", total / 60, total % 60)
}

func fmtBytes(_ bytes: Double) -> String {
    guard bytes > 0 else { return "" }
    let units = ["B", "KB", "MB", "GB"]
    var v = bytes, i = 0
    while v >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
    return i == 0 ? String(format: "%.0f %@", v, units[i]) : String(format: "%.1f %@", v, units[i])
}

/// The backend writes sizes as "9.6MB"; show them with a space.
func prettySize(_ size: String) -> String {
    size.replacingOccurrences(of: #"([\d.])(MB|KB|GB|B)$"#, with: "$1 $2", options: .regularExpression)
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

// MARK: - Track

/// One song, either online (resolved through musicdl) or a file in the music folder.
struct Track: Identifiable, Hashable, Codable {
    var sourceId: String
    var token: String
    var source: String          // "local" or the short name of the music source ("Migu" …)
    var sourceLabel: String
    var songName: String
    var singers: String
    var album: String
    var ext: String
    var fileSize: String
    var duration: String
    var coverUrl: String
    var hasLyric: Bool
    var lossless: Bool
    var isLocal: Bool
    var albumId: String = ""
    var hasCover: Bool = false

    var id: String { key }
    var key: String { "\(source)|\(sourceId)" }

    /// AVFoundation decodes everything the backend serves except these two
    static let undecodable: Set<String> = ["ape", "wma"]
    var isPlayable: Bool { !Self.undecodable.contains(ext.lowercased()) }

    var durationSeconds: Double { parseDuration(duration) }

    var playPath: String { isLocal ? "/api/library/play?id=\(urlEncode(sourceId))" : "/api/stream/\(token)" }
    var lyricPath: String { isLocal ? "/api/library/lyric?id=\(urlEncode(sourceId))" : "/api/lyric/\(token)" }
    var coverPath: String {
        if isLocal { return hasCover ? "/api/library/cover?id=\(urlEncode(albumId))" : "" }
        if !token.isEmpty { return "/api/cover/\(token)" }
        return coverUrl.isEmpty ? "" : "/api/cover?url=\(urlEncode(coverUrl))"
    }

    var qualityLabel: String {
        if isLocal { return "本地" }
        if lossless { return "SQ" }
        return ""
    }

    /// A copy that can be kept on disk: tokens expire, online tracks are resolved again when played.
    var forSaving: Track {
        var copy = self
        if !copy.isLocal { copy.token = "" }
        return copy
    }
}

// MARK: - Local library

struct LibraryAlbum: Identifiable, Hashable {
    let id: String
    var title: String
    var kind: String
    var year: String
    var artist: String
    var hasCover: Bool
    var tracks: [Track]

    var coverPath: String { hasCover ? "/api/library/cover?id=\(urlEncode(id))" : "" }
    var subtitle: String {
        [artist, year, "\(tracks.count) 首"].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct MusicLibrary: Equatable {
    var root: String = ""
    var downloads: String = ""
    var albums: [LibraryAlbum] = []
    var isComplete = false

    static let empty = MusicLibrary()
    var allTracks: [Track] { albums.flatMap(\.tracks) }
    func album(_ id: String) -> LibraryAlbum? { albums.first { $0.id == id } }

    /// Where a local track's file lives on disk.
    func fileURL(for track: Track) -> URL? {
        guard track.isLocal else { return nil }
        let id = track.sourceId
        if id.hasPrefix(".downloads/"), !downloads.isEmpty {
            return URL(fileURLWithPath: downloads).appendingPathComponent(String(id.dropFirst(".downloads/".count)))
        }
        return URL(fileURLWithPath: root).appendingPathComponent(id)
    }
}

/// The local tracks that share an artist tag.
struct ArtistGroup: Identifiable, Hashable {
    let name: String
    var tracks: [Track]

    var id: String { name }
    var coverPath: String { tracks.first(where: \.hasCover)?.coverPath ?? "" }
}

// MARK: - Navigation

enum SidebarItem: Hashable {
    case search, liked, recent, library, downloads
    case playlist(UUID)
}

enum LibraryRoute: Hashable {
    case album(String)
    case artist(String)
}

struct TextPrompt: Identifiable {
    let id = UUID()
    var title: String
    var initial: String
    var confirm: String
    var action: (String) -> Void
}
