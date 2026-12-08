// design.md §14.5 `cover_cache` / §6.2 的缓存布局与去重。
#include <catch2/catch_test_macros.hpp>

#include <atomic>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#include "cover/cover_cache.h"
#include "cover/cover_extractor.h"
#include "ffi_test_util.h"
#include "image_fixture.h"
#include "util/sha1.h"

using namespace yinxia::cover;
namespace fs = std::filesystem;

namespace {

CoverImage pngImage(int w, int h) {
  CoverImage image;
  image.bytes = yxtest::makePng(w, h);
  image.format = ImageFormat::Png;
  image.source = CoverSource::Embedded;
  return image;
}

std::string readFile(const fs::path& p) {
  std::ifstream in(p, std::ios::binary);
  return std::string(std::istreambuf_iterator<char>(in), std::istreambuf_iterator<char>());
}

// 只读 PNG 的 IHDR 就够了：第 16 字节起是宽高（大端 32 位）。
// 这里不用 stb 去解，是为了让断言独立于被测代码用的那个解码器。
std::pair<int, int> pngSize(const std::string& bytes) {
  auto be32 = [&](size_t at) {
    return (static_cast<unsigned char>(bytes[at]) << 24) |
           (static_cast<unsigned char>(bytes[at + 1]) << 16) |
           (static_cast<unsigned char>(bytes[at + 2]) << 8) |
           static_cast<unsigned char>(bytes[at + 3]);
  };
  return {be32(16), be32(20)};
}

// JPEG 的 SOF0/SOF2 段里是高、宽（各两字节大端）。
std::pair<int, int> jpegSize(const std::string& bytes) {
  for (size_t i = 2; i + 9 < bytes.size();) {
    if (static_cast<unsigned char>(bytes[i]) != 0xFF) break;
    const auto marker = static_cast<unsigned char>(bytes[i + 1]);
    const size_t len = (static_cast<unsigned char>(bytes[i + 2]) << 8) |
                       static_cast<unsigned char>(bytes[i + 3]);
    if (marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 &&
        marker != 0xCC) {
      const int h = (static_cast<unsigned char>(bytes[i + 5]) << 8) |
                    static_cast<unsigned char>(bytes[i + 6]);
      const int w = (static_cast<unsigned char>(bytes[i + 7]) << 8) |
                    static_cast<unsigned char>(bytes[i + 8]);
      return {w, h};
    }
    i += 2 + len;
  }
  return {0, 0};
}

} // namespace

TEST_CASE("cover cache stores the original and both thumbnails", "[cover][cache]") {
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  const auto image = pngImage(400, 400);

  auto stored = cache.put(image);
  REQUIRE(stored.has_value());
  CHECK(stored->coverId == yinxia::util::sha1Hex(image.bytes));
  CHECK(stored->thumbnails);
  CHECK(fs::exists(stored->original));
  CHECK(readFile(stored->original) == image.bytes); // 没超尺寸上限，原样存

  for (int px : kThumbnailSizes) {
    auto thumb = cache.locate(stored->coverId, px);
    INFO(px);
    REQUIRE(thumb.has_value());
    auto [w, h] = jpegSize(readFile(*thumb));
    CHECK(w == px);
    CHECK(h == px);
  }
}

TEST_CASE("cover cache lays files out in two level buckets", "[cover][cache]") {
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  auto stored = cache.put(pngImage(64, 64));
  REQUIRE(stored.has_value());

  const auto id = stored->coverId;
  CHECK(stored->original ==
        dir.path / "covers" / "orig" / id.substr(0, 2) / (id + ".png"));
  CHECK(cache.locate(id, 160) ==
        dir.path / "covers" / "160" / id.substr(0, 2) / (id + ".jpg"));
}

TEST_CASE("cover cache deduplicates identical images", "[cover][cache]") {
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  const auto image = pngImage(100, 100);

  auto first = cache.put(image);
  REQUIRE(first.has_value());
  const auto writtenAt = fs::last_write_time(first->original);

  auto second = cache.put(image);
  REQUIRE(second.has_value());
  CHECK(second->coverId == first->coverId);
  CHECK(second->original == first->original);
  // 第二次不该重写文件——扫描一张专辑会连着调十几次。
  CHECK(yxtest::sameFileTime(fs::last_write_time(second->original), writtenAt));
}

