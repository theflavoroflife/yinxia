// meta/lyrics（LRC 解析 + sidecar/内嵌查找）、encoding_fix 的 decodeTextBytes，
// 以及 FFI `lyrics.get` 的端到端测试。
#include <catch2/catch_test_macros.hpp>

#include <chrono>
#include <filesystem>
#include <string>
#include <thread>

#include "audio_fixture.h"
#include "ffi_test_util.h"
#include "image_fixture.h"
#include "meta/encoding_fix.h"
#include "meta/lyrics.h"

namespace fs = std::filesystem;
using nlohmann::json;
using yinxia::meta::decodeTextBytes;
using yinxia::meta::loadLyrics;
using yinxia::meta::parseLrc;
using yxtest::Ctx;
using yxtest::data;
using yxtest::errorCode;
using yxtest::openCtx;
using yxtest::TempDir;

namespace {

int64_t timeOf(const yinxia::meta::Lyrics& l, size_t i) { return l.lines.at(i).timeMs.value(); }
const std::string& textOf(const yinxia::meta::Lyrics& l, size_t i) { return l.lines.at(i).text; }

void waitForScanDone(yx_ctx* ctx, int timeoutMs = 10000) {
  using namespace std::chrono;
  auto deadline = steady_clock::now() + milliseconds(timeoutMs);
  while (steady_clock::now() < deadline) {
    if (!data(ctx, "library.scan.status")["running"].get<bool>()) return;
    std::this_thread::sleep_for(milliseconds(5));
  }
  FAIL("scan did not finish within the timeout");
}

} // namespace

TEST_CASE("parseLrc reads timestamps in every fraction width", "[lyrics]") {
  auto l = parseLrc("[00:01]a\n[00:02.5]b\n[00:03.25]c\n[00:04.125]d\n[01:05:50]e\n[100:00.00]f");
  REQUIRE(l.synced);
  REQUIRE(l.lines.size() == 6);
  CHECK(timeOf(l, 0) == 1000);
  CHECK(timeOf(l, 1) == 2500);
  CHECK(timeOf(l, 2) == 3250);
  CHECK(timeOf(l, 3) == 4125);
  CHECK(timeOf(l, 4) == 65500);
  CHECK(timeOf(l, 5) == 6000000);
  CHECK(textOf(l, 0) == "a");
  CHECK(textOf(l, 5) == "f");
}

TEST_CASE("parseLrc expands multiple timestamps and sorts by time", "[lyrics]") {
  auto l = parseLrc("[00:30.00]verse\n[00:10.00][00:50.00]chorus\r\n");
  REQUIRE(l.lines.size() == 3);
  CHECK(timeOf(l, 0) == 10000);
  CHECK(textOf(l, 0) == "chorus");
  CHECK(timeOf(l, 1) == 30000);
  CHECK(textOf(l, 1) == "verse");
  CHECK(timeOf(l, 2) == 50000);
  CHECK(textOf(l, 2) == "chorus");
}

TEST_CASE("parseLrc keeps original/translation order at the same time", "[lyrics]") {
  auto l = parseLrc("[00:02.00]second\n[00:01.00]hello\n[00:01.00]你好\n");
  REQUIRE(l.lines.size() == 3);
  CHECK(textOf(l, 0) == "hello");
  CHECK(textOf(l, 1) == "你好");
  CHECK(textOf(l, 2) == "second");
}

TEST_CASE("parseLrc drops ID tags and applies offset", "[lyrics]") {
  auto l = parseLrc("[ti:Song]\n[ar:Someone]\n[offset:+500]\n[length:03:00]\n"
                    "[00:00.20]first\n[00:02.00]second\n");
  REQUIRE(l.synced);
  REQUIRE(l.lines.size() == 2);
  // 正 offset 让歌词提前；不会被推到负数。
  CHECK(timeOf(l, 0) == 0);
  CHECK(timeOf(l, 1) == 1500);

  auto later = parseLrc("[offset:-250]\n[00:01.00]x");
  CHECK(timeOf(later, 0) == 1250);

  auto bogus = parseLrc("[offset:abc]\n[00:01.00]x");
  CHECK(timeOf(bogus, 0) == 1000);
}

TEST_CASE("parseLrc keeps bracketed text after a timestamp", "[lyrics]") {
  auto l = parseLrc("[00:10.00][合唱]啦啦啦\n[00:11.00]  spaced  ");
  REQUIRE(l.lines.size() == 2);
  CHECK(textOf(l, 0) == "[合唱]啦啦啦");
  CHECK(textOf(l, 1) == "spaced");
}

