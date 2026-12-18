<div align="right">

[English](README.md) · **简体中文**

</div>

# 声轨 · Soundtrack

一个基于 [musicdl](https://github.com/CharlesPikachu/musicdl) 的现代化音乐 **搜索 / 下载 / 播放器**（Web 界面）。
支持网易云、酷我、QQ、咪咕四个音乐源，**默认只开启咪咕**，其余在界面顶部一键启用。

## 为什么不会卡死

musicdl 的搜索很慢，因为它会为**每一条结果**实时解析真正的音频直链（多次网络往返）。
如果直接 `music_client.search()` 同步等待，界面会一次性卡住十几到几十秒。本项目用了几个手段规避：

- **逐条流式返回**：后端直接驱动 musicdl 的 `_search`，监听它内部边解析边追加的结果列表，
  每解析出一首就通过 SSE（Server-Sent Events）立刻推给前端 —— 结果是逐条浮现，而不是整页等待。
- **多源并发**：每个音乐源各自独立线程，快的源（咪咕）先出，慢的源后到，互不阻塞。
- **看门狗超时**：任何源若卡住超过 `PER_SOURCE_TIMEOUT` 秒就被丢弃并标记，绝不拖垮整个界面。
- **即点即放**：搜索时已解析出直链，播放走后端代理（支持 Range 拖动进度），无需先下载整首。
- **下载实时进度**：分块下载，实时显示已下载 MB 与速度。

## 运行

```bash
pip install -r requirements.txt
python app.py
# 浏览器打开 http://127.0.0.1:5000
```

可用 `PORT=8080 python app.py` 指定端口。下载的文件保存在 `downloads/<源>/` 下。

### 原生 Mac App

不想开浏览器的话，[`../soundtrack-macos`](../soundtrack-macos) 里有一个 SwiftUI 写的原生播放器「声轨」：
它自己启动这个 `app.py` 作为音乐服务，提供多源搜索（搜索历史）、队列、歌词窗口（原文 + 译文）和桌面歌词、
我喜欢 / 最近播放 / 歌单、本地音乐（专辑 / 歌曲 / 歌手）、下载、定时停止、媒体键、控制中心和 Dock 菜单。

```bash
cd ../soundtrack-macos && ./build.sh --install   # 安装到 ~/Applications/声轨.app
```

> ⚠️ 需要能正常访问各音乐平台的网络环境。本工具仅供学习研究，请尊重版权与各平台条款。

## 使用

- 顶部输入关键词搜索，结果逐条流式出现。
- 顶部芯片切换音乐源（默认仅咪咕）。
- 每行：▷ 播放，⭳ 下载。双击行也可播放。
- 底部播放条：上一首 / 播放暂停 / 下一首、进度拖动、音量、实时频谱。
- 「词」按钮打开同步歌词面板；右下角按钮打开下载列表。
- 侧边栏「本地音乐」：列出 `musicdl_outputs/`（musicdl 默认的下载目录，在仓库根目录）和本播放器下载到 `downloads/` 的歌，一个文件夹算一张专辑。能播放、看歌词（同名 `.lrc`）、加入队列 / 我喜欢 / 歌单，和在线的歌曲一样。自己的歌按「歌手 / 专辑」放进文件夹再点「刷新」就会出现；想指向别的文件夹：`SOUNDTRACK_LIBRARY=/你的/音乐文件夹 python app.py`。浏览器能解码的格式都能播（MP3 / FLAC / WAV / M4A / AAC / OGG），APE、WMA 会被标成不可播放。
- 快捷键：空格播放/暂停，`Alt+←/→` 上一首/下一首。

## 结构

```
app.py             Flask 后端：流式搜索(SSE) / 音频代理(Range) / 封面代理 / 下载进度(SSE) / 本地音乐库
static/index.html  界面结构
static/style.css   视觉样式（深色"录音棚"主题）
static/app.js      前端逻辑：流式渲染 / Web Audio 频谱 / 同步歌词 / 下载 / 本地音乐
```

## 调整

`app.py` 顶部常量：

- `SUPPORTED_SOURCES` —— 增删音乐源、改默认开关。
- `SEARCH_SIZE_PER_SOURCE` —— 每个源尝试解析的歌曲数（越大越慢）。
- `PER_SOURCE_TIMEOUT` —— 单源超时秒数。
- 环境变量 `SOUNDTRACK_LIBRARY` —— 本地音乐所在的文件夹（默认是仓库根目录的 `musicdl_outputs`）。

如需会员音质，可在 `ClientManager._build()` 里给对应源加 `default_search_cookies`，用法同 musicdl 官方文档。

## 致谢

基于 [CharlesPikachu/musicdl](https://github.com/CharlesPikachu/musicdl) 构建。所有搜索与音频解析逻辑均来自 musicdl；本项目在其之上提供了流式 Web 界面、播放器与下载体验。
