#pragma once
// design.md §6.2「歌词」/ §14.4 `lyrics`：LRC 解析，以及本地歌词的查找。
//
// 本地来源有两个，按优先级：
//   1. 同目录同名的 `.lrc`（`a.flac` → `a.lrc`）——用户自己配的，多半是逐行同步的；
//   2. 文件里内嵌的歌词（USLT / LYRICS，见 tag_reader 的 readEmbeddedLyrics）——
//      多半是不带时间戳的纯文本，偶尔也有整段 LRC 塞进去的。
// 在线歌词（QQ 音乐 / LRCLIB，design.md §6.2「在线歌词」）由 App 侧的 provider
// 取回文本，再经 `lyrics.parse` 交给同一个 [parseLrc]——本地和在线走一套语法，
// 不会出现「网上找来的歌词换个写法就不认了」。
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

// 同一时刻的几行里，第一行是原文，其余的是它的译文或音译（罗马音 / 拼音）。
enum class LyricKind : std::uint8_t { Original, Translation, Transliteration };

struct LyricWord {
  // 这个词开始的时刻（毫秒，已扣掉 [offset:]）。
  int64_t timeMs = 0;
  // 词本身，连同它后面到下一个词之前的空白；首尾空白修剪过。
  std::string text;
};

struct LyricLine {
  // 这一行开始显示的时刻（毫秒，已扣掉 [offset:]）。不同步的歌词为空。
  std::optional<int64_t> timeMs;
  // 已去掉行首时间戳、首尾空白；逐字时间标记（`<mm:ss.xx>`）挪进了 words。
  // 可以是空串——同步歌词里的空行是间奏的意思，保留它，播到那儿高亮才会
  // 从上一句移开。
  std::string text;
  LyricKind kind = LyricKind::Original;
  // 带 `<mm:ss.xx>` 逐字时间的行才有；各词的 text 拼起来就是 text。
  // 译文 / 音译行永远是空的。
  std::vector<LyricWord> words;
};

struct Lyrics {
  // 至少有一行带时间戳。为 false 时 lines 里的 timeMs 全为空，UI 只能静态展示。
  bool synced = false;
  // synced 时按 timeMs 升序（稳定排序：同一时刻的原文 + 译文保持文件里的先后）。
  std::vector<LyricLine> lines;
};

// 两个时间戳差不超过这个数就认为是「同一句的原文 + 译文」。译文的时间戳
// 常常和原文差零点几秒（两个来源各自标注的），按同一个时刻处理。
inline constexpr int64_t kLyricGroupToleranceMs = 80;

// 解析一段已经是 UTF-8 的歌词文本。认的格式：
//   - 行首一个或多个 `[mm:ss]` / `[mm:ss.x]` / `[mm:ss.xx]` / `[mm:ss.xxx]` /
//     `[mm:ss:xx]`，多个时间戳表示同一句在这些时刻都出现（副歌的常见写法）；
//   - `[offset:±ms]`：整体平移，正数让歌词**提前**出现（LRC 惯例）；
//   - 其余 `[xx:...]` 形式的 ID 标签（ti/ar/al/by/re/ve/length…）丢掉；
//   - 正文里的 `<mm:ss.xx>` 是逐字时间，收进 LyricLine::words；
//   - 一个时间戳都没有时整段当纯文本：每行一句，去掉首尾的空行。
// 同一时刻的几行（相差不超过 kLyricGroupToleranceMs）算一组：第一行是原文，
// 其余按文字分——原文含中日韩文字而这一行只有拉丁字母 → 音译，否则 → 译文；
// 它们的时间戳对齐到组首，高亮逻辑只需要比较相等。
//
// [translationUtf8] / [transliterationUtf8] 是另外单独给的整段译文 / 音译
// （QQ 音乐、LRCLIB 都是原文译文分两个文本给的）。只取其中带时间戳的行，
// 按时间戳挂到原文对应的那一组后面（对不上的丢掉）；原文本身不是同步歌词
// 时两者都不管。
//
// 什么都没解出来（空文本、只有标签）返回 lines 为空的结果。
Lyrics parseLrc(std::string_view utf8, std::string_view translationUtf8 = {},
                std::string_view transliterationUtf8 = {});

// 播放页要的那一份：sidecar 优先，其次内嵌。source 是 "sidecar" / "embedded"。
struct LoadedLyrics {
  std::string source;
  Lyrics lyrics;
};

// sidecar 超过这个大小就不读（正常的 `.lrc` 几 KB；大文件多半是放错了东西）。
// 在线歌词交给 `lyrics.parse` 的文本也是这个上限。
inline constexpr std::uintmax_t kMaxLyricsFileBytes = 1u << 20;

// [audio] 是能直接打开的绝对路径（scan::resolvePath 的产物）。都没有返回 nullopt。
// 找到了却解不出一行的（空文件、只有标签）当作没有，继续看下一个来源。
std::optional<LoadedLyrics> loadLyrics(const std::filesystem::path& audio);

} // namespace yinxia::meta