TEST_CASE("parseLrc strips enhanced word timestamps", "[lyrics]") {
  auto l = parseLrc("[00:01.00]<00:01.00>Hel<00:01.50>lo <00:02.00>world <not a time>");
  REQUIRE(l.lines.size() == 1);
  CHECK(textOf(l, 0) == "Hello world <not a time>");
}

TEST_CASE("parseLrc keeps empty synced lines as interludes", "[lyrics]") {
  auto l = parseLrc("[00:01.00]a\n[00:05.00]\n[00:09.00]b");
  REQUIRE(l.lines.size() == 3);
  CHECK(textOf(l, 1).empty());
  CHECK(timeOf(l, 1) == 5000);
}

TEST_CASE("parseLrc rejects malformed timestamps", "[lyrics]") {
  // 不合法的时间戳整行当纯文本；没有一行同步就是纯文本歌词。
  auto l = parseLrc("[00:12.00abc]x\n[0012]y\n[:12]z");
  CHECK_FALSE(l.synced);
  REQUIRE(l.lines.size() == 3);
  CHECK(textOf(l, 0) == "[00:12.00abc]x");
  CHECK_FALSE(l.lines[0].timeMs.has_value());
}

TEST_CASE("parseLrc treats untimed text as plain lyrics", "[lyrics]") {
  auto l = parseLrc("\n\n  first line\r\n\nsecond line\n\n\n");
  CHECK_FALSE(l.synced);
  REQUIRE(l.lines.size() == 3);
  CHECK(textOf(l, 0) == "first line");
  CHECK(textOf(l, 1).empty()); // 段落之间的空行留着
  CHECK(textOf(l, 2) == "second line");
}

TEST_CASE("parseLrc drops untimed lines once anything is synced", "[lyrics]") {
  auto l = parseLrc("Some header\n[00:01.00]a\n");
  REQUIRE(l.synced);
  REQUIRE(l.lines.size() == 1);
  CHECK(textOf(l, 0) == "a");
}

TEST_CASE("parseLrc returns nothing for empty or tag-only input", "[lyrics]") {
  CHECK(parseLrc("").lines.empty());
  CHECK(parseLrc("\n  \n").lines.empty());
  auto tags = parseLrc("[ti:x]\n[ar:y]\n");
  CHECK(tags.lines.empty());
  CHECK_FALSE(tags.synced);
}

TEST_CASE("decodeTextBytes handles BOMs, UTF-8 and GBK", "[lyrics][encoding]") {
  CHECK(decodeTextBytes("plain") == "plain");
  CHECK(decodeTextBytes("") == "");
  CHECK(decodeTextBytes("\xEF\xBB\xBF" "abc") == "abc");
  CHECK(decodeTextBytes("中文") == "中文");

  // UTF-16LE / BE，含一个代理对（U+1F600）。
  CHECK(decodeTextBytes(std::string("\xFF\xFE" "a\0\x2D\x4E", 6)) == "a中");
  CHECK(decodeTextBytes(std::string("\xFE\xFF\0a\x4E\x2D", 6)) == "a中");
  CHECK(decodeTextBytes(std::string("\xFF\xFE\x3D\xD8\x00\xDE", 6)) == "\xF0\x9F\x98\x80");
  // 孤立的代理项替换成 U+FFFD，奇数尾字节丢掉。
  CHECK(decodeTextBytes(std::string("\xFF\xFE\x3D\xD8" "a\0x", 7)) == "\xEF\xBF\xBD" "a");

  // GBK 的「你好」。
  CHECK(decodeTextBytes("\xC4\xE3\xBA\xC3") == "你好");
  // 坏字节替换而不是整段丢掉。
  CHECK(decodeTextBytes("abc\xFF") == "abc\xEF\xBF\xBD");
  CHECK(decodeTextBytes("\xC4\xE3\x81\x30\x81\x30x") == "你\xEF\xBF\xBDx");
}

TEST_CASE("loadLyrics prefers the sidecar .lrc", "[lyrics]") {
  TempDir dir;
  const auto audio = dir.path / "Song.wav";
  yxtest::writeWav(audio);
  CHECK_FALSE(loadLyrics(audio).has_value());

  // GBK 编码的 sidecar 也能读。
  yxtest::writeBytes(dir.path / "Song.lrc", "[00:01.00]\xC4\xE3\xBA\xC3\n");
  auto loaded = loadLyrics(audio);
  REQUIRE(loaded.has_value());
  CHECK(loaded->source == "sidecar");
  REQUIRE(loaded->lyrics.lines.size() == 1);
  CHECK(loaded->lyrics.lines[0].text == "你好");
}

