# 音匣 / Yinxia

本地音乐播放器 + 开放授权曲源管理器（Jamendo、Internet Archive）。Windows + Android，Flutter UI + C++ 核心。

- 下载：[GitHub Releases](https://github.com/theflavoroflife/yinxia/releases)（Windows 安装包、Android APK）
- 需求：[`docs/requirements.md`](docs/requirements.md)
- 设计：[`docs/design.md`](docs/design.md)
- 转码 CLI：[`docs/transcode.md`](docs/transcode.md)
- 开发者 / 接手须知：[`AGENTS.md`](AGENTS.md)、当前进度：[`docs/handoff.md`](docs/handoff.md)

不做任何流媒体抓取或 DRM 解密；在线曲源只接开放授权（CC / 公版）的曲库。

旧的 Python 批量转 MP3 脚本（`yinxia-convert` 的参考实现）在 [`legacy/`](legacy/README.md)。
