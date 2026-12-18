// swift-tools-version:5.9
import PackageDescription

// 声轨 · Soundtrack for Mac: a native SwiftUI front end for the musicdl backend
// (examples/claudeai-modern-web-music-player/app.py, started as a helper process).
let package = Package(
    name: "Soundtrack",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Soundtrack",
            path: "Sources/Soundtrack"
        )
    ]
)