TEST_CASE("loadLyrics ignores an empty or oversized sidecar", "[lyrics]") {
  TempDir dir;
  const auto audio = dir.path / "Song.wav";
  yxtest::writeWav(audio);

  yxtest::writeBytes(dir.path / "Song.lrc", "[ti:only tags]\n");
  CHECK_FALSE(loadLyrics(audio).has_value());

  std::string big = "[00:01.00]x\n";
  big.resize(yinxia::meta::kMaxLyricsFileBytes + 1, ' ');
  yxtest::writeBytes(dir.path / "Song.lrc", big);
  CHECK_FALSE(loadLyrics(audio).has_value());
}

#ifndef YINXIA_NO_TAGLIB

TEST_CASE("loadLyrics falls back to embedded lyrics", "[lyrics]") {
  TempDir dir;
  const auto audio = dir.path / "Song.wav";
  yxtest::TagFields fields;
  fields.title = "Song";
  fields.lyrics = "Line one\nLine two";
  REQUIRE(yxtest::writeTaggedWav(audio, fields));

  auto loaded = loadLyrics(audio);
  REQUIRE(loaded.has_value());
  CHECK(loaded->source == "embedded");
  CHECK_FALSE(loaded->lyrics.synced);
  REQUIRE(loaded->lyrics.lines.size() == 2);
  CHECK(loaded->lyrics.lines[1].text == "Line two");

  // sidecar 一出现就盖过内嵌的。
  yxtest::writeBytes(dir.path / "Song.lrc", "[00:01.00]from lrc");
  loaded = loadLyrics(audio);
  REQUIRE(loaded.has_value());
  CHECK(loaded->source == "sidecar");
}

TEST_CASE("loadLyrics parses embedded LRC text as synced", "[lyrics]") {
  TempDir dir;
  const auto audio = dir.path / "Song.wav";
  yxtest::TagFields fields;
  fields.lyrics = "[00:01.00]one\n[00:02.00]two";
  REQUIRE(yxtest::writeTaggedWav(audio, fields));

  auto loaded = loadLyrics(audio);
  REQUIRE(loaded.has_value());
  CHECK(loaded->lyrics.synced);
  REQUIRE(loaded->lyrics.lines.size() == 2);
  CHECK(loaded->lyrics.lines[1].timeMs == 2000);
}

#endif

TEST_CASE("lyrics.get validates trackId", "[ffi][lyrics]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "lyrics.get", "{}") == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "lyrics.get", json{{"trackId", "nope"}}.dump()) == "not_found");
}

TEST_CASE("lyrics.get returns null source when the file has none", "[ffi][lyrics]") {
  TempDir dir;
  // 库里有、磁盘上没有的曲目（root 指向不存在的 /m1）。
  auto ids = yxtest::seedTracks(dir, {"Ghost"});
  Ctx ctx;
  openCtx(ctx, dir);

  auto got = data(ctx.ptr, "lyrics.get", json{{"trackId", ids[0]}}.dump());
  CHECK(got["source"].is_null());
  CHECK(got["synced"] == false);
  CHECK(got["lines"].empty());
}

TEST_CASE("lyrics.get reads the sidecar of a scanned track", "[ffi][lyrics]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  const auto music = dir.path / "music";
  yxtest::writeWav(music / "01 - Alpha.wav");
  yxtest::writeBytes(music / "01 - Alpha.lrc", "[ar:x]\n[00:01.50]hello\n[00:03.00]world\n");
  data(ctx.ptr, "library.addRoot", json{{"path", music.string()}}.dump());
  data(ctx.ptr, "library.scan.start");
  waitForScanDone(ctx.ptr);

  auto items = data(ctx.ptr, "library.tracks.query")["items"];
  REQUIRE(items.size() == 1);
  const auto id = items[0]["id"].get<std::string>();

  auto got = data(ctx.ptr, "lyrics.get", json{{"trackId", id}}.dump());
  CHECK(got["source"] == "sidecar");
  CHECK(got["synced"] == true);
  REQUIRE(got["lines"].size() == 2);
  CHECK(got["lines"][0]["timeMs"] == 1500);
  CHECK(got["lines"][0]["text"] == "hello");
  CHECK(got["lines"][1]["text"] == "world");

  // 不缓存：改了 .lrc 立刻生效。
  yxtest::writeBytes(music / "01 - Alpha.lrc", "just text");
  got = data(ctx.ptr, "lyrics.get", json{{"trackId", id}}.dump());
  CHECK(got["synced"] == false);
  REQUIRE(got["lines"].size() == 1);
  CHECK(got["lines"][0]["timeMs"].is_null());
}
