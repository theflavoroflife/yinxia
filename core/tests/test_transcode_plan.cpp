// 输入展开与输出路径推导（docs/transcode.md §2.1、§5）。
//
// 这一层的错误最难发现：用户看到的是"转完了"，但文件去了别的地方、或者
// 两首同名的歌只剩一首。所以重名、已存在、输出==输入这几条都单独钉住。
#include <catch2/catch_test_macros.hpp>

#include <atomic>
#include <filesystem>
#include <fstream>
#include <string>

#include "transcode/plan.h"

using namespace yinxia::transcode;
namespace fs = std::filesystem;

namespace {

struct TempDir {
  fs::path path;
  TempDir() {
    static std::atomic<int> counter{0};
    path = fs::temp_directory_path() /
           ("yinxia-plan-" + std::to_string(counter.fetch_add(1)) + "-" +
            std::to_string(reinterpret_cast<uintptr_t>(this)));
    fs::remove_all(path);
    fs::create_directories(path);
  }
  TempDir(const TempDir&) = delete;
  TempDir& operator=(const TempDir&) = delete;
  ~TempDir() {
    std::error_code ec;
    fs::remove_all(path, ec);
  }
};

void touch(const fs::path& p, const char* content = "x") {
  fs::create_directories(p.parent_path());
  std::ofstream(p, std::ios::binary) << content;
}

Options optionsFor(std::vector<std::string> args) {
  auto r = parseArgs(args);
  REQUIRE(r.error.empty());
  return r.options;
}

SourceInfo flacSource() {
  SourceInfo s;
  s.codec = "flac";
  s.sampleRate = 44100;
  s.bitsPerSample = 16;
  return s;
}

SourceInfo mp3Source() {
  SourceInfo s;
  s.codec = "mp3";
  s.sampleRate = 44100;
  s.lossy = true;
  return s;
}

} // namespace

TEST_CASE("audio extensions are recognised case insensitively", "[transcode][plan]") {
  CHECK(isAudioExtension(".flac"));
  CHECK(isAudioExtension(".FLAC"));
  CHECK(isAudioExtension(".m4a"));
  CHECK_FALSE(isAudioExtension(".txt"));
  CHECK_FALSE(isAudioExtension(".jpg"));
  CHECK_FALSE(isAudioExtension(""));
}

TEST_CASE("the qmc family is recognised as drm", "[transcode][plan]") {
  // `.qmc*` 是一整族（qmc0 / qmc3 / qmcflac …），按前缀认才不会漏。
  CHECK(isDrmExtension(".mflac"));
  CHECK(isDrmExtension(".mgg"));
  CHECK(isDrmExtension(".qmc0"));
  CHECK(isDrmExtension(".qmcflac"));
  CHECK(isDrmExtension(".QMC3"));
  CHECK_FALSE(isDrmExtension(".flac"));
}

TEST_CASE("the default output dir sits next to the input dir", "[transcode][plan]") {
  // §2.1：`<输入目录同级>/<目录名>_<format>`。
  TempDir t;
  fs::create_directories(t.path / "Album");
  auto out = defaultOutDir({(t.path / "Album").string()}, Format::Mp3);
  CHECK(out == t.path / "Album_mp3");
}

TEST_CASE("a file input uses its parent directory name", "[transcode][plan]") {
  TempDir t;
  touch(t.path / "Album" / "01.flac");
  auto out = defaultOutDir({(t.path / "Album" / "01.flac").string()}, Format::Flac);
  CHECK(out == t.path / "Album_flac");
}

TEST_CASE("a trailing separator does not produce an empty name", "[transcode][plan]") {
  // `D:\Music\Album\` 的 filename() 是空的，不处理的话拼出来是 `Album/_flac`。
  TempDir t;
  fs::create_directories(t.path / "Album");
  auto out = defaultOutDir({(t.path / "Album").string() + "/"}, Format::Flac);
  CHECK(out == t.path / "Album_flac");
}

