import Foundation

struct LyricLine: Identifiable, Hashable {
    var id: Int
    var time: TimeInterval
    var text: String
    /// A second line that shares the timestamp — usually the translation.
    var translation = ""
}

struct Lyrics: Equatable {
    var lines: [LyricLine] = []
    var synced = false

    static let empty = Lyrics()

    /// Index of the line shown at `t`, nil when there is no synced line yet.
    func index(at t: TimeInterval) -> Int? {
        guard synced, !lines.isEmpty else { return nil }
        var lo = 0, hi = lines.count - 1, answer: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= t {
                answer = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return answer
    }

    /// The line at `index` and the one after it (桌面歌词 shows both).
    func current(_ index: Int?) -> (line: LyricLine?, next: LyricLine?) {
        guard let index, lines.indices.contains(index) else { return (nil, nil) }
        return (lines[index], index + 1 < lines.count ? lines[index + 1] : nil)
    }
}

/// LRC parser: `[mm:ss.xx]`, several tags per line, metadata tags skipped,
/// word-level `<mm:ss.xx>` marks stripped. Lines that share a timestamp are one
/// entry: the first is the text, the others (a translation) go with it.
enum LRC {
    private static let timeTag = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#)
    private static let wordTag = try! NSRegularExpression(pattern: #"<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>"#)

    static func parse(_ text: String) -> Lyrics {
        var items: [(time: TimeInterval, text: String)] = []
        var synced = false
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let ns = line as NSString
            let full = NSRange(location: 0, length: ns.length)
            let matches = timeTag.matches(in: line, range: full)
            if matches.isEmpty {
                if !line.hasPrefix("[") { items.append((0, line)) }
                continue
            }
            var times: [TimeInterval] = []
            for m in matches {
                guard let minutes = Double(ns.substring(with: m.range(at: 1))),
                      let seconds = Double(ns.substring(with: m.range(at: 2))) else { continue }
                var fraction = 0.0
                if m.range(at: 3).location != NSNotFound {
                    let digits = ns.substring(with: m.range(at: 3))
                    if let v = Double(digits) { fraction = v / pow(10, Double(digits.count)) }
                }
                let t = minutes * 60 + seconds + fraction
                if t < 24 * 3600 { times.append(t) }
            }
            guard !times.isEmpty else { continue }
            var content = timeTag.stringByReplacingMatches(in: line, range: full, withTemplate: "")
            content = wordTag.stringByReplacingMatches(in: content, range: NSRange(location: 0, length: (content as NSString).length), withTemplate: "")
            content = content.trimmingCharacters(in: .whitespaces)
            for t in times { items.append((t, content)) }
            synced = true
        }
        // Stable: equal times keep the order they have in the file (original before translation).
        let ordered = items.enumerated().sorted { a, b in
            a.element.time != b.element.time ? a.element.time < b.element.time : a.offset < b.offset
        }
        var out: [LyricLine] = []
        for (_, item) in ordered {
            if synced, let last = out.last, abs(last.time - item.time) < 0.02 {
                // The same moment again: a translation (or a second credit line) shown with the line.
                if item.text.isEmpty { continue }
                if out[out.count - 1].text.isEmpty {
                    out[out.count - 1].text = item.text
                } else if out[out.count - 1].translation.isEmpty {
                    out[out.count - 1].translation = item.text
                } else {
                    out[out.count - 1].translation += "\n" + item.text
                }
            } else {
                out.append(LyricLine(id: out.count, time: item.time, text: item.text))
            }
        }
        for i in out.indices { out[i].id = i }
        return Lyrics(lines: out, synced: synced)
    }
}
