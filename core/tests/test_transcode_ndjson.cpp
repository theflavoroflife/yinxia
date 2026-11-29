// NDJSON 事件输出（docs/transcode.md §3）。
//
// 这一层的契约里有两条是"必须成立"而不是"最好成立"的：每行都是合法 JSON、
// summary 必发且只发一次。用例主要盯这两条，顺带钉住字段名——消费者是
// Dart 侧的解析代码，字段名改了那边会静默拿到 null。
#include <catch2/catch_test_macros.hpp>

#include <sstream>
#include <string>
#include <vector>

#include "transcode/ndjson_writer.h"
#include "transcode/options.h"
#include "util/json.h"

using namespace yinxia::transcode;
using yinxia::Json;

namespace {

/// 把输出按行解析成 JSON。任何一行解析失败就直接让用例失败——
/// transcode.md §3 说了"不出现非 JSON 行"。
std::vector<Json> lines(const std::string& text) {
  std::vector<Json> out;
  std::istringstream in(text);
  std::string line;
  while (std::getline(in, line)) {
    INFO("这一行不是合法 JSON: " << line);
    REQUIRE_NOTHROW(out.push_back(Json::parse(line)));
  }
  return out;
}

Options optionsFor(std::vector<std::string> args) {
  auto r = parseArgs(args);
  REQUIRE(r.error.empty());
  return r.options;
}

} // namespace

TEST_CASE("every event is one json object on its own line", "[transcode][ndjson]") {
  std::ostringstream out;
  {
    NdjsonWriter w(out);
    w.job(optionsFor({"-f", "mp3", "a.flac"}), 3, "D:/Music_mp3");
    w.progress(1, 3, "Artist/Album/01.flac");
    w.done("Artist/Album/01.flac", "Artist/Album/01.mp3", 9876543, 1420);
    w.skip("b.flac", "target_exists");
    w.error("c.flac", ErrorCode::DecodeFailed, "ffmpeg: Invalid data found");
    w.summary(Summary{1, 1, 1, 3, 184300});
  }

  auto events = lines(out.str());
  REQUIRE(events.size() == 6);
  CHECK(events[0]["type"] == "job");
  CHECK(events[1]["type"] == "progress");
  CHECK(events[2]["type"] == "done");
  CHECK(events[3]["type"] == "skip");
  CHECK(events[4]["type"] == "error");
  CHECK(events[5]["type"] == "summary");
}

TEST_CASE("the job event echoes the resolved parameters", "[transcode][ndjson]") {
  std::ostringstream out;
  {
    NdjsonWriter w(out);
    w.job(optionsFor({"--preset", "compat", "a.flac"}), 120, "D:\\Music_mp3");
    w.summary(Summary{});
  }

  auto events = lines(out.str());
  CHECK(events[0]["total"] == 120);
  // 反斜杠要被 JSON 转义，解析回来还得是原来那个路径。
  CHECK(events[0]["out"] == "D:\\Music_mp3");
  // 回显的是**展开后**的值，不是用户写的 --preset compat。
  CHECK(events[0]["format"] == "mp3");
  CHECK(events[0]["quality"] == "320k");
  CHECK(events[0]["preset"] == "compat");
}

TEST_CASE("the job event omits preset when none was used", "[transcode][ndjson]") {
  // 省掉这个键，消费者就不用区分 null 和 "standard"。
  std::ostringstream out;
  {
    NdjsonWriter w(out);
    w.job(optionsFor({"a.flac"}), 1, "out");
    w.summary(Summary{});
  }
  CHECK_FALSE(lines(out.str())[0].contains("preset"));
}

