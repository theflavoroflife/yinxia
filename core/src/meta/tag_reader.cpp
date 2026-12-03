#include "meta/tag_reader.h"

#include "meta/encoding_fix.h"

#ifndef YINXIA_NO_TAGLIB
#include <taglib/audioproperties.h>
#include <taglib/fileref.h>
#include <taglib/tpropertymap.h>
#include <taglib/tstring.h>
#endif

#include <cctype>
#include <string>

#include "util/paths.h"

namespace yinxia::meta {

#ifdef YINXIA_NO_TAGLIB

bool tagReadingAvailable() { return false; }

std::optional<RawTags> readTags(const std::filesystem::path&) {
  // TagLib 没 vendor。返回 nullopt 而不是抛异常：扫描仍然要能把文件入库，
  // 只是标题走文件名兜底、needs_meta 计数全算上（见 track_builder）。
  return std::nullopt;
}

std::optional<std::string> readEmbeddedLyrics(const std::filesystem::path&) {
  return std::nullopt;
}

#else

namespace {

std::optional<std::string> firstValue(const TagLib::PropertyMap& props, const char* key) {
  auto it = props.find(key);
  if (it == props.end() || it->second.isEmpty()) return std::nullopt;
  return it->second.front().to8Bit(/*unicode=*/true);
}

// "2003-05-01" / "2003" 都只取年份；取不到合法的四位数就当没有。
std::optional<int64_t> parseYear(const std::optional<std::string>& raw) {
  if (!raw || raw->size() < 4) return std::nullopt;
  for (size_t i = 0; i < 4; ++i) {
    if (!std::isdigit(static_cast<unsigned char>((*raw)[i]))) return std::nullopt;
  }
  return std::stoll(raw->substr(0, 4));
}

// "3/12" 这种 "序号/总数" 写法只取前半截。标签是外来数据，一长串数字
// （"99999999999999999999"）会让 stoll 抛 out_of_range——解析线程里抛出去
// 就是整个进程没了。正常的音轨号/碟号不会超过 6 位，超了就当没有。
std::optional<int64_t> parseOrdinal(const std::optional<std::string>& raw) {
  if (!raw) return std::nullopt;
  size_t i = 0;
  while (i < raw->size() && std::isdigit(static_cast<unsigned char>((*raw)[i]))) ++i;
  if (i == 0 || i > 6) return std::nullopt;
  return std::stoll(raw->substr(0, i));
}

bool nonEmpty(const std::optional<std::string>& s) { return s && !s->empty(); }

} // namespace

bool tagReadingAvailable() { return true; }

std::optional<RawTags> readTags(const std::filesystem::path& file) {
  // Windows 上 path::c_str() 是 wchar_t*，TagLib::FileName 有对应的隐式构造，
  // 所以中文路径不用再转一次 UTF-8。走长路径形式：TagLib 2.x 的文件层是
  // CreateFileW，`\\?\` 前缀原样通过，否则超 MAX_PATH 的库根下标签读不出来。
  TagLib::FileRef ref(util::win32Extended(file).c_str());
  return tagsFromFileRef(ref);
}

std::optional<RawTags> tagsFromFileRef(const TagLib::FileRef& ref) {
  if (ref.isNull() || ref.file() == nullptr) return std::nullopt;

  RawTags tags;
  // 统一用 PropertyMap 而不是 Tag：后者没有 ALBUMARTIST / DISCNUMBER，
  // 而 PropertyMap 在 ID3v2 / Vorbis / MP4 / APE 之间的键名是归一化过的。
  const auto props = ref.file()->properties();
  tags.title = firstValue(props, "TITLE");
  tags.artist = firstValue(props, "ARTIST");
  tags.album = firstValue(props, "ALBUM");
  tags.albumArtist = firstValue(props, "ALBUMARTIST");
  tags.genre = firstValue(props, "GENRE");
  tags.trackNo = parseOrdinal(firstValue(props, "TRACKNUMBER"));
  tags.discNo = parseOrdinal(firstValue(props, "DISCNUMBER"));
  tags.year = parseYear(firstValue(props, "DATE"));
  if (!tags.year) tags.year = parseYear(firstValue(props, "ORIGINALDATE"));

  if (const auto* audio = ref.audioProperties()) {
    tags.durationMs = audio->lengthInMilliseconds();
    if (audio->bitrate() > 0) tags.bitrate = audio->bitrate();
    if (audio->sampleRate() > 0) tags.sampleRate = audio->sampleRate();
    if (audio->channels() > 0) tags.channels = audio->channels();
  }

  tags.hasTags = nonEmpty(tags.title) || nonEmpty(tags.artist) || nonEmpty(tags.album);
  // §6.2：GBK 乱码在这里一次性修掉，结果随扫描写库，之后不再重复猜。
  // 放在 hasTags 之后——修不修都不改变"有没有标签"这个结论。
  fixTags(tags);
  return tags;
}

std::optional<std::string> readEmbeddedLyrics(const std::filesystem::path& file) {
  TagLib::FileRef ref(util::win32Extended(file).c_str());
  if (ref.isNull() || ref.file() == nullptr) return std::nullopt;

  const auto props = ref.file()->properties();
  auto pick = [&props]() -> std::optional<std::string> {
    for (const char* key : {"LYRICS", "UNSYNCEDLYRICS"}) {
      if (auto v = firstValue(props, key); nonEmpty(v)) return v;
    }
    // ID3v2 的 USLT 带了描述就成了 "LYRICS:<描述>"，取第一条。
    for (const auto& [key, values] : props) {
      if (key.startsWith("LYRICS:") && !values.isEmpty() && !values.front().isEmpty()) {
        return values.front().to8Bit(/*unicode=*/true);
      }
    }
    return std::nullopt;
  }();
  // 和曲名同一个坑：ID3v2.3 的 Latin-1 帧里塞 GBK。
  if (pick) *pick = fixMojibake(*pick);
  return pick;
}

#endif // YINXIA_NO_TAGLIB

} // namespace yinxia::meta
