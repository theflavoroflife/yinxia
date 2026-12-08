// design.md §14.3 parse_pool：多线程解析，结果按输入顺序回填。
#include <catch2/catch_test_macros.hpp>

#include <atomic>
#include <filesystem>
#include <fstream>
#include <set>
#include <string>
#include <vector>

#include "audio_fixture.h"
#include "cover/cover_cache.h"
#include "ffi_test_util.h"
#include "image_fixture.h"
#include "scan/parse_pool.h"
#include "util/sha1.h"

namespace fs = std::filesystem;
using yinxia::cover::CoverCache;
using yinxia::scan::ChangedFile;
using yinxia::scan::ChangeKind;
using yinxia::scan::FileEntry;
using yinxia::scan::ParsePool;
using yxtest::TempDir;

namespace {

ChangedFile changed(std::string path) {
  ChangedFile c;
  c.file.relativePath = std::move(path);
  c.file.size = 2048;
  c.file.mtime = 1700000000;
  c.kind = ChangeKind::kAdded;
  return c;
}

void touch(const fs::path& p) {
  fs::create_directories(p.parent_path());
  std::ofstream out(p, std::ios::binary);
  out << std::string(2048, 'x');
}

} // namespace

TEST_CASE("parse pool starts at least one worker", "[scan][parse_pool]") {
  ParsePool pool;
  CHECK(pool.workerCount() >= 1);
  CHECK(pool.workerCount() <= 8);

  ParsePool explicitSize(3);
  CHECK(explicitSize.workerCount() == 3);
}

TEST_CASE("parse pool returns results in input order", "[scan][parse_pool]") {
  TempDir dir;
  std::vector<ChangedFile> batch;
  for (int i = 0; i < 24; ++i) {
    auto name = "sub/" + std::to_string(i) + " - Song" + std::to_string(i) + ".mp3";
    touch(dir.path / "sub" / (std::to_string(i) + " - Song" + std::to_string(i) + ".mp3"));
    batch.push_back(changed(name));
  }

  ParsePool pool(4);
  auto results = pool.parse("r1", dir.path, batch);

  REQUIRE(results.size() == batch.size());
  for (size_t i = 0; i < results.size(); ++i) {
    INFO("index " << i);
    REQUIRE(results[i].has_value());
    CHECK(results[i]->input.path == batch[i].file.relativePath);
    CHECK(results[i]->input.rootId == "r1");
    CHECK(results[i]->input.size == 2048);
    CHECK(*results[i]->input.format == "mp3");
  }
}

TEST_CASE("parse pool hands a batch to workers directory by directory",
          "[scan][parse_pool]") {
  // 扫描顺序上同一张专辑的歌是连着的。交错之后相邻两个要派出去的文件来自不同目录，
  // 几个 worker 才不会同时去存同一张专辑封面（§14.5 的 CoverCache::put）。
  std::vector<ChangedFile> batch;
  for (const char* path : {"a/1.mp3", "a/2.mp3", "a/3.mp3", "b/1.mp3", "b/2.mp3", "c/1.mp3"}) {
    batch.push_back(changed(path));
  }

  const auto order = ParsePool::processingOrder(batch);

  REQUIRE(order.size() == batch.size());
  std::set<std::size_t> seen;
  std::vector<std::string> handedOut;
  for (std::size_t i : order) {
    REQUIRE(i < batch.size());
    seen.insert(i); // 每个下标恰好出现一次
    handedOut.push_back(batch[i].file.relativePath);
  }
  CHECK(seen.size() == batch.size());
  CHECK(handedOut == std::vector<std::string>{"a/1.mp3", "b/1.mp3", "c/1.mp3",
                                              "a/2.mp3", "b/2.mp3", "a/3.mp3"});
}

TEST_CASE("parse pool keeps results in input order across several directories",
          "[scan][parse_pool]") {
  // 派活顺序被打乱之后，结果数组的第 i 项仍然必须是输入的第 i 个文件。
  TempDir dir;
  std::vector<ChangedFile> batch;
  for (int album = 0; album < 3; ++album) {
    for (int i = 0; i < 5; ++i) {
      const auto name = "album" + std::to_string(album) + "/" + std::to_string(i) + ".mp3";
      touch(dir.path / ("album" + std::to_string(album)) / (std::to_string(i) + ".mp3"));
      batch.push_back(changed(name));
    }
  }

  ParsePool pool(4);
  auto results = pool.parse("r1", dir.path, batch);

  REQUIRE(results.size() == batch.size());
  for (std::size_t i = 0; i < results.size(); ++i) {
    INFO("index " << i);
    REQUIRE(results[i].has_value());
    CHECK(results[i]->input.path == batch[i].file.relativePath);
  }
}

