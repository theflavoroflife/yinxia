#pragma once
#include <array>
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_set>

#include "cover/cover_extractor.h"

namespace yinxia::cover {

// design.md §14.5 `cover_cache` / §6.2 的缓存布局：
//   <dataDir>/covers/orig/<sha1 前 2 位>/<sha1>.<ext>
//   <dataDir>/covers/160/<sha1 前 2 位>/<sha1>.jpg
//   <dataDir>/covers/320/<sha1 前 2 位>/<sha1>.jpg
// 分两级目录是因为一个万首规模的库可能有几千张不同封面，全平铺在一个目录里
// 在 Windows 和老文件系统上都会明显变慢。
//
// `cover_id` = **原始图片字节**的 sha1，也就是 tracks.cover_id。同一张封面被
// 一百首歌引用也只存一份，这是这一层存在的主要理由。注意 id 算的是原始字节，
// 哪怕后面因为图太大而把"原图"降采样存了，id 也不变——id 的作用是去重，
// 不是校验落盘文件。

// 缩略图尺寸。和 §4.2 `cover.get` 的 `px` 取值一一对应（0 = 原图）。
inline constexpr std::array<int, 2> kThumbnailSizes = {160, 320};

// §6.2 的"读取上限"：长边超过 4000 的图，存的时候缩到 1600。
// 不是为了省磁盘，是为了别让后续每次解码都去啃一张 6000×6000 的图。
inline constexpr int kDownscaleThreshold = 4000;
inline constexpr int kMaxStoredEdge = 1600;

// 解码前的像素数上限。图片头里写的尺寸是**不可信输入**：一个 100KB 的 PNG
// 可以声称自己是 30000×30000，解出来就是 3.6GB。stb 不会替我们拦，所以在调用
// 解码器之前先用 stbi_info 问一次尺寸，超了直接不解。
inline constexpr int64_t kMaxDecodePixels = 64ll * 1000 * 1000; // 8000×8000

class CoverCache {
public:
  // root 一般是 <dataDir>/covers。目录不存在时按需创建，构造函数不碰磁盘。
  explicit CoverCache(std::filesystem::path root);

  const std::filesystem::path& root() const { return root_; }

  struct Stored {
    std::string coverId;                // 40 位十六进制 sha1
    std::filesystem::path original;     // 落盘的原图（可能是降采样后的）
    bool thumbnails = false;            // 160/320 是否都生成出来了
  };

  // 落盘一张封面。已经存在就直接返回现有路径，不重复编码——扫描时同一张专辑的
  // 十几首歌会接连调到这里，重复编码的开销比算一次 sha1 大得多。
  // **可以多线程同时调**：同一张图正被别的线程写着的时候，后来的线程等它写完、
  // 直接用结果（见私有成员上的说明）。
  // 返回 nullopt：写盘失败。注意**解码失败不算失败**——原图照存，只是没有缩略图
  // （webp 就是这种情况，stb 不认，但原图交给 UI 一样能显示）。
  std::optional<Stored> put(const CoverImage& image);

  // px 取 0（原图）或 kThumbnailSizes 里的值。找不到返回 nullopt。
  std::optional<std::filesystem::path> locate(std::string_view coverId, int px) const;

  bool contains(std::string_view coverId) const;

  // put 真正动手（解码 + 落盘）的累计次数，命中缓存的那些不算。排查扫描耗时用：
  // 按专辑存歌的库里它应该约等于不同封面的张数。
  uint64_t storeAttempts() const { return storeAttempts_.load(std::memory_order_relaxed); }

private:
  std::filesystem::path root_;

  // 正在写入的 cover_id。parse pool 的几个 worker 会同时拿着同一张专辑封面调 put
  // （扫描顺序上同专辑的歌是连着的），而「查到没有 → 解码 → 落盘」不是原子的：
  // 不设这道闸的话每个 worker 都查到「没有」，同一张图被各解码、各编码、各写三遍
  // （2026-12-08 实测：1000 首 / 100 张封面的库首次导入 3.0 秒里六成是这种重复劳动，
  // 见 design.md §14.5 落地注）。先到的干活，后到的在条件变量上等它离场，然后要么
  // 命中、要么自己再试一次（上一次写盘失败 / 没解出缩略图的情况）。
  std::mutex flightMutex_;
  std::condition_variable flightCv_;
  std::unordered_set<std::string> inFlight_;
  std::atomic<uint64_t> storeAttempts_{0};
};

} // namespace yinxia::cover
