# 音匣 / Yinxia

本地音乐播放器 + 开放授权曲源管理器（Jamendo、Internet Archive）。Windows + Android，Flutter UI + C++ 核心。

- 手机适配下载页：[音匣客户端下载](https://theflavoroflife.github.io/yinxia/download.html)（推荐手机打开，自动按 Android APK / iPhone IPA / Windows 分组）
- 在线网页播放器：[音匣 Web 版](https://theflavoroflife.github.io/yinxia/)（免登录直播本地音乐，或连接 Google Drive 播歌）
- 原始发布页：[GitHub Releases](https://github.com/theflavoroflife/yinxia/releases)（Windows / Android / iOS / Linux）
- 需求：[`docs/requirements.md`](docs/requirements.md)
- 设计：[`docs/design.md`](docs/design.md)
- 转码 CLI：[`docs/transcode.md`](docs/transcode.md)
- 开发者 / 接手须知：[`AGENTS.md`](AGENTS.md)、当前进度：[`docs/handoff.md`](docs/handoff.md)

在线曲源目前接的是开放授权（CC / 公版）曲库：Jamendo、Internet Archive。歌词 / 曲目元数据可以接公开的歌词接口。

旧的 Python 批量转 MP3 脚本（`yinxia-convert` 的参考实现）在 [`legacy/`](legacy/README.md)。
