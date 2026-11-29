// design.md §6.1 流水线第二段：增量比对。纯函数，不开库。
#include <catch2/catch_test_macros.hpp>

#include <string>
#include <unordered_map>
#include <vector>

#include "scan/diff.h"

using yinxia::db::ScanIndexEntry;
using yinxia::scan::ChangeKind;
using yinxia::scan::diffAgainstIndex;
using yinxia::scan::FileEntry;

namespace {

FileEntry file(std::string path, int64_t size, int64_t mtime) {
  FileEntry e;
  e.relativePath = std::move(path);
  e.size = size;
  e.mtime = mtime;
  return e;
}

ScanIndexEntry known(std::string id, int64_t size, int64_t mtime, bool deleted = false) {
  ScanIndexEntry e;
  e.id = std::move(id);
  e.size = size;
  e.mtime = mtime;
  e.deleted = deleted;
  return e;
}

} // namespace

TEST_CASE("diff treats unknown paths as added", "[scan][diff]") {
  std::vector<FileEntry> files{file("a.mp3", 100, 10), file("b.mp3", 200, 20)};
  std::unordered_map<std::string, ScanIndexEntry> index;

  auto result = diffAgainstIndex(files, index);

  REQUIRE(result.changed.size() == 2);
  CHECK(result.changed[0].kind == ChangeKind::kAdded);
  CHECK(result.changed[0].existingId.empty());
  CHECK(result.changed[1].file.relativePath == "b.mp3");
  CHECK(result.unchanged == 0);
}

TEST_CASE("diff skips files whose size and mtime are unchanged", "[scan][diff]") {
  std::vector<FileEntry> files{file("a.mp3", 100, 10)};
  std::unordered_map<std::string, ScanIndexEntry> index{{"a.mp3", known("t1", 100, 10)}};

  auto result = diffAgainstIndex(files, index);

  CHECK(result.changed.empty());
  CHECK(result.unchanged == 1);
}

TEST_CASE("diff flags a changed size or mtime as modified", "[scan][diff]") {
  std::unordered_map<std::string, ScanIndexEntry> index{{"a.mp3", known("t1", 100, 10)}};

  SECTION("size changed") {
    auto result = diffAgainstIndex({file("a.mp3", 101, 10)}, index);
    REQUIRE(result.changed.size() == 1);
    CHECK(result.changed[0].kind == ChangeKind::kModified);
    CHECK(result.changed[0].existingId == "t1");
  }

  SECTION("mtime changed") {
    auto result = diffAgainstIndex({file("a.mp3", 100, 11)}, index);
    REQUIRE(result.changed.size() == 1);
    CHECK(result.changed[0].kind == ChangeKind::kModified);
  }
}

TEST_CASE("diff revives tombstoned rows even when nothing changed", "[scan][diff]") {
  std::unordered_map<std::string, ScanIndexEntry> index{
      {"a.mp3", known("t1", 100, 10, /*deleted=*/true)}};

  auto result = diffAgainstIndex({file("a.mp3", 100, 10)}, index);

  REQUIRE(result.changed.size() == 1);
  CHECK(result.changed[0].kind == ChangeKind::kRevived);
  CHECK(result.changed[0].existingId == "t1");
  CHECK(result.unchanged == 0);
}

TEST_CASE("diff collects every seen path including unchanged ones", "[scan][diff]") {
  std::unordered_map<std::string, ScanIndexEntry> index{
      {"a.mp3", known("t1", 100, 10)},
      {"gone.mp3", known("t2", 1, 1)},
  };

  auto result = diffAgainstIndex({file("a.mp3", 100, 10), file("new.mp3", 5, 5)}, index);

  // seenPaths 是喂给 softDeleteMissing 的，没变的文件也必须在里面，
  // 否则它们会被当成"消失了"打上墓碑。
  REQUIRE(result.seenPaths.size() == 2);
  CHECK(result.seenPaths.count("a.mp3") == 1);
  CHECK(result.seenPaths.count("new.mp3") == 1);
  CHECK(result.seenPaths.count("gone.mp3") == 0);
}

TEST_CASE("diff preserves walk order", "[scan][diff]") {
  std::vector<FileEntry> files{file("a.mp3", 1, 1), file("sub/b.mp3", 1, 1),
                               file("sub/c.mp3", 1, 1)};
  auto result = diffAgainstIndex(files, {});

  REQUIRE(result.changed.size() == 3);
  CHECK(result.changed[0].file.relativePath == "a.mp3");
  CHECK(result.changed[1].file.relativePath == "sub/b.mp3");
  CHECK(result.changed[2].file.relativePath == "sub/c.mp3");
}

TEST_CASE("diff on an empty walk yields nothing", "[scan][diff]") {
  std::unordered_map<std::string, ScanIndexEntry> index{{"a.mp3", known("t1", 1, 1)}};
  auto result = diffAgainstIndex({}, index);
  CHECK(result.changed.empty());
  CHECK(result.unchanged == 0);
  CHECK(result.seenPaths.empty());
}
