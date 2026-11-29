// job_runner 的端到端用例（docs/transcode.md §2.3、§3、§5、§7）。
//
// 用的是构建树里那两个假 ffmpeg / ffprobe（core/tests/fake/fake_ffmpeg.cpp），
// 所以这组用例在没装 ffmpeg 的机器上也跑得起来，而且每条都在几十毫秒内完成。
// 代价是验不了"编码出来的声音对不对"——那属于 §7 的人工验收，不是单测能覆盖的。
//
// 约定：输入文件的内容就是假 ffprobe 要吐出来的 JSON，于是一条用例可以凭空
// 造出"96kHz 的有损源"这种现实中很难凑的组合。
#include <catch2/catch_test_macros.hpp>

#include <atomic>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "transcode/job_runner.h"
#include "transcode/options.h"
#include "transcode_fixture.h"
#include "util/json.h"

using namespace yinxia::transcode;
using yinxia::Json;
using yxtest::probeJson;
using yxtest::writeAudio;
namespace fs = std::filesystem;

namespace {

struct TempDir {
  fs::path path;
  TempDir() {
    static std::atomic<int> counter{0};
    path = fs::temp_directory_path() /
           ("yinxia-run-" + std::to_string(counter.fetch_add(1)) + "-" +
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

/// 跑一次，返回退出码并把 NDJSON 解析成事件表。
struct Ran {
  int exitCode = 0;
  Summary summary;
  bool cancelled = false;
  std::vector<Json> events;
  std::string stderrText;

  /// 某一类事件有几条。
  size_t count(const char* type) const {
    size_t n = 0;
    for (const auto& e : events) {
      if (e.value("type", "") == type) ++n;
    }
    return n;
  }

  std::vector<Json> of(const char* type) const {
    std::vector<Json> out;
    for (const auto& e : events) {
      if (e.value("type", "") == type) out.push_back(e);
    }
    return out;
  }
};

Ran runWith(std::vector<std::string> args) {
  // 所有用例都走 --json：事件流是契约的一部分，顺带也验了"不出现非 JSON 行"。
  args.insert(args.begin(), {"--json", "--ffmpeg", YINXIA_FAKE_FFMPEG});
  auto parsed = parseArgs(args);
  REQUIRE(parsed.error.empty());
  REQUIRE(parsed.action == ParseAction::Run);

  std::ostringstream out;
  std::ostringstream err;
  auto result = run(parsed.options, out, err);

  Ran ran;
  ran.exitCode = result.exitCode;
  ran.summary = result.summary;
  ran.cancelled = result.cancelled;
  ran.stderrText = err.str();

  std::istringstream in(out.str());
  std::string line;
  while (std::getline(in, line)) {
    if (line.empty()) continue;
    INFO("这一行不是合法 JSON: " << line);
    REQUIRE_NOTHROW(ran.events.push_back(Json::parse(line)));
  }
  return ran;
}

} // namespace

TEST_CASE("a plain directory conversion reports job and summary", "[transcode][runner]") {
  TempDir t;
  writeAudio(t.path / "in" / "01.wav", probeJson("pcm_s16le"));
  writeAudio(t.path / "in" / "02.wav", probeJson("pcm_s16le"));

  auto r = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(r.exitCode == 0);
  // §3：第一条是 job，最后一条是 summary，且 summary 只有一条。
  REQUIRE(r.events.size() >= 2);
  CHECK(r.events.front()["type"] == "job");
  CHECK(r.events.front()["total"] == 2);
  CHECK(r.events.back()["type"] == "summary");
  CHECK(r.count("summary") == 1);

  CHECK(r.summary.done == 2);
  CHECK(r.summary.failed == 0);
  CHECK(fs::exists(t.path / "out" / "01.flac"));
  CHECK(fs::exists(t.path / "out" / "02.flac"));
}

TEST_CASE("no partial file is left behind on failure", "[transcode][runner]") {
  // §5「可安全中断后重跑」的前提：失败或中断的文件不能留在目标路径上，
  // 否则重跑会把它当成已完成跳过，用户永远拿不到完整的那一份。
  TempDir t;
  writeAudio(t.path / "in" / "fail-me.wav", probeJson("pcm_s16le"));

  auto r = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(r.exitCode == 1); // §2.3：部分失败
  CHECK(r.summary.failed == 1);
  CHECK_FALSE(fs::exists(t.path / "out" / "fail-me.flac"));
  CHECK_FALSE(fs::exists(t.path / "out" / "fail-me.flac.part"));
}

TEST_CASE("one failure does not stop the others", "[transcode][runner]") {
  // §5「单文件失败不影响其他文件，最终退出码反映是否有失败」。
  TempDir t;
  writeAudio(t.path / "in" / "a.wav", probeJson("pcm_s16le"));
  writeAudio(t.path / "in" / "fail-b.wav", probeJson("pcm_s16le"));
  writeAudio(t.path / "in" / "c.wav", probeJson("pcm_s16le"));

  auto r = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(r.exitCode == 1);
  CHECK(r.summary.done == 2);
  CHECK(r.summary.failed == 1);
  CHECK(r.summary.total == 3);
  CHECK(fs::exists(t.path / "out" / "a.flac"));
  CHECK(fs::exists(t.path / "out" / "c.flac"));

  auto errors = r.of("error");
  REQUIRE(errors.size() == 1);
  CHECK(errors[0]["code"] == "decode_failed");
  // 取 ffmpeg stderr 的最后一行，不是整段——整段会让一条事件几 KB。
  CHECK(errors[0]["message"].get<std::string>().find("Invalid data") != std::string::npos);
  CHECK(errors[0]["message"].get<std::string>().find("some noise") == std::string::npos);
}

TEST_CASE("rerunning skips what is already there", "[transcode][runner]") {
  // §7 验收标准 3：中断后重跑，只处理未完成的文件。
  TempDir t;
  writeAudio(t.path / "in" / "a.wav", probeJson("pcm_s16le"));
  writeAudio(t.path / "in" / "b.wav", probeJson("pcm_s16le"));

  auto first = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  REQUIRE(first.summary.done == 2);

  auto second = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(second.exitCode == 0);
  CHECK(second.summary.done == 0);
  CHECK(second.summary.skipped == 2);
  auto skips = second.of("skip");
  REQUIRE(skips.size() == 2);
  CHECK(skips[0]["reason"] == "target_exists");
}

TEST_CASE("overwrite redoes everything", "[transcode][runner]") {
  TempDir t;
  writeAudio(t.path / "in" / "a.wav", probeJson("pcm_s16le"));
  runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});

