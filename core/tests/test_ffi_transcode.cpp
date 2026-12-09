// transcode.* 三个 FFI 方法的端到端用例（design.md §4.2 / §9.1、transcode.md §3）。
//
// 这一层和 test_transcode_runner.cpp 测的不是一回事：那边验"转出来的文件对不对"，
// 这边验**异步任务的那一圈**——start 立刻返回 jobId、后台跑、list 能看见进度、
// cancel 能停下、每个任务恰好一条 transcode.done。所以断言几乎都落在状态机上，
// 文件只在"确实写出来了"这一条上看一眼。
//
// 用的还是构建树里那个假 ffmpeg（见 transcode_fixture.h），通过 `ffmpeg` 入参
// 传进去——核心本身不认识 YINXIA_FAKE_FFMPEG，它只是在命令行上多给了一个
// `--ffmpeg`，和用户自己指定一个 ffmpeg 路径走的是同一条路。
#include <catch2/catch_test_macros.hpp>

#include <chrono>
#include <filesystem>
#include <string>
#include <thread>
#include <vector>

#include "ffi_test_util.h"
#include "transcode_fixture.h"

using yxtest::json;
using yxtest::probeJson;
using yxtest::writeAudio;
namespace fs = std::filesystem;

namespace {

/// 一个指向假 ffmpeg 的 start 入参。用例只要改自己关心的那几个键。
json baseArgs(const fs::path& in, const fs::path& out) {
  return json{
      {"inputs", json::array({in.string()})},
      {"outDir", out.string()},
      {"ffmpeg", YINXIA_FAKE_FFMPEG},
  };
}

bool isTerminal(const std::string& state) {
  return state == "done" || state == "cancelled" || state == "failed";
}

/// 轮询 transcode.list 直到任务进入终态。
///
/// FFI 这一层没有 `wait()`——Dart 侧只有事件和轮询两种手段，用例也只该用这两种，
/// 否则就测不到"从外面看得见吗"这件事。5ms 一轮是因为假 ffmpeg 快得很，
/// 睡太久反而让整组用例变慢。
///
/// 上限给到一分钟：等的每一步都要起子进程（假 ffmpeg / 假 ffprobe），GitHub 的
/// macOS 机器忙起来一次要好几秒（2026-12-09 iOS 的 CI 上，同一台机器还在起模拟器
/// 的时候，20 秒没等到第一个文件转完）。平时几百毫秒就到终态，上限只在机器卡住
/// 或者真有 bug 时才起作用。
json waitForJob(yx_ctx* ctx, const std::string& jobId, int timeoutMs = 60000) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
  for (;;) {
    auto items = yxtest::data(ctx, "transcode.list", json{{"jobId", jobId}}.dump())["items"];
    REQUIRE(items.size() == 1);
    if (isTerminal(items[0].value("state", ""))) return items[0];
    INFO("任务迟迟不结束: " << items[0].dump());
    REQUIRE(std::chrono::steady_clock::now() < deadline);
    std::this_thread::sleep_for(std::chrono::milliseconds(5));
  }
}

/// 等某一类事件攒够 n 条。状态先于事件写入（job_manager 先改 JobInfo 再 emit），
/// 所以 waitForJob 返回之后事件可能还在路上，不等一下就会偶发失败。
std::vector<json> waitForEvents(yxtest::EventSink& sink, const std::string& type, size_t n,
                                int timeoutMs = 5000) {
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
  for (;;) {
    auto got = sink.ofType(type);
    if (got.size() >= n) return got;
    INFO(type << " 只收到 " << got.size() << " 条，期望 " << n);
    REQUIRE(std::chrono::steady_clock::now() < deadline);
    std::this_thread::sleep_for(std::chrono::milliseconds(5));
  }
}

} // namespace

