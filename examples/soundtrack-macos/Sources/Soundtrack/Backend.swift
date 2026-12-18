import AppKit
import Combine
import Darwin
import Foundation

// MARK: - Where things live

/// The interpreter that has musicdl installed, the backend script and the two music folders.
/// Defaults are baked into the app bundle at build time (backend.json); Settings can override them.
struct BackendConfig: Codable, Equatable {
    var python = ""
    var backend = ""
    var library = ""
    var downloads = ""

    var isValid: Bool {
        FileManager.default.isExecutableFile(atPath: python) && FileManager.default.fileExists(atPath: backend)
    }

    subscript(key: String) -> String {
        get {
            switch key {
            case "python": return python
            case "backend": return backend
            case "library": return library
            default: return downloads
            }
        }
        set {
            switch key {
            case "python": python = newValue
            case "backend": backend = newValue
            case "library": library = newValue
            default: downloads = newValue
            }
        }
    }

    private static let keys = ["python", "backend", "library", "downloads"]

    static var bundled: BackendConfig? {
        let override = ProcessInfo.processInfo.environment["SOUNDTRACK_BACKEND_JSON"].map { URL(fileURLWithPath: $0) }
        let dirs = [Bundle.main.resourceURL, Bundle.main.bundleURL,
                    Bundle.main.executableURL?.deletingLastPathComponent()].compactMap { $0 }
        for url in [override].compactMap({ $0 }) + dirs.map({ $0.appendingPathComponent("backend.json") }) {
            if let data = try? Data(contentsOf: url),
               let cfg = try? JSONDecoder().decode(BackendConfig.self, from: data), !cfg.python.isEmpty {
                return cfg
            }
        }
        return nil
    }

    static func load(_ defaults: UserDefaults = Prefs.defaults) -> BackendConfig {
        var cfg = bundled ?? BackendConfig()
        for key in keys {
            if let value = defaults.string(forKey: "cfg." + key), !value.isEmpty { cfg[key] = value }
        }
        return cfg
    }

    func save(_ defaults: UserDefaults = Prefs.defaults) {
        for key in Self.keys { defaults.set(self[key], forKey: "cfg." + key) }
    }

    /// The paths a checkout of musicdl provides (venv, backend, music folder, downloads folder).
    static func fromRepo(_ url: URL) -> BackendConfig {
        var cfg = BackendConfig()
        let fm = FileManager.default
        for venv in [".venv", "venv", "env"] {
            let python = url.appendingPathComponent(venv).appendingPathComponent("bin").appendingPathComponent("python").path
            if fm.isExecutableFile(atPath: python) { cfg.python = python; break }
        }
        if cfg.python.isEmpty { cfg.python = "/usr/bin/python3" }
        cfg.backend = url.appendingPathComponent("examples/claudeai-modern-web-music-player/app.py").path
        cfg.library = url.appendingPathComponent("musicdl_outputs").path
        cfg.downloads = url.appendingPathComponent("examples/claudeai-modern-web-music-player/downloads").path
        return cfg
    }
}

// MARK: - Process

/// Starts the Flask backend as a child process on a free loopback port and keeps it alive.
@MainActor
final class BackendManager: ObservableObject {
    enum State: Equatable {
        case idle, starting, ready(Int), failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var logTail = ""
    /// The backend has not answered for a few seconds: macOS is probably waiting for the user's OK to
    /// read the folders (the musicdl checkout lies in ~/Documents), so the UI explains that.
    @Published private(set) var slowStart = false
    var onReady: ((URL) -> Void)?

    private var process: Process?
    private var port = 0
    private var stopping = false
    private var retries = 0
    private var lastConfig = BackendConfig()
    private var healthTask: Task<Void, Never>?
    private let logQueue = DispatchQueue(label: "soundtrack.backend.log")
    private let appLogURL: URL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs").appendingPathComponent("Soundtrack").appendingPathComponent("backend.log")
    /// The log file: in test mode it lies in the throw-away data folder.
    nonisolated private var logURL: URL { Prefs.testMode ? Prefs.directory.appendingPathComponent("backend.log") : appLogURL }

    var baseURL: URL? {
        if case .ready(let p) = state { return URL(string: "http://127.0.0.1:\(p)") }
        return nil
    }

    var logPath: String { logURL.path }

