import AVFoundation
import Combine
import Foundation

enum PlayMode: String, Codable, CaseIterable {
    case repeatAll, repeatOne, shuffle

    var label: String {
        switch self {
        case .repeatAll: return "列表循环"
        case .repeatOne: return "单曲循环"
        case .shuffle: return "随机播放"
        }
    }

    var icon: String {
        switch self {
        case .repeatAll: return "repeat"
        case .repeatOne: return "repeat.1"
        case .shuffle: return "shuffle"
        }
    }

    var next: PlayMode {
        switch self {
        case .repeatAll: return .repeatOne
        case .repeatOne: return .shuffle
        case .shuffle: return .repeatAll
        }
    }
}

struct PlayerState: Codable {
    var queue: [Track]
    var index: Int
    var title: String
}

/// The queue and the AVPlayer that plays it. Local files and online streams both arrive as
/// HTTP from the backend, so seeking works the same for both.
@MainActor
final class PlayerCenter: ObservableObject {
    @Published private(set) var queue: [Track] = []
    @Published private(set) var index: Int = -1
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var isResolving = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var lyrics = Lyrics.empty
    @Published private(set) var lyricLine: Int?
    @Published private(set) var queueTitle = ""
    /// 定时停止播放：the moment playback fades out and pauses (nil when no timer is set).
    @Published private(set) var sleepDeadline: Date?
    @Published var mode: PlayMode {
        didSet { if oldValue != mode { rebuildOrder(); persist() } }
    }
    @Published var volume: Double {
        didSet {
            player.volume = Float(volume)
            if abs(oldValue - volume) > 0.001 { Prefs.defaults.set(volume, forKey: "player.volume") }
        }
    }

    let player = AVPlayer()
    var baseURL: URL?
    var resolveTrack: ((Track) async throws -> Track)?
    var fetchLyrics: ((Track) async -> String?)?
    var onFailure: ((String) -> Void)?
    /// A track started playing (最近播放 keeps these).
    var onTrackStart: ((Track) -> Void)?
    /// (track, position, duration, playing) — throttled, for Now Playing
    var onProgress: ((Track?, Double, Double, Bool) -> Void)?