TEST_CASE("parse pool falls back to the filename when tags are unavailable",
          "[scan][parse_pool]") {
  TempDir dir;
  touch(dir.path / "05 - Hello.mp3");

  ParsePool pool(2);
  auto results = pool.parse("r1", dir.path, {changed("05 - Hello.mp3")});

  REQUIRE(results.size() == 1);
  REQUIRE(results[0].has_value());
  CHECK(results[0]->input.title == "Hello");
  // TagLib 还没 vendor（或文件没有标签）时这首歌要计入 needs_meta。
  CHECK(results[0]->needsMeta);
}

TEST_CASE("parse pool tolerates files that disappeared", "[scan][parse_pool]") {
  TempDir dir;
  // 文件在 walk 之后、parse 之前被删掉：不该抛异常，退化成无标签入库。
  ParsePool pool(2);
  auto results = pool.parse("r1", dir.path, {changed("ghost.mp3")});

  REQUIRE(results.size() == 1);
  REQUIRE(results[0].has_value());
  CHECK(results[0]->input.title == "ghost");
  CHECK(results[0]->needsMeta);
}

TEST_CASE("parse pool stops early when cancelled", "[scan][parse_pool]") {
  TempDir dir;
  std::vector<ChangedFile> batch;
  for (int i = 0; i < 200; ++i) {
    auto name = std::to_string(i) + ".mp3";
    touch(dir.path / name);
    batch.push_back(changed(name));
  }

  ParsePool pool(2);
  std::atomic<bool> cancel{true};
  auto results = pool.parse("r1", dir.path, batch, [&cancel] { return cancel.load(); });

  REQUIRE(results.size() == batch.size());
  // 一开始就取消：每个 worker 最多领走一条就退出，绝大多数位置是空的。
  size_t done = 0;
  for (const auto& r : results) {
    if (r.has_value()) ++done;
  }
  CHECK(done <= pool.workerCount());
}

TEST_CASE("parse pool can be reused for several batches", "[scan][parse_pool]") {
  TempDir dir;
  touch(dir.path / "a.mp3");
  touch(dir.path / "b.mp3");

  ParsePool pool(2);
  for (int round = 0; round < 5; ++round) {
    auto results = pool.parse("r1", dir.path, {changed("a.mp3"), changed("b.mp3")});
    REQUIRE(results.size() == 2);
    REQUIRE(results[0].has_value());
    REQUIRE(results[1].has_value());
    CHECK(results[0]->input.title == "a");
    CHECK(results[1]->input.title == "b");
  }
}

TEST_CASE("parse pool handles an empty batch", "[scan][parse_pool]") {
  TempDir dir;
  ParsePool pool(2);
  CHECK(pool.parse("r1", dir.path, {}).empty());
}

// —— 封面（§6.2 的前两级接进扫描链路）——————————————————————————

TEST_CASE("parse pool leaves coverId empty without a cache", "[scan][parse_pool][cover]") {
  // covers = nullptr 是"只给了 dbPath、没有数据目录"的场景：照常入库，不碰封面。
  TempDir dir;
  yxtest::writeBytes(dir.path / "album" / "cover.png", yxtest::makePng(64, 64));
  touch(dir.path / "album" / "a.mp3");

  ParsePool pool(2);
  auto results = pool.parse("r1", dir.path, {changed("album/a.mp3")});

  REQUIRE(results.size() == 1);
  REQUIRE(results[0].has_value());
  CHECK_FALSE(results[0]->input.coverId.has_value());
}

