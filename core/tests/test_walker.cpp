// design.md §6.1 扫描流水线第一段：目录遍历 + 扩展名白名单。
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_string.hpp>

#include <algorithm>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>

#include "ffi_test_util.h"
#include "scan/walker.h"

namespace fs = std::filesystem;
using yinxia::scan::walk;
using yinxia::scan::WalkOptions;
using yxtest::TempDir;

namespace {

// 写一个指定大小的文件；默认 2KB，刚好越过 1KB 的最小体积门槛。
void writeFile(const fs::path& p, size_t bytes = 2048) {
  fs::create_directories(p.parent_path());
  std::ofstream out(p, std::ios::binary);
  out << std::string(bytes, 'x');
}

std::vector<std::string> paths(const yinxia::scan::WalkResult& r) {
  std::vector<std::string> out;
  for (const auto& f : r.files) out.push_back(f.relativePath);
  return out;
}

bool contains(const std::vector<std::string>& v, const std::string& s) {
  return std::find(v.begin(), v.end(), s) != v.end();
}

} // namespace

TEST_CASE("audio extension whitelist covers the documented formats", "[walker]") {
  using yinxia::scan::isAudioExtension;
  for (auto ext : {".mp3", ".flac", ".wav", ".m4a", ".aac", ".ogg", ".opus", ".wma", ".ape",
                   ".aiff", ".aif", ".wv", ".tta", ".mp1", ".mp2", ".dsf"}) {
    INFO(ext);
    CHECK(isAudioExtension(ext));
  }
  // 带不带点、大小写都认。
  CHECK(isAudioExtension("MP3"));
  CHECK(isAudioExtension(".FlAc"));
  CHECK_FALSE(isAudioExtension(""));
  CHECK_FALSE(isAudioExtension(".txt"));
  CHECK_FALSE(isAudioExtension(".mp4"));
  CHECK_FALSE(isAudioExtension(".cue"));
  CHECK_FALSE(isAudioExtension(".dff"));
}

TEST_CASE("encrypted container extensions are recognized", "[walker]") {
  using yinxia::scan::isEncryptedExtension;
  CHECK(isEncryptedExtension(".ncm"));
  CHECK(isEncryptedExtension(".mflac"));
  CHECK(isEncryptedExtension(".mflac0"));
  CHECK(isEncryptedExtension(".mgg"));
  CHECK(isEncryptedExtension(".mgg1"));
  CHECK(isEncryptedExtension(".qmc0"));
  CHECK(isEncryptedExtension(".qmc3"));
  CHECK(isEncryptedExtension(".qmcflac"));
  CHECK(isEncryptedExtension(".QMCOGG"));
  CHECK_FALSE(isEncryptedExtension(".mp3"));
  CHECK_FALSE(isEncryptedExtension(".flac"));
}

TEST_CASE("walker finds audio files recursively", "[walker]") {
  TempDir dir;
  writeFile(dir.path / "a.mp3");
  writeFile(dir.path / "sub" / "b.flac");
  writeFile(dir.path / "sub" / "deep" / "c.ogg");
  writeFile(dir.path / "sub" / "d.MP1");
  writeFile(dir.path / "sub" / "e.mp2");
  writeFile(dir.path / "sub" / "f.DSF");

  auto result = walk(dir.path);

  auto p = paths(result);
  REQUIRE(p.size() == 6);
  // 相对路径用 '/'，与库里存的 path 一致（Windows 上也不能冒出反斜杠）。
  CHECK(contains(p, "a.mp3"));
  CHECK(contains(p, "sub/b.flac"));
  CHECK(contains(p, "sub/deep/c.ogg"));
  CHECK(contains(p, "sub/d.MP1"));
  CHECK(contains(p, "sub/e.mp2"));
  CHECK(contains(p, "sub/f.DSF"));
  CHECK(result.skippedOther == 0);
  CHECK_FALSE(result.cancelled);
}

TEST_CASE("walker reports file size and mtime", "[walker]") {
  TempDir dir;
  writeFile(dir.path / "a.mp3", 4096);

  auto result = walk(dir.path);

  REQUIRE(result.files.size() == 1);
  CHECK(result.files[0].size == 4096);
  // 刚写出来的文件，时间戳得是个像样的 Unix 秒（2020-01-01 之后）。
  CHECK(result.files[0].mtime > 1577836800);
}

