import AppKit
import Foundation

// MARK: - Errors

enum APIError: LocalizedError {
    case noBackend
    case badStatus(Int, String)
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .noBackend:
            return "音乐服务还没有启动"
        case .badStatus(let code, let text):
            return "服务器返回 \(code)" + (text.isEmpty ? "" : "：" + text)
        case .invalid(let what):
            return "无法读取\(what)"
        }
    }
}

// MARK: - Payloads the backend sends (snake_case, decoded with convertFromSnakeCase)

struct MusicSource: Codable, Identifiable, Hashable {
    var id: String
    var label: String
    var short: String
    var isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case id, label, short
        case isDefault = "default"
    }
}

struct OnlinePayload: Decodable {
    var token: String
    var id: String
    var source: String
    var sourceLabel: String
    var songName: String
    var singers: String
    var album: String
    var ext: String
    var fileSize: String
    var duration: String
    var coverUrl: String
    var hasLyric: Bool?
    var lossless: Bool?

    var track: Track {
        Track(sourceId: id, token: token, source: source, sourceLabel: sourceLabel, songName: songName,
              singers: singers, album: album, ext: ext, fileSize: fileSize, duration: duration,
              coverUrl: coverUrl, hasLyric: hasLyric ?? false, lossless: lossless ?? false, isLocal: false)
    }
}

struct LocalPayload: Decodable {
    var id: String
    var source: String
    var sourceLabel: String
    var songName: String
    var singers: String
    var album: String
    var ext: String
    var fileSize: String
    var duration: String
    var lyric: Bool?
    var albumId: String?
    var n: Int?
    var cover: Bool?

    var track: Track {
        Track(sourceId: id, token: "", source: "local", sourceLabel: sourceLabel, songName: songName,
              singers: singers, album: album, ext: ext, fileSize: fileSize, duration: duration,
              coverUrl: "", hasLyric: lyric ?? false, lossless: ext.lowercased() == "flac",
              isLocal: true, albumId: albumId ?? "", hasCover: cover ?? false)
    }
}

struct AlbumPayload: Decodable {
    var id: String
    var title: String
    var kind: String?
    var year: String?
    var artist: String?
    var cover: Bool?
    var tracks: [LocalPayload]
}

struct LibraryPayload: Decodable {
    var root: String
    var downloads: String?
    var complete: Bool
    var albums: [AlbumPayload]
}

struct LyricPayload: Decodable { var lyric: String }
struct DownloadStartPayload: Decodable { var downloadId: String }

struct DownloadProgress: Decodable {
    var status: String
    var downloaded: Double?
    var total: Double?
    var speed: Double?
    var name: String?
    var path: String?
    var message: String?
}

struct SourceDonePayload: Decodable {
    var source: String
    var count: Int
    var timedOut: Bool
}

struct SourceErrorPayload: Decodable {
    var source: String
    var message: String
}

// MARK: - Client

/// Talks to the Flask backend that this app starts (examples/claudeai-modern-web-music-player/app.py).
final class APIClient {
    var baseURL: URL?
    private let session: URLSession
    private let decoder = JSONDecoder()

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 150
        cfg.timeoutIntervalForResource = 900
        session = URLSession(configuration: cfg)
        decoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    func decode<T: Decodable>(_ data: Data) throws -> T {
        try decoder.decode(T.self, from: data)
    }

    /// `path` already starts with "/api/…" and may carry its own query string.
    func url(_ path: String, query: [URLQueryItem] = []) -> URL {
        let base = (baseURL ?? URL(string: "http://127.0.0.1:1")!).absoluteString
        var comps = URLComponents(string: base + path)!
        if !query.isEmpty { comps.queryItems = query }
        return comps.url!
    }