TEST_CASE("collecting a directory recurses and filters", "[transcode][plan]") {
  TempDir t;
  touch(t.path / "01.flac");
  touch(t.path / "Disc 2" / "02.flac");
  touch(t.path / "cover.jpg");  // 不是音频
  touch(t.path / "notes.txt");

  auto r = collectInputs({t.path.string()});
  REQUIRE(r.error.empty());
  REQUIRE(r.entries.size() == 2);
  // 相对路径用 `/`，NDJSON 里不必再转义反斜杠。
  CHECK(r.entries[0].relative == "01.flac");
  CHECK(r.entries[1].relative == "Disc 2/02.flac");
}

TEST_CASE("drm files are collected rather than filtered out", "[transcode][plan]") {
  // 悄悄过滤掉只会让人以为"这些歌不知道哪儿去了"。用户需要看到那条 error。
  TempDir t;
  touch(t.path / "locked.mflac");
  auto r = collectInputs({t.path.string()});
  REQUIRE(r.error.empty());
  REQUIRE(r.entries.size() == 1);
}

TEST_CASE("a named file is taken even with an unusual extension", "[transcode][plan]") {
  // 用户点名要转的文件就该转；扩展名过滤只在目录递归时有意义。
  TempDir t;
  touch(t.path / "weird.xyz");
  auto r = collectInputs({(t.path / "weird.xyz").string()});
  REQUIRE(r.error.empty());
  CHECK(r.entries.size() == 1);
}

TEST_CASE("a missing input path is reported", "[transcode][plan]") {
  // §2.3 的退出码 3，和"某个文件转换失败"（退出码 1）是两回事。
  auto r = collectInputs({"Z:/definitely/not/here"});
  CHECK_FALSE(r.error.empty());
  CHECK(r.entries.empty());
}

TEST_CASE("the collected order is stable", "[transcode][plan]") {
  // 中断后重跑时进度条的推进方式得一致，否则"已完成 37/120"没有意义。
  TempDir t;
  touch(t.path / "c.flac");
  touch(t.path / "a.flac");
  touch(t.path / "b.flac");
  auto first = collectInputs({t.path.string()});
  auto second = collectInputs({t.path.string()});
  REQUIRE(first.entries.size() == 3);
  for (size_t i = 0; i < first.entries.size(); ++i) {
    CHECK(first.entries[i].path == second.entries[i].path);
  }
  CHECK(first.entries[0].relative == "a.flac");
}

TEST_CASE("flat output keeps only the file name", "[transcode][plan]") {
  TempDir t;
  NameRegistry names;
  InputEntry e{t.path / "Disc 1" / "01.flac", "Disc 1/01.flac"};
  auto plan = planItem(optionsFor({"-f", "mp3", "x"}), t.path / "out", e, flacSource(), names);
  CHECK(plan.action == ItemAction::Encode);
  CHECK(plan.output == t.path / "out" / "01.mp3");
  CHECK(plan.outputRelative == "01.mp3");
}

TEST_CASE("a flat name collision gets a numbered suffix", "[transcode][plan]") {
  // §5：「冲突时自动加 ` (2)` 后缀」。不加的话两张碟的 01.flac 只剩一首，
  // 而 summary 还会说"全部成功"。
  TempDir t;
  NameRegistry names;
  auto o = optionsFor({"-f", "mp3", "x"});
  auto a = planItem(o, t.path / "out", {t.path / "D1" / "01.flac", "D1/01.flac"}, flacSource(),
                    names);
  auto b = planItem(o, t.path / "out", {t.path / "D2" / "01.flac", "D2/01.flac"}, flacSource(),
                    names);
  auto c = planItem(o, t.path / "out", {t.path / "D3" / "01.flac", "D3/01.flac"}, flacSource(),
                    names);
  CHECK(a.output.filename() == "01.mp3");
  CHECK(b.output.filename() == "01 (2).mp3");
  CHECK(c.output.filename() == "01 (3).mp3");
}

