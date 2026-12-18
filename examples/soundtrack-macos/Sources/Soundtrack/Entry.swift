import AppKit
import SwiftUI

/// Entry point: the GUI app, or one of the command-line modes used to verify it without a display.
@main
struct Entry {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--help") || args.contains("-h") {
            print("""
            声轨 · Soundtrack — musicdl 的原生 Mac 播放器

            Soundtrack                          打开播放器
            Soundtrack --open <页面>             直接显示某一页：search / liked / recent / library / downloads / album / artist
            Soundtrack --selftest               启动音乐服务并自检播放、歌词、搜索翻页、下载、定时停止（终端输出结果）
            Soundtrack --snapshot <目录>        把各个页面离屏渲染成 PNG（不开窗口）
            Soundtrack --sidebar-probe          在屏幕外点一遍侧边栏，确认每一行都能选中、列表不会藏到播放条后面
            Soundtrack --lyrics-probe           在鼠标下方短暂显示桌面歌词，用模拟事件检查悬停、拖动、关闭
            """)
            return
        }
        if args.contains("--selftest") {
            Prefs.testMode = true
            runBlocking { await SelfTest.run() }
            Prefs.cleanTestState()
            return
        }
        if args.contains("--lyrics-probe") {
            Prefs.testMode = true
            runBlocking { await LyricsProbe.run() }
            Prefs.cleanTestState()
            return
        }
        if args.contains("--sidebar-probe") {
            Prefs.testMode = true
            runBlocking { await SidebarProbe.run() }
            Prefs.cleanTestState()
            return
        }
        if let i = args.firstIndex(of: "--snapshot") {
            let directory = args.indices.contains(i + 1) ? args[i + 1] : "/tmp/soundtrack-snapshots"
            Prefs.testMode = true
            runBlocking { await Snapshots.run(to: directory) }
            Prefs.cleanTestState()
            return
        }
        if let i = args.firstIndex(of: "--open"), args.indices.contains(i + 1) {
            Prefs.startPage = args[i + 1]
        }
        SoundtrackApp.main()
    }

    /// Run an async main-actor job from synchronous main, keeping the main run loop turning.
    static func runBlocking(_ job: @escaping @MainActor () async -> Void) {
        let done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            await job()
            done.signal()
        }
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }
}

/// `await` until `condition` holds or `timeout` passes; returns whether it held.
@MainActor
func waitUntil(_ timeout: TimeInterval, _ condition: @escaping () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return condition()
}
