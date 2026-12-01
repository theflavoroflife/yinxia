#pragma once
// 造一个"真的能被 TagLib 认出来"的音频文件。
//
// 之前所有扫描用例写的都是一堆 'x'，TagLib vendor 之后那条真分支就一次都跑不到了
// （FileRef 直接 isNull）。这里用最小的合法 PCM WAV 当载体：44 字节头 + 一段静音，
// 手写就能生成，不用往仓库里塞二进制 fixture；标签则交给 TagLib 自己写，
// 读回来的那一侧才是我们要测的 meta::readTags。
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <optional>
#include <string>

#ifndef YINXIA_NO_TAGLIB
#include <taglib/fileref.h>
#include <taglib/tbytevector.h>
#include <taglib/tfile.h>
#include <taglib/tpropertymap.h>
#include <taglib/tvariant.h>
#endif

namespace yxtest {

namespace detail {

inline void putLe(std::ofstream& out, uint32_t v, int bytes) {
  for (int i = 0; i < bytes; ++i) {
    out.put(static_cast<char>((v >> (8 * i)) & 0xff));
  }
}

} // namespace detail

// 8000Hz / 单声道 / 16bit 的静音 WAV。durationMs 直接决定 TagLib 算出来的时长，
// 用例可以拿它断言 audioProperties 真的读到了。
/// 读整个文件（和 yinxiad 的 /stream 返回的字节比对用）。
inline std::string readAll(const std::filesystem::path& path) {
  std::ifstream in(path, std::ios::binary);
  return std::string((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

inline void writeWav(const std::filesystem::path& path, int64_t durationMs = 500) {
  namespace fs = std::filesystem;
  fs::create_directories(path.parent_path());

  constexpr uint32_t kSampleRate = 8000;
  constexpr uint32_t kChannels = 1;
  constexpr uint32_t kBits = 16;
  const uint32_t frames = static_cast<uint32_t>(kSampleRate * durationMs / 1000);
  const uint32_t dataBytes = frames * kChannels * (kBits / 8);

  std::ofstream out(path, std::ios::binary);
  out.write("RIFF", 4);
  detail::putLe(out, 36 + dataBytes, 4);
  out.write("WAVEfmt ", 8);
  detail::putLe(out, 16, 4);                                      // fmt chunk 长度
  detail::putLe(out, 1, 2);                                       // PCM
  detail::putLe(out, kChannels, 2);
  detail::putLe(out, kSampleRate, 4);
  detail::putLe(out, kSampleRate * kChannels * (kBits / 8), 4);    // byte rate
  detail::putLe(out, kChannels * (kBits / 8), 2);                  // block align
  detail::putLe(out, kBits, 2);
  out.write("data", 4);
  detail::putLe(out, dataBytes, 4);
  for (uint32_t i = 0; i < dataBytes; ++i) out.put('\0');
}

struct TagFields {
  std::optional<std::string> title;
  std::optional<std::string> artist;
  std::optional<std::string> album;
  std::optional<std::string> albumArtist;
  std::optional<std::string> genre;
  std::optional<std::string> trackNumber; // 原样写进去，"3/12" 这种也允许
  std::optional<std::string> discNumber;
  std::optional<std::string> date;
  std::optional<std::string> lyrics; // 落到 ID3v2 USLT / Vorbis LYRICS
};

#ifndef YINXIA_NO_TAGLIB

// 往已有文件上写一组标签。走 PropertyMap 而不是 Tag：ALBUMARTIST/DISCNUMBER
// 在 Tag 接口上根本没有，而 readTags 读的也正是 PropertyMap。
inline bool tagFile(const std::filesystem::path& path, const TagFields& fields) {
  TagLib::FileRef ref(path.c_str());
  if (ref.isNull() || ref.file() == nullptr) return false;

  TagLib::PropertyMap props;
  auto set = [&props](const char* key, const std::optional<std::string>& value) {
    if (value) props.insert(key, TagLib::String(*value, TagLib::String::UTF8));
  };
  set("TITLE", fields.title);
  set("ARTIST", fields.artist);
  set("ALBUM", fields.album);
  set("ALBUMARTIST", fields.albumArtist);
  set("GENRE", fields.genre);
  set("TRACKNUMBER", fields.trackNumber);
  set("DISCNUMBER", fields.discNumber);
  set("DATE", fields.date);
  set("LYRICS", fields.lyrics);

  ref.file()->setProperties(props);
  return ref.save();
}

inline bool writeTaggedWav(const std::filesystem::path& path, const TagFields& fields,
                           int64_t durationMs = 500) {
  writeWav(path, durationMs);
  return tagFile(path, fields);
}

// 往已有文件里塞一张内嵌封面。走 TagLib 2.x 的 complexProperties("PICTURE")——
// 和 cover_extractor 读的是同一套归一化接口，所以这个 fixture 不挑容器格式。
// pictureType 默认 "Front Cover"，传别的值可以测"只有 Back Cover 时也认"。
inline bool embedPicture(const std::filesystem::path& path, const std::string& imageBytes,
                         const char* mimeType = "image/png",
                         const char* pictureType = "Front Cover") {
  TagLib::FileRef ref(path.c_str());
  if (ref.isNull() || ref.file() == nullptr) return false;

  TagLib::VariantMap picture;
  picture.insert("data", TagLib::ByteVector(imageBytes.data(),
                                            static_cast<unsigned int>(imageBytes.size())));
  picture.insert("mimeType", TagLib::String(mimeType, TagLib::String::UTF8));
  picture.insert("pictureType", TagLib::String(pictureType, TagLib::String::UTF8));
  picture.insert("description", TagLib::String("", TagLib::String::UTF8));

  if (!ref.file()->setComplexProperties("PICTURE", {picture})) return false;
  return ref.save();
}

#endif // YINXIA_NO_TAGLIB

} // namespace yxtest
