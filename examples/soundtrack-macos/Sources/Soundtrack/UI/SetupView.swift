import AppKit
import SwiftUI

/// Shown when the backend's Python or app.py cannot be found: point at the musicdl checkout.
struct SetupView: View {
    let message: String
    @EnvironmentObject var model: AppModel

    init(message: String) {
        self.message = message
    }

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "waveform")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(Theme.accent)
            Text(model.config.isValid ? "音乐服务没能启动" : "需要 musicdl 的运行环境").font(.title2.weight(.bold))
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
            VStack(alignment: .leading, spacing: 6) {
                pathLine("Python", model.config.python)
                pathLine("app.py", model.config.backend)
                pathLine("音乐文件夹", model.config.library)
                pathLine("下载文件夹", model.config.downloads)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
            HStack {
                Button("选择 musicdl 文件夹…") { pickRepo() }
                    .buttonStyle(.borderedProminent)
                Button(model.config.isValid ? "重试" : "重新检测") { model.restartBackend() }
                Button("打开设置…") {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
            }
            .controlSize(.large)
            Text("声轨用 musicdl 搜索和解析音乐，这是它的运行环境所在。选一次 musicdl 的仓库文件夹（里面有 .venv 和 examples），其它的会自动填好；也可以在「设置」里逐项指定。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pathLine(_ name: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: value.isEmpty || !FileManager.default.fileExists(atPath: value) ? "xmark.circle" : "checkmark.circle")
                .foregroundStyle(value.isEmpty || !FileManager.default.fileExists(atPath: value) ? Color.red : Color.green)
                .frame(width: 16)
            Text(name).foregroundStyle(.secondary).frame(width: 80, alignment: .leading)
            Text(value.isEmpty ? "（未设置）" : value).font(.callout.monospaced()).textSelection(.enabled)
        }
    }

    private func pickRepo() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择 musicdl 的文件夹"
        panel.prompt = "使用这个文件夹"
        if panel.runModal() == .OK, let url = panel.url {
            model.adoptRepoFolder(url)
        }
    }
}
