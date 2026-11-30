#pragma once
// design.md §6.2「歌词」/ §14.4 `lyrics`：本地歌词的查找与 LRC 解析。
//
// 来源只有两个，按优先级：
//   1. 同目录同名的 `.lrc`（`a.flac` → `a.lrc`）——用户自己配的，多半是逐行同步的；
//   2. 文件里内嵌的歌词（USLT / LYRICS，见 tag_reader 的 readEmbeddedLyrics）——
//      多半是不带时间戳的纯文本，偶尔也有整段 LRC 塞进去的。
// 不做任何在线抓取（§13.1：歌词只做本地）。
//
// 解析放在核心而不是 Dart：`.lrc` 的编码五花八门（GBK 占大头），解码要用核心
// 自带的 GBK 表（Dart 没有）；顺手把时间轴也解了，Dart 拿到的就是能直接用的行表。
#include <cstdint>
#include <filesystem>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace yinxia::meta {

struct LyricLine {
  // 这一行开始显示的时刻（毫秒，已扣掉 [offset:]）。不同步的歌词为空。
  std::optional<int64_t> timeMs;
  // 已去掉时间戳和逐字时间标记（`<mm:ss.xx>`）、首尾空白。可以是空串——
  // 同步歌词里的空行是间奏的意思，保留它，播到那儿高亮才会从上一句移开。
  std::string text;
};

struct Lyrics {
  // 至少有一行带时间戳。为 false 时 lines 里的 timeMs 全为空，UI 只能静态展示。
  bool synced = false;
  // synced 时按 timeMs 升序（稳定排序：同一时刻的原文 + 译文保持文件里的先后）。
  std::vector<LyricLine> lines;
};

// 解析一段已经是 UTF-8 的歌词文本。认的格式：
//   - 行首一个或多个 `[mm:ss]` / `[mm:ss.x]` / `[mm:ss.xx]` / `[mm:ss.xxx]` /
//     `[mm:ss:xx]`，多个时间戳表示同一句在这些时刻都出现（副歌的常见写法）；
//   - `[offset:±ms]`：整体平移，正数让歌词**提前**出现（LRC 惯例）；
//   - 其余 `[xx:...]` 形式的 ID 标签（ti/ar/al/by/re/ve/length…）丢掉；
//   - 一个时间戳都没有时整段当纯文本：每行一句，去掉首尾的空行。
// 什么都没解出来（空文本、只有标签）返回 lines 为空的结果。
Lyrics parseLrc(std::string_view utf8);

// 播放页要的那一份：sidecar 优先，其次内嵌。source 是 "sidecar" / "embedded"。
struct LoadedLyrics {
  std::string source;
  Lyrics lyrics;
};

// sidecar 超过这个大小就不读（正常的 `.lrc` 几 KB；大文件多半是放错了东西）。
inline constexpr std::uintmax_t kMaxLyricsFileBytes = 1u << 20;

// [audio] 是能直接打开的绝对路径（scan::resolvePath 的产物）。都没有返回 nullopt。
// 找到了却解不出一行的（空文件、只有标签）当作没有，继续看下一个来源。
std::optional<LoadedLyrics> loadLyrics(const std::filesystem::path& audio);

} // namespace yinxia::meta
