import AppKit
import Combine
import SwiftUI

/// 桌面歌词：悬浮在所有窗口之上的歌词条，显示正在唱的句子和下一句（参考 QQ 音乐）。
/// 可以拖到任意位置，锁定后鼠标会穿透它；位置、字号、锁定状态都记得住。
@MainActor
final class DesktopLyricsController: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isShown = false
    @Published var isHovering = false
    /// Locked: clicks go through the lyrics to whatever lies under them.
    @Published var isLocked = Prefs.defaults.bool(forKey: "lyrics.desktop.locked") {
        didSet {
            Prefs.defaults.set(isLocked, forKey: "lyrics.desktop.locked")
            panel?.ignoresMouseEvents = isLocked
            if isLocked { isHovering = false }
            relayout()
        }
    }
    @Published var fontSize = Prefs.defaults.object(forKey: "lyrics.desktop.fontSize") as? Double ?? 30 {
        didSet {
            fontSize = min(48, max(18, fontSize))
            Prefs.defaults.set(fontSize, forKey: "lyrics.desktop.fontSize")
            relayout()
        }
    }
    /// `--lyrics-probe` shows these lines instead of the real ones (to check the layout with a long line).
    var probeOverride: (line: LyricLine, next: LyricLine?)? {
        didSet { signature = ""; relayout() }
    }

    private var panel: NSPanel?
    private var hosting: LyricsHostingView<DesktopLyricsView>?
    private weak var player: PlayerCenter?
    private var changes: AnyCancellable?
    private var signature = ""
    private static let maxWidth: CGFloat = 760

    func attach(_ player: PlayerCenter) {
        guard self.player == nil else { return }
        self.player = player
        changes = player.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.relayout() }        // after the new line has landed
        }
    }

    func toggle() { isShown ? hide() : show() }

    func show() {
        let panel = self.panel ?? makePanel()
        isShown = true
        relayout()
        if let origin = Self.savedOrigin, NSScreen.screens.contains(where: { NSMouseInRect(origin, $0.frame, false) }) {
            panel.setFrameOrigin(origin)
        } else if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: visible.midX - panel.frame.width / 2, y: visible.minY + 56))
        }
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
        isShown = false
        isHovering = false
    }

    func nudgeFontSize(_ delta: Double) { fontSize += delta }

    /// Called while the strip is dragged: one gesture (same start point) moves the panel from where it began.
    func drag(from start: CGPoint, by translation: CGSize) {
        guard let panel, !isLocked else { return }
        if dragStart?.start != start {
            dragStart = (start, panel.frame.origin)
        }
        let origin = dragStart!.origin
        panel.setFrameOrigin(NSPoint(x: origin.x + translation.width, y: origin.y - translation.height))
    }

    private var dragStart: (start: CGPoint, origin: NSPoint)?

    // For `--lyrics-probe`: where the panel is and what it shows.
    var probeWindowNumber: Int? { panel?.windowNumber }
    var probeFrame: NSRect? { panel?.frame }
    /// For `--lyrics-probe`: the last measurement and the line it was for.
    private(set) var probeFit = CGSize.zero
    private(set) var probeText = ""

    var probeTranslation: String? {
        guard let player else { return nil }
        return player.lyrics.current(player.lyricLine).line?.translation
    }

    func probeCenter(on point: NSPoint) {
        guard let panel else { return }
        panel.setFrameOrigin(NSPoint(x: point.x - panel.frame.width / 2, y: point.y - panel.frame.height / 2))
    }

    // MARK: Internals

    private func makePanel() -> NSPanel {
        let view = DesktopLyricsView(controller: self, line: nil, next: nil, upcoming: nil, title: "")
        let hosting = LyricsHostingView(rootView: view)
        // The window is sized by relayout(); without this the view's minimum size (a two-line main
        // sentence at the narrowest width) would keep the panel from shrinking back to one line.
        hosting.sizingOptions = []
        hosting.onHover = { [weak self] inside in
            guard let self, !self.isLocked else { return }
            self.isHovering = inside
            self.relayout()                                 // the hover controls need room
        }
        hosting.frame = NSRect(x: 0, y: 0, width: 160, height: 60)
        let panel = NSPanel(contentRect: hosting.frame,
                            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.ignoresMouseEvents = isLocked
        panel.animationBehavior = .none
        panel.delegate = self
        panel.contentView = hosting
        self.panel = panel
        self.hosting = hosting
        return panel
    }

    /// What the strip shows right now.
    private func content() -> (line: LyricLine?, next: LyricLine?, upcoming: LyricLine?, title: String) {
        var line: LyricLine?, next: LyricLine?, upcoming: LyricLine?
        var title = "声轨"
        if let probeOverride {
            (line, next) = (probeOverride.line, probeOverride.next)
        } else if let player {
            (line, next) = player.lyrics.current(player.lyricLine)
            upcoming = line == nil ? player.lyrics.lines.first : nil
            if let track = player.current { title = "\(track.songName) — \(track.singers)" }
        }
        return (line, next, upcoming, title)
    }

    /// Size the panel to its content — measured with the width cap, so a line that fits is shown whole and a
    /// longer one wraps — while keeping the top centre where it is.
    private func relayout() {
        guard isShown, let panel, let hosting else { return }
        let content = content()
        let signature = [content.line?.text ?? "", content.line?.translation ?? "", content.next?.text ?? "",
                         content.upcoming?.text ?? "", content.title, "\(fontSize)",
                         "\(isHovering)", "\(isLocked)"].joined(separator: "\u{1F}")
        guard signature != self.signature else { return }
        self.signature = signature
        let view = DesktopLyricsView(controller: self, line: content.line, next: content.next,
                                     upcoming: content.upcoming, title: content.title)
        hosting.rootView = view
        probeFit = Self.measure(view)
        probeText = content.line?.text ?? ""
        let size = probeFit
        let old = panel.frame
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.setContentSize(size)
        panel.setFrameOrigin(NSPoint(x: old.midX - size.width / 2, y: old.maxY - size.height))
    }

    /// The size the strip needs: as wide as its longest line, up to the cap; a longer line wraps.
    static func measure(_ view: DesktopLyricsView) -> CGSize {
        // A fresh hosting controller every time: a reused one keeps the previous size when only the
        // controller's own state changed (hover), so the hover controls would not get their room.
        let measurer = NSHostingController(rootView: view)
        _ = measurer.view
        let fit = measurer.sizeThatFits(in: CGSize(width: maxWidth, height: 10_000))
        return NSSize(width: min(max(fit.width, 120), maxWidth), height: max(fit.height, 40))
    }

    private static var savedOrigin: NSPoint? {
        guard let values = Prefs.defaults.array(forKey: "lyrics.desktop.origin") as? [Double], values.count == 2 else { return nil }
        return NSPoint(x: values[0], y: values[1])
    }

    // MARK: NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        guard isShown, let panel, panel.screen != nil, !panel.frame.isEmpty else { return }
        Prefs.defaults.set([Double(panel.frame.origin.x), Double(panel.frame.origin.y)], forKey: "lyrics.desktop.origin")
    }
}

