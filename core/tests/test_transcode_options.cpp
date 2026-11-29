// yinxia-convert 参数解析（docs/transcode.md §2）。
//
// 这组用例盯的主要是**优先级与互斥**：默认值 ← 预设 ← 显式选项，以及几组
// 不该同时成立的组合。取值范围校验也在这里，因为错一个数字就会让整批文件
// 用错参数转一遍。
#include <catch2/catch_test_macros.hpp>

#include "transcode/options.h"

using namespace yinxia::transcode;

namespace {
Options parseOk(std::vector<std::string> args) {
  auto r = parseArgs(args);
  REQUIRE(r.error.empty());
  REQUIRE(r.action == ParseAction::Run);
  return r.options;
}

std::string parseErr(std::vector<std::string> args) {
  auto r = parseArgs(args);
  REQUIRE_FALSE(r.error.empty());
  return r.error;
}
} // namespace

TEST_CASE("defaults match the documented ones", "[transcode][options]") {
  auto o = parseOk({"a.wav"});
  CHECK(o.format == Format::Flac);
  CHECK(o.flacLevel == 8);
  CHECK(o.structure == Structure::Flat);
  CHECK(o.existing == ExistingPolicy::Skip);
  CHECK(o.jobs >= 1);
  CHECK_FALSE(o.dryRun);
  CHECK_FALSE(o.json);
  CHECK(o.outDir.empty()); // 空 = 留给 job_runner 从输入推导
  CHECK(o.inputs == std::vector<std::string>{"a.wav"});
}

TEST_CASE("the quality default follows the format", "[transcode][options]") {
  // transcode.md §2.1：mp3 默认 320k，aac 默认 256k。
  CHECK(parseOk({"-f", "mp3", "a.wav"}).quality == Quality::K320);
  CHECK(parseOk({"-f", "aac", "a.wav"}).quality == Quality::K256);
}

TEST_CASE("inputs and options can be interleaved", "[transcode][options]") {
  auto o = parseOk({"a.wav", "-f", "mp3", "b.flac", "--json", "c.wav"});
  CHECK(o.format == Format::Mp3);
  CHECK(o.json);
  CHECK(o.inputs == std::vector<std::string>{"a.wav", "b.flac", "c.wav"});
}

TEST_CASE("a double dash makes everything after it an input", "[transcode][options]") {
  // 给以 - 开头的文件名留的后门。
  auto o = parseOk({"--format", "mp3", "--", "--weird-name.wav", "-x.flac"});
  CHECK(o.inputs == std::vector<std::string>{"--weird-name.wav", "-x.flac"});
}

TEST_CASE("presets expand into the documented options", "[transcode][options]") {
  auto walkman = parseOk({"--preset", "walkman", "a.flac"});
  CHECK(walkman.format == Format::Flac);
  CHECK(walkman.bitDepth == 16);
  CHECK(walkman.structure == Structure::ArtistAlbum);
  CHECK(walkman.existing == ExistingPolicy::Overwrite);
  CHECK(walkman.preset == Preset::Walkman);

  auto compat = parseOk({"--preset", "compat", "a.flac"});
  CHECK(compat.format == Format::Mp3);
  CHECK(compat.quality == Quality::K320);
}

TEST_CASE("an explicit option beats the preset regardless of order",
          "[transcode][options]") {
  // transcode.md §2.2 的例子。两种书写顺序必须等价——边读边覆盖的实现
  // 会在其中一种顺序下让预设赢。
  auto after = parseOk({"--preset", "walkman", "--quality", "vbr0", "--format", "mp3", "a.flac"});
  auto before = parseOk({"--quality", "vbr0", "--format", "mp3", "--preset", "walkman", "a.flac"});
  CHECK(after.quality == Quality::Vbr0);
  CHECK(after.format == Format::Mp3);
  CHECK(before.quality == after.quality);
  CHECK(before.format == after.format);
  // 预设里没被覆盖的部分照常生效。
  CHECK(after.structure == Structure::ArtistAlbum);
  CHECK(before.structure == Structure::ArtistAlbum);
}

TEST_CASE("an explicit skip-existing beats the walkman overwrite", "[transcode][options]") {
  auto o = parseOk({"--preset", "walkman", "--skip-existing", "a.flac"});
  CHECK(o.existing == ExistingPolicy::Skip);
}

TEST_CASE("overwrite and skip-existing together is an error", "[transcode][options]") {
  // 自相矛盾的输入不猜。
  CHECK_FALSE(parseErr({"--overwrite", "--skip-existing", "a.flac"}).empty());
}

TEST_CASE("help and version are not errors", "[transcode][options]") {
  auto help = parseArgs(std::vector<std::string>{"--help"});
  CHECK(help.action == ParseAction::Help);
  CHECK(help.error.empty());

  auto version = parseArgs(std::vector<std::string>{"--version"});
  CHECK(version.action == ParseAction::Version);
  CHECK(version.error.empty());

  // --help 优先于一切：求助的人通常正是因为不知道怎么写才打的这一行，
  // 不该先因为前一个选项缺值挨一顿骂。
  auto mixed = parseArgs(std::vector<std::string>{"--format", "--help"});
  CHECK(mixed.action == ParseAction::Help);

  // 但 `--` 之后是文件名，不是请求帮助。
  auto escaped = parseArgs(std::vector<std::string>{"--", "--help"});
  CHECK(escaped.action == ParseAction::Run);
  CHECK(escaped.options.inputs == std::vector<std::string>{"--help"});
}

