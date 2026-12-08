// design.md §19.7：用内存区间给 TagLib 解析 WAV，验证缺口和探针上限。
#include <catch2/catch_test_macros.hpp>

#include "audio_fixture.h"
#include "ffi_test_util.h"
#include "meta/sparse_stream.h"
#include "meta/tag_reader.h"

#ifndef YINXIA_NO_TAGLIB
#include <fstream>
#include <iterator>

#include <taglib/fileref.h>

TEST_CASE("sparse stream reports aligned holes and bounds oversized blocks", "[remote][taglib]") {
  yinxia::meta::SparseStream stream("track.wav", 12 * 1024 * 1024, {{0, "RIFF"}});
  CHECK(stream.readBlock(4) == TagLib::ByteVector("RIFF"));
  CHECK(stream.readBlock(12) == TagLib::ByteVector(12, 0));
  REQUIRE(stream.missing().size() == 1);
  CHECK(stream.missing().front() == yinxia::meta::SparseStream::Range{0, 64 * 1024});
  stream.seek(0, TagLib::IOStream::Beginning);
  CHECK(stream.readBlock(9 * 1024 * 1024).isEmpty());
  CHECK(stream.missing().front().second > 8 * 1024 * 1024);
}

TEST_CASE("sparse WAV produces the same tags as the file after fetching holes", "[remote][taglib]") {
  yxtest::TempDir dir;
  const auto file = dir.path / "track.wav";
  yxtest::TagFields fields;
  fields.title = "Sparse title";
  REQUIRE(yxtest::writeTaggedWav(file, fields));
  std::ifstream input(file, std::ios::binary);
  const std::string bytes{std::istreambuf_iterator<char>(input), {}};
  REQUIRE(bytes.size() > 1024);
  constexpr size_t span = 512;
  const auto size = static_cast<int64_t>(bytes.size());
  // 块的偏移量是带符号的 TagLib::offset_t。size - span 是无符号数，直接写进 {…}
  // 会被 Apple 的 clang 判成窄化而编不过（-Wc++11-narrowing），GCC 只给警告，
  // 所以先在带符号的一侧算出来。
  const auto tail = size - static_cast<int64_t>(span);
  std::vector<yinxia::meta::SparseStream::Chunk> chunks{
    {0, bytes.substr(0, span)}, {tail, bytes.substr(size - span)}};
  {
    yinxia::meta::SparseStream stream("track.wav", size, chunks);
    TagLib::FileRef reference(&stream);
    REQUIRE_FALSE(stream.missing().empty());
    for (const auto [offset, count] : stream.missing())
      chunks.push_back({offset, bytes.substr(offset, count)});
  }
  yinxia::meta::SparseStream filled("track.wav", size, std::move(chunks));
  TagLib::FileRef reference(&filled);
  const auto complete = yinxia::meta::tagsFromFileRef(reference);
  REQUIRE(complete);
  CHECK(complete->title == fields.title);
}
#endif
