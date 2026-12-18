import AppKit
import AVFoundation
import Foundation

/// `--selftest`: starts the backend like the app does, then exercises search, the local library,
/// playback through AVPlayer, lyrics and a download. Audio is muted, downloads go to the throw-away
/// test folder. Exit code 1 when a check fails.
enum SelfTest {
    @MainActor
    static func run() async {
        setvbuf(stdout, nil, _IONBF, 0)
        var passed = 0, failed = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            if ok { passed += 1 } else { failed += 1 }
            print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  — " + detail)")
        }

        // 1. LRC parser
        let lrc = LRC.parse("[ti:歌]\n[00:01.50][00:03.00]hello <00:01.50>world\n\n[ar:手]\nplain line\n[00:02.2]second")
        check("LRC: 时间标签、多标签、元数据、逐字标记", lrc.synced && lrc.lines.map(\.time) == [0, 1.5, 2.2, 3.0]
              && lrc.lines[1].text == "hello world" && lrc.index(at: 2.5) == 2 && lrc.index(at: 0.5) == 0,
              "\(lrc.lines.count) 行")
        check("LRC: 无时间标签当纯文本", !LRC.parse("a\nb").synced && LRC.parse("a\nb").lines.count == 2)
        let translated = LRC.parse("[00:11.301]Memories light the corners\n[00:11.301]回忆照亮我心中的角落\n[00:21.341]Misty water")
        check("LRC: 同一时间戳的原文和译文合成一行", translated.lines.count == 2
              && translated.lines[0].text == "Memories light the corners" && translated.lines[0].translation == "回忆照亮我心中的角落"
              && translated.index(at: 12) == 0, "\(translated.lines.count) 行")
        let (line, next) = translated.current(0)
        check("LRC: 桌面歌词取当前句和下一句", line?.text == "Memories light the corners" && next?.text == "Misty water")

        // 2. backend
        let model = AppModel()
        model.config.downloads = Prefs.directory.appendingPathComponent("downloads").path   // keep the test download out of the user's folder
        model.start()
        let started = Date()
        let ready = await waitUntil(45) {
            if case .ready = model.backend.state { return true }
            if case .failed = model.backend.state { return true }
            return false
        }
        var port = 0
        if case .ready(let p) = model.backend.state { port = p }
        check("后端: 作为子进程启动并通过健康检查", ready && port > 0, port > 0 ? "端口 \(port)，\(String(format: "%.1f", Date().timeIntervalSince(started))) s" : "\(model.backend.state)")

        // 3. sources and the local library
        let sources = (try? await model.api.sources()) ?? []
        check("音乐源: 4 个", sources.count == 4, sources.map(\.label).joined(separator: "/"))
        let libraryStarted = Date()
        let libraryReady = await waitUntil(60) { model.library.library.isComplete && !model.library.albums.isEmpty }
        let library = model.library.library
        check("本地音乐: 扫描到专辑并读 complete", libraryReady && library.albums.count >= 45 && library.allTracks.count >= 300,
              "\(library.albums.count) 张专辑 · \(library.allTracks.count) 首 · \(library.root)")
        let withCover = library.albums.filter(\.hasCover).count
        check("本地音乐: 有封面的专辑", withCover >= 40, "\(withCover) 张")
        let flac = library.allTracks.first { $0.ext.lowercased() == "flac" && $0.hasLyric }
        let ogg = library.allTracks.first { $0.ext.lowercased() == "ogg" }
        let mp3 = library.allTracks.first { $0.ext.lowercased() == "mp3" }
        check("本地音乐: FLAC / OGG / MP3 各找到一首", flac != nil && ogg != nil && mp3 != nil)
        let groups = model.library.artistGroups
        check("本地音乐: 按歌手分组", !groups.isEmpty && groups.contains { $0.name.contains("张国荣") } && groups.allSatisfy { !$0.tracks.isEmpty },
              "\(groups.count) 位歌手")
        if let cover = library.albums.first(where: \.hasCover), let image = await model.images.image(cover.coverPath) {
            check("封面: 能从后端读到图片", image.size.width > 0, "\(Int(image.size.width))px")
        } else {
            check("封面: 能从后端读到图片", false)
        }

        // 4. playback through AVPlayer (muted)
        model.player.player.isMuted = true
        if let flac {
            model.player.play([flac], title: "自测")
            let ok = await waitUntil(20) { model.player.position > 1.0 && model.player.duration > 10 }
            check("播放: 本地 FLAC 能播、进度走、时长对", ok, String(format: "%.1f s / %.0f s", model.player.position, model.player.duration))
            let lyrics = (try? await model.api.lyric(flac.lyricPath)) ?? ""
            let parsed = LRC.parse(lyrics)
            check("歌词: 本地 FLAC 同名 .lrc 能读并同步", parsed.synced && parsed.lines.count > 5 && model.player.lyrics.lines.count > 5,
                  "\(parsed.lines.count) 行")
            let lyricShown = await waitUntil(3) { model.player.lyricLine != nil }
            check("歌词: 播放时高亮当前行", lyricShown && (model.player.lyricLine ?? -1) >= 0)
        }
        if let ogg {
            model.player.play([ogg], title: "自测")
            let ok = await waitUntil(15) { model.player.position > 1.0 && model.player.isPlaying }
            check("播放: 本地 OGG 能播", ok, String(format: "%.1f s / %.0f s", model.player.position, model.player.duration))
        }
        // queue behaviour
        if let mp3, let flac {
            model.player.play([flac, mp3], title: "自测")
            model.player.next()
            let switched = await waitUntil(10) { model.player.current?.key == mp3.key && model.player.position > 0.5 }
            check("队列: 下一首", switched, model.player.current?.songName ?? "nil")
            model.player.previous()
            let back = await waitUntil(10) { model.player.current?.key == flac.key && model.player.position > 0.3 }
            check("队列: 上一首", back, model.player.current?.songName ?? "nil")
            model.player.seek(to: 60)
            let sought = await waitUntil(5) { abs(model.player.position - 60) < 3 }
            check("播放: 拖动到 60 s", sought, String(format: "%.1f s", model.player.position))
            model.player.playNext([mp3])
            let inserted = model.player.queue.count == 3 && model.player.queue.indices.contains(model.player.index + 1)
                && model.player.queue[model.player.index + 1].key == mp3.key
            check("队列: 下一首播放插入到当前之后", inserted, "\(model.player.queue.count) 首")
            check("最近播放: 播过的歌按顺序记下", model.store.recent.count >= 3 && model.store.recent.first?.key == model.player.current?.key,
                  "\(model.store.recent.count) 首，最新《\(model.store.recent.first?.songName ?? "")》")
        }
        // 定时停止播放
        model.player.setSleepTimer(minutes: 10)
        let armed = model.player.sleepDeadline != nil
        model.player.setSleepTimer(minutes: nil)
        check("定时停止: 能设置也能取消", armed && model.player.sleepDeadline == nil)
        if model.player.current != nil {
            if !model.player.isPlaying { model.player.toggle() }
            _ = await waitUntil(5) { model.player.isPlaying }
            model.player.setSleepTimer(minutes: 0.04)             // 2.4 s
            let paused = await waitUntil(12) { !model.player.isPlaying && model.player.sleepDeadline == nil }
            check("定时停止: 到点淡出并暂停", paused)
        }

        // 5. online search + stream
        var online: Track?
        if let migu = sources.first(where: { $0.short == "Migu" }) ?? sources.first {
            var tracks: [Track] = []
            let stream = model.api.events("/api/search", query: [
                URLQueryItem(name: "q", value: "张国荣 沉默是金"),
                URLQueryItem(name: "sources", value: migu.id),
                URLQueryItem(name: "page", value: "1")
            ])
            let deadline = Date().addingTimeInterval(40)
            do {
                for try await (event, data) in stream {
                    if event == "result", let payload = try? model.api.decode(Data(data.utf8)) as OnlinePayload {
                        tracks.append(payload.track)
                        if tracks.count >= 4 || Date() > deadline { break }
                    }
                    if Date() > deadline { break }
                }
            } catch {
                print("      search stream: \(error.localizedDescription)")
            }
            check("搜索: 咪咕流式返回结果", tracks.count >= 1, "\(tracks.count) 条，\(tracks.first?.songName ?? "") - \(tracks.first?.singers ?? "")")
            if let first = tracks.first {
                let resolved = try? await model.api.resolve(first.forSaving)
                check("解析: 用保存的记录重新拿到 token", resolved?.token.isEmpty == false)
                let token = resolved?.token ?? first.token
                var copy = first
                copy.token = token
                online = copy
                model.player.play([copy], title: "自测")
                let ok = await waitUntil(25) { model.player.position > 1.0 && model.player.duration > 10 }
                check("播放: 在线流通过后端代理能播、能拖", ok, String(format: "%.1f s / %.0f s", model.player.position, model.player.duration))
                model.player.seek(to: 30)
                let sought = await waitUntil(5) { abs(model.player.position - 30) < 3 }
                check("播放: 在线流拖动到 30 s", sought)
                let text = (try? await model.api.lyric(copy.lyricPath)) ?? ""
                check("歌词: 在线歌词有内容", text.contains("["), "\(text.count) 字符")
                let saved = copy.forSaving
                let data = try? JSONEncoder().encode(saved)
                let back = data.flatMap { try? JSONDecoder().decode(Track.self, from: $0) }
                check("持久化: Track 能存能读且不含 token", back?.key == copy.key && back?.token == "" && back?.isLocal == false)
            }
        }

        // 6. a download made by the app, end to end (into the throw-away folder)
        if let track = online {
            await model.downloads.download(track)
            if let record = model.store.downloads.first {
                let size = (try? FileManager.default.attributesOfItem(atPath: record.path)[.size] as? Int) ?? 0
                check("下载: 进度走完、文件落盘", size > 100_000, "\(fmtBytes(Double(size))) → \((record.path as NSString).lastPathComponent)")
                let listed = await waitUntil(30) {
                    model.library.library.allTracks.contains { $0.isLocal && $0.sourceId.hasPrefix(".downloads/") && $0.songName == record.track.songName }
                }
                check("下载: 本地音乐和下载页都能看到它", listed && model.downloadRecords.contains { $0.path == record.path }
                      && model.library.albums.contains { $0.kind == "下载" })
            } else {
                check("下载: 进度走完、文件落盘", false)
                check("下载: 本地音乐和下载页都能看到它", false)
            }
        }

        // 7. the search model with two sources, then "load more"
        let two = sources.prefix(2)
        if !two.isEmpty {
            model.search.enabled = Set(two.map(\.id))
            model.search.query = "周杰伦"
            model.search.run()
            let page1 = await waitUntil(90) { model.search.pageReady && model.search.active == 0 }
            let count1 = model.search.results.count
            check("搜索: 两个音源的第一页收齐", page1 && count1 >= 1, "\(two.map(\.short).joined(separator: "+")) · \(count1) 首")
            var more = false
            for _ in 0..<3 {
                guard model.search.active == 0, !model.search.finished, model.search.pageReady, !more else { break }
                model.search.sentinelVisible = true
                model.search.maybeLoadMore()
                _ = await waitUntil(90) { model.search.active == 0 }
                more = model.search.results.count > count1
            }
            let unique = Set(model.search.results.map(\.key)).count == model.search.results.count
            check("搜索: 滚动到底自动加载下一页", more || model.search.finished,
                  "\(count1) → \(model.search.results.count) 首" + (model.search.finished ? "，没有更多了" : ""))
            check("搜索: 结果按曲目去重", unique)
            check("搜索历史: 记下刚才的关键词", model.search.history.first == "周杰伦")
        }
        model.search.noteSearched("甲")
        model.search.noteSearched("乙")
        model.search.noteSearched("甲")
        check("搜索历史: 最新在前且不重复", model.search.history == ["甲", "乙", "周杰伦"], model.search.history.joined(separator: " / "))
        model.search.clearHistory()
        check("搜索历史: 能清空", model.search.history.isEmpty)

        // 8. the store
        if let flac, let mp3 {
            let store = model.store
            store.toggleLike(flac)
            let liked = store.isLiked(flac)
            store.toggleLike(flac)
            check("我喜欢: 收起又取消", liked && !store.isLiked(flac))
            let playlist = store.createPlaylist(named: "自测", tracks: [flac])
            store.add([flac, mp3], to: playlist.id)
            let added = store.playlist(playlist.id)?.tracks.count == 2
            store.remove(flac, from: playlist.id)
            check("歌单: 新建、加入不重复、移除", added && store.playlist(playlist.id)?.tracks.count == 1)
            let reloaded = Store(directory: Prefs.directory)
            check("持久化: 最近播放和歌单重新读出", reloaded.recent.map(\.key) == store.recent.map(\.key)
                  && reloaded.playlists.count == 1 && reloaded.playlists.first?.tracks.count == 1
                  && reloaded.downloads.count == store.downloads.count)
            store.playlists.removeAll()
        }

        model.player.stop()
        model.backend.stop()
        print("\n\(passed) passed, \(failed) failed")
        Prefs.cleanTestState()
        exit(failed == 0 ? 0 : 1)
    }
}
