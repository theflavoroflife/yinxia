#include "cover/cover_cache.h"

#include <stb_image.h>
#include <stb_image_resize2.h>
#include <stb_image_write.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstdio>
#include <fstream>
#include <memory>
#include <system_error>

#include "util/paths.h"
#include "util/sha1.h"

namespace yinxia::cover {
namespace {

namespace fs = std::filesystem;

// 原图可能是任意一种我们认得的格式，locate 时按这个顺序试。比在库里多存一列
// 扩展名简单得多，代价是最多 5 次 stat。
constexpr std::array<ImageFormat, 5> kAllFormats = {ImageFormat::Jpeg, ImageFormat::Png,
                                                    ImageFormat::Webp, ImageFormat::Gif,
                                                    ImageFormat::Bmp};

// 缩略图一律存 JPEG：相册封面基本没有有意义的透明通道，而 320×320 的 PNG 往往
// 比同尺寸 JPEG 大五到十倍，一个几千张封面的库差出来的就是几百 MB。
// 代价是原图里的透明区域会变成它底下的 RGB 值（常常是黑的），可以接受。
constexpr int kThumbnailQuality = 85;

bool isValidCoverId(std::string_view id) {
  if (id.size() != 40) return false;
  return std::all_of(id.begin(), id.end(), [](char c) {
    return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f');
  });
}

fs::path bucketDir(const fs::path& root, std::string_view tier, std::string_view id) {
  return root / tier / std::string(id.substr(0, 2));
}

// 先写临时文件再 rename：扫描是多线程的，而且随时可能被用户杀进程。
// 直接往目标路径写，中途断电就会留下一个"存在但是半张"的缓存文件，
// 之后 contains() 说有、UI 加载却失败，比没有还糟。
bool writeAtomically(const fs::path& target, std::string_view bytes) {
  std::error_code ec;
  util::createDirs(target.parent_path(), ec);
  if (ec) return false;

  static std::atomic<uint64_t> counter{0};
  const auto tmp = target.parent_path() /
                   (target.filename().string() + ".tmp" +
                    std::to_string(counter.fetch_add(1, std::memory_order_relaxed)));
  {
    std::ofstream out(util::win32Extended(tmp), std::ios::binary | std::ios::trunc);
    if (!out) return false;
    out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
    if (!out) {
      out.close();
      fs::remove(util::win32Extended(tmp), ec);
      return false;
    }
  }
  fs::rename(util::win32Extended(tmp), util::win32Extended(target), ec);
  if (ec) {
    // Windows 上两个 worker 同时 rename 到同一个目标是会失败的。目标已经在了
    // 就当成功——内容寻址的前提下，别人写的和我要写的是同一份字节。
    const bool alreadyThere = fs::exists(util::win32Extended(target), ec);
    fs::remove(util::win32Extended(tmp), ec);
    return alreadyThere;
  }
  return true;
}

// 解出来的 RGB 位图。用 unique_ptr 托管 stb 分配的内存，省得每条错误分支都记得 free。
// 删除器统一用 stbi_image_free（它就是 free），所以 resizeToFit 里自己 malloc 的
// 缓冲区也能交给同一个 Bitmap 管。
struct Bitmap {
  std::unique_ptr<unsigned char, void (*)(void*)> pixels{nullptr, stbi_image_free};
  int width = 0;
  int height = 0;
};

std::optional<Bitmap> decodeRgb(std::string_view bytes) {
  const auto* data = reinterpret_cast<const unsigned char*>(bytes.data());
  const int len = static_cast<int>(bytes.size());

  // 先只读图片头问尺寸，确认不是解压炸弹再真解码。
  int w = 0, h = 0, channels = 0;
  if (!stbi_info_from_memory(data, len, &w, &h, &channels)) return std::nullopt;
  if (w <= 0 || h <= 0) return std::nullopt;
  if (static_cast<int64_t>(w) * h > kMaxDecodePixels) return std::nullopt;

  Bitmap bmp;
  // req_comp = 3：统一成 RGB，缩放和 JPEG 编码都不用再分通道数讨论。
  // 有 alpha 的图会被直接丢掉 alpha（不做白底合成），见上面关于缩略图格式的说明。
  bmp.pixels.reset(stbi_load_from_memory(data, len, &w, &h, &channels, 3));
  if (!bmp.pixels) return std::nullopt;
  bmp.width = w;
  bmp.height = h;
  return bmp;
}

// 等比缩到长边不超过 maxEdge。本来就小于等于就返回 nullopt（调用方该用原图）。
std::optional<Bitmap> resizeToFit(const Bitmap& src, int maxEdge) {
  const int longEdge = std::max(src.width, src.height);
  if (longEdge <= maxEdge) return std::nullopt;

  // 等比缩放，不裁切也不补边：封面绝大多数是方的，少数不方的让 UI 自己决定怎么摆，
  // 缓存层替它裁掉就没法反悔了。
  const double scale = static_cast<double>(maxEdge) / longEdge;
  Bitmap out;
  out.width = std::max(1, static_cast<int>(src.width * scale));
  out.height = std::max(1, static_cast<int>(src.height * scale));

  auto* buffer = static_cast<unsigned char*>(
      std::malloc(static_cast<size_t>(out.width) * out.height * 3));
  if (buffer == nullptr) return std::nullopt;
  out.pixels.reset(buffer);
  // sRGB 版本：在线性空间里做加权平均，否则缩小后的图会明显发暗。
  if (stbir_resize_uint8_srgb(src.pixels.get(), src.width, src.height, 0, out.pixels.get(),
                              out.width, out.height, 0, STBIR_RGB) == nullptr) {
    return std::nullopt;
  }
  return out;
}

std::optional<std::string> encodeJpeg(const Bitmap& bmp) {
  std::string out;
  auto sink = [](void* context, void* data, int size) {
    static_cast<std::string*>(context)->append(static_cast<const char*>(data),
                                               static_cast<size_t>(size));
  };
  if (!stbi_write_jpg_to_func(sink, &out, bmp.width, bmp.height, 3, bmp.pixels.get(),
                              kThumbnailQuality)) {
    return std::nullopt;
  }
  if (out.empty()) return std::nullopt;
  return out;
}

} // namespace

CoverCache::CoverCache(fs::path root) : root_(std::move(root)) {}

std::optional<fs::path> CoverCache::locate(std::string_view coverId, int px) const {
  if (!isValidCoverId(coverId)) return std::nullopt;

  std::error_code ec;
  if (px == 0) {
    const auto dir = bucketDir(root_, "orig", coverId);
    for (ImageFormat fmt : kAllFormats) {
      auto candidate = dir / (std::string(coverId) + "." + std::string(extensionFor(fmt)));
      // 探存在要走长路径形式；返回给调用方（最终是 cover.get → Dart）的
      // candidate 保持普通形式。
      if (fs::exists(util::win32Extended(candidate), ec)) return candidate;
    }
    return std::nullopt;
  }

  if (std::find(kThumbnailSizes.begin(), kThumbnailSizes.end(), px) ==
      kThumbnailSizes.end()) {
    return std::nullopt;
  }
  auto candidate =
      bucketDir(root_, std::to_string(px), coverId) / (std::string(coverId) + ".jpg");
  if (fs::exists(util::win32Extended(candidate), ec)) return candidate;
  return std::nullopt;
}

bool CoverCache::contains(std::string_view coverId) const {
  return locate(coverId, 0).has_value();
}

std::optional<CoverCache::Stored> CoverCache::put(const CoverImage& image) {
  if (image.bytes.empty()) return std::nullopt;

  Stored stored;
  stored.coverId = util::sha1Hex(image.bytes);

  {
    // 先等别的线程把同一张封面写完，再查一遍——查和写之间不能让别人插进来。
    std::unique_lock<std::mutex> flight(flightMutex_);
    flightCv_.wait(flight, [this, &id = stored.coverId] { return !inFlight_.count(id); });
    // 已经存过就直接走人。扫描一张专辑的十几首歌会连着调到这里，重复解码+编码
    // 的开销远大于算一次 sha1。
    if (auto existing = locate(stored.coverId, 0)) {
      stored.original = *existing;
      stored.thumbnails = std::all_of(kThumbnailSizes.begin(), kThumbnailSizes.end(),
                                      [&](int px) { return locate(stored.coverId, px).has_value(); });
      if (stored.thumbnails) return stored;
      // 原图在、缩略图缺（上次解码失败，或者写到一半被打断）——补一次。
    }
    inFlight_.insert(stored.coverId);
    storeAttempts_.fetch_add(1, std::memory_order_relaxed);
  }
  // 不管从哪条路离开（写盘失败、抛异常），都要把它从「正在写」里拿掉并叫醒等着的人。
  // id 存一份拷贝而不是引用 stored.coverId：`return stored` 可能把 stored 移走，
  // 那之后引用读到的是空串，erase 就擦不掉，等着的人永远醒不过来。
  struct Depart {
    CoverCache& cache;
    std::string id;
    ~Depart() {
      {
        std::lock_guard<std::mutex> lock(cache.flightMutex_);
        cache.inFlight_.erase(id);
      }
      cache.flightCv_.notify_all();
    }
  } depart{*this, stored.coverId};

  auto decoded = decodeRgb(image.bytes);

  // 原图：太大就降采样后存 JPEG，否则原样存。stb 认不出来的格式（webp）
  // 走的也是"原样存"这一支，于是 UI 至少还有一张图可用。
  if (stored.original.empty()) {
    std::string originalBytes = image.bytes;
    ImageFormat originalFormat = image.format;
    if (decoded && std::max(decoded->width, decoded->height) > kDownscaleThreshold) {
      if (auto shrunk = resizeToFit(*decoded, kMaxStoredEdge)) {
        if (auto jpeg = encodeJpeg(*shrunk)) {
          originalBytes = std::move(*jpeg);
          originalFormat = ImageFormat::Jpeg;
          decoded = std::move(shrunk); // 缩略图从缩过的图再缩，别再啃原始大图
        }
      }
    }
    const auto target = bucketDir(root_, "orig", stored.coverId) /
                        (stored.coverId + "." + std::string(extensionFor(originalFormat)));
    if (!writeAtomically(target, originalBytes)) return std::nullopt;
    stored.original = target;
  }

  if (!decoded) {
    stored.thumbnails = false;
    return stored; // 解不开就只有原图，不算失败
  }

  bool allThumbs = true;
  for (int px : kThumbnailSizes) {
    const auto target =
        bucketDir(root_, std::to_string(px), stored.coverId) / (stored.coverId + ".jpg");
    std::error_code ec;
    if (fs::exists(util::win32Extended(target), ec)) continue;

    // 原图比缩略图还小的时候不放大，直接按原尺寸编一张——UI 拿到的永远是
    // "不超过 px"的图，放大只会浪费磁盘又糊。
    auto shrunk = resizeToFit(*decoded, px);
    const Bitmap& source = shrunk ? *shrunk : *decoded;
    auto jpeg = encodeJpeg(source);
    if (!jpeg || !writeAtomically(target, *jpeg)) {
      allThumbs = false;
      continue;
    }
  }
  stored.thumbnails = allThumbs;
  return stored;
}

} // namespace yinxia::cover
