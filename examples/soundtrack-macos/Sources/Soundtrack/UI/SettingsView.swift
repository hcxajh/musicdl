import AppKit
import SwiftUI

/// ⌘, — where the backend lives.
struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section("音乐服务（musicdl 运行环境）") {
                pathRow("Python 解释器", "python", pickDirectories: false)
                pathRow("后端脚本 app.py", "backend", pickDirectories: false)
                Text("声轨用 musicdl 搜索和解析音乐，需要能运行的 Python 环境（通常是仓库里的 .venv）和 examples/claudeai-modern-web-music-player/app.py。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("文件夹") {
                pathRow("音乐文件夹", "library", pickDirectories: true)
                pathRow("下载文件夹", "downloads", pickDirectories: true)
            }
            Section("启动") {
                HStack {
                    Text("修改路径后需要重启音乐服务")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("恢复默认") { model.resetConfig() }
                    Button("重启音乐服务") { model.restartBackend() }
                        .disabled(!model.config.isValid)
                }
                if case .ready(let port) = model.backend.state {
                    Text("音乐服务运行中：127.0.0.1:\(port)").font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    Text("后端日志：\(model.backend.logPath)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("打开日志文件夹") { model.openLogs() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 500)
    }

    private func pathRow(_ label: String, _ key: String, pickDirectories: Bool) -> some View {
        HStack {
            Text(label).frame(width: 130, alignment: .leading)
            TextField("", text: Binding(get: { model.config[key] }, set: { model.config[key] = $0 }))
                .font(.callout.monospaced())
                .textFieldStyle(.roundedBorder)
            Button("选择…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = !pickDirectories
                panel.canChooseDirectories = pickDirectories
                panel.allowsMultipleSelection = false
                let current = model.config[key]
                if !current.isEmpty, FileManager.default.fileExists(atPath: current) {
                    panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent()
                }
                if panel.runModal() == .OK, let url = panel.url {
                    model.config[key] = url.path
                }
            }
        }
    }
}