TEST_CASE("transcode start converts a directory in the background", "[ffi][transcode]") {
  yxtest::TempDir dir;
  yxtest::EventSink sink;
  yxtest::Ctx ctx;
  const auto in = dir.path / "src";
  const auto out = dir.path / "dst";
  writeAudio(in / "a.wav", probeJson("pcm_s16le"));
  writeAudio(in / "b.wav", probeJson("pcm_s16le"));
  yxtest::openCtx(ctx, dir, sink);

  auto started = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, out).dump());
  const auto jobId = started["jobId"].get<std::string>();
  // start 是立刻返回的：它只入队，真正的活在后台线程上。
  CHECK_FALSE(jobId.empty());

  auto info = waitForJob(ctx.ptr, jobId);
  CHECK(info["state"] == "done");
  CHECK(info["total"] == 2);
  CHECK(info["done"] == 2);
  CHECK(info["failed"] == 0);
  CHECK(info["skipped"] == 0);
  CHECK(info["format"] == "flac");
  CHECK(info["outDir"] == out.string());
  // 结束之后 currentFile 要清空，不然 UI 上会留着最后一首的名字。
  CHECK(info["currentFile"] == "");
  CHECK(info["startedAt"].get<int64_t>() >= info["createdAt"].get<int64_t>());
  CHECK(info["finishedAt"].get<int64_t>() >= info["startedAt"].get<int64_t>());

  CHECK(fs::exists(out / "a.flac"));
  CHECK(fs::exists(out / "b.flac"));

  auto done = waitForEvents(sink, "transcode.done", 1);
  REQUIRE(done.size() == 1);
  CHECK(done[0]["jobId"] == jobId);
  CHECK(done[0]["state"] == "done");
  CHECK(done[0]["summary"]["done"] == 2);
  CHECK(done[0]["summary"]["total"] == 2);
  CHECK(done[0]["errors"].empty());
}

TEST_CASE("transcode done is emitted exactly once", "[ffi][transcode]") {
  // §4.3：每个任务恰好一条终态事件。多一条会让 UI 把"转换完成"的提示弹两次，
  // 少一条会让那一行永远停在"转换中"。
  yxtest::TempDir dir;
  yxtest::EventSink sink;
  yxtest::Ctx ctx;
  const auto in = dir.path / "src";
  writeAudio(in / "a.wav", probeJson("pcm_s16le"));
  yxtest::openCtx(ctx, dir, sink);

  auto started =
      yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, dir.path / "dst").dump());
  waitForJob(ctx.ptr, started["jobId"].get<std::string>());
  waitForEvents(sink, "transcode.done", 1);
  // 再给迟到的那一条一点时间：如果有第二条，它只会比第一条晚一点点。
  std::this_thread::sleep_for(std::chrono::milliseconds(120));
  CHECK(sink.ofType("transcode.done").size() == 1);
}

TEST_CASE("transcode start rejects bad arguments", "[ffi][transcode]") {
  // 校验规则只有一份（options.cpp），这几条用例证明 JSON 这个入口确实走到了它，
  // 而不是另写了一套宽松的检查。
  yxtest::TempDir dir;
  yxtest::Ctx ctx;
  yxtest::openCtx(ctx, dir);

  SECTION("inputs 不能为空") {
    CHECK(yxtest::errorCode(ctx.ptr, "transcode.start", json{{"inputs", json::array()}}.dump()) ==
          "invalid_arg");
  }
  SECTION("inputs 必须有") {
    CHECK(yxtest::errorCode(ctx.ptr, "transcode.start", "{}") == "invalid_arg");
  }
  SECTION("格式只有三种") {
    auto args = baseArgs(dir.path, dir.path / "dst");
    args["format"] = "wav";
    CHECK(yxtest::errorCode(ctx.ptr, "transcode.start", args.dump()) == "invalid_arg");
  }
  SECTION("flacLevel 超出 0-8") {
    auto args = baseArgs(dir.path, dir.path / "dst");
    args["flacLevel"] = 9;
    CHECK(yxtest::errorCode(ctx.ptr, "transcode.start", args.dump()) == "invalid_arg");
  }
  SECTION("预设名字写错") {
    auto args = baseArgs(dir.path, dir.path / "dst");
    args["preset"] = "hifi";
    CHECK(yxtest::errorCode(ctx.ptr, "transcode.start", args.dump()) == "invalid_arg");
  }
  SECTION("被拒的任务不该出现在列表里") {
    yxtest::call(ctx.ptr, "transcode.start", json{{"inputs", json::array()}}.dump());
    auto items = yxtest::data(ctx.ptr, "transcode.list")["items"];
    CHECK(items.empty());
  }
}