    private func check(_ response: URLResponse, _ data: Data) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = json?["error"] as? String ?? ""
            throw APIError.badStatus(http.statusCode, message)
        }
    }

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        guard baseURL != nil else { throw APIError.noBackend }
        let (data, response) = try await session.data(from: url(path, query: query))
        try check(response, data)
        return try decode(data)
    }

    func post<T: Decodable>(_ path: String, body: [String: Any]) async throws -> T {
        guard baseURL != nil else { throw APIError.noBackend }
        var request = URLRequest(url: url(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        try check(response, data)
        return try decode(data)
    }

    /// Server-sent events as `(event, data)` pairs; the sequence ends when the server closes the stream.
    func events(_ path: String, query: [URLQueryItem] = []) -> AsyncThrowingStream<(event: String, data: String), Error> {
        let (stream, continuation) = AsyncThrowingStream<(event: String, data: String), Error>.makeStream()
        let task = Task {
            do {
                let request = URLRequest(url: url(path, query: query))
                let (bytes, response) = try await session.bytes(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw APIError.badStatus(http.statusCode, "")
                }
                var event = "message"
                for try await line in bytes.lines {
                    if line.hasPrefix("event:") {
                        event = String(line.dropFirst(6)).trimmed
                    } else if line.hasPrefix("data:") {
                        let data = String(line.dropFirst(5)).trimmed
                        continuation.yield((event, data))
                        event = "message"
                    }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    // MARK: Endpoints

    func sources() async throws -> [MusicSource] {
        try await get("/api/sources")
    }

    func library() async throws -> MusicLibrary {
        let payload: LibraryPayload = try await get("/api/library")
        var library = MusicLibrary()
        library.root = payload.root
        library.downloads = payload.downloads ?? ""
        library.isComplete = payload.complete
        library.albums = payload.albums.map { album in
            LibraryAlbum(id: album.id, title: album.title, kind: album.kind ?? "", year: album.year ?? "",
                         artist: album.artist ?? "", hasCover: album.cover ?? false, tracks: album.tracks.map(\.track))
        }
        return library
    }

    func resolve(_ track: Track) async throws -> Track {
        let payload: OnlinePayload = try await post("/api/resolve", body: [
            "source": track.source, "song_name": track.songName, "singers": track.singers, "id": track.sourceId
        ])
        return payload.track
    }

    func lyric(_ path: String) async throws -> String {
        let payload: LyricPayload = try await get(path)
        return payload.lyric
    }

    func startDownload(token: String) async throws -> String {
        let payload: DownloadStartPayload = try await post("/api/download", body: ["token": token])
        return payload.downloadId
    }
}

// MARK: - Cover images

/// Small in-memory cache for covers served by the backend.
@MainActor
final class ImageStore {
    var baseURL: URL?
    private let cache = NSCache<NSString, NSImage>()
    private var waiting: [String: [(NSImage?) -> Void]] = [:]
    private var hits = Set<String>()

    var count: Int { hits.count }

    /// The image when it has been loaded already, so a view can show it at once.
    func cached(_ path: String) -> NSImage? {
        path.isEmpty ? nil : cache.object(forKey: path as NSString)
    }

    init() {
        cache.totalCostLimit = 256 * 1024 * 1024
    }

    func image(_ path: String) async -> NSImage? {
        guard !path.isEmpty, let base = baseURL else { return nil }
        if let cached = cache.object(forKey: path as NSString) { return cached }
        return await withCheckedContinuation { continuation in
            if waiting[path] != nil {
                waiting[path]?.append(continuation.resume)
                return
            }
            waiting[path] = [continuation.resume]
            var request = URLRequest(url: URL(string: base.absoluteString + path)!)
            request.timeoutInterval = 30
            URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
                var image: NSImage?
                if let data, (response as? HTTPURLResponse)?.statusCode == 200 {
                    image = NSImage(data: data)
                }
                Task { @MainActor [weak self] in self?.finish(path, image) }
            }.resume()
        }
    }

    private func finish(_ path: String, _ image: NSImage?) {
        if let image {
            cache.setObject(image, forKey: path as NSString)
            hits.insert(path)
        }
        let callbacks = waiting.removeValue(forKey: path) ?? []
        for callback in callbacks { callback(image) }
    }
}