TEST_CASE("the registry does not renumber on a rerun", "[transcode][plan]") {
  // 磁盘上已存在的文件不归 NameRegistry 管——混在一起的话，`--overwrite`
  // 重跑会把每个文件都写成 ` (2)`，一次翻一倍。
  TempDir t;
  touch(t.path / "out" / "01.mp3");
  NameRegistry names;
  auto plan = planItem(optionsFor({"-f", "mp3", "--overwrite", "x"}), t.path / "out",
                       {t.path / "01.flac", "01.flac"}, flacSource(), names);
  CHECK(plan.output.filename() == "01.mp3");
  CHECK(plan.action == ItemAction::Encode);
}

TEST_CASE("artist-album builds two levels of directories", "[transcode][plan]") {
  TempDir t;
  NameRegistry names;
  auto src = flacSource();
  src.artist = "林海";
  src.album = "琵琶相";
  auto plan = planItem(optionsFor({"--structure", "artist-album", "x"}), t.path / "out",
                       {t.path / "01.flac", "01.flac"}, src, names);
  CHECK(plan.output == t.path / "out" / "林海" / "琵琶相" / "01.flac");
  CHECK(plan.outputRelative == "林海/琵琶相/01.flac");
}

TEST_CASE("missing tags fall back to a placeholder directory", "[transcode][plan]") {
  // 缺标签不该让文件失败——丢进"未知"目录，用户一眼能看出哪些要补标签。
  TempDir t;
  NameRegistry names;
  auto plan = planItem(optionsFor({"--structure", "artist-album", "x"}), t.path / "out",
                       {t.path / "01.flac", "01.flac"}, flacSource(), names);
  CHECK(plan.outputRelative == "未知艺术家/未知专辑/01.flac");
}

TEST_CASE("tag text is sanitized into a legal file name", "[transcode][plan]") {
  // `AC/DC` 会凭空多出一层目录；结尾的点在 Windows 上能创建却打不开。
  CHECK(sanitizeComponent("AC/DC") == "AC_DC");
  CHECK(sanitizeComponent("a:b*c?") == "a_b_c_");
  CHECK(sanitizeComponent("trailing.") == "trailing");
  CHECK(sanitizeComponent("  spaced  ") == "spaced");
  CHECK(sanitizeComponent("") == "_");
  CHECK(sanitizeComponent("...") == "_");
  // 中文不动。
  CHECK(sanitizeComponent("林海") == "林海");
}

TEST_CASE("an existing target is skipped by default", "[transcode][plan]") {
  // §5「目标已存在默认跳过，可安全中断后重跑」。
  TempDir t;
  touch(t.path / "out" / "01.mp3");
  NameRegistry names;
  auto plan = planItem(optionsFor({"-f", "mp3", "x"}), t.path / "out",
                       {t.path / "01.flac", "01.flac"}, flacSource(), names);
  CHECK(plan.action == ItemAction::Skip);
  CHECK(plan.skipReason == "target_exists");
}

TEST_CASE("overwrite goes ahead anyway", "[transcode][plan]") {
  TempDir t;
  touch(t.path / "out" / "01.mp3");
  NameRegistry names;
  auto plan = planItem(optionsFor({"-f", "mp3", "--overwrite", "x"}), t.path / "out",
                       {t.path / "01.flac", "01.flac"}, flacSource(), names);
  CHECK(plan.action == ItemAction::Encode);
}

TEST_CASE("writing onto the source file is refused", "[transcode][plan]") {
  // `-o` 指回源目录时，覆盖等于毁掉源文件。
  TempDir t;
  touch(t.path / "01.flac");
  NameRegistry names;
  auto plan = planItem(optionsFor({"--overwrite", "x"}), t.path, {t.path / "01.flac", "01.flac"},
                       flacSource(), names);
  CHECK(plan.action == ItemAction::Skip);
  CHECK(plan.skipReason == "same_file");
}

