#include "meta/track_builder.h"

#include <algorithm>
#include <cctype>

#include "meta/title_fallback.h"

namespace yinxia::meta {
namespace {

// 明显不合理的值直接丢掉，宁可显示"未知"也不要把垃圾写进库：
//   - 时长：负数或超过 24 小时（单曲不可能，多半是解析错位）；
//   - 码率/采样率/声道：非正数。
constexpr int64_t kMaxDurationMs = 24LL * 60 * 60 * 1000;

int64_t sanitizeDuration(int64_t ms) {
  if (ms < 0 || ms > kMaxDurationMs) return 0;
  return ms;
}

std::optional<int64_t> positiveOr(const std::optional<int64_t>& v) {
  if (v && *v > 0) return v;
  return std::nullopt;
}

std::string valueOrEmpty(const std::optional<std::string>& v) {
  return v ? *v : std::string();
}

// 扩展名（小写、不带点）当 format 列。walker 已经保证它在白名单里。
std::optional<std::string> formatOf(const std::string& relativePath) {
  auto dot = relativePath.find_last_of('.');
  if (dot == std::string::npos || dot + 1 >= relativePath.size()) return std::nullopt;
  std::string ext = relativePath.substr(dot + 1);
  std::transform(ext.begin(), ext.end(), ext.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return ext;
}

} // namespace

BuildResult buildTrack(std::string_view rootId,
                       const scan::FileEntry& file,
                       const std::optional<RawTags>& tags) {
  BuildResult out;
  auto& in = out.input;
  in.rootId = std::string(rootId);
  in.path = file.relativePath;
  in.size = file.size;
  in.mtime = file.mtime;
  in.format = formatOf(file.relativePath);

  const std::optional<std::string> noTitle;
  in.title = resolveTitle(tags ? tags->title : noTitle, file.relativePath);

  if (tags) {
    in.artist = valueOrEmpty(tags->artist);
    in.album = valueOrEmpty(tags->album);
    // 专辑艺术家缺失时退回艺术家——不然同一张专辑会按空字符串聚成一堆，
    // library.albums.query 的分组（album_artist || album）就废了。
    in.albumArtist = tags->albumArtist && !tags->albumArtist->empty() ? *tags->albumArtist
                                                                      : in.artist;
    in.genre = tags->genre && !tags->genre->empty() ? tags->genre : std::nullopt;
    in.trackNo = positiveOr(tags->trackNo);
    in.discNo = positiveOr(tags->discNo);
    in.year = tags->year && *tags->year > 0 ? tags->year : std::nullopt;
    in.durationMs = sanitizeDuration(tags->durationMs);
    in.bitrate = positiveOr(tags->bitrate);
    in.sampleRate = positiveOr(tags->sampleRate);
    in.channels = positiveOr(tags->channels);
  }

  out.needsMeta = !tags || !tags->hasTags;
  return out;
}

} // namespace yinxia::meta
