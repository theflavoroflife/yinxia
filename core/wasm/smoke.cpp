// WASM 冒烟程序（design.md §22）：把核心的静态库链成一个 Emscripten 可执行文件，
// 经 C ABI 走一遍「建库 → 扫描 → 查询 → 收藏 / 歌单 → 错误调用 → 关闭」，证明核心
// 还能编进浏览器、而且跑得起来。只在 Emscripten 工具链 + -DYINXIA_BUILD_WASM_SMOKE=ON
// 时构建，由 CI 的 wasm.yml 在 node 里跑；不进安装包，也不在 ctest 里。
//
// 两处取舍：
//   · 曲目不靠 --preload-file：用 tests/audio_fixture.h 的 writeWav 现写进 Emscripten 的
//     内存文件系统（MEMFS），所以这个目标自带全部输入。其中一个文件名带中文，顺带看
//     UTF-8 的文件名在 WASM 上能不能原样入库。
//   · 断言写成一张清单（check）：哪一条没过就记下来，最后一起打印并用非零退出码告诉
//     CI；每个调用的返回值照旧打一行，红了的时候对着看。
#include "yx/ffi.h"

#include <nlohmann/json.hpp>

#include "util/paths.h"

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <exception>
#include <string>
#include <thread>
#include <vector>

// 只在构建这个目标时可用；fixture 里和 TagLib 有关的函数这里不用。
#include "../tests/audio_fixture.h"

namespace {

using Json = nlohmann::json;

std::atomic<int> g_events{0};
std::atomic<int> g_changed{0};
std::atomic<int> g_progress{0};
std::atomic<int> g_done{0};

// event_json 的所有权在回调这边（yx/ffi.h），读完必须 yx_string_free。事件是在发它的
// 那条线程上直接调进来的（扫描线程 / 调用 yx_call 的线程），所以计数都用原子的。
void onEvent(const char* json, void* /*user_data*/) {
  g_events.fetch_add(1, std::memory_order_relaxed);
  if (std::strstr(json, "library.changed") != nullptr) {
    g_changed.fetch_add(1, std::memory_order_relaxed);
  } else if (std::strstr(json, "scan.progress") != nullptr) {
    g_progress.fetch_add(1, std::memory_order_relaxed);
  } else if (std::strstr(json, "scan.done") != nullptr) {
    g_done.fetch_add(1, std::memory_order_relaxed);
  }
  yx_string_free(const_cast<char*>(json));
}

std::string call(yx_ctx* ctx, const char* method, const char* args) {
  char* out = yx_call(ctx, method, args);
  std::string text = out != nullptr ? std::string(out) : std::string("(null)");
  if (out != nullptr) yx_string_free(out);
  return text;
}

void show(const char* label, const std::string& text, std::size_t limit = 300) {
  std::printf("%s: %s%s\n", label, text.substr(0, limit).c_str(),
              text.size() > limit ? "…(truncated)" : "");
}

class Checks {
public:
  void expect(bool ok, const char* what) {
    if (ok) {
      ++passed_;
    } else {
      failed_.push_back(what);
    }
  }

  // 取出 {ok, data} 信封里的 data；信封不对时返回空对象并记一条不过的检查。
  Json data(const char* label, const std::string& text) {
    try {
      const Json envelope = Json::parse(text);
      expect(envelope.value("ok", false), label);
      return envelope.value("data", Json::object());
    } catch (const std::exception& e) {
      expect(false, label);
      std::printf("  （%s 的返回值不是 JSON：%s）\n", label, e.what());
      return Json::object();
    }
  }