TEST_CASE("event fields use the documented names", "[transcode][ndjson]") {
  std::ostringstream out;
  {
    NdjsonWriter w(out);
    w.progress(37, 120, "Artist/Album/01.flac");
    w.done("Artist/Album/01.flac", "Artist/Album/01.mp3", 9876543, 1420);
    w.skip("b.flac", "target_exists");
    w.error("c.flac", ErrorCode::DrmProtected, "加密容器");
    w.summary(Summary{118, 1, 1, 120, 184300});
  }
  auto e = lines(out.str());

  CHECK(e[0]["done"] == 37);
  CHECK(e[0]["total"] == 120);
  CHECK(e[0]["file"] == "Artist/Album/01.flac");

  CHECK(e[1]["out"] == "Artist/Album/01.mp3");
  CHECK(e[1]["bytes"] == 9876543);
  CHECK(e[1]["ms"] == 1420);

  CHECK(e[2]["reason"] == "target_exists");

  CHECK(e[3]["code"] == "drm_protected");
  CHECK(e[3]["message"] == "加密容器"); // UTF-8 原样往返

  // summary 用的是 elapsed_ms（下划线），和别处的驼峰不一样——
  // transcode.md §3 的示例就是这么写的，改成驼峰会悄悄破坏消费者。
  CHECK(e[4]["done"] == 118);
  CHECK(e[4]["skipped"] == 1);
  CHECK(e[4]["failed"] == 1);
  CHECK(e[4]["total"] == 120);
  CHECK(e[4]["elapsed_ms"] == 184300);
}

TEST_CASE("all error codes serialize to the documented strings", "[transcode][ndjson]") {
  // 这是个闭集合，UI 会按它分支。
  CHECK(std::string(errorCodeName(ErrorCode::DecodeFailed)) == "decode_failed");
  CHECK(std::string(errorCodeName(ErrorCode::UnsupportedFormat)) == "unsupported_format");
  CHECK(std::string(errorCodeName(ErrorCode::WriteFailed)) == "write_failed");
  CHECK(std::string(errorCodeName(ErrorCode::TooLarge)) == "too_large");
  CHECK(std::string(errorCodeName(ErrorCode::DrmProtected)) == "drm_protected");
  CHECK(std::string(errorCodeName(ErrorCode::Internal)) == "internal");
}

TEST_CASE("summary is written exactly once", "[transcode][ndjson]") {
  std::ostringstream out;
  {
    NdjsonWriter w(out);
    w.summary(Summary{5, 0, 0, 5, 100});
    w.summary(Summary{999, 0, 0, 999, 100}); // 第二次应当被忽略
  }
  auto events = lines(out.str());
  REQUIRE(events.size() == 1);
  CHECK(events[0]["done"] == 5);
}

TEST_CASE("summary is written even when nobody called it", "[transcode][ndjson]") {
  // 提前 return 或者抛异常的路径上，消费者还在等那一行；读不到 summary 的
  // UI 会把进度条永远停在那儿。
  std::ostringstream out;
  {
    NdjsonWriter w(out);
    w.progress(1, 2, "a.flac");
    CHECK_FALSE(w.summaryWritten());
  }
  auto events = lines(out.str());
  REQUIRE(events.size() == 2);
  CHECK(events[1]["type"] == "summary");
  CHECK(events[1]["done"] == 0);
}

TEST_CASE("paths with quotes and newlines stay parseable", "[transcode][ndjson]") {
  // 文件名里真的可能有引号（Linux 上换行也合法）。拼字符串的实现会在这里
  // 产出非 JSON 行，而消费者是逐行解析的——一行坏掉就全断了。
  std::ostringstream out;
  {
    NdjsonWriter w(out);
    w.skip("a \"quoted\" name.flac", "target_exists");
    w.error("line\nbreak.flac", ErrorCode::Internal, "tab\there");
    w.summary(Summary{});
  }
  auto events = lines(out.str());
  REQUIRE(events.size() == 3);
  CHECK(events[0]["file"] == "a \"quoted\" name.flac");
  CHECK(events[1]["file"] == "line\nbreak.flac");
  CHECK(events[1]["message"] == "tab\there");
}
