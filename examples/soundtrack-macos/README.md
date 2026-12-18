# 声轨 · Soundtrack for Mac

[musicdl](https://github.com/CharlesPikachu/musicdl) 的原生 macOS 播放器（SwiftUI + AppKit），界面是 macOS 的样子，功能参考 QQ 音乐。
它把 [examples/claudeai-modern-web-music-player/app.py](../claudeai-modern-web-music-player/app.py) 当作音乐服务跑在本机，
自己负责搜索、播放、歌词、歌单、本地音乐和下载。网页版不受影响，两个可以同时用。

## 功能

- **发现音乐**：咪咕 / 网易云 / 酷我 / QQ 多个音乐源，可逐个开关或「全部」，结果逐条流式出现，滚动到底自动加载更多；记着最近的搜索，一键清空。
- **播放**：队列、上一首 / 下一首、拖动进度、音量、列表循环 / 单曲循环 / 随机播放、「下一首播放」、「加入队列」，双击即播；定时停止播放（15 / 30 / 60 / 90 分钟后淡出暂停）。
- **歌词**：独立歌词窗口（⌘L）和**桌面歌词**（⌘⇧L，悬浮在所有窗口之上，可拖动、可调字号，锁定后鼠标穿透），本地的 `.lrc` 和在线歌词都逐行同步；同一句的原文和译文排在一起，点一行跳到那句。
- **我的音乐**：我喜欢、最近播放（最多 200 首）、自己创建的歌单（重命名 / 删除）、本地音乐、下载（实时进度、在 Finder 中显示）。
- **本地音乐**：读取 musicdl 的下载目录（`musicdl_outputs`）和播放器自己的下载目录；专辑 / 歌曲 / 歌手三种浏览方式，可筛选；封面、时长、歌手在后台读取，扫完自动补齐。
- **系统整合**：键盘媒体键、控制中心「正在播放」、Dock 图标右键菜单（播放 / 上一首 / 下一首 / 桌面歌词）、空格播放 / 暂停、⌘← / ⌘→ 切歌、深色模式。
- 支持的格式：MP3、FLAC（含 192 kHz）、OGG、在线音频流。APE、WMA 播放不了（AVPlayer 不支持）。

## 运行需要

- macOS 14 或更新。
- 一份 musicdl 仓库，以及装好依赖的 Python 环境（`.venv`、`venv` 或 `env`）。App 启动时用这个 Python 把 `app.py`
  作为子进程跑在本机的空闲端口上，退出 App 时它会自己结束；崩了会自动重启（最多 3 次）。
- Python、`app.py`、音乐文件夹、下载文件夹四项在构建时写进了 `Resources/backend.json`，也可以在「声轨 › 设置」里逐项修改。

## 构建

```bash
cd examples/soundtrack-macos
./build.sh              # 生成 dist/声轨.app
./build.sh --install    # 并复制到 ~/Applications
```

只需要 Command Line Tools（`swift`、`iconutil`、`codesign`），不需要 Xcode。
`CONFIGURATION=debug ./build.sh` 构建调试版，`./build.sh --icon` 重新绘制图标。

> **首次启动的授权**：musicdl 仓库一般放在「文稿」里，macOS 会询问是否允许声轨访问「文稿」文件夹，点「允许」即可。
> App 是 ad-hoc 签名，每次重新构建后系统可能会再问一次。如果没点到，App 会在启动页提示，并在一分钟后给出说明和「重试」。

## 命令行

```
Soundtrack                      打开播放器
Soundtrack --open library       直接显示某一页：search / liked / recent / library / downloads / album / artist
Soundtrack --selftest           自检：后端启动、本地库、播放、歌词、搜索翻页、下载到临时目录、定时停止，结果打印到终端
Soundtrack --snapshot <目录>    把各个页面离屏渲染成 PNG（不开窗口）
Soundtrack --sidebar-probe      在屏幕外点一遍侧边栏：每一行都能选中、列表不会藏到播放条后面
Soundtrack --lyrics-probe       在鼠标下方短暂显示桌面歌词，用模拟事件检查悬停、拖动、关闭
```

这几个模式用的都是一次性的独立数据目录和设置（下载也落到临时目录里），
不会碰你的喜欢、歌单、最近播放、队列、偏好和下载文件夹。

## 快捷键

| 按键 | 作用 |
| --- | --- |
| 空格 | 播放 / 暂停 |
| ⌘← / ⌘→ | 上一首 / 下一首 |
| ⌘L | 歌词窗口 |
| ⌘⇧L | 桌面歌词开关 |
| 媒体键 | 播放 / 暂停 / 上一首 / 下一首 |

## 数据位置

| 内容 | 位置 |
| --- | --- |
| 喜欢、最近播放、歌单、下载记录 | `~/Library/Application Support/Soundtrack/library.json` |
| 上次的队列 | `~/Library/Application Support/Soundtrack/player.json` |
| 搜索历史、桌面歌词的位置 / 字号 / 锁定 | `defaults` 域 `local.soundtrack.mac` |
| 音乐服务的日志 | `~/Library/Logs/Soundtrack/backend.log` |

## 结构

```
Sources/Soundtrack/
  App.swift             窗口、侧边栏、页面路由、菜单、Dock 菜单
  AppModel.swift        状态中枢（后端、API、播放器、各业务模型、快捷键、菜单动作）
  Backend.swift         音乐服务进程管理（选端口、健康检查、自动重启、日志）与路径配置
  PlayerCenter.swift    AVPlayer 播放中心：队列、播放模式、歌词、定时停止、持久化
  DesktopLyrics.swift   桌面歌词面板（悬浮、拖动、锁定、字号、位置记忆）
  NowPlaying.swift      媒体键与控制中心「正在播放」
  API.swift             后端 API 客户端、SSE、封面缓存
  StateModels.swift     搜索、本地音乐、下载
  Store.swift           我喜欢 / 最近播放 / 歌单 / 下载记录
  Models.swift          曲目、专辑、库、样式
  UI/                   各个页面
  Entry.swift           命令行入口（上面的几个参数）
  SelfTest.swift        --selftest
  Snapshots.swift       --snapshot
  Probe.swift           --lyrics-probe
  SidebarProbe.swift    --sidebar-probe
tools/                 绘制图标、列出窗口（截图用）
build.sh               构建并打包 .app
```

> ⚠️ 需要能正常访问各音乐平台的网络环境。本工具仅供学习研究，请尊重版权与各平台条款。