TEST_CASE("transcode options reach the runner", "[ffi][transcode]") {
  // 入参 → 命令行 → Options 这条链路上任何一环掉了，表现都是"选项被无视"，
  // 而不是报错。所以挑几个看得见后果的选项验一遍。
  yxtest::TempDir dir;
  yxtest::Ctx ctx;
  const auto in = dir.path / "src";
  const auto out = dir.path / "dst";
  writeAudio(in / "a.wav", probeJson("pcm_s16le", 44100, "林海", "琵琶相"));
  yxtest::openCtx(ctx, dir);

  SECTION("preset 原样回显，并且带上它展开出来的目录结构") {
    auto args = baseArgs(in, out);
    args["preset"] = "walkman";
    auto started = yxtest::data(ctx.ptr, "transcode.start", args.dump());
    auto info = waitForJob(ctx.ptr, started["jobId"].get<std::string>());
    CHECK(info["state"] == "done");
    CHECK(info["preset"] == "walkman");
    // walkman 预设含 artist-album，所以输出是两级目录。
    CHECK(fs::exists(out / "林海" / "琵琶相" / "a.flac"));
  }

  SECTION("显式选项压过预设") {
    auto args = baseArgs(in, out);
    args["preset"] = "walkman"; // 预设给 flac
    args["format"] = "mp3";     // 显式的赢
    args["quality"] = "192k";
    auto started = yxtest::data(ctx.ptr, "transcode.start", args.dump());
    auto info = waitForJob(ctx.ptr, started["jobId"].get<std::string>());
    CHECK(info["format"] == "mp3");
    CHECK(info["quality"] == "192k");
    CHECK(fs::exists(out / "林海" / "琵琶相" / "a.mp3"));
  }

  SECTION("dryRun 什么都不写") {
    auto args = baseArgs(in, out);
    args["dryRun"] = true;
    auto started = yxtest::data(ctx.ptr, "transcode.start", args.dump());
    auto info = waitForJob(ctx.ptr, started["jobId"].get<std::string>());
    CHECK(info["state"] == "done");
    CHECK(info["done"] == 0);
    CHECK(info["skipped"] == 1);
    CHECK_FALSE(fs::exists(out / "a.flac"));
  }

  SECTION("重跑默认跳过已经转好的") {
    auto started = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, out).dump());
    REQUIRE(waitForJob(ctx.ptr, started["jobId"].get<std::string>())["done"] == 1);

    auto again = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, out).dump());
    auto info = waitForJob(ctx.ptr, again["jobId"].get<std::string>());
    CHECK(info["done"] == 0);
    CHECK(info["skipped"] == 1);
  }

  SECTION("overwrite 重新转一遍") {
    auto started = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, out).dump());
    REQUIRE(waitForJob(ctx.ptr, started["jobId"].get<std::string>())["done"] == 1);

    auto args = baseArgs(in, out);
    args["overwrite"] = true;
    auto again = yxtest::data(ctx.ptr, "transcode.start", args.dump());
    auto info = waitForJob(ctx.ptr, again["jobId"].get<std::string>());
    CHECK(info["done"] == 1);
    CHECK(info["skipped"] == 0);
  }

  SECTION("没给 outDir 时按 §2.1 推导，并且 list 里看得到推导结果") {
    auto args = baseArgs(in, out);
    args.erase("outDir");
    args["format"] = "mp3";
    auto started = yxtest::data(ctx.ptr, "transcode.start", args.dump());
    auto info = waitForJob(ctx.ptr, started["jobId"].get<std::string>());
    CHECK(info["state"] == "done");
    // 解析期 outDir 是空的，job 事件回填之后 UI 才能告诉用户"转到哪儿去了"。
    CHECK(info["outDir"] == (dir.path / "src_mp3").string());
    CHECK(fs::exists(dir.path / "src_mp3" / "a.mp3"));
  }
}