TEST_CASE("walker skips non-audio files", "[walker]") {
  TempDir dir;
  writeFile(dir.path / "a.mp3");
  writeFile(dir.path / "cover.jpg");
  writeFile(dir.path / "notes.txt");
  writeFile(dir.path / "album.cue");

  auto result = walk(dir.path);

  REQUIRE(paths(result) == std::vector<std::string>{"a.mp3"});
  CHECK(result.skippedOther == 3);
}

TEST_CASE("walker counts encrypted containers separately", "[walker]") {
  TempDir dir;
  writeFile(dir.path / "a.mp3");
  writeFile(dir.path / "b.ncm");
  writeFile(dir.path / "c.qmcflac");
  writeFile(dir.path / "d.txt");

  auto result = walk(dir.path);

  REQUIRE(paths(result) == std::vector<std::string>{"a.mp3"});
  CHECK(result.skippedEncrypted == 2);
  CHECK(result.skippedOther == 1);
}

TEST_CASE("walker skips files below the size floor", "[walker]") {
  TempDir dir;
  writeFile(dir.path / "tiny.mp3", 100);
  writeFile(dir.path / "real.mp3", 2048);

  auto result = walk(dir.path);
  REQUIRE(paths(result) == std::vector<std::string>{"real.mp3"});
  CHECK(result.skippedSmall == 1);

  // 门槛可调：调到 0 就什么都不过滤。
  WalkOptions opts;
  opts.minFileSize = 0;
  auto all = walk(dir.path, opts);
  CHECK(all.files.size() == 2);
  CHECK(all.skippedSmall == 0);
}

TEST_CASE("walker skips hidden and system directories", "[walker]") {
  TempDir dir;
  writeFile(dir.path / "a.mp3");
  writeFile(dir.path / ".git" / "objects" / "b.mp3");
  writeFile(dir.path / ".Trash" / "c.mp3");
  writeFile(dir.path / "$RECYCLE.BIN" / "d.mp3");
  writeFile(dir.path / "System Volume Information" / "e.mp3");

  auto result = walk(dir.path);

  REQUIRE(paths(result) == std::vector<std::string>{"a.mp3"});
  // 跳过的整棵子树不该计进 skippedOther——那个计数是给"看过但不要"的文件用的。
  CHECK(result.skippedOther == 0);
}

TEST_CASE("walker skips dotfiles", "[walker]") {
  TempDir dir;
  writeFile(dir.path / "a.mp3");
  writeFile(dir.path / "._a.mp3");

  auto result = walk(dir.path);
  REQUIRE(paths(result) == std::vector<std::string>{"a.mp3"});
}

TEST_CASE("walker order is deterministic", "[walker]") {
  TempDir dir;
  writeFile(dir.path / "b.mp3");
  writeFile(dir.path / "a.mp3");
  writeFile(dir.path / "c.mp3");
  writeFile(dir.path / "sub" / "a.mp3");

  auto first = walk(dir.path);
  auto second = walk(dir.path);

  // 同一目录内按文件名排序，文件先于子目录。
  REQUIRE(paths(first) ==
          std::vector<std::string>{"a.mp3", "b.mp3", "c.mp3", "sub/a.mp3"});
  CHECK(paths(second) == paths(first));
}

TEST_CASE("walker stops when cancelled and keeps what it found", "[walker]") {
  TempDir dir;
  for (int i = 0; i < 20; ++i) {
    writeFile(dir.path / ("t" + std::to_string(i) + ".mp3"));
  }

  int calls = 0;
  auto result = walk(dir.path, {}, [&calls] { return ++calls > 5; });

  CHECK(result.cancelled);
  CHECK(result.files.size() < 20);
}

TEST_CASE("walker on a missing root reports io_error", "[walker]") {
  TempDir dir;
  auto missing = dir.path / "nope";
  REQUIRE_THROWS_WITH(walk(missing), Catch::Matchers::ContainsSubstring("io_error"));
}

TEST_CASE("walker on a file instead of a directory reports io_error", "[walker]") {
  TempDir dir;
  writeFile(dir.path / "a.mp3");
  REQUIRE_THROWS_WITH(walk(dir.path / "a.mp3"),
                      Catch::Matchers::ContainsSubstring("io_error"));
}

TEST_CASE("walker handles an empty directory", "[walker]") {
  TempDir dir;
  fs::create_directories(dir.path / "empty");
  auto result = walk(dir.path);
  CHECK(result.files.empty());
  CHECK(result.skippedOther == 0);
  CHECK_FALSE(result.cancelled);
}