TEST_CASE("cover cache keeps different images apart", "[cover][cache]") {
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  auto a = cache.put(pngImage(32, 32));
  auto b = cache.put(pngImage(48, 48));
  REQUIRE(a.has_value());
  REQUIRE(b.has_value());
  CHECK(a->coverId != b->coverId);
  CHECK(cache.storeAttempts() == 2);
}

TEST_CASE("cover cache stores an image once when workers race on it", "[cover][cache]") {
  // parse pool 的几个 worker 会同时拿着同一张专辑封面调 put：只该有一个真去解码落盘，
  // 其余的等它写完直接拿结果。以前是各查各的、各干各的——1000 首 / 100 张封面的库
  // 首次导入的耗时六成花在这上面（design.md §14.5 落地注）。
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  // 够大：一次解码 + 落盘要几毫秒，8 个线程才挤得进同一段时间。
  const auto image = pngImage(600, 600);

  std::atomic<bool> go{false};
  std::vector<std::thread> threads;
  std::vector<std::optional<CoverCache::Stored>> got(8);
  for (std::size_t t = 0; t < got.size(); ++t) {
    threads.emplace_back([&, t] {
      while (!go.load()) std::this_thread::yield();
      got[t] = cache.put(image);
    });
  }
  go.store(true);
  for (auto& thread : threads) thread.join();

  for (const auto& stored : got) {
    REQUIRE(stored.has_value());
    CHECK(stored->coverId == yinxia::util::sha1Hex(image.bytes));
    CHECK(stored->thumbnails);
  }
  CHECK(cache.storeAttempts() == 1);
}

TEST_CASE("cover cache lets waiters retry a cover that got no thumbnails",
          "[cover][cache]") {
  // 先到的没解出缩略图（webp）时，等着的不该把「原图在、缩略图缺」当成最终结果，
  // 而是轮到自己再试一次——也不会因此卡住。
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  CoverImage image;
  image.bytes = std::string("RIFF\x10\x00\x00\x00WEBPVP8 fake payload", 31);
  image.format = ImageFormat::Webp;

  std::atomic<bool> go{false};
  std::vector<std::thread> threads;
  std::vector<std::optional<CoverCache::Stored>> got(4);
  for (std::size_t t = 0; t < got.size(); ++t) {
    threads.emplace_back([&, t] {
      while (!go.load()) std::this_thread::yield();
      got[t] = cache.put(image);
    });
  }
  go.store(true);
  for (auto& thread : threads) thread.join();

  for (const auto& stored : got) {
    REQUIRE(stored.has_value());
    CHECK_FALSE(stored->thumbnails);
    CHECK(fs::exists(stored->original));
  }
  CHECK(cache.storeAttempts() == got.size());
}

TEST_CASE("cover cache does not upscale small images", "[cover][cache]") {
  // 原图比 160 还小：缩略图按原尺寸出，不放大。
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  auto stored = cache.put(pngImage(40, 40));
  REQUIRE(stored.has_value());

  auto thumb = cache.locate(stored->coverId, 320);
  REQUIRE(thumb.has_value());
  auto [w, h] = jpegSize(readFile(*thumb));
  CHECK(w == 40);
  CHECK(h == 40);
}

TEST_CASE("cover cache preserves aspect ratio in thumbnails", "[cover][cache]") {
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  auto stored = cache.put(pngImage(400, 200));
  REQUIRE(stored.has_value());

  auto thumb = cache.locate(stored->coverId, 160);
  REQUIRE(thumb.has_value());
  auto [w, h] = jpegSize(readFile(*thumb));
  CHECK(w == 160); // 长边贴着上限
  CHECK(h == 80);  // 短边等比缩，不裁不补
}

