按 docs/design.md §17.1：vendor cpp-httplib 的单头文件 `httplib.h` 到这里（MIT 协议，
不用 FetchContent 联网拉取，理由同 §16.5）。版本见 `HTTPLIB_VERSION.txt`，升级时
整个文件替换并更新那个文件。只有 `server/`（yinxiad）和它的用例 include 它，
核心（core/）不碰。