  int report() const {
    std::printf("checks: %d passed, %d failed\n", passed_, static_cast<int>(failed_.size()));
    for (const std::string& what : failed_) std::printf("  FAILED: %s\n", what.c_str());
    return failed_.empty() ? 0 : 1;
  }

private:
  int passed_ = 0;
  std::vector<std::string> failed_;
};

} // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  Checks checks;

  std::printf("abi=%d\n", yx_abi_version());
  checks.expect(yx_abi_version() == YX_ABI_VERSION, "ABI 版本和头文件里的一致");

  // 测试曲目：两个 1 秒的 8 kHz 单声道 WAV，一个英文名、一个中文名。建目录走 util/paths
  // 的 createDirs（AGENTS.md 硬约束 2）——这里虽然只是内存文件系统里的路径。
  std::error_code fsError;
  yinxia::util::createDirs("/music", fsError);
  yinxia::util::createDirs("/yx-data", fsError);
  yxtest::writeWav("/music/Track One.wav", 1000);
  yxtest::writeWav("/music/中文 歌名.wav", 1000);

  char* err = nullptr;
  yx_ctx* ctx = yx_init(R"({"dataDir":"/yx-data"})", &onEvent, nullptr, &err);
  if (err != nullptr) {
    std::printf("init error: %s\n", err);
    yx_string_free(err);
    err = nullptr;
  }
  checks.expect(ctx != nullptr, "yx_init 成功");
  if (ctx == nullptr) return checks.report();
  std::printf("init ok\n");

  const Json root = checks.data("library.addRoot", call(ctx, "library.addRoot", R"({"path":"/music"})"));
  const std::string rootId = root.value("rootId", std::string());
  checks.expect(!rootId.empty(), "library.addRoot 给出 rootId");

  checks.data("library.scan.start", call(ctx, "library.scan.start", "{}"));

  // 和 Dart 侧一样按状态轮询，等扫描结束（上限 60 秒）。这一轮不看信封对不对：
  // 真坏了的话下面的状态检查自然会不过。
  const auto begin = std::chrono::steady_clock::now();
  Json status = Json::object();
  bool running = true;
  for (int i = 0; i < 6000 && running; ++i) {
    try {
      status = Json::parse(call(ctx, "library.scan.status", "{}")).at("data");
    } catch (const std::exception&) {
      // 这一轮没读到现在扫描的状态，下一轮再看。
    }
    running = !status.is_object() || status.value("running", true);
    if (running) std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  const auto elapsedMs =
      std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now() - begin)
          .count();
  std::printf("scan: state=%s scanned=%d added=%d in %lld ms\n",
              status.value("state", std::string()).c_str(), status.value("scanned", -1),
              status.value("added", -1), static_cast<long long>(elapsedMs));
  checks.expect(!running, "扫描在 60 秒内结束");
  checks.expect(status.value("state", std::string()) == "done", "扫描的状态是 done");
  checks.expect(status.value("added", -1) == 2, "扫进来 2 首");

  const std::string tracksText = call(ctx, "library.tracks.query", "{}");
  show("tracks.query", tracksText, 200);
  const Json tracks = checks.data("library.tracks.query", tracksText);
  checks.expect(tracks.value("total", -1) == 2, "library.tracks.query 共 2 首");

  std::string firstTrackId;
  const Json items = tracks.value("items", Json::array());
  bool sawChineseTitle = false;
  bool sawAudioProperties = false;
  for (const Json& item : items) {
    const std::string title = item.value("title", std::string());
    if (title == "Track One") firstTrackId = item.value("id", std::string());
    if (title == "中文 歌名") sawChineseTitle = true;
    if (item.value("durationMs", int64_t{0}) == 1000 && item.value("sampleRate", 0) == 8000 &&
        item.value("channels", 0) == 1) {
      sawAudioProperties = true;
    }
  }
  checks.expect(sawChineseTitle, "中文文件名的曲目原样入库（标题是「中文 歌名」）");
  checks.expect(sawAudioProperties, "TagLib 在 WASM 里读到了时长 / 采样率 / 声道");
  checks.expect(!firstTrackId.empty(), "找到了「Track One」的曲目 id");

  if (!firstTrackId.empty()) {
    checks.data("favorite.set",
                call(ctx, "favorite.set",
                     Json{{"trackId", firstTrackId}, {"value", true}}.dump().c_str()));
    const Json favorites = checks.data("favorite.list", call(ctx, "favorite.list", "{}"));
    checks.expect(favorites.value("total", -1) == 1, "收藏列表里有 1 首");

    // 搜索走的是 FTS5：验证编进 WASM 的 SQLite 带着 FTS5。
    const Json search = checks.data(
        "tracks.query(search=Track)",
        call(ctx, "library.tracks.query", R"({"filter":{"search":"Track"}})"));
    checks.expect(search.value("total", -1) == 1, "全文搜索（FTS5）命中 1 首");

    const Json created =
        checks.data("playlist.create", call(ctx, "playlist.create", R"({"name":"wasm smoke"})"));
    const std::string playlistId = created.value("id", std::string());
    checks.expect(!playlistId.empty(), "playlist.create 给出 id");
    if (!playlistId.empty()) {
      checks.data("playlist.addItems",
                  call(ctx, "playlist.addItems",
                       Json{{"id", playlistId}, {"trackIds", Json::array({firstTrackId})}}.dump().c_str()));
      const Json playlist =
          checks.data("playlist.items", call(ctx, "playlist.items", Json{{"id", playlistId}}.dump().c_str()));
      checks.expect(playlist.value("items", Json::array()).size() == 1, "歌单里有 1 首");
    }
  }

  const Json stats = checks.data("library.stats", call(ctx, "library.stats", "{}"));
  checks.expect(stats.value("tracks", -1) == 2, "library.stats 是 2 首");
  checks.expect(stats.value("sizeBytes", int64_t{-1}) == 32088, "library.stats 的总大小对得上");

  // 错误路径：参数 JSON 坏了、方法名不存在、参数类型不对。核心靠 C++ 异常把这三样变成
  // {ok:false} 的信封（ffi_api.cpp 的 yx_call）——WASM 上异常要是没编进去，第一个坏调用
  // 就会让整个实例 abort，这一段根本走不到（design.md §22.3 规矩三）。
  for (const char* label : {"bad json", "bad method", "bad type"}) {
    const char* method = std::strcmp(label, "bad method") == 0 ? "no.such.method" : "library.tracks.query";
    const char* args = std::strcmp(label, "bad json") == 0    ? "{not json"
                       : std::strcmp(label, "bad type") == 0 ? R"({"limit":"abc"})"
                                                             : "{}";
    std::string text;
    try {
      text = call(ctx, method, args);
    } catch (const std::exception& e) {
      text = std::string("(threw ") + e.what() + ")";
    }
    show(label, text, 160);
    checks.expect(text.find("\"ok\":false") != std::string::npos, label);
  }
  yx_ctx* bad = yx_init("not json", nullptr, nullptr, &err);
  checks.expect(bad == nullptr && err != nullptr, "yx_init 收到坏的 JSON 时失败并给出原因");
  if (bad != nullptr) yx_shutdown(bad);
  if (err != nullptr) yx_string_free(err);

  yx_shutdown(ctx);
  std::printf("shutdown ok\n");
  std::printf("events=%d library.changed=%d scan.progress=%d scan.done=%d\n", g_events.load(),
              g_changed.load(), g_progress.load(), g_done.load());
  checks.expect(g_changed.load() >= 1, "收到过 library.changed 事件");
  checks.expect(g_progress.load() >= 1, "收到过 scan.progress 事件");
  checks.expect(g_done.load() >= 1, "收到过 scan.done 事件");
  return checks.report();
}