TEST_CASE("a path starting with a dash is still an input", "[ffi][transcode]") {
  // 入参是拼成命令行再解析的，所以"路径被当成选项"是这条路独有的风险。
  yxtest::TempDir dir;
  yxtest::Ctx ctx;
  const auto in = dir.path / "-live-";
  const auto out = dir.path / "dst";
  writeAudio(in / "a.wav", probeJson("pcm_s16le"));
  yxtest::openCtx(ctx, dir);

  auto started = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, out).dump());
  auto info = waitForJob(ctx.ptr, started["jobId"].get<std::string>());
  CHECK(info["state"] == "done");
  CHECK(info["done"] == 1);
}

TEST_CASE("per-file failures do not fail the job", "[ffi][transcode]") {
  // §6.6：单个文件转不动是"部分失败"，任务本身还是完成了。把它标成 failed
  // 会让用户以为一首都没转出来。
  yxtest::TempDir dir;
  yxtest::EventSink sink;
  yxtest::Ctx ctx;
  const auto in = dir.path / "src";
  const auto out = dir.path / "dst";
  writeAudio(in / "ok.wav", probeJson("pcm_s16le"));
  writeAudio(in / "fail-bad.wav", probeJson("pcm_s16le"));
  yxtest::openCtx(ctx, dir, sink);

  auto started = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, out).dump());
  auto info = waitForJob(ctx.ptr, started["jobId"].get<std::string>());
  CHECK(info["state"] == "done");
  CHECK(info["done"] == 1);
  CHECK(info["failed"] == 1);
  CHECK(info["error"] == ""); // 整任务没出事，所以这一栏是空的
  REQUIRE(info["errors"].size() == 1);
  CHECK(info["errors"][0]["file"] == "fail-bad.wav");
  CHECK(info["errors"][0]["code"] == "decode_failed");
  CHECK_FALSE(info["errors"][0]["message"].get<std::string>().empty());

  auto done = waitForEvents(sink, "transcode.done", 1);
  CHECK(done[0]["summary"]["failed"] == 1);
  CHECK(done[0]["errors"].size() == 1);
}

TEST_CASE("a job that cannot start at all is failed", "[ffi][transcode]") {
  yxtest::TempDir dir;
  yxtest::EventSink sink;
  yxtest::Ctx ctx;
  yxtest::openCtx(ctx, dir, sink);

  SECTION("输入路径不存在") {
    // 这个不是 invalid_arg：路径的合法性要碰文件系统才知道，而 start 必须
    // 立刻返回。所以它是一个"立刻失败的任务"，UI 从 state 上看到原因。
    auto args = baseArgs(dir.path / "nope", dir.path / "dst");
    args["inputs"] = json::array({"Z:/definitely/not/here"});
    auto started = yxtest::data(ctx.ptr, "transcode.start", args.dump());
    auto info = waitForJob(ctx.ptr, started["jobId"].get<std::string>());
    CHECK(info["state"] == "failed");
    CHECK(info["error"].get<std::string>().rfind("input_error:", 0) == 0);
  }

  SECTION("找不到 ffmpeg") {
    const auto in = dir.path / "src";
    writeAudio(in / "a.wav", probeJson("pcm_s16le"));
    auto args = baseArgs(in, dir.path / "dst");
    args["ffmpeg"] = "Z:/nope/ffmpeg.exe";
    auto started = yxtest::data(ctx.ptr, "transcode.start", args.dump());
    auto info = waitForJob(ctx.ptr, started["jobId"].get<std::string>());
    CHECK(info["state"] == "failed");
    // 这条消息会直接显示给用户，得说清楚是"没装 ffmpeg"而不是某个文件坏了。
    CHECK(info["error"].get<std::string>().rfind("ffmpeg_missing:", 0) == 0);
    CHECK(info["error"].get<std::string>().find("ffmpeg") != std::string::npos);
  }

  // 失败的任务同样要有终态事件。
  auto done = waitForEvents(sink, "transcode.done", 1);
  CHECK(done[0]["state"] == "failed");
}