TEST_CASE("parse pool picks up a sidecar cover", "[scan][parse_pool][cover]") {
  TempDir dir;
  const auto png = yxtest::makePng(96, 96);
  yxtest::writeBytes(dir.path / "album" / "cover.png", png);
  touch(dir.path / "album" / "a.mp3");

  CoverCache cache(dir.path / "covers");
  ParsePool pool(2, &cache);
  auto results = pool.parse("r1", dir.path, {changed("album/a.mp3")});

  REQUIRE(results.size() == 1);
  REQUIRE(results[0].has_value());
  REQUIRE(results[0]->input.coverId.has_value());
  CHECK(*results[0]->input.coverId == yinxia::util::sha1Hex(png));
  // 不光记了 id，图也真进了缓存——否则 cover.get 拿着 id 什么也找不到。
  CHECK(cache.contains(*results[0]->input.coverId));
}

TEST_CASE("parse pool shares one sidecar cover across a directory",
          "[scan][parse_pool][cover]") {
  // 同一张专辑的所有曲目指向同一个 cover_id，而且目录只会被找一次（memo）。
  TempDir dir;
  yxtest::writeBytes(dir.path / "album" / "folder.jpg", yxtest::makePng(80, 80));
  // 另一个目录放另一张图，确认 memo 是按目录分的，不是全局一张。
  yxtest::writeBytes(dir.path / "other" / "cover.png", yxtest::makePng(48, 48));

  std::vector<ChangedFile> batch;
  for (int i = 0; i < 12; ++i) {
    const auto name = "album/" + std::to_string(i) + ".mp3";
    touch(dir.path / "album" / (std::to_string(i) + ".mp3"));
    batch.push_back(changed(name));
  }
  touch(dir.path / "other" / "x.mp3");
  batch.push_back(changed("other/x.mp3"));

  CoverCache cache(dir.path / "covers");
  ParsePool pool(4, &cache);
  auto results = pool.parse("r1", dir.path, batch);

  REQUIRE(results.size() == batch.size());
  std::set<std::string> ids;
  for (const auto& r : results) {
    REQUIRE(r.has_value());
    REQUIRE(r->input.coverId.has_value());
    ids.insert(*r->input.coverId);
  }
  CHECK(ids.size() == 2); // 两个目录两张图，12 首歌没有各存一份

  // folder.jpg 里装的其实是 PNG 字节；按魔数判格式，所以存成 .png 而不是 .jpg。
  const auto id = *results[0]->input.coverId;
  auto original = cache.locate(id, 0);
  REQUIRE(original.has_value());
  CHECK(original->extension() == ".png");
}

TEST_CASE("parse pool leaves coverId empty when a directory has no image",
          "[scan][parse_pool][cover]") {
  TempDir dir;
  touch(dir.path / "album" / "a.mp3");
  // 名字对、内容不是图片：按魔数判，不该被当成封面（扫描目录里常有这种占位文件）。
  yxtest::writeBytes(dir.path / "album" / "cover.jpg", "not actually an image");

  CoverCache cache(dir.path / "covers");
  ParsePool pool(2, &cache);
  auto results = pool.parse("r1", dir.path, {changed("album/a.mp3")});

  REQUIRE(results.size() == 1);
  REQUIRE(results[0].has_value());
  CHECK_FALSE(results[0]->input.coverId.has_value());
}

#ifndef YINXIA_NO_TAGLIB

TEST_CASE("parse pool prefers an embedded cover over the sidecar",
          "[scan][parse_pool][cover]") {
  TempDir dir;
  const auto sidecar = yxtest::makePng(64, 64);
  const auto embedded = yxtest::makePng(128, 128);
  yxtest::writeBytes(dir.path / "album" / "cover.png", sidecar);

  const auto audio = dir.path / "album" / "a.wav";
  yxtest::writeWav(audio);
  REQUIRE(yxtest::embedPicture(audio, embedded));

  // 同目录另一首没有内嵌图，它该回落到 sidecar——顺带验证 memo 不会把
  // "这个目录有内嵌封面"错误地记成整个目录的答案。
  yxtest::writeWav(dir.path / "album" / "b.wav");

  CoverCache cache(dir.path / "covers");
  ParsePool pool(2, &cache);
  auto results = pool.parse("r1", dir.path, {changed("album/a.wav"), changed("album/b.wav")});

  REQUIRE(results.size() == 2);
  REQUIRE(results[0]->input.coverId.has_value());
  REQUIRE(results[1]->input.coverId.has_value());
  CHECK(*results[0]->input.coverId == yinxia::util::sha1Hex(embedded));
  CHECK(*results[1]->input.coverId == yinxia::util::sha1Hex(sidecar));
}

#endif // YINXIA_NO_TAGLIB
