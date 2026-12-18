import AppKit
import Foundation
import SwiftUI

/// `--sidebar-probe`: hosts the main window's content in an invisible window far off-screen and clicks its way
/// down the sidebar with synthesized events, printing which sidebar rows change the selection.
enum SidebarProbe {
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
        _ = await waitUntil(20) { model.library.library.isComplete }
        let playlist = model.store.createPlaylist(named: "探测歌单", tracks: [])
        model.selection = .liked            // so that clicking the first row (发现音乐) shows up as a change

        let hosting = NSHostingView(rootView: MainView().environmentObject(model).tint(Theme.accent))
        hosting.frame = NSRect(x: 0, y: 0, width: 980, height: 644)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) - 1)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))           // far outside every screen
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        await pump(1.2)

        func current() -> String { model.selection.map { "\($0)" } ?? "nil" }
        var last = current()
        print("START \(last)")
        var selected: [String] = []
        let height = hosting.frame.height
        for top in stride(from: 16, through: 440, by: 5) {
            click(window: window, at: NSPoint(x: 100, y: height - Double(top)))
            await pump(0.12)
            let now = current()
            if now != last {
                print("  y=\(top) -> \(now)")
                selected.append(now)
                last = now
            }
        }
        let names: [String: String] = ["liked": "我喜欢", "recent": "最近播放", "library": "本地音乐", "downloads": "下载"]
        var missing = names.values.sorted()
        for (key, name) in names where selected.contains(where: { $0 == key }) { missing.removeAll { $0 == name } }
        let gotPlaylist = selected.contains { $0.hasPrefix("playlist(") }
        print("CLICK \(selected.contains(where: { $0 == "search" }) ? "OK" : "FAIL no row reacted to the clicks")")
        print("PLAYLIST \(gotPlaylist ? "OK" : "FAIL")")
        print("ROWS \(missing.isEmpty ? "OK" : "FAIL missing \(missing.joined(separator: ", "))")")

        // The player bar sits below the split view, so both columns have to end at the top of the bar: a
        // column that runs on under it hides its last rows (and the sidebar's status line) behind the bar.
        // More playlists than fit, scrolled to the end: the last row must still sit above the bar.
        // (Coordinates are the hosting view's: 0 is the top edge.)
        model.selection = .library
        model.library.section = .songs
        for i in 0..<40 { model.store.createPlaylist(named: "歌单 \(i)", tracks: []) }
        await pump(1.0)
        func findScroll(_ prefix: String) -> NSScrollView? {
            func search(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView, scroll.frame.width > 150,
                   String(describing: type(of: scroll)).hasPrefix(prefix) { return scroll }
                for sub in view.subviews { if let found = search(sub) { return found } }
                return nil
            }
            return search(hosting)
        }
        func report(_ scroll: NSScrollView, as name: String) -> CGRect {
            let frame = scroll.convert(scroll.bounds, to: hosting)
            print(String(format: "%@ y %.0f..%.0f of %.0f (bar %.0f)", name, frame.minY, frame.maxY, hosting.frame.height, PlayerBar.height))
            return frame
        }
        let detailScroll = findScroll("HostingScrollView")
        let sidebar = findScroll("ListCore")
        let detail = detailScroll.map { report($0, as: "DETAIL") }
        let sidebarFrame = sidebar.map { report($0, as: "SIDEBAR") }
        let clear = [detail, sidebarFrame].compactMap { $0 }.count == 2
            && [detail, sidebarFrame].compactMap { $0 }.allSatisfy { abs($0.maxY - (hosting.frame.height - PlayerBar.height)) < 2 }
        print("COLUMNS \(clear ? "OK" : "FAIL a column runs on under the player bar")")
        if let sidebar {
            scrollToEnd(sidebar)
            await pump(0.8)
            hosting.layoutSubtreeIfNeeded()
            if let bottom = lastRowBottom(in: sidebar) {
                print(String(format: "LAST ROW bottom edge %.0f pt from the bottom", bottom))
                print("TAIL \(bottom >= PlayerBar.height - 1 ? "OK" : "FAIL the last row stays behind the player bar")")
            } else {
                print("TAIL FAIL no table row found")
            }
        }
        if let path = ProcessInfo.processInfo.environment["SOUNDTRACK_PROBE_IMAGE"],
           let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
                print("IMAGE \(path)")
            }
        }
        window.orderOut(nil)
        window.contentView = nil
        model.player.stop()
        model.backend.stop()
    }

    /// Scrolls a scroll view to the end of its document.
    private static func scrollToEnd(_ scroll: NSScrollView) {
        guard let clip = scroll.contentView as? NSClipView, let doc = clip.documentView else { return }
        clip.scroll(to: NSPoint(x: 0, y: doc.isFlipped ? max(0, doc.frame.height - clip.bounds.height) : 0))
        scroll.reflectScrolledClipView(clip)
    }

    /// The bottom edge of the sidebar's last row in hosting-view coordinates.
    private static func lastRowBottom(in scroll: NSScrollView) -> CGFloat? {
        guard let table = scroll.contentView.documentView as? NSTableView, table.numberOfRows > 0,
              let row = table.rowView(atRow: table.numberOfRows - 1, makeIfNecessary: false) else { return nil }
        return row.convert(row.bounds, to: scroll.enclosingScrollView?.window?.contentView).minY
    }

    /// Keep the main loop turning and hand the queued events to the windows.
    private static func pump(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            var event = await nextEvent()
            while let current = event {
                NSApp.sendEvent(current)
                event = await nextEvent()
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private static func nextEvent() async -> NSEvent? {
        await NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.02), inMode: .default, dequeue: true)
    }

    private static func click(window: NSWindow, at point: NSPoint) {
        func post(_ type: NSEvent.EventType) {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            else { return }
            NSApp.postEvent(event, atStart: false)
        }
        post(.leftMouseDown)
        post(.leftMouseUp)
    }
}