/// The hosting view reports the pointer entering or leaving, also while the panel is not the key window.
private final class LyricsHostingView<Content: View>: NSHostingView<Content> {
    var onHover: ((Bool) -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        self.area = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHover?(false)
    }
}

struct DesktopLyricsView: View {
    @ObservedObject var controller: DesktopLyricsController
    /// The line being sung and the one after it.
    let line: LyricLine?
    let next: LyricLine?
    /// Before the first line starts it is already shown faintly.
    let upcoming: LyricLine?
    /// Without any lyrics: the song.
    let title: String

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                if let line {
                    text(line.text.isEmpty ? "♪" : line.text, size: controller.fontSize, weight: .bold,
                         color: Theme.accent, lines: 2)
                    if !line.translation.isEmpty {
                        text(line.translation, size: controller.fontSize * 0.6, weight: .regular, color: .secondary)
                    }
                    if let next, !next.text.isEmpty {
                        text(next.text, size: controller.fontSize * 0.55, weight: .regular, color: Color.secondary.opacity(0.8))
                    }
                } else if let upcoming {
                    text(upcoming.text.isEmpty ? "♪" : upcoming.text, size: controller.fontSize, weight: .bold, color: Color.secondary)
                } else {
                    text(title, size: controller.fontSize * 0.7, weight: .semibold, color: .secondary)
                }
            }
            if controller.isHovering && !controller.isLocked {
                controls
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.primary.opacity(controller.isHovering && !controller.isLocked ? 0.14 : 0.06)))
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .gesture(dragGesture)
        .animation(.easeInOut(duration: 0.15), value: controller.isHovering)
    }

    /// Dragging the strip moves the panel (WindowDragGesture needs macOS 15; this works on 14 too).
    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in controller.drag(from: value.startLocation, by: value.translation) }
    }

    private func text(_ string: String, size: Double, weight: Font.Weight, color: Color, lines: Int = 1) -> some View {
        Text(string)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(color)
            .lineLimit(lines)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .truncationMode(.tail)
    }

    private var controls: some View {
        HStack(spacing: 2) {
            controlButton("textformat.size.smaller", "小一号") { controller.nudgeFontSize(-2) }
            controlButton("textformat.size.larger", "大一号") { controller.nudgeFontSize(2) }
            controlButton("lock", "锁定歌词（锁定后鼠标会穿透歌词，在「播放」菜单里解锁）") { controller.isLocked = true }
            controlButton("xmark", "关闭桌面歌词") { controller.hide() }
        }
    }

    private func controlButton(_ icon: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