    func start(_ cfg: BackendConfig) {
        stop()
        stopping = false
        lastConfig = cfg
        guard cfg.isValid else {
            state = .failed("找不到 musicdl 的运行环境（Python 解释器或 app.py）。请在设置里重新指定 musicdl 所在的文件夹。")
            return
        }
        try? FileManager.default.createDirectory(atPath: cfg.library, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: cfg.downloads, withIntermediateDirectories: true)
        logQueue.async { [weak self] in self?.write("== 启动 \(Date())\n") }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cfg.python)
        proc.arguments = [cfg.backend]
        proc.currentDirectoryURL = URL(fileURLWithPath: cfg.backend).deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        port = Self.freePort()
        env["PORT"] = String(port)
        env["SOUNDTRACK_LIBRARY"] = cfg.library
        env["SOUNDTRACK_DOWNLOADS"] = cfg.downloads
        env["SOUNDTRACK_QUIET"] = "1"
        env["SOUNDTRACK_PARENT_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        proc.environment = env
        let pipe = Pipe()
        proc.standardError = pipe
        proc.standardOutput = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            self?.logQueue.async { self?.write(text) }
        }
        proc.terminationHandler = { [weak self] p in Task { @MainActor in self?.exited(p) } }
        do {
            try proc.run()
        } catch {
            state = .failed("无法启动音乐服务：\(error.localizedDescription)")
            return
        }
        process = proc
        state = .starting
        healthTask?.cancel()
        slowStart = false
        let port = port
        healthTask = Task { [weak self] in
            guard let self else { return }
            for tries in 0..<240 {
                if Task.isCancelled { return }
                if await Self.healthy(port) {
                    if case .starting = state {
                        retries = 0
                        slowStart = false
                        state = .ready(port)
                        onReady?(URL(string: "http://127.0.0.1:\(port)")!)
                    }
                    return
                }
                if tries == 20 { slowStart = true }        // 5 s: most likely macOS is waiting for the user (folder access)
                if process == nil { return }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            if case .starting = state {
                state = .failed("音乐服务一分钟内没有启动。macOS 若弹出过「允许访问文稿文件夹」的提示，请点「允许」后重试。日志：\(logURL.path)")
            }
        }
    }

    func stop() {
        stopping = true
        slowStart = false
        healthTask?.cancel()
        guard let proc = process else { return }
        process = nil
        proc.terminationHandler = nil
        (proc.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        if proc.isRunning {
            proc.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            }
        }
        state = .idle
    }

    private func exited(_ proc: Process) {
        guard process === proc else { return }
        process = nil
        healthTask?.cancel()
        guard !stopping else { return }
        let hadBeenReady: Bool
        if case .ready = state { hadBeenReady = true } else { hadBeenReady = false }
        if hadBeenReady, retries < 3 {
            retries += 1
            state = .starting
            let cfg = lastConfig
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self.start(cfg)
            }
        } else {
            state = .failed(hadBeenReady
                ? "音乐服务意外退出（代码 \(proc.terminationStatus)）。日志：\(logURL.path)"
                : "音乐服务没能启动（代码 \(proc.terminationStatus)）。若刚才 macOS 询问过是否允许访问「文稿」文件夹，"
                  + "请到「系统设置 › 隐私与安全性 › 文件与文件夹」里允许声轨访问，然后点「重试」。日志：\(logURL.path)")
        }
    }

    private static func healthy(_ port: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/sources") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    nonisolated private func write(_ text: String) {
        if !FileManager.default.fileExists(atPath: logURL.deletingLastPathComponent().path) {
            try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(text.data(using: .utf8) ?? Data())
            try? handle.close()
        } else {
            try? text.data(using: .utf8)?.write(to: logURL)
        }
        Task { @MainActor [weak self] in
            self?.appendTail(text)
        }
    }

    private func appendTail(_ text: String) {
        logTail = Array((logTail + text).components(separatedBy: "\n").suffix(80)).joined(separator: "\n")
    }

    /// Ask the kernel for a loopback port that is free right now.
    static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return 5100 + Int.random(in: 0..<800) }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return 5100 + Int.random(in: 0..<800) }
        var name = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &name) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        guard ok == 0 else { return 5100 + Int.random(in: 0..<800) }
        let port = Int(UInt16(bigEndian: name.sin_port))
        return port > 0 ? port : 5100 + Int.random(in: 0..<800)
    }
}

// MARK: - Small persisted values

enum Prefs {
    /// True for the command-line modes (`--selftest`, `--snapshot`): they keep their settings, library,
    /// queue and log in a throw-away folder instead of the user's.
    static var testMode = false
    /// `--open <page>`: the sidebar page to show at launch.
    static var startPage: String?

    private static let testSuite = "local.soundtrack.mac.test"
    private static let testDirectory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("soundtrack-test-" + UUID().uuidString, isDirectory: true)

    /// The app's settings, or a separate suite in test mode.
    static var defaults: UserDefaults {
        testMode ? (UserDefaults(suiteName: testSuite) ?? .standard) : .standard
    }

    static var directory: URL {
        let dir = testMode ? testDirectory
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Soundtrack", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Forget everything a test run wrote.
    static func cleanTestState() {
        guard testMode else { return }
        UserDefaults.standard.removePersistentDomain(forName: testSuite)
        try? FileManager.default.removeItem(at: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(testSuite).plist"))
        try? FileManager.default.removeItem(at: testDirectory)
    }

    static func load<T: Codable>(_ name: String) -> T? {
        let url = directory.appendingPathComponent(name + ".json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    static func save<T: Codable>(_ value: T, name: String) {
        let url = directory.appendingPathComponent(name + ".json")
        if let data = try? JSONEncoder().encode(value) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