TEST_CASE("missing inputs is an error", "[transcode][options]") {
  CHECK_FALSE(parseErr({"--format", "mp3"}).empty());
}

TEST_CASE("an unknown option is an error rather than an input", "[transcode][options]") {
  // 把 --fromat 当成文件名收下，会在很久以后才表现为"文件不存在"。
  CHECK_FALSE(parseErr({"--fromat", "mp3", "a.wav"}).empty());
}

TEST_CASE("an option without its value is an error", "[transcode][options]") {
  CHECK_FALSE(parseErr({"a.wav", "--format"}).empty());
  CHECK_FALSE(parseErr({"a.wav", "-o"}).empty());
}

TEST_CASE("enum values outside the documented set are rejected", "[transcode][options]") {
  CHECK_FALSE(parseErr({"-f", "ogg", "a.wav"}).empty()); // ogg 只能做输入
  CHECK_FALSE(parseErr({"-q", "128k", "a.wav"}).empty());
  CHECK_FALSE(parseErr({"--structure", "nested", "a.wav"}).empty());
  CHECK_FALSE(parseErr({"--preset", "hifi", "a.wav"}).empty());
}

TEST_CASE("numeric options reject partially numeric input", "[transcode][options]") {
  // strtol 会把 "8abc" 读成 8。这里要的是整串都是数字。
  CHECK_FALSE(parseErr({"--flac-level", "8abc", "a.wav"}).empty());
  CHECK_FALSE(parseErr({"--jobs", "", "a.wav"}).empty());
}

TEST_CASE("numeric options are range checked", "[transcode][options]") {
  CHECK_FALSE(parseErr({"--flac-level", "9", "a.wav"}).empty());
  CHECK_FALSE(parseErr({"--flac-level", "-1", "a.wav"}).empty());
  CHECK_FALSE(parseErr({"--bit-depth", "32", "a.wav"}).empty());
  CHECK_FALSE(parseErr({"--sample-rate", "0", "a.wav"}).empty());
  CHECK_FALSE(parseErr({"--jobs", "0", "a.wav"}).empty());
  CHECK(parseOk({"--flac-level", "0", "a.wav"}).flacLevel == 0);
  CHECK(parseOk({"--bit-depth", "24", "a.wav"}).bitDepth == 24);
}

TEST_CASE("vbr0 is rejected for aac", "[transcode][options]") {
  // LAME 的 VBR 档在 aac 编码器上没有对应概念，默默当成 256k 会骗人。
  CHECK_FALSE(parseErr({"-f", "aac", "-q", "vbr0", "a.wav"}).empty());
  CHECK(parseOk({"-f", "mp3", "-q", "vbr0", "a.wav"}).quality == Quality::Vbr0);
}

TEST_CASE("the argv entry point skips the program name", "[transcode][options]") {
  const char* argv[] = {"yinxia-convert", "-f", "mp3", "a.wav"};
  auto r = parseArgs(4, argv);
  REQUIRE(r.error.empty());
  CHECK(r.options.format == Format::Mp3);
  CHECK(r.options.inputs == std::vector<std::string>{"a.wav"});
}

TEST_CASE("aac is packaged as m4a", "[transcode][options]") {
  // 裸 ADTS 流很多设备认不出来（transcode.md §1）。
  CHECK(std::string(extensionFor(Format::Aac)) == ".m4a");
  CHECK(std::string(extensionFor(Format::Flac)) == ".flac");
  CHECK(std::string(extensionFor(Format::Mp3)) == ".mp3");
}

TEST_CASE("lossy input formats are recognised case insensitively",
          "[transcode][options]") {
  CHECK(isLossyExtension(".mp3"));
  CHECK(isLossyExtension(".M4A"));
  CHECK(isLossyExtension(".opus"));
  CHECK_FALSE(isLossyExtension(".flac"));
  CHECK_FALSE(isLossyExtension(".wav"));
}

TEST_CASE("enum names round trip", "[transcode][options]") {
  // NDJSON 回显用的是这些名字，和解析期认的必须是同一组字符串，
  // 否则 `--json` 的输出喂不回给自己。
  for (auto f : {Format::Flac, Format::Mp3, Format::Aac}) {
    CHECK(parseFormat(formatName(f)) == f);
  }
  for (auto q : {Quality::K320, Quality::K256, Quality::K192, Quality::Vbr0}) {
    CHECK(parseQuality(qualityName(q)) == q);
  }
  for (auto s : {Structure::Flat, Structure::ArtistAlbum}) {
    CHECK(parseStructure(structureName(s)) == s);
  }
  for (auto p : {Preset::Standard, Preset::Walkman, Preset::Compat}) {
    CHECK(parsePreset(presetName(p)) == p);
  }
}
