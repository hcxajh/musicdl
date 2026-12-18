import AppKit
import SwiftUI

// MARK: - Small controls

struct TagView: View {
    let text: String
    var color: Color = Theme.accent

    var body: some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(color.opacity(0.8), lineWidth: 0.8))
    }
}

struct IconHoverButton: View {
    let icon: String
    var help = ""
    var active = false
    var activeIcon: String?
    var activeColor: Color = .pink
    let action: () -> Void
    @State var hover = false

    private var color: Color {
        if active { return activeColor }
        return hover ? .primary : .secondary
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: active ? (activeIcon ?? icon) : icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

struct Chip: View {
    let title: String
    let isOn: Bool
    let action: () -> Void
    @State var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(isOn ? .medium : .regular))
                .padding(.horizontal, 11)
                .padding(.vertical, 4)
                .background(Capsule().fill(isOn ? Theme.accent.opacity(0.15)
                                                : (hover ? Color.primary.opacity(0.1) : Color.primary.opacity(0.05))))
                .foregroundStyle(isOn ? Theme.accent : Color.secondary)
                .overlay(Capsule().stroke(isOn ? Theme.accent.opacity(0.55) : Color.clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// Cover served by the backend (`/api/cover/<token>`, `/api/library/cover?id=…`) with a ♪ placeholder.
struct CoverImage: View {
    let path: String
    var corner: CGFloat = 6
    @EnvironmentObject var model: AppModel
    @State var image: NSImage?
    @State var loadNumber = 0

    init(path: String, corner: CGFloat = 6) {
        self.path = path
        self.corner = corner
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(LinearGradient(colors: [Color.primary.opacity(0.08), Color.primary.opacity(0.18)],
                                     startPoint: .top, endPoint: .bottom))
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: corner >= 20 ? 30 : 13, weight: .light))
                    .foregroundStyle(.secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .onChange(of: path, initial: true) { load() }
    }

    /// A cover that was loaded before shows at once; a new one is fetched in the background.
    private func load() {
        image = model.images.cached(path)
        guard !path.isEmpty else { return }
        loadNumber += 1
        let number = loadNumber
        Task {
            let loaded = await model.images.image(path)
            if number == loadNumber { image = loaded }      // the path may have changed meanwhile
        }
    }
}

// MARK: - Overlays

struct ToastView: View {
    @EnvironmentObject var model: AppModel

    init() {}

    var body: some View {
        if let text = model.toastMessage {
            Text(text)
                .font(.callout)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                .padding(.top, 10)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

struct PromptSheet: View {
    let prompt: TextPrompt
    @State private var text: String
    @Environment(\.dismiss) private var dismiss

    init(prompt: TextPrompt) {
        self.prompt = prompt
        _text = State(initialValue: prompt.initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(prompt.title).font(.headline)
            TextField("名称", text: $text)
                .textFieldStyle(.roundedBorder)
                .onSubmit(confirm)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(prompt.confirm, action: confirm)
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func confirm() {
        let value = text.trimmed
        guard !value.isEmpty else { return }
        dismiss()
        prompt.action(value)
    }
}

// MARK: - List headers

struct ListHeader: View {
    let title: String
    var subtitle = ""
    var systemImage = "music.note"
    var tracks: [Track] = []
    var tint: Color = Theme.accent
    var coverPath = ""
    @EnvironmentObject var model: AppModel

    init(title: String, subtitle: String = "", systemImage: String = "music.note", tracks: [Track] = [],
         tint: Color = Theme.accent, coverPath: String = "") {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.tracks = tracks
        self.tint = tint
        self.coverPath = coverPath
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 20) {
            Group {
                if coverPath.isEmpty {
                    Image(systemName: systemImage)
                        .font(.system(size: 44, weight: .light))
                        .foregroundStyle(.white)
                        .frame(width: 120, height: 120)
                        .background(tint.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    CoverImage(path: coverPath, corner: 10).frame(width: 120, height: 120)
                }
            }
            .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.system(size: 26, weight: .bold)).lineLimit(2)
                Text(subtitle).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button { model.player.play(tracks, title: title) } label: { Label("播放全部", systemImage: "play.fill") }
                        .buttonStyle(.borderedProminent)
                        .disabled(tracks.isEmpty)
                    Button { model.player.play(tracks, title: title, shuffle: true) } label: { Label("随机播放", systemImage: "shuffle") }
                        .disabled(tracks.isEmpty)
                    Button { model.addToQueue(tracks) } label: { Label("加入队列", systemImage: "plus") }
                        .disabled(tracks.isEmpty)
                }
                .padding(.top, 4)
                .controlSize(.large)
            }
            Spacer()
        }
        .padding(24)
    }
}