    private var order: [Int] = []      // queue indices in play order (shuffled when the mode says so)
    private var pos = 0                 // where we are in `order`
    private var generation = 0
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var sleepTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var lastReported = Date.distantPast

    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }
    var hasNext: Bool { !order.isEmpty }

    /// Seconds until the sleep timer fires (0 when none is set).
    var sleepRemaining: TimeInterval { sleepDeadline.map { max(0, $0.timeIntervalSinceNow) } ?? 0 }

    init() {
        mode = PlayMode(rawValue: Prefs.defaults.string(forKey: "player.mode") ?? "") ?? .repeatAll
        volume = Prefs.defaults.object(forKey: "player.volume") as? Double ?? 0.8
        player.actionAtItemEnd = .pause
        player.volume = Float(volume)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in self?.tick(time) }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.itemEnded()
            }
        }
        player.publisher(for: \.timeControlStatus).sink { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = status != .paused
                self.isBuffering = status == .waitingToPlayAtSpecifiedRate
            }
        }.store(in: &cancellables)
        player.publisher(for: \.currentItem).compactMap { $0 }.map { $0.publisher(for: \.status) }
            .switchToLatest()
            .sink { [weak self] status in Task { @MainActor in self?.itemStatusChanged(status) } }
            .store(in: &cancellables)
    }

    // MARK: Queue

    /// Play a list: it becomes the queue and `start` is the first track.
    func play(_ tracks: [Track], at start: Int = 0, title: String, shuffle: Bool = false) {
        guard !tracks.isEmpty else { return }
        queue = tracks
        queueTitle = title
        if shuffle { mode = .shuffle }
        rebuildOrder(around: max(0, min(start, tracks.count - 1)), startAtFirst: shuffle)
        startCurrent()
        persist()
    }

    func addToQueue(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        let wasEmpty = queue.isEmpty
        let first = queue.count
        queue.append(contentsOf: tracks)
        order.append(contentsOf: first..<queue.count)
        if wasEmpty {
            pos = 0
            index = order[0]
            startCurrent()
        }
        persist()
    }

    /// Insert right after the current track.
    func playNext(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        if current == nil { addToQueue(tracks); return }
        let at = index + 1
        queue.insert(contentsOf: tracks, at: at)
        order = order.map { $0 >= at ? $0 + tracks.count : $0 }
        order.insert(contentsOf: at..<(at + tracks.count), at: pos + 1)
        persist()
    }

    func jump(to queueIndex: Int) {
        guard let p = order.firstIndex(of: queueIndex) else { return }
        pos = p
        startCurrent()
    }

    func removeFromQueue(_ queueIndex: Int) {
        guard queue.indices.contains(queueIndex) else { return }
        queue.remove(at: queueIndex)
        order.removeAll { $0 == queueIndex }
        order = order.map { $0 > queueIndex ? $0 - 1 : $0 }
        if queueIndex == index {
            player.replaceCurrentItem(with: nil)
            index = -1
            lyrics = .empty
            lyricLine = nil
            position = 0
            duration = 0
        } else if queueIndex < index {
            index -= 1
        }
        pos = order.firstIndex(of: index) ?? 0
        persist()
    }

    func clearQueue(keepingCurrent: Bool = true) {
        guard let current else { return }
        queue = keepingCurrent ? [current] : []
        index = keepingCurrent ? 0 : -1
        order = keepingCurrent ? [0] : []
        pos = 0
        if !keepingCurrent { stop() }
        persist()
    }

    // MARK: Transport

    func toggle() {
        if player.currentItem == nil {
            guard !order.isEmpty else { return }
            startCurrent()
            return
        }
        if isPlaying { player.pause() } else { player.play() }
    }

    func next() { advance(1) }
    func previous() {
        guard !order.isEmpty else { return }
        if position > 4 { seek(to: 0); return }
        advance(-1)
    }

    func seek(to seconds: Double) {
        let target = max(0, min(seconds, duration > 0 ? duration - 0.2 : seconds))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.position = target }
        }
    }

    func stop() {
        generation += 1
        player.replaceCurrentItem(with: nil)
        isResolving = false
        isBuffering = false
        lyrics = .empty
        lyricLine = nil
        position = 0
    }

    // MARK: Sleep timer

    /// Pause after `minutes` (the last 3 seconds fade out); nil cancels the timer.
    func setSleepTimer(minutes: Double?) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepDeadline = minutes.map { Date().addingTimeInterval($0 * 60) }
        guard let deadline = sleepDeadline else { return }
        sleepTask = Task { [weak self] in
            let wait = max(0, deadline.timeIntervalSinceNow - 3)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let self, let deadline = self.sleepDeadline else { return }
            await self.fadeOutAndPause(until: deadline)
        }
    }

    private func fadeOutAndPause(until deadline: Date) async {
        let original = player.volume
        while Date() < deadline {
            let left = deadline.timeIntervalSinceNow
            player.volume = Float(Double(original) * max(0, left / 3))
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        player.pause()
        player.volume = original
        sleepDeadline = nil
        sleepTask = nil
    }

    // MARK: Internals

    private func advance(_ delta: Int) {
        guard !order.isEmpty else { return }
        var p = pos + delta
        if p >= order.count { p = 0 }
        if p < 0 { p = order.count - 1 }
        pos = p
        startCurrent()
    }

    private func startCurrent() {
        guard order.indices.contains(pos) else { return }
        index = order[pos]
        guard queue.indices.contains(index) else { return }
        onTrackStart?(queue[index])
        load(queue[index])
        persist()
    }

    /// Rebuild `order` so that `around` is at `pos` (or first for a fresh shuffle).
    private func rebuildOrder(around aroundIndex: Int? = nil, startAtFirst: Bool = false) {
        let count = queue.count
        guard count > 0 else { order = []; return }
        let currentIdx = aroundIndex ?? index
        if mode == .shuffle {
            var rest = Array(0..<count).filter { $0 != currentIdx }
            rest.shuffle()
            order = [currentIdx] + rest
            pos = 0
        } else {
            order = Array(0..<count)
            pos = startAtFirst ? 0 : max(0, min(currentIdx, count - 1))
        }
    }

    private func load(_ track: Track, at offset: Double = 0) {
        guard track.isPlayable else {
            onFailure?("《\(track.songName)》是 \(track.ext.uppercased()) 格式，系统播放器无法解码")
            return
        }
        generation += 1
        let gen = generation
        position = 0
        lyricLine = nil
        lyrics = .empty
        duration = track.durationSeconds
        player.pause()
        player.replaceCurrentItem(with: nil)
        onProgress?(track, 0, duration, false)
        isResolving = true
        Task {
            var resolved = track
            if !track.isLocal, track.token.isEmpty, let resolve = resolveTrack {
                do {
                    resolved = try await resolve(track)
                } catch {
                    if gen == generation {
                        isResolving = false
                        onFailure?("无法播放《\(track.songName)》：\(error.localizedDescription)")
                    }
                    return
                }
                if gen == generation, let i = queue.firstIndex(where: { $0.key == track.key }) {
                    queue[i] = resolved
                }
            }
            guard gen == generation else { return }
            isResolving = false
            guard let base = baseURL, let url = URL(string: base.absoluteString + resolved.playPath) else {
                onFailure?("音乐服务还没有准备好")
                return
            }
            let item = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: item)
            player.play()
            if offset > 0 { seek(to: offset) }
            loadLyrics(for: resolved, gen: gen)
        }
    }

    private func loadLyrics(for track: Track, gen: Int) {
        Task {
            guard let fetch = fetchLyrics else { return }
            let text = await fetch(track) ?? ""
            guard gen == generation else { return }
            lyrics = LRC.parse(text)
        }
    }

    private func tick(_ time: CMTime) {
        let seconds = time.seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        position = seconds
        if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0, abs(d - duration) > 0.5 {
            duration = d
        }
        lyricLine = lyrics.index(at: seconds + 0.25)
        if Date().timeIntervalSince(lastReported) > 1.0 {
            lastReported = Date()
            onProgress?(current, seconds, duration, isPlaying)
        }
    }

    private func itemStatusChanged(_ status: AVPlayerItem.Status) {
        switch status {
        case .readyToPlay:
            if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 { duration = d }
        case .failed:
            isResolving = false
            if let error = player.currentItem?.error {
                onFailure?("无法播放《\(current?.songName ?? "")》：\(error.localizedDescription)")
            }
        case .unknown:
            break
        }
    }

    private func itemEnded() {
        if mode == .repeatOne {
            player.seek(to: .zero)
            player.play()
        } else {
            advance(1)
        }
    }

    // MARK: Persistence

    private func persist() {
        Prefs.defaults.set(mode.rawValue, forKey: "player.mode")
        Prefs.save(PlayerState(queue: queue.map(\.forSaving), index: index, title: queueTitle), name: "player")
    }

    /// Bring back the queue of the last session (paused, tokens dropped — they are resolved again on play).
    func restore() {
        guard let saved = Prefs.load("player") as PlayerState?, !saved.queue.isEmpty else { return }
        queue = saved.queue
        queueTitle = saved.title
        index = max(0, min(saved.index, saved.queue.count - 1))
        order = Array(queue.indices)
        pos = index
        if let track = current { duration = track.durationSeconds }
    }
}
