import AppKit
import Foundation

/// `--lyrics-probe`: shows the real 桌面歌词 panel for a few seconds right under the mouse pointer
/// (nothing is activated) and checks with synthesized events that hovering, dragging and the close
/// button work in a panel that is never the key window. Prints what it observed.
enum LyricsProbe {
    @MainActor
    static func run() async {
        setvbuf(stdout, nil, _IONBF, 0)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let model = AppModel()
        model.player.player.isMuted = true
        model.start()
        let ready = await waitUntil(45) {
            if case .ready = model.backend.state { return true }
            return false
        }
        guard ready else { print("FAIL backend not ready"); model.backend.stop(); return }
        _ = await waitUntil(90) { model.library.library.isComplete && !model.library.albums.isEmpty }
        let track = model.library.allTracks.first { $0.songName.lowercased().contains("from now on") }
            ?? model.library.allTracks.first { $0.ext.lowercased() == "flac" && $0.hasLyric }
        guard let track else { print("FAIL no track"); model.backend.stop(); return }
        model.player.play([track], title: "probe")
        _ = await waitUntil(15) { model.player.position > 1 && model.player.lyricLine != nil }
        model.player.seek(to: 20)
        await pump(0.8)
        if model.player.isPlaying { model.player.toggle() }      // keep this line while the panel is checked

        let mouse = NSEvent.mouseLocation
        let lyrics = model.desktopLyrics
        lyrics.show()
        lyrics.probeCenter(on: mouse)
        await pump(0.8)
        let window = lyrics.probeWindowNumber ?? -1
        print("WINDOW \(window) HOVER \(lyrics.isHovering) FRAME \(lyrics.probeFrame.map { NSStringFromRect($0) } ?? "-")")
        print("TRACK \(track.songName) · 译文行 \(lyrics.probeTranslation ?? "-")")
        print("FIT \(lyrics.probeFit) TEXT \(lyrics.probeText)")
        await pump(1.5)                                       // the shell screenshots the window meanwhile

        // 1. drag the strip 80 pt to the right by its text
        let before = lyrics.probeFrame?.origin.x ?? 0
        click(window: window, at: NSPoint(x: 80, y: (lyrics.probeFrame?.height ?? 60) / 2), drag: CGSize(width: 80, height: 0))
        await pump(0.8)
        let after = lyrics.probeFrame?.origin.x ?? 0
        print("DRAG \(Int(before)) -> \(Int(after)) \(abs(after - before - 80) < 3 ? "OK" : "FAIL")")

        // 2. back under the pointer, then click the close button
        lyrics.probeCenter(on: mouse)
        await pump(0.8)
        print("HOVER2 \(lyrics.isHovering)")

        // 3. a line longer than the width cap wraps (two lines at most) instead of being cut
        let single = lyrics.probeFrame?.height ?? 0
        lyrics.probeOverride = (LyricLine(id: 0, time: 0, text: String(repeating: "生活可以如此完美 ", count: 30),
                                          translation: "Life can be so perfect, when we share it together"),
                                LyricLine(id: 1, time: 10, text: "下一句"))
        await pump(0.5)
        if let frame = lyrics.probeFrame {
            let ok = frame.width <= 760.5 && frame.height > single + 12
            print("WRAP \(NSStringFromRect(frame)) \(ok ? "OK" : "FAIL")")
        }
        await pump(1.5)                                       // the shell screenshots the window meanwhile
        lyrics.probeOverride = nil
        await pump(0.6)

        if let frame = lyrics.probeFrame {
            click(window: window, at: NSPoint(x: frame.width - 18 - 12, y: frame.height / 2), drag: .zero)
        }
        await pump(0.6)
        print("CLOSED \(lyrics.isShown ? "FAIL still shown" : "OK")")
        lyrics.hide()
        model.player.stop()
        model.backend.stop()
        return
    }

    /// Keep the main loop turning and hand the queued events to the windows.
    private static func pump(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            while let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.02),
                                               inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static func click(window: Int, at point: NSPoint, drag: CGSize) {
        func post(_ type: NSEvent.EventType, _ at: NSPoint) {
            guard let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { return }
            NSApp.postEvent(event, atStart: false)
        }
        post(.leftMouseDown, point)
        for i in 1...6 {
            post(.leftMouseDragged, NSPoint(x: point.x + drag.width * Double(i) / 6, y: point.y - drag.height * Double(i) / 6))
        }
        post(.leftMouseUp, NSPoint(x: point.x + drag.width, y: point.y - drag.height))
    }
}
