#pragma once
namespace TagLib { class FileRef; }
#include <cstdint>
#include <filesystem>
#include <optional>
#include <string>

namespace yinxia::meta {

// design.md §14.4 `tag_reader`：把 TagLib 的各种标签格式统一成一个内部结构。
// 上层（track_builder / scan）只认这个结构，不直接 include 任何 TagLib 头文件——
// 这样 TagLib 还没 vendor 进来时整条扫描链路照样能编译、能跑（标题走文件名兜底）。
//
// 字段语义：optional 为空 = 文件里没有这一项；空字符串 = 标签存在但内容为空。
// 两者在 track_builder 里的处理是一样的，但区分开能让 needs_meta 的判断更准。
struct RawTags {
  std::optional<std::string> title;
  std::optional<std::string> artist;
  std::optional<std::string> album;
  std::optional<std::string> albumArtist;
  std::optional<std::string> genre;
  std::optional<int64_t> trackNo;
  std::optional<int64_t> discNo;
  std::optional<int64_t> year;

  // 音频属性。读不出来时保持默认值：durationMs=0 表示未知，
  // track_builder 会原样写库（UI 显示 "--:--"），不编造数字。
  int64_t durationMs = 0;
  std::optional<int64_t> bitrate;
  std::optional<int64_t> sampleRate;
  std::optional<int64_t> channels;

  // 文件里至少读到了一个非空的文本标签。false 时这首歌要计入 needs_meta
  // （§6.1 "无标签文件：入库但标 needs_meta"）。
  bool hasTags = false;
};

// TagLib 是否已经编进来。没有时 readTags 永远返回 nullopt，调用方据此走兜底，
// 而不是把整次扫描判定为失败。
bool tagReadingAvailable();
std::optional<RawTags> tagsFromFileRef(const TagLib::FileRef& ref);

// 读一个文件的标签与音频属性。
// 返回 nullopt 的情况：TagLib 不可用、文件打不开、或格式无法识别。
// 注意这个函数会被 parse_pool 的多个 worker 并发调用，必须保持无状态。
std::optional<RawTags> readTags(const std::filesystem::path& file);

// 内嵌歌词（§6.2 歌词的第二来源）：ID3v2 的 USLT、Vorbis/APE 的 LYRICS、
// MP4 的 ©lyr——TagLib 的 PropertyMap 都归一到 "LYRICS"（ID3 带描述的是
// "LYRICS:<描述>"）。内容可能本身就是 LRC 格式，解析交给 meta/lyrics。
// 不随扫描入库：歌词只在播放页打开时按需读一次。
// 没有 / 读不出 / TagLib 不可用都返回 nullopt。
std::optional<std::string> readEmbeddedLyrics(const std::filesystem::path& file);

} // namespace yinxia::meta