TEST_CASE("transcode cancel stops a queued job", "[ffi][transcode]") {
  // 任务队列是串行的，所以第二个任务在第一个跑完之前一直排队。取消它应当
  // 当场生效，而不是等轮到它才被发现。
  yxtest::TempDir dir;
  yxtest::EventSink sink;
  yxtest::Ctx ctx;
  const auto in = dir.path / "src";
  for (int i = 0; i < 40; ++i) {
    writeAudio(in / ("t" + std::to_string(i) + ".wav"), probeJson("pcm_s16le"));
  }
  yxtest::openCtx(ctx, dir, sink);

  auto first = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, dir.path / "d1").dump());
  auto second = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, dir.path / "d2").dump());
  const auto secondId = second["jobId"].get<std::string>();
  CHECK(first["jobId"] != secondId);

  auto res = yxtest::data(ctx.ptr, "transcode.cancel", json{{"jobId", secondId}}.dump());
  CHECK(res["ok"] == true);

  auto info = waitForJob(ctx.ptr, secondId);
  CHECK(info["state"] == "cancelled");
  CHECK(info["done"] == 0);
  CHECK_FALSE(fs::exists(dir.path / "d2"));

  // 被取消的任务也要发 transcode.done，否则 UI 上那一行永远是"排队中"。
  const auto done = waitForEvents(sink, "transcode.done", 1);
  bool sawSecond = false;
  for (const auto& e : done) {
    if (e["jobId"] == secondId) {
      sawSecond = true;
      CHECK(e["state"] == "cancelled");
    }
  }
  CHECK(sawSecond);
}

TEST_CASE("transcode cancel stops a running job midway", "[ffi][transcode]") {
  // 取消的语义是"不再派发新文件"：已经开工的那个会写完，剩下的根本不碰。
  yxtest::TempDir dir;
  yxtest::Ctx ctx;
  const auto in = dir.path / "src";
  const auto out = dir.path / "dst";
  for (int i = 0; i < 60; ++i) {
    writeAudio(in / ("t" + std::to_string(i) + ".wav"), probeJson("pcm_s16le"));
  }
  yxtest::openCtx(ctx, dir);

  auto started = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, out).dump());
  const auto jobId = started["jobId"].get<std::string>();

  // 等它真的开始跑再取消——取消一个还没开工的任务测的是上一条用例的路径。
  // 一分钟的上限和 waitForJob 同理：这里等的也是子进程，机器再忙也该等到第一个
  // 文件；真卡住了（任务一直不动）一分钟后照样报出来。
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(60);
  for (;;) {
    auto items = yxtest::data(ctx.ptr, "transcode.list", json{{"jobId", jobId}}.dump())["items"];
    REQUIRE(items.size() == 1);
    const auto state = items[0].value("state", "");
    if (state == "running" && items[0].value("done", 0) > 0) break;
    REQUIRE(state != "done"); // 60 个文件不该在轮询间隙里全转完
    REQUIRE(std::chrono::steady_clock::now() < deadline);
    std::this_thread::sleep_for(std::chrono::milliseconds(1));
  }

  CHECK(yxtest::data(ctx.ptr, "transcode.cancel", json{{"jobId", jobId}}.dump())["ok"] == true);
  auto info = waitForJob(ctx.ptr, jobId);
  CHECK(info["state"] == "cancelled");
  CHECK(info["total"] == 60);
  CHECK(info["done"].get<int>() < 60);
  // 没轮到的文件既不算完成也不算跳过（见 RunResult::cancelled 的注释）。
  CHECK(info["done"].get<int>() + info["skipped"].get<int>() + info["failed"].get<int>() < 60);
  for (const auto& e : fs::directory_iterator(out)) {
    CHECK(e.path().extension() != ".part");
  }
}

