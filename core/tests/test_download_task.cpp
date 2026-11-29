// design.md §6.5 单任务那一半：续传、原子改名、校验、暂停。
//
// 全部用假 HttpClient（fake_http.h）+ 临时目录，一次真实网络请求都不发。
#include <catch2/catch_test_macros.hpp>

#include <atomic>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "download/download_task.h"
#include "fake_http.h"
#include "util/sha256.h"

namespace fs = std::filesystem;
using namespace yinxia::download;

namespace {

struct TempDir {
  fs::path path;
  TempDir() {
    static std::atomic<int> counter{0};
    path = fs::temp_directory_path() /
           ("yinxia-dl-" + std::to_string(counter.fetch_add(1)) + "-" +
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

std::string readAll(const fs::path& p) {
  std::ifstream in(p, std::ios::binary);
  std::ostringstream ss;
  ss << in.rdbuf();
  return ss.str();
}

TaskSpec specFor(const TempDir& t, const std::string& url, const char* name = "song.mp3") {
  TaskSpec spec;
  spec.url = url;
  spec.finalPath = t.path / "music" / name;
  spec.tempPath = t.path / "music" / ".yinxia-tmp" / "job1.part";
  return spec;
}

// 一段看得出顺序的内容：拼接错位、前后颠倒都会被 CHECK 抓住。
std::string payload(size_t n) {
  std::string s;
  s.reserve(n);
  for (size_t i = 0; i < n; ++i) s += static_cast<char>('A' + (i % 26));
  return s;
}

} // namespace

TEST_CASE("a plain download lands at the final path", "[download][task]") {
  TempDir t;
  yxtest::FakeHttp http;
  const std::string body = payload(10000);
  http.addFile("http://x/song", body);

  int64_t lastProgress = 0;
  int64_t reportedTotal = -1;
  TaskHooks hooks;
  hooks.onTotal = [&](int64_t v) { reportedTotal = v; };
  hooks.onProgress = [&](int64_t v) { lastProgress = v; };

  const auto spec = specFor(t, "http://x/song");
  const auto r = runTask(http, spec, hooks);

  CHECK(r.outcome == TaskOutcome::Done);
  CHECK(r.errorCode.empty());
  CHECK(r.bytesDone == static_cast<int64_t>(body.size()));
  CHECK(reportedTotal == static_cast<int64_t>(body.size()));
  CHECK(lastProgress == static_cast<int64_t>(body.size()));
  CHECK(r.path == spec.finalPath);
  CHECK(readAll(r.path) == body);
  // `.part` 和临时目录里不该有残留。
  CHECK_FALSE(fs::exists(spec.tempPath));
}

TEST_CASE("an interrupted download resumes from where it stopped", "[download][task]") {
  TempDir t;
  const std::string body = payload(10000);
  const auto spec = specFor(t, "http://x/song");

  {
    // 第一次：下到 4000 字节就断流。
    yxtest::FakeHttp http;
    yxtest::FakeHttp::Route route;
    route.body = body;
    route.chunkSize = 1000;
    route.failAfterBytes = 4000;
    http.addRoute("http://x/song", route);

    const auto r = runTask(http, spec, TaskHooks{});
    CHECK(r.outcome == TaskOutcome::Failed);
    CHECK(r.errorCode == "network");
    // 断流不删 `.part`——那正是续传的本钱。
    REQUIRE(fs::exists(spec.tempPath));
    CHECK(fs::file_size(spec.tempPath) == 4000);
  }

  {
    // 第二次：从 4000 接着下。
    yxtest::FakeHttp http;
    http.addFile("http://x/song", body, 1000);
    int64_t firstProgress = -1;
    TaskHooks hooks;
    hooks.onProgress = [&](int64_t v) {
      if (firstProgress < 0) firstProgress = v;
    };

    const auto r = runTask(http, spec, hooks);
    CHECK(r.outcome == TaskOutcome::Done);
    CHECK(r.resumed);
    CHECK(r.bytesDone == static_cast<int64_t>(body.size()));
    // 进度是累计量，不是"这次下了多少"——否则进度条会从头开始爬。
    CHECK(firstProgress == 5000);
    CHECK(http.rangeStarts() == std::vector<int64_t>{4000});
    CHECK(readAll(r.path) == body);
  }
}

TEST_CASE("a server that ignores Range makes the task start over", "[download][task]") {
  TempDir t;
  const std::string body = payload(6000);
  const auto spec = specFor(t, "http://x/song");

  // 先造出一段"已下载"的残留。
  fs::create_directories(spec.tempPath.parent_path());
  std::ofstream(spec.tempPath, std::ios::binary) << body.substr(0, 2000);

  yxtest::FakeHttp http;
  yxtest::FakeHttp::Route route;
  route.body = body;
  route.supportsRange = false; // 回 200 + 整个文件
  http.addRoute("http://x/song", route);

  const auto r = runTask(http, spec, TaskHooks{});
  REQUIRE(r.outcome == TaskOutcome::Done);
  CHECK_FALSE(r.resumed);
  // 关键：结果必须是**干净的一份**，不是 2000 字节重复了两遍的 8000 字节。
  CHECK(r.bytesDone == 6000);
  CHECK(readAll(r.path) == body);
}

TEST_CASE("a stale part file that the server rejects with 416 is discarded",
          "[download][task]") {
  TempDir t;
  const std::string body = payload(3000);
  const auto spec = specFor(t, "http://x/song");

  // `.part` 比服务器上的文件还大——源换了内容，或者上次写坏了。
  fs::create_directories(spec.tempPath.parent_path());
  std::ofstream(spec.tempPath, std::ios::binary) << payload(9000);

  yxtest::FakeHttp http;
  http.addFile("http://x/song", body);

  const auto r = runTask(http, spec, TaskHooks{});
  REQUIRE(r.outcome == TaskOutcome::Done);
  CHECK(readAll(r.path) == body);
  // 两次请求：416 的那次，和从 0 重来的那次。
  CHECK(http.rangeStarts() == std::vector<int64_t>{9000, 0});
}

TEST_CASE("stopping leaves the part file for next time", "[download][task]") {
  TempDir t;
  yxtest::FakeHttp http;
  http.addFile("http://x/song", payload(10000), 1000);

  TaskHooks hooks;
  int64_t done = 0;
  hooks.onProgress = [&](int64_t v) { done = v; };
  hooks.shouldStop = [&] { return done >= 3000; };

  const auto spec = specFor(t, "http://x/song");
  const auto r = runTask(http, spec, hooks);

  CHECK(r.outcome == TaskOutcome::Stopped);
  CHECK(r.errorCode.empty()); // 暂停不是错误
  CHECK(r.bytesDone == 3000);
  REQUIRE(fs::exists(spec.tempPath));
  CHECK(fs::file_size(spec.tempPath) == 3000);
  CHECK_FALSE(fs::exists(spec.finalPath));
}

TEST_CASE("an http error never reaches the audio file", "[download][task]") {
  TempDir t;
  yxtest::FakeHttp http;

  SECTION("404 is reported as not_found") {
    yxtest::FakeHttp::Route route;
    route.status = 404;
    route.body = "<html>no such track</html>";
    http.addRoute("http://x/gone", route);

    const auto spec = specFor(t, "http://x/gone");
    const auto r = runTask(http, spec, TaskHooks{});
    CHECK(r.outcome == TaskOutcome::Failed);
    CHECK(r.errorCode == "not_found");
    CHECK(r.bytesDone == 0);
    // 错误页绝不能被当成音频写下去。
    CHECK(readAll(spec.tempPath).empty());
    CHECK_FALSE(fs::exists(spec.finalPath));
  }

  SECTION("403 keeps the network code but says why") {
    yxtest::FakeHttp::Route route;
    route.status = 403;
    http.addRoute("http://x/denied", route);
    const auto r = runTask(http, specFor(t, "http://x/denied"), TaskHooks{});
    CHECK(r.errorCode == "network");
    CHECK(r.errorMessage.find("403") != std::string::npos);
  }

  SECTION("an unknown url behaves like a 404") {
    const auto r = runTask(http, specFor(t, "http://x/never-registered"), TaskHooks{});
    CHECK(r.errorCode == "not_found");
  }
}

TEST_CASE("a truncated response is caught by the size check", "[download][task]") {
  TempDir t;
  yxtest::FakeHttp http;
  yxtest::FakeHttp::Route route;
  route.body = payload(1000);
  // 服务端声称有 5000 字节，实际只发了 1000：连接正常结束，没有任何错误信号。
  route.contentLength = 5000;
  http.addRoute("http://x/short", route);

  const auto spec = specFor(t, "http://x/short");
  const auto r = runTask(http, spec, TaskHooks{});
  CHECK(r.outcome == TaskOutcome::Failed);
  CHECK(r.errorCode == "network");
  CHECK(r.errorMessage.find("不完整") != std::string::npos);
  CHECK_FALSE(fs::exists(spec.finalPath));
  // 留着 `.part`：下次续传说不定就补上了。
  CHECK(fs::exists(spec.tempPath));
}

TEST_CASE("a chunked response without a length still succeeds", "[download][task]") {
  TempDir t;
  yxtest::FakeHttp http;
  yxtest::FakeHttp::Route route;
  route.body = payload(777);
  route.contentLength = -1; // 服务端没给
  http.addRoute("http://x/chunked", route);

  bool totalReported = false;
  TaskHooks hooks;
  hooks.onTotal = [&](int64_t) { totalReported = true; };

  const auto r = runTask(http, specFor(t, "http://x/chunked"), hooks);
  CHECK(r.outcome == TaskOutcome::Done);
  CHECK(r.total == -1);
  CHECK_FALSE(totalReported); // 不知道总数就别报，UI 该显示成不确定进度
  CHECK(readAll(r.path) == route.body);
}

TEST_CASE("the sha256 of the finished file is verified", "[download][task]") {
  TempDir t;
  const std::string body = payload(5000);
  yxtest::FakeHttp http;
  http.addFile("http://x/song", body, 512);

  SECTION("a matching digest passes") {
    auto spec = specFor(t, "http://x/song");
    spec.sha256 = yinxia::util::sha256Hex(body);
    const auto r = runTask(http, spec, TaskHooks{});
    CHECK(r.outcome == TaskOutcome::Done);
  }

  SECTION("a wrong digest fails and removes the part file") {
    auto spec = specFor(t, "http://x/song");
    spec.sha256 = yinxia::util::sha256Hex("something else");
    const auto r = runTask(http, spec, TaskHooks{});
    CHECK(r.outcome == TaskOutcome::Failed);
    CHECK(r.errorMessage.find("校验失败") != std::string::npos);
    CHECK_FALSE(fs::exists(spec.finalPath));
    // 内容已经确定是错的，留着只会让下一次把它当成可续传的部分。
    CHECK_FALSE(fs::exists(spec.tempPath));
  }

  SECTION("resuming still produces the right digest") {
    // 已下的那一段也要喂给摘要算法，否则续传回来的校验必然失败。
    auto spec = specFor(t, "http://x/song");
    spec.sha256 = yinxia::util::sha256Hex(body);
    fs::create_directories(spec.tempPath.parent_path());
    std::ofstream(spec.tempPath, std::ios::binary) << body.substr(0, 1234);

    const auto r = runTask(http, spec, TaskHooks{});
    CHECK(r.outcome == TaskOutcome::Done);
    CHECK(r.resumed);
    CHECK(readAll(r.path) == body);
  }
}

TEST_CASE("a name clash gets a numbered suffix", "[download][task]") {
  TempDir t;
  yxtest::FakeHttp http;
  http.addFile("http://x/song", payload(100));

  auto spec = specFor(t, "http://x/song");
  fs::create_directories(spec.finalPath.parent_path());
  std::ofstream(spec.finalPath, std::ios::binary) << "已经有一个同名文件";

  const auto r = runTask(http, spec, TaskHooks{});
  REQUIRE(r.outcome == TaskOutcome::Done);
  CHECK(r.path.filename().string() == "song (2).mp3");
  // 原来那个文件一个字节都没被动过。
  CHECK(readAll(spec.finalPath) == "已经有一个同名文件");
}

TEST_CASE("the http status table says something useful", "[download][task]") {
  std::string code, message;
  describeHttpStatus(404, code, message);
  CHECK(code == "not_found");
  describeHttpStatus(410, code, message);
  CHECK(code == "not_found");
  describeHttpStatus(401, code, message);
  CHECK(code == "network");
  describeHttpStatus(429, code, message);
  CHECK(message.find("频繁") != std::string::npos);
  describeHttpStatus(503, code, message);
  CHECK(message.find("服务器") != std::string::npos);
  describeHttpStatus(0, code, message);
  CHECK(code == "network");
  // 没列进表里的码也得有话说，不能是空字符串。
  describeHttpStatus(418, code, message);
  CHECK(code == "network");
  CHECK(message.find("418") != std::string::npos);
}
