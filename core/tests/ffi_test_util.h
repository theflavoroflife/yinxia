#pragma once
// FFI 层测试共用的脚手架：临时目录、ctx 的 RAII 包装、yx_call 的 JSON 封装。
// 单独放一个头文件而不是每个 test_ffi_*.cpp 各抄一份——三份拷贝迟早会漂移。
#include <catch2/catch_test_macros.hpp>

#include <atomic>
#include <cstdint>
#include <filesystem>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <nlohmann/json.hpp>

#include "db/connection.h"
#include "db/migrations.h"
#include "db/repo_tracks.h"
#include "yx/ffi.h"

namespace yxtest {

using nlohmann::json;

// 包一层 RAII，避免某条 REQUIRE 失败时漏掉 yx_shutdown。
struct Ctx {
  yx_ctx* ptr = nullptr;
  Ctx() = default;
  Ctx(const Ctx&) = delete;
  Ctx& operator=(const Ctx&) = delete;
  ~Ctx() {
    if (ptr) yx_shutdown(ptr);
  }
};

// yx_init 会真的建目录、建库文件，所以每条用例用一个独立的临时目录，析构时
// 整个删掉——否则用例之间共用同一个库，顺序一变就互相影响。
struct TempDir {
  std::filesystem::path path;
  TempDir() {
    static std::atomic<int> counter{0};
    path = std::filesystem::temp_directory_path() /
           ("yinxia-test-" + std::to_string(counter.fetch_add(1)) + "-" +
            std::to_string(reinterpret_cast<uintptr_t>(this)));
    std::filesystem::remove_all(path);
    std::filesystem::create_directories(path);
  }
  TempDir(const TempDir&) = delete;
  TempDir& operator=(const TempDir&) = delete;
  ~TempDir() {
    std::error_code ec;
    std::filesystem::remove_all(path, ec);
  }
  std::string dbPath() const { return (path / "yinxia.db").string(); }
  std::string pathsJson() const { return json{{"dataDir", path.string()}}.dump(); }
};

inline void openCtx(Ctx& ctx, const TempDir& dir) {
  char* err = nullptr;
  ctx.ptr = yx_init(dir.pathsJson().c_str(), nullptr, nullptr, &err);
  REQUIRE(err == nullptr);
  REQUIRE(ctx.ptr != nullptr);
}

// 事件收集器：yx_init 的回调会被扫描线程调用，所以收集时必须自带锁。
struct EventSink {
  std::mutex mutex;
  std::vector<json> events;

  static void onEvent(const char* text, void* userData) {
    auto* self = static_cast<EventSink*>(userData);
    {
      std::lock_guard<std::mutex> lock(self->mutex);
      self->events.push_back(json::parse(text));
    }
    // event_json 的所有权归回调（yx/ffi.h 的 typedef 上写了）。不还回去的话
    // 每条事件漏一次，扫描量一大 ASan 就该叫了。
    yx_string_free(const_cast<char*>(text));
  }

  std::vector<json> ofType(const std::string& type) {
    std::lock_guard<std::mutex> lock(mutex);
    std::vector<json> out;
    for (const auto& e : events) {
      if (e.value("type", "") == type) out.push_back(e);
    }
    return out;
  }

  size_t count() {
    std::lock_guard<std::mutex> lock(mutex);
    return events.size();
  }
};

inline void openCtx(Ctx& ctx, const TempDir& dir, EventSink& sink) {
  char* err = nullptr;
  ctx.ptr = yx_init(dir.pathsJson().c_str(), &EventSink::onEvent, &sink, &err);
  REQUIRE(err == nullptr);
  REQUIRE(ctx.ptr != nullptr);
}

inline json call(yx_ctx* ctx, const char* method, const std::string& args = "{}") {
  char* raw = yx_call(ctx, method, args.c_str());
  REQUIRE(raw != nullptr);
  json parsed = json::parse(raw);
  yx_string_free(raw);
  return parsed;
}

// 成功时返回 data，失败时直接让用例失败并把 message 打出来——绝大多数断言都
// 只关心 data，不想每次都先写一遍 REQUIRE(res["ok"])。
inline json data(yx_ctx* ctx, const char* method, const std::string& args = "{}") {
  auto res = call(ctx, method, args);
  INFO(method << " -> " << res.dump());
  REQUIRE(res["ok"] == true);
  return res["data"];
}

inline std::string errorCode(yx_ctx* ctx, const char* method, const std::string& args) {
  auto res = call(ctx, method, args);
  INFO(method << " -> " << res.dump());
  REQUIRE(res["ok"] == false);
  return res["error"]["code"].get<std::string>();
}

// 往 dir/yinxia.db 直接写入若干 track（绕开 FFI，测的是 handler 读/改已有数据的
// 行为），返回它们的 id。调用时机必须在 openCtx 之前——两个连接同时开着写
// 同一个文件没有必要。
inline std::vector<std::string> seedTracks(const TempDir& dir,
                                           const std::vector<std::string>& titles) {
  using namespace yinxia::db;
  Database db = Database::open(dir.dbPath());
  migrate(db);
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m1', 1, 0)").step();

  std::vector<std::string> ids;
  auto txn = db.begin();
  int64_t n = 0;
  for (const auto& title : titles) {
    ScanTrackInput in;
    in.rootId = "r1";
    in.path = title + ".mp3";
    in.title = title;
    in.artist = "Artist";
    in.album = "Album";
    in.albumArtist = "Artist";
    in.durationMs = 1000;
    in.size = 10;
    in.mtime = 10;
    in.format = std::string("mp3");
    ids.push_back(upsertFromScan(db, in, 1000 + (++n), "seed-device"));
  }
  txn.commit();
  return ids;
}

// 比较 file_time_type 要先算成 bool 再交给 Catch2 的断言：断言会把两个操作数各自
// 打印出来，而 libc++（Apple 平台）里这个类型的计数是 __int128，流不出去，编不过
// （iOS 的 CI 上才发现，Windows / Linux 上没事）。别再直接写
// CHECK(fs::last_write_time(a) == fs::last_write_time(b))。
inline bool sameFileTime(const std::filesystem::file_time_type& a,
                         const std::filesystem::file_time_type& b) {
  return a == b;
}

} // namespace yxtest