TEST_CASE("writing onto another input of the same batch is refused", "[transcode][plan]") {
  // a.flac → a.mp3 落在源目录里，而 a.mp3 本身也是这一批的输入：--overwrite
  // 下照写的话，那个源文件就没了。
  TempDir t;
  touch(t.path / "a.flac");
  touch(t.path / "a.mp3", "original");
  auto collected = collectInputs({t.path.string()});
  REQUIRE(collected.entries.size() == 2);

  NameRegistry names;
  for (const auto& e : collected.entries) names.reserveInput(e.path);
  const auto opts = optionsFor({"-f", "mp3", "--overwrite", "x"});
  const auto& flac = collected.entries[0];
  REQUIRE(flac.relative == "a.flac");
  auto plan = planItem(opts, t.path, flac, flacSource(), names);
  CHECK(plan.action == ItemAction::Skip);
  CHECK(plan.skipReason == "same_file");

  // 没登记过输入的那一批照旧放行——这条规则只认"这批的输入"。
  NameRegistry fresh;
  auto elsewhere = planItem(opts, t.path / "out", flac, flacSource(), fresh);
  CHECK(elsewhere.action == ItemAction::Encode);
}

TEST_CASE("a lossy source is copied instead of wrapped in flac", "[transcode][plan]") {
  // §1：「源本身是有损格式时，不默认转 FLAC」。输出保留原扩展名。
  TempDir t;
  NameRegistry names;
  auto plan = planItem(optionsFor({"x"}), t.path / "out", {t.path / "01.mp3", "01.mp3"},
                       mp3Source(), names);
  CHECK(plan.action == ItemAction::Copy);
  CHECK(plan.skipReason == "lossy_source");
  CHECK(plan.output.extension() == ".mp3");
}

TEST_CASE("an explicit lossy target still transcodes a lossy source",
          "[transcode][plan]") {
  // 写了 `-f mp3` 就是要统一成 mp3，哪怕源已经是别的有损格式。
  TempDir t;
  NameRegistry names;
  auto plan = planItem(optionsFor({"-f", "mp3", "x"}), t.path / "out", {t.path / "01.m4a", "01.m4a"},
                       mp3Source(), names);
  CHECK(plan.action == ItemAction::Encode);
  CHECK(plan.output.extension() == ".mp3");
}

TEST_CASE("an identical flac is copied not re-encoded", "[transcode][plan]") {
  // §5「已是目标格式且参数一致时直接复制，不重编码」。
  TempDir t;
  NameRegistry names;
  auto plan = planItem(optionsFor({"x"}), t.path / "out", {t.path / "01.flac", "01.flac"},
                       flacSource(), names);
  CHECK(plan.action == ItemAction::Copy);
  CHECK(plan.skipReason == "same_format");
}

TEST_CASE("a drm container fails without being opened", "[transcode][plan]") {
  TempDir t;
  NameRegistry names;
  auto plan = planItem(optionsFor({"x"}), t.path / "out", {t.path / "a.mflac", "a.mflac"},
                       std::nullopt, names);
  CHECK(plan.action == ItemAction::Fail);
  CHECK(plan.errorCode == ErrorCode::DrmProtected);
  CHECK_FALSE(plan.errorMessage.empty());
}

TEST_CASE("a failed probe still produces an encode plan", "[transcode][plan]") {
  // 探测失败退回"保守地重新编码"，而不是跳过——跳过会让用户少文件。
  TempDir t;
  NameRegistry names;
  auto plan = planItem(optionsFor({"x"}), t.path / "out", {t.path / "01.flac", "01.flac"},
                       std::nullopt, names);
  CHECK(plan.action == ItemAction::Encode);
}

TEST_CASE("short paths are left alone", "[transcode][plan]") {
  CHECK(longPath(fs::path("a.flac")) == "a.flac");
}

#ifdef _WIN32
TEST_CASE("long absolute paths get the unc prefix", "[transcode][plan]") {
  // §5：Windows 下 >260 字符的路径要 `\\?\` 前缀，否则 CreateFile 直接失败。
  std::string deep = "D:\\";
  for (int i = 0; i < 20; ++i) deep += "aaaaaaaaaaaaaaaaaaaa\\";
  deep += "x.flac";
  auto result = longPath(fs::path(deep));
  CHECK(result.rfind("\\\\?\\D:\\", 0) == 0);
  // `\\?\` 之后内核不再规范化路径，正斜杠必须已经换掉。
  CHECK(result.find('/') == std::string::npos);
}
#endif
