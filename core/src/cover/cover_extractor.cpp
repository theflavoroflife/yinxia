#include "cover/cover_extractor.h"

#ifndef YINXIA_NO_TAGLIB
#include <taglib/fileref.h>
#include <taglib/tbytevector.h>
#include <taglib/tfile.h>
#include <taglib/tvariant.h>
#endif

#include <algorithm>
#include <array>
#include <cctype>
#include <cstdint>
#include <fstream>
#include <string>
#include <system_error>
#include <utility>
#include <vector>

#include "util/paths.h"

namespace yinxia::cover {
namespace {

bool startsWith(std::string_view s, std::string_view prefix) {
  return s.size() >= prefix.size() && s.compare(0, prefix.size(), prefix) == 0;
}

std::string toLowerAscii(std::string s) {
  for (char& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  return s;
}

// 把文件整个读进内存，超过上限直接放弃（不读一半——半张图没有任何用处）。
std::optional<std::string> readAllCapped(const std::filesystem::path& p) {
  std::error_code ec;
  // 长路径形式只喂给文件 API：超 MAX_PATH 的库根下，未加前缀的 open 就是
  // "打不开"，整张封面就丢了。
  const auto longP = util::win32Extended(p);
  auto size = std::filesystem::file_size(longP, ec);
  if (ec || size == 0 || size > kMaxCoverBytes) return std::nullopt;

  std::ifstream in(longP, std::ios::binary);
  if (!in) return std::nullopt;
  std::string bytes(static_cast<size_t>(size), '\0');
  in.read(bytes.data(), static_cast<std::streamsize>(size));
  if (static_cast<size_t>(in.gcount()) != bytes.size()) return std::nullopt;
  return bytes;
}

} // namespace

std::string_view extensionFor(ImageFormat fmt) {
  switch (fmt) {
    case ImageFormat::Jpeg: return "jpg";
    case ImageFormat::Png:  return "png";
    case ImageFormat::Webp: return "webp";
    case ImageFormat::Gif:  return "gif";
    case ImageFormat::Bmp:  return "bmp";
  }
  return "bin";
}

std::string_view mimeFor(ImageFormat fmt) {
  switch (fmt) {
    case ImageFormat::Jpeg: return "image/jpeg";
    case ImageFormat::Png:  return "image/png";
    case ImageFormat::Webp: return "image/webp";
    case ImageFormat::Gif:  return "image/gif";
    case ImageFormat::Bmp:  return "image/bmp";
  }
  return "application/octet-stream";
}

std::optional<ImageFormat> sniffImageFormat(std::string_view bytes) {
  // JPEG：SOI + 任意 marker。只认 FF D8 FF，光看 FF D8 误判率太高。
  if (startsWith(bytes, "\xFF\xD8\xFF")) return ImageFormat::Jpeg;
  if (startsWith(bytes, "\x89PNG\r\n\x1A\n")) return ImageFormat::Png;
  // WebP 是 RIFF 容器：前 4 字节 "RIFF"，8..11 是 "WEBP"（中间 4 字节是长度）。
  if (bytes.size() >= 12 && startsWith(bytes, "RIFF") &&
      bytes.compare(8, 4, "WEBP") == 0) {
    return ImageFormat::Webp;
  }
  if (startsWith(bytes, "GIF87a") || startsWith(bytes, "GIF89a")) return ImageFormat::Gif;
  // BMP 的魔数只有两个字节，很容易撞上别的东西，所以额外校验文件头里的长度字段。
  if (bytes.size() >= 6 && startsWith(bytes, "BM")) {
    auto u8 = [&](size_t i) { return static_cast<unsigned char>(bytes[i]); };
    uint32_t declared = u8(2) | (u8(3) << 8) | (u8(4) << 16) | (uint32_t{u8(5)} << 24);
    if (declared == bytes.size()) return ImageFormat::Bmp;
  }
  return std::nullopt;
}

#ifdef YINXIA_NO_TAGLIB

bool embeddedExtractionAvailable() { return false; }

std::optional<CoverImage> extractEmbedded(const std::filesystem::path&) {
  return std::nullopt;
}

#else

bool embeddedExtractionAvailable() { return true; }

std::optional<CoverImage> extractEmbedded(const std::filesystem::path& audioFile) {
  // TagLib 2.x 的文件层走 CreateFileW（tfilestream.cpp），`\\?\` 前缀原样通过。
  TagLib::FileRef ref(util::win32Extended(audioFile).c_str());
  return coverFromFileRef(ref);
}

std::optional<CoverImage> coverFromFileRef(const TagLib::FileRef& ref) {
  if (ref.isNull() || ref.file() == nullptr) return std::nullopt;

  // TagLib 2.x 的 complexProperties("PICTURE") 把 ID3v2 APIC、FLAC 的
  // METADATA_BLOCK_PICTURE、MP4 的 covr、APE 的 Cover Art 全都归一化成同一个
  // VariantMap 了。不用再按容器分支写五份代码——这是这次 vendor 2.3.2 而不是
  // 1.x 的直接好处。
  const auto pictures = ref.file()->complexProperties("PICTURE");
  if (pictures.isEmpty()) return std::nullopt;

  const TagLib::VariantMap* chosen = nullptr;
  for (const auto& pic : pictures) {
    auto it = pic.find("pictureType");
    if (it != pic.end() && it->second.toString() == "Front Cover") {
      chosen = &pic;
      break;
    }
  }
  // 没有标成 Front Cover 的就取第一张：写标签的软件经常把类型留空或写错，
  // 而"有图总比没图好"——反正后三级兜底的结果只会更差。
  if (chosen == nullptr) chosen = &(*pictures.begin());

  auto dataIt = chosen->find("data");
  if (dataIt == chosen->end()) return std::nullopt;
  bool ok = false;
  const TagLib::ByteVector data = dataIt->second.toByteVector(&ok);
  if (!ok || data.isEmpty() || data.size() > kMaxCoverBytes) return std::nullopt;

  std::string bytes(data.data(), data.size());
  auto fmt = sniffImageFormat(bytes);
  if (!fmt) return std::nullopt; // 认不出来的格式当没有封面，见头文件

  CoverImage image;
  image.bytes = std::move(bytes);
  image.format = *fmt;
  image.source = CoverSource::Embedded;
  return image;
}

#endif // YINXIA_NO_TAGLIB

std::optional<CoverImage> findSidecar(const std::filesystem::path& audioFile) {
  const auto dir = audioFile.parent_path();
  if (dir.empty()) return std::nullopt;

  // 基名与扩展名都按优先级排好；**不逐个 exists() 去试**，而是把目录列一遍再匹配：
  // 一是 Linux 下大小写敏感，`Folder.JPG` 用 exists("folder.jpg") 找不到；
  // 二是一个目录里几十首歌，每首都试 12 次 stat 远不如列一次目录。
  static constexpr std::array<std::string_view, 3> kBaseNames = {"cover", "folder", "album"};
  static constexpr std::array<std::string_view, 4> kExtensions = {"jpg", "jpeg", "png", "webp"};

  // 命中的候选按 (基名序, 扩展名序) 排序，取最优的那个。
  std::optional<std::pair<size_t, size_t>> bestRank;
  std::filesystem::path bestPath;

  // 枚举走 util::listDirectory（FindFirstFileW）：fs::directory_iterator 对
  // 超长前缀路径会静默枚举当前工作目录（util/paths.h），深层目录必须绕开。
  // 返回的 name 是纯文件名，`dir / name` 天然是普通形式——前缀不会漏进
  // sidecarPath。
  std::error_code iterEc;
  const auto entries = util::listDirectory(dir, iterEc);
  if (iterEc) return std::nullopt;
  for (const auto& entry : entries) {
    if (entry.isDirectory) continue;

    const auto stem = toLowerAscii(entry.name.stem().string());
    auto ext = toLowerAscii(entry.name.extension().string());
    if (!ext.empty() && ext.front() == '.') ext.erase(0, 1);

    auto baseIt = std::find(kBaseNames.begin(), kBaseNames.end(), stem);
    if (baseIt == kBaseNames.end()) continue;
    auto extIt = std::find(kExtensions.begin(), kExtensions.end(), ext);
    if (extIt == kExtensions.end()) continue;

    std::pair<size_t, size_t> rank{static_cast<size_t>(baseIt - kBaseNames.begin()),
                                   static_cast<size_t>(extIt - kExtensions.begin())};
    if (!bestRank || rank < *bestRank) {
      bestRank = rank;
      bestPath = dir / entry.name;
    }
  }
  if (!bestRank) return std::nullopt;

  auto bytes = readAllCapped(bestPath);
  if (!bytes) return std::nullopt;
  auto fmt = sniffImageFormat(*bytes);
  // 扩展名对不上内容（`cover.jpg` 其实是个 html 错误页，下载封面时很常见）就当没有。
  if (!fmt) return std::nullopt;

  CoverImage image;
  image.bytes = std::move(*bytes);
  image.format = *fmt;
  image.source = CoverSource::Sidecar;
  image.sidecarPath = bestPath;
  return image;
}

std::optional<CoverImage> extract(const std::filesystem::path& audioFile) {
  if (auto embedded = extractEmbedded(audioFile)) return embedded;
  return findSidecar(audioFile);
}

} // namespace yinxia::cover