TEST_CASE("cover cache stores oversized images downscaled", "[cover][cache]") {
  // §6.2：长边超过 4000 的图，存的时候缩到 1600。
  // 4100×10 这种细长条只是为了把像素数压下来，用例才跑得快。
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  const auto image = pngImage(4100, 10);

  auto stored = cache.put(image);
  REQUIRE(stored.has_value());
  CHECK(stored->original.extension() == ".jpg"); // 重编码成了 JPEG
  const auto onDisk = readFile(stored->original);
  CHECK(onDisk != image.bytes);
  auto [w, h] = jpegSize(onDisk);
  CHECK(w == kMaxStoredEdge);
  // cover_id 仍然是**原始字节**的 sha1：它的用途是去重，不是校验落盘文件。
  CHECK(stored->coverId == yinxia::util::sha1Hex(image.bytes));
}

TEST_CASE("cover cache stores undecodable images without thumbnails", "[cover][cache]") {
  // webp 就是这种情况：stb 不认，但原图交给 UI 照样能显示。
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  CoverImage image;
  image.bytes = std::string("RIFF\x10\x00\x00\x00WEBPVP8 fake payload", 31);
  image.format = ImageFormat::Webp;

  auto stored = cache.put(image);
  REQUIRE(stored.has_value());
  CHECK_FALSE(stored->thumbnails);
  CHECK(stored->original.extension() == ".webp");
  CHECK(readFile(stored->original) == image.bytes);
  CHECK(cache.contains(stored->coverId));
  CHECK_FALSE(cache.locate(stored->coverId, 160).has_value());
}

TEST_CASE("cover cache backfills thumbnails that went missing", "[cover][cache]") {
  // 上次写到一半被杀进程：原图在、缩略图没了。再 put 一次应该补回来。
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  const auto image = pngImage(200, 200);
  auto stored = cache.put(image);
  REQUIRE(stored.has_value());

  fs::remove(*cache.locate(stored->coverId, 160));
  REQUIRE_FALSE(cache.locate(stored->coverId, 160).has_value());

  auto again = cache.put(image);
  REQUIRE(again.has_value());
  CHECK(again->thumbnails);
  CHECK(cache.locate(stored->coverId, 160).has_value());
}

TEST_CASE("cover cache rejects lookups with a malformed id", "[cover][cache]") {
  // locate 的入参来自库里的 cover_id，但 FFI 那一层也可能把用户给的字符串直接传进来。
  // 不校验的话 "../../etc/passwd" 这种 id 会把路径拼到缓存目录外面去。
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  CHECK_FALSE(cache.locate("", 0).has_value());
  CHECK_FALSE(cache.locate("../../../etc/passwd", 0).has_value());
  CHECK_FALSE(cache.locate("ZZZZ3e364706816aba3e25717850c26c9cd0d89d", 0).has_value());
  CHECK_FALSE(cache.contains("short"));
}

TEST_CASE("cover cache rejects a thumbnail size it does not keep", "[cover][cache]") {
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  auto stored = cache.put(pngImage(64, 64));
  REQUIRE(stored.has_value());
  CHECK_FALSE(cache.locate(stored->coverId, 200).has_value());
}

TEST_CASE("cover cache put on empty bytes yields nothing", "[cover][cache]") {
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  CHECK_FALSE(cache.put(CoverImage{}).has_value());
}

TEST_CASE("cover cache locate finds nothing for an unknown id", "[cover][cache]") {
  yxtest::TempDir dir;
  CoverCache cache(dir.path / "covers");
  const std::string unknown(40, 'a');
  CHECK_FALSE(cache.locate(unknown, 0).has_value());
  CHECK_FALSE(cache.contains(unknown));
}

TEST_CASE("cover cache round trips a sidecar image from disk", "[cover][cache]") {
  // 端到端：目录里放一张图 → cover_extractor 找到 → cover_cache 存下来。
  yxtest::TempDir dir;
  const auto audio = dir.path / "music" / "01.wav";
  yxtest::writeBytes(audio, "placeholder");
  const auto png = yxtest::makePng(300, 300);
  yxtest::writeBytes(dir.path / "music" / "cover.png", png);

  auto found = findSidecar(audio);
  REQUIRE(found.has_value());

  CoverCache cache(dir.path / "covers");
  auto stored = cache.put(*found);
  REQUIRE(stored.has_value());
  CHECK(stored->thumbnails);
  CHECK(readFile(stored->original) == png);
  CHECK(pngSize(readFile(stored->original)) == std::pair<int, int>{300, 300});
}
