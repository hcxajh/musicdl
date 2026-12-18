// Lists on-screen windows (number, owner, title, bounds) so a window can be captured with
// `screencapture -l<number>`. Usage: swift tools/list-windows.swift [owner substring]
import CoreGraphics
import Foundation

let filter = CommandLine.arguments.count > 1 ? CommandLine.arguments[1].lowercased() : ""
let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { exit(1) }
for info in list {
    let owner = info[kCGWindowOwnerName as String] as? String ?? ""
    guard filter.isEmpty || owner.lowercased().contains(filter) else { continue }
    let number = info[kCGWindowNumber as String] as? Int ?? 0
    let title = info[kCGWindowName as String] as? String ?? ""
    let layer = info[kCGWindowLayer as String] as? Int ?? 0
    let bounds = info[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let w = bounds["Width"] as? Double ?? 0, h = bounds["Height"] as? Double ?? 0
    guard w > 100, h > 100, layer == 0 else { continue }
    print("\(number)\t\(owner)\t\(title)\t\(Int(w))x\(Int(h))")
}