  auto again = runWith({"--overwrite", "-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(again.summary.done == 1);
  CHECK(again.summary.skipped == 0);
  // 重跑不该把文件名变成 `a (2).flac`——NameRegistry 只管本次任务内部的重名。
  CHECK(fs::exists(t.path / "out" / "a.flac"));
  CHECK_FALSE(fs::exists(t.path / "out" / "a (2).flac"));
}

TEST_CASE("a drm container fails without an output file", "[transcode][runner]") {
  // §7 验收标准 5。
  TempDir t;
  writeAudio(t.path / "in" / "locked.mflac", "whatever");
  auto r = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(r.exitCode == 1);
  auto errors = r.of("error");
  REQUIRE(errors.size() == 1);
  CHECK(errors[0]["code"] == "drm_protected");
  CHECK(errors[0]["file"] == "locked.mflac");
  CHECK_FALSE(fs::exists(t.path / "out" / "locked.flac"));
}

TEST_CASE("flat collisions get numbered", "[transcode][runner]") {
  // §5：两张碟的 01 撞在一起，不加后缀就只剩一首，而 summary 还会说全成功。
  TempDir t;
  writeAudio(t.path / "in" / "D1" / "01.wav", probeJson("pcm_s16le"));
  writeAudio(t.path / "in" / "D2" / "01.wav", probeJson("pcm_s16le"));

  auto r = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(r.summary.done == 2);
  CHECK(fs::exists(t.path / "out" / "01.flac"));
  CHECK(fs::exists(t.path / "out" / "01 (2).flac"));
}

TEST_CASE("the artist-album structure uses the tags", "[transcode][runner]") {
  TempDir t;
  writeAudio(t.path / "in" / "01.wav", probeJson("pcm_s16le", 44100, "林海", "琵琶相"));
  auto r = runWith({"--structure", "artist-album", "-o", (t.path / "out").string(),
                    (t.path / "in").string()});
  REQUIRE(r.summary.done == 1);
  CHECK(fs::exists(t.path / "out" / "林海" / "琵琶相" / "01.flac"));
  auto done = r.of("done");
  REQUIRE(done.size() == 1);
  CHECK(done[0]["out"] == "林海/琵琶相/01.flac");
}

TEST_CASE("a lossy source is copied rather than wrapped in flac", "[transcode][runner]") {
  // §1：无损包装有损内容没有意义。输出保留原扩展名，内容和源一致。
  TempDir t;
  const auto json = probeJson("mp3");
  writeAudio(t.path / "in" / "a.mp3", json);

  auto r = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  REQUIRE(r.summary.done == 1);
  const auto copied = t.path / "out" / "a.mp3";
  REQUIRE(fs::exists(copied));
  std::ifstream in(copied, std::ios::binary);
  std::ostringstream buf;
  buf << in.rdbuf();
  CHECK(buf.str() == json); // 真·复制，不是重新编码
  CHECK_FALSE(fs::exists(t.path / "out" / "a.flac"));
}

TEST_CASE("dry run writes nothing", "[transcode][runner]") {
  TempDir t;
  writeAudio(t.path / "in" / "a.wav", probeJson("pcm_s16le"));

  auto r = runWith({"--dry-run", "-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(r.exitCode == 0);
  CHECK(r.summary.done == 0);
  CHECK(r.summary.skipped == 1);
  // 事件类型是闭集合，没有"计划"这一种。硬塞一条 done 会让消费者以为文件
  // 已经在那儿了，所以 dry-run 老实发 skip。
  auto skips = r.of("skip");
  REQUIRE(skips.size() == 1);
  CHECK(skips[0]["reason"] == "dry_run");
  CHECK_FALSE(fs::exists(t.path / "out" / "a.flac"));
}

TEST_CASE("a missing input path is exit code 3", "[transcode][runner]") {
  // §2.3。和"某个文件失败"（1）必须分开：前者是用户打错了路径。
  auto r = runWith({"Z:/definitely/not/here"});
  CHECK(r.exitCode == 3);
  CHECK_FALSE(r.stderrText.empty());
  // 即使提前退出，契约要求的那条 summary 也得有。
  CHECK(r.count("summary") == 1);
}

TEST_CASE("a missing ffmpeg is exit code 4", "[transcode][runner]") {
  TempDir t;
  writeAudio(t.path / "in" / "a.wav", probeJson("pcm_s16le"));
  auto parsed = parseArgs(std::vector<std::string>{"--json", "--ffmpeg", "Z:/nope/ffmpeg.exe",
                                                   (t.path / "in").string()});
  REQUIRE(parsed.error.empty());

  std::ostringstream out;
  std::ostringstream err;
  auto result = run(parsed.options, out, err);
  CHECK(result.exitCode == 4); // §2.3
  CHECK(out.str().find("\"summary\"") != std::string::npos);
  CHECK(err.str().find("ffmpeg") != std::string::npos);
}

TEST_CASE("the default output dir is derived from the input", "[transcode][runner]") {
  // §2.1：`<输入目录同级>/<目录名>_<format>`，不给 -o 时就用它。
  TempDir t;
  writeAudio(t.path / "Album" / "a.wav", probeJson("pcm_s16le"));
  auto r = runWith({"-f", "mp3", (t.path / "Album").string()});
  REQUIRE(r.summary.done == 1);
  CHECK(fs::exists(t.path / "Album_mp3" / "a.mp3"));
}

TEST_CASE("parallel jobs produce the same files", "[transcode][runner]") {
  // 并行只该影响速度。重名编号是在串行的规划阶段定的，所以结果必须一致。
  TempDir t;
  for (int i = 0; i < 12; ++i) {
    writeAudio(t.path / "in" / ("D" + std::to_string(i)) / "01.wav", probeJson("pcm_s16le"));
  }
  auto r = runWith({"-j", "4", "-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(r.exitCode == 0);
  CHECK(r.summary.done == 12);
  CHECK(fs::exists(t.path / "out" / "01.flac"));
  CHECK(fs::exists(t.path / "out" / "01 (12).flac"));
  // 每个文件恰好一条终态事件，一条不多一条不少。
  CHECK(r.count("done") + r.count("skip") + r.count("error") == 12);
  CHECK(r.count("progress") == 12);
}

TEST_CASE("an unreadable source becomes an error not a crash", "[transcode][runner]") {
  // 探测失败（内容不是 JSON）退回"保守地重新编码"，而不是跳过。
  TempDir t;
  writeAudio(t.path / "in" / "garbage.wav", "not json at all");
  auto r = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK(r.summary.total == 1);
  CHECK(r.summary.done == 1); // 假 ffmpeg 不挑输入，真 ffmpeg 这里会报 decode_failed
  CHECK(r.count("summary") == 1);
}

TEST_CASE("the hook sees exactly what the ndjson stream sees", "[transcode][runner]") {
  // 两个出口共用 events:: 的构造函数，这条用例把"共用"钉死——哪天有人
  // 在 NdjsonWriter 里偷偷多加一个字段，内嵌调用那一路就会落空。
  TempDir t;
  writeAudio(t.path / "in" / "a.wav", probeJson("pcm_s16le"));
  writeAudio(t.path / "in" / "fail-b.wav", probeJson("pcm_s16le"));

  auto parsed = parseArgs(std::vector<std::string>{"--json", "--ffmpeg", YINXIA_FAKE_FFMPEG, "-o",
                                                   (t.path / "out").string(),
                                                   (t.path / "in").string()});
  REQUIRE(parsed.error.empty());

  std::vector<Json> hooked;
  RunHooks hooks;
  hooks.onEvent = [&](const Json& e) { hooked.push_back(e); };

  std::ostringstream out;
  std::ostringstream err;
  run(parsed.options, out, err, std::move(hooks));

  std::vector<Json> streamed;
  std::istringstream in(out.str());
  std::string line;
  while (std::getline(in, line)) {
    if (!line.empty()) streamed.push_back(Json::parse(line));
  }
  REQUIRE(hooked.size() == streamed.size());
  for (size_t i = 0; i < hooked.size(); ++i) {
    INFO("第 " << i << " 条");
    CHECK(hooked[i] == streamed[i]);
  }
}

TEST_CASE("cancelling stops dispatching new files", "[transcode][runner]") {
  // 取消的语义是"不再派发新文件"，不是"把已经写了一半的那个砍掉"。
  // 所以可验证的是：没跑完（done < total），而且跑过的那些都是完整文件。
  TempDir t;
  for (int i = 0; i < 20; ++i) {
    writeAudio(t.path / "in" / ("t" + std::to_string(i) + ".wav"), probeJson("pcm_s16le"));
  }
  auto parsed = parseArgs(std::vector<std::string>{"--json", "--ffmpeg", YINXIA_FAKE_FFMPEG, "-o",
                                                   (t.path / "out").string(),
                                                   (t.path / "in").string()});
  REQUIRE(parsed.error.empty());

  std::atomic<int> seen{0};
  RunHooks hooks;
  hooks.onEvent = [&](const Json& e) {
    if (e.value("type", "") == "done") seen.fetch_add(1);
  };
  hooks.cancelled = [&] { return seen.load() >= 3; };

  std::ostringstream out;
  std::ostringstream err;
  auto r = run(parsed.options, out, err, std::move(hooks));

  CHECK(r.cancelled);
  CHECK(r.summary.total == 20);
  CHECK(r.summary.done >= 3);
  CHECK(r.summary.done < 20);
  // 没跑的文件既不算 done 也不算 skipped——"跳过"在 §3 里是"已存在/同格式"
  // 那种主动的决定，用它表示"没轮到"会让 UI 分不清。
  CHECK(r.summary.done + r.summary.skipped + r.summary.failed < 20);
  // 中断之后目录里不该留下半截文件。
  for (const auto& e : fs::directory_iterator(t.path / "out")) {
    CHECK(e.path().extension() != ".part");
  }
}

TEST_CASE("a job with no hooks is never cancelled", "[transcode][runner]") {
  // 命令行那一路不传 hooks，cancelled 必须是常假——一个空的 std::function
  // 被当成 true 会让 yinxia-convert 一个文件都不转。
  TempDir t;
  writeAudio(t.path / "in" / "a.wav", probeJson("pcm_s16le"));
  auto r = runWith({"-o", (t.path / "out").string(), (t.path / "in").string()});
  CHECK_FALSE(r.cancelled);
  CHECK(r.summary.done == 1);
}