TEST_CASE("cancelling an unknown job is not an error", "[ffi][transcode]") {
  // 取消按钮和任务自然结束之间天然有竞态：点下去的时候任务可能刚好转完了。
  // 那不是错误，只是"没什么可取消的"。
  yxtest::TempDir dir;
  yxtest::Ctx ctx;
  const auto in = dir.path / "src";
  writeAudio(in / "a.wav", probeJson("pcm_s16le"));
  yxtest::openCtx(ctx, dir);

  CHECK(yxtest::data(ctx.ptr, "transcode.cancel", json{{"jobId", "no-such-job"}}.dump())["ok"] ==
        false);
  // 不带 jobId 表示"取消正在跑的那个"，没有正在跑的也一样返回 false。
  CHECK(yxtest::data(ctx.ptr, "transcode.cancel")["ok"] == false);

  auto started = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, dir.path / "dst").dump());
  waitForJob(ctx.ptr, started["jobId"].get<std::string>());
  CHECK(yxtest::data(ctx.ptr, "transcode.cancel",
                     json{{"jobId", started["jobId"]}}.dump())["ok"] == false);
}

TEST_CASE("transcode list shows every job and filters by id", "[ffi][transcode]") {
  yxtest::TempDir dir;
  yxtest::Ctx ctx;
  const auto in = dir.path / "src";
  writeAudio(in / "a.wav", probeJson("pcm_s16le"));
  yxtest::openCtx(ctx, dir);

  CHECK(yxtest::data(ctx.ptr, "transcode.list")["items"].empty());

  auto a = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, dir.path / "d1").dump());
  auto b = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, dir.path / "d2").dump());
  waitForJob(ctx.ptr, a["jobId"].get<std::string>());
  waitForJob(ctx.ptr, b["jobId"].get<std::string>());

  auto all = yxtest::data(ctx.ptr, "transcode.list")["items"];
  REQUIRE(all.size() == 2);
  // 入队顺序就是列表顺序，而且两个任务是**串行**跑的（§6.6：同时转两个任务
  // 只会互相抢 CPU）。
  CHECK(all[0]["jobId"] == a["jobId"]);
  CHECK(all[1]["jobId"] == b["jobId"]);
  CHECK(all[1]["startedAt"].get<int64_t>() >= all[0]["finishedAt"].get<int64_t>());

  auto one = yxtest::data(ctx.ptr, "transcode.list", json{{"jobId", b["jobId"]}}.dump())["items"];
  REQUIRE(one.size() == 1);
  CHECK(one[0]["jobId"] == b["jobId"]);

  // 不认识的 id 返回空列表，不是错误——轮询一个已经被清理掉的任务很常见。
  auto none = yxtest::data(ctx.ptr, "transcode.list", json{{"jobId", "nope"}}.dump())["items"];
  CHECK(none.empty());
}

TEST_CASE("shutting down does not wait for a running job", "[ffi][transcode]") {
  // 用户关窗口的时候不会愿意等一个 200 首的任务转完。这条用例的价值在于
  // 它会挂住或崩掉——yx_shutdown 必须能在几百毫秒内收住后台线程。
  yxtest::TempDir dir;
  const auto in = dir.path / "src";
  for (int i = 0; i < 60; ++i) {
    writeAudio(in / ("t" + std::to_string(i) + ".wav"), probeJson("pcm_s16le"));
  }

  yxtest::Ctx ctx;
  yxtest::openCtx(ctx, dir);
  auto started = yxtest::data(ctx.ptr, "transcode.start", baseArgs(in, dir.path / "dst").dump());
  CHECK_FALSE(started["jobId"].get<std::string>().empty());

  const auto begin = std::chrono::steady_clock::now();
  yx_shutdown(ctx.ptr);
  ctx.ptr = nullptr;
  const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
                           std::chrono::steady_clock::now() - begin)
                           .count();
  INFO("yx_shutdown 耗时 " << elapsed << "ms");
  // 阈值放得松：正在跑的那个文件要等 ffmpeg 退出，CI 上慢一点很正常。
  // 它能区分的是"等当前文件"和"等整个任务"——后者是好几秒。
  CHECK(elapsed < 3000);
}
