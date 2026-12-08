// design.md §6.5 队列那一半：并发闸门、暂停/恢复/取消、落盘后入库、启动恢复。
//
// 和 test_download_task.cpp 的分工：那边测"一个任务怎么下"，这边测"一堆任务
// 怎么被调度、状态怎么落库"。同样一个字节的真实网络流量都不产生。
//
// 这些用例直接拿 CoreContext 而不是走 yx_call，就是为了能把 FakeHttp 塞进去
// ——FFI 那一层没有注入点（见 test_ffi_download.cpp 的开头说明）。代价是必须
// 自己遵守 download_manager.h 写的锁序：公开方法假定调用方已经握着 dbMutex。
#include <catch2/catch_test_macros.hpp>

#include <atomic>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

#include "audio_fixture.h"
#include "cover/cover_extractor.h"
#include "db/repo_downloads.h"
#include "db/repo_favorites.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"
#include "download/download_manager.h"
#include "fake_http.h"
#include "ffi_test_util.h"
#include "image_fixture.h"
#include "meta/tag_reader.h"
#include "scan/walker.h"
#include "sync/apply.h"
#include "util/paths.h"

namespace fs = std::filesystem;
using namespace yinxia;
using namespace yinxia::download;
using yinxia::db::DownloadState;

namespace {

// 每条用例都要重复的那句"先拿 dbMutex 再调"。包成一个函数而不是让每个用例
// 自己写 lock_guard，是因为漏掉一次就是一个随机复现的数据竞争。
template <class F>
auto withDb(core::CoreContext& ctx, F&& f) -> decltype(f()) {
  std::lock_guard<std::mutex> lock(ctx.dbMutex());
  return f();
}

struct Fixture {
  yxtest::TempDir dir;
  yxtest::EventSink sink;
  core::CoreContext ctx;
  yxtest::FakeHttp* http = nullptr;   // 所有权在 ctx.downloads() 手里
  DownloadManager* mgr = nullptr;

  // [autoStart] = false 时队列保持停摆（start() 没调过），用来测那些"不该有
  // worker 来插一脚"的状态流转。
  explicit Fixture(bool withHttp = true, bool autoStart = true) {
    ctx.paths.dataDir = dir.path.string();
    ctx.paths.dbPath = dir.dbPath();
    ctx.setEventCallback(&yxtest::EventSink::onEvent, &sink);
    ctx.openDatabase(); // 顺带建出 downloads()

    mgr = &ctx.downloads();
    if (withHttp) {
      auto fake = std::make_unique<yxtest::FakeHttp>();
      http = fake.get();
      mgr->setHttpClient(std::move(fake));
    }

    Settings settings;
    settings.dir = musicDir();
    mgr->configure(settings);
    if (autoStart) mgr->start();
  }

  fs::path musicDir() const { return dir.path / "Music"; }

  std::string enqueue(const std::string& title, const std::string& url,
                      const std::string& format = "mp3") {
    db::DownloadRequest req;
    req.sourceId = "fake";
    req.remoteId = title + "-id";
    req.title = title;
    req.artist = "艺术家";
    req.album = "专辑";
    req.url = url;
    req.format = format;
    return withDb(ctx, [&] { return mgr->enqueue(req); });
  }

  db::DownloadRecord record(const std::string& id) {
    auto row = withDb(ctx, [&] { return db::getDownloadById(ctx.db(), id); });
    REQUIRE(row.has_value());
    return *row;
  }

  void settle() { mgr->wait(); }
};

std::string readAll(const fs::path& p) {
  std::ifstream in(p, std::ios::binary);
  std::ostringstream ss;
  ss << in.rdbuf();
  return ss.str();
}

std::string payload(size_t n) {
  std::string s;
  s.reserve(n);
  for (size_t i = 0; i < n; ++i) s += static_cast<char>('A' + (i % 26));
  return s;
}

// 一段**真的能被 TagLib 认出来**的音频。标签写回那条路只有在落盘的是真音频
// 文件时才走得到：payload() 那串 'A' 到 FileRef 那里直接 isNull，于是写标签
// 的用例会一条都测不到真分支。[scratch] 是生成它用的临时文件，内容读完即弃。
std::string wavBytes(const fs::path& scratch) {
  yxtest::writeWav(scratch);
  return readAll(scratch);
}

// 等某个条件成立。用例里凡是"等后台线程做完某件事"的地方都走这里，
// 免得散落一堆 sleep_for 常数。
template <class Pred>
bool waitFor(Pred pred, std::chrono::milliseconds limit = std::chrono::milliseconds(5000)) {
  const auto deadline = std::chrono::steady_clock::now() + limit;
  while (std::chrono::steady_clock::now() < deadline) {
    if (pred()) return true;
    std::this_thread::sleep_for(std::chrono::milliseconds(2));
  }
  return pred();
}

} // namespace

TEST_CASE("an enqueued download runs and lands on disk", "[download][manager]") {
  Fixture f;
  const std::string body = payload(8000);
  f.http->addFile("http://x/a", body);

  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();

  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kDone);
  CHECK(row.bytesDone == 8000);
  CHECK(row.bytesTotal == 8000);
  REQUIRE(row.filePath.has_value());
  // **不是**逐字节相同：下完会写一遍标签（§6.5），payload() 又不是真音频，
  // 于是 TagLib 在它前面接了一个 ID3v2 头。要断言的是服务器发来的正文原样
  // 落在了盘上，而不是文件没被动过。
  CHECK(readAll(*row.filePath).find(body) != std::string::npos);

  // §6.5 的落盘布局：<根>/<艺术家>/<专辑>/<标题>.<格式>
  const fs::path expected = f.musicDir() / "艺术家" / "专辑" / "歌名.mp3";
  CHECK(fs::path(*row.filePath) == expected);
  // 临时文件和临时目录都不该留下。
  CHECK_FALSE(fs::exists(expected.parent_path() / ".yinxia-tmp" / (id + ".part")));
}

TEST_CASE("a finished download emits done and progress events", "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(4000), 256);
  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();

  REQUIRE(waitFor([&] { return !f.sink.ofType("download.done").empty(); }));
  const auto done = f.sink.ofType("download.done");
  REQUIRE(done.size() == 1);
  CHECK(done[0]["id"] == id);
  CHECK(done[0]["state"] == "done");
  CHECK(done[0]["path"].get<std::string>().find("歌名.mp3") != std::string::npos);
  CHECK(f.sink.ofType("download.error").empty());
  // progress 是节流的（250ms），4000 字节一瞬间就下完了，所以这里只能断言
  // "不多于一条"，不能断言"至少一条"——否则这条用例会随机红。
  CHECK(f.sink.ofType("download.progress").size() <= 1);
}

TEST_CASE("a failing download is recorded with its error code", "[download][manager]") {
  Fixture f;
  yxtest::FakeHttp::Route route;
  route.status = 404;
  f.http->addRoute("http://x/gone", route);

  const auto id = f.enqueue("没了", "http://x/gone");
  f.settle();

  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kFailed);
  REQUIRE(row.errorCode.has_value());
  CHECK(*row.errorCode == "not_found");
  CHECK_FALSE(row.filePath.has_value());

  REQUIRE(waitFor([&] { return !f.sink.ofType("download.error").empty(); }));
  const auto errors = f.sink.ofType("download.error");
  CHECK(errors[0]["id"] == id);
  CHECK(errors[0]["code"] == "not_found");
}

TEST_CASE("without an http client a task fails with unsupported instead of vanishing",
          "[download][manager]") {
  // §16.6 的降级行为（构建没链 libcurl 时 CoreContext 交给 manager 的就是
  // nullptr）。vendor libcurl 之后真实构建里不再是默认状态，所以这里显式
  // 换成空客户端来钉住这个分支：入队要成功，UI 的列表里要看得见这一行和
  // 失败原因——让 enqueue 直接报错的话，用户只会得到一个没有上下文的弹窗。
  Fixture f(/*withHttp=*/false);
  f.mgr->setHttpClient(nullptr);
  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();

  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kFailed);
  REQUIRE(row.errorCode.has_value());
  CHECK(*row.errorCode == "unsupported");
}

TEST_CASE("pausing a running download keeps the part file and resume finishes it",
          "[download][manager]") {
  Fixture f;
  const std::string body = payload(10000);

  int64_t seen = 0;
  yxtest::FakeHttp::Route route;
  route.body = body;
  route.chunkSize = 500;
  route.afterChunk = [&] {
    // 下到 2000 字节的时候按下暂停。这是 worker 自己的线程在调，它此刻两把
    // 锁都没拿着，和真实调用路径（FFI 线程）的锁序完全一致。
    // 按"当前在跑的那一个"去找 id，而不是让用例先把 id 算出来——后者要求
    // 入队和叫醒 worker 之间有个缝，而那个缝正好是竞态。
    seen += 500;
    if (seen != 2000) return;
    withDb(f.ctx, [&] {
      for (const auto& row : f.mgr->list(DownloadState::kRunning, 0, 10)) {
        f.mgr->pause(row.id);
      }
      return 0;
    });
  };
  f.http->addRoute("http://x/a", route);

  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();

  auto row = f.record(id);
  CHECK(row.state == DownloadState::kPaused);
  // 2500 而不是 2000：停止标志是在**下一块**的 onData 里才被看到的，那一块
  // 已经收下来了，写盘比丢掉它合算（丢了还得重下）。
  CHECK(row.bytesDone == 2500);
  CHECK_FALSE(row.filePath.has_value());
  const fs::path part =
      f.musicDir() / "艺术家" / "专辑" / ".yinxia-tmp" / (id + ".part");
  REQUIRE(fs::exists(part));
  CHECK(fs::file_size(part) == 2500);

  // 继续：从 2500 接着下，最终内容必须是完整的一份。
  f.http->addFile("http://x/a", body, 4096); // 换掉会自暂停的那条路由
  CHECK(withDb(f.ctx, [&] { return f.mgr->resume(id); }));
  f.settle();

  row = f.record(id);
  CHECK(row.state == DownloadState::kDone);
  CHECK(row.bytesDone == 10000);
  REQUIRE(row.filePath.has_value());
  // 同上：落盘之后还写了一遍标签，所以比的是"正文完整"而不是"文件没被动过"。
  // 续传真正要防的是前半段重复或者缺一块，find 一次就能抓住。
  CHECK(readAll(*row.filePath).find(body) != std::string::npos);
  CHECK(f.http->rangeStarts().back() == 2500);
}

TEST_CASE("cancelling a running download throws away the part file", "[download][manager]") {
  Fixture f;
  int64_t seen = 0;
  yxtest::FakeHttp::Route route;
  route.body = payload(10000);
  route.chunkSize = 500;
  route.afterChunk = [&] {
    seen += 500;
    if (seen != 1500) return;
    withDb(f.ctx, [&] {
      for (const auto& row : f.mgr->list(DownloadState::kRunning, 0, 10)) {
        f.mgr->cancel(row.id);
      }
      return 0;
    });
  };
  f.http->addRoute("http://x/a", route);

  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();

  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kCancelled);
  // 取消和暂停的唯一区别就在这一行：不打算再下了，半截文件没有留的理由。
  CHECK_FALSE(fs::exists(f.musicDir() / "艺术家" / "专辑" / ".yinxia-tmp" / (id + ".part")));
  CHECK_FALSE(fs::exists(f.musicDir() / "艺术家" / "专辑" / "歌名.mp3"));

  REQUIRE(waitFor([&] { return !f.sink.ofType("download.done").empty(); }));
  CHECK(f.sink.ofType("download.done")[0]["state"] == "cancelled");
}

TEST_CASE("cancelling a queued download needs no worker", "[download][manager]") {
  Fixture f(/*withHttp=*/false, /*autoStart=*/false);
  db::DownloadRequest req;
  req.sourceId = "fake";
  req.remoteId = "r";
  req.title = "歌名";
  req.url = "http://x/a";
  req.format = "mp3";
  std::string id;
  {
    std::lock_guard<std::mutex> lock(f.ctx.dbMutex());
    id = db::enqueue(f.ctx.db(), req, core::CoreContext::nowMs());
    // 不叫醒队列，这一行就一直是 queued。
  }
  CHECK(withDb(f.ctx, [&] { return f.mgr->cancel(id); }));
  CHECK(f.record(id).state == DownloadState::kCancelled);
  // 已经取消的再取消一次是 false，不是崩溃。
  CHECK_FALSE(withDb(f.ctx, [&] { return f.mgr->cancel(id); }));
  CHECK_FALSE(withDb(f.ctx, [&] { return f.mgr->cancel("不存在的 id"); }));
}

TEST_CASE("cancelling on the final chunk wins before the download is committed",
          "[download][manager]") {
  Fixture f;
  bool cancelled = false;
  yxtest::FakeHttp::Route route;
  route.body = payload(100);
  route.afterChunk = [&] {
    withDb(f.ctx, [&] {
      for (const auto& row : f.mgr->list(DownloadState::kRunning, 0, 10)) {
        cancelled = f.mgr->cancel(row.id);
      }
    });
  };
  f.http->addRoute("http://x/last", route);
  const auto id = f.enqueue("歌名", "http://x/last");
  f.settle();

  CHECK(cancelled);
  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kCancelled);
  CHECK(row.bytesDone == 0);
  CHECK_FALSE(row.filePath);
  CHECK_FALSE(fs::exists(f.musicDir() / "艺术家" / "专辑" / "歌名.mp3"));
  const auto events = f.sink.ofType("download.done");
  REQUIRE(events.size() == 1);
  CHECK(events[0]["state"] == "cancelled");
}

TEST_CASE("pausing on the final chunk resumes from the published file",
          "[download][manager]") {
  Fixture f;
  yxtest::FakeHttp::Route route;
  route.body = payload(100);
  route.afterChunk = [&] {
    withDb(f.ctx, [&] {
      for (const auto& row : f.mgr->list(DownloadState::kRunning, 0, 10)) {
        f.mgr->pause(row.id);
      }
    });
  };
  f.http->addRoute("http://x/last", route);
  const auto id = f.enqueue("歌名", "http://x/last");
  f.settle();

  const auto paused = f.record(id);
  CHECK(paused.state == DownloadState::kPaused);
  REQUIRE(paused.filePath);
  CHECK(fs::exists(*paused.filePath));
  CHECK(f.sink.ofType("download.done").empty());
  CHECK(withDb(f.ctx, [&] { return f.mgr->resume(id); }));
  f.settle();
  const auto done = f.record(id);
  CHECK(done.state == DownloadState::kDone);
  CHECK(done.filePath == paused.filePath);
  CHECK(f.http->rangeStarts().size() == 1);
}

TEST_CASE("resume only applies to tasks that stopped", "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(100));
  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();
  REQUIRE(f.record(id).state == DownloadState::kDone);

  // done 不能 resume：要重下得走 enqueue（它会复用这一行并清空进度）。
  CHECK_FALSE(withDb(f.ctx, [&] { return f.mgr->resume(id); }));
  CHECK_FALSE(withDb(f.ctx, [&] { return f.mgr->resume("不存在的 id"); }));
  CHECK(f.record(id).state == DownloadState::kDone);
}

TEST_CASE("removing a task deletes the row but not the music", "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(100));
  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();
  const auto file = *f.record(id).filePath;

  CHECK(withDb(f.ctx, [&] { return f.mgr->remove(id); }));
  CHECK_FALSE(withDb(f.ctx, [&] { return db::getDownloadById(f.ctx.db(), id).has_value(); }));
  // 清任务和删歌是两件事。
  CHECK(fs::exists(file));
}

// §7.2 下载页「按专辑删除」：removeAlbum 把 (artist, album) 分组连同落盘
// 文件一起清掉。Fixture::enqueue 固定 artist=艺术家 album=专辑，这里要别的
// 分组，自己拼请求。
namespace {
db::DownloadRequest albumRequest(const std::string& title, const std::string& url,
                                 const std::string& artist, const std::string& album,
                                 const char* license = nullptr) {
  db::DownloadRequest req;
  req.sourceId = "fake";
  req.remoteId = title + "-id";
  req.title = title;
  req.artist = artist;
  req.album = album;
  req.url = url;
  req.format = "mp3";
  if (license) req.license = std::string(license);
  return req;
}
} // namespace

TEST_CASE("removeAlbum clears files sidecars rows and empty dirs", "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(3000));
  f.http->addFile("http://x/b", payload(2000));
  f.http->addFile("http://x/c", payload(1000));

  std::string id1, id2, id3;
  withDb(f.ctx, [&] {
    id1 = f.mgr->enqueue(albumRequest("歌一", "http://x/a", "艺术家", "专辑", "CC BY 4.0"));
    id2 = f.mgr->enqueue(albumRequest("歌二", "http://x/b", "艺术家", "专辑"));
    id3 = f.mgr->enqueue(albumRequest("歌三", "http://x/c", "另一位", "另一张"));
    return 0;
  });
  f.settle();
  REQUIRE(f.record(id1).state == DownloadState::kDone);
  REQUIRE(f.record(id2).state == DownloadState::kDone);
  REQUIRE(f.record(id3).state == DownloadState::kDone);

  const auto out = withDb(f.ctx, [&] { return f.mgr->removeAlbum("艺术家", "专辑"); });
  CHECK(out.removed == 2);
  // 歌一成品 + sidecar + 歌二成品（没有许可，没写 sidecar）。
  CHECK(out.filesDeleted == 3);
  // 成品比正文大（标签写回接了 ID3 头），sidecar 又添几百字节——只断言下限。
  CHECK(out.bytesFreed >= 5000);

  const fs::path dir = f.musicDir() / "艺术家" / "专辑";
  CHECK_FALSE(fs::exists(dir / "歌一.mp3"));
  CHECK_FALSE(fs::exists(dir / "歌一.mp3.license.json"));
  CHECK_FALSE(fs::exists(dir / "歌二.mp3"));
  // 空目录连着清掉：专辑目录、艺术家目录都不留壳。
  CHECK_FALSE(fs::exists(dir));
  CHECK_FALSE(fs::exists(f.musicDir() / "艺术家"));
  // 别的分组毫发无损。
  CHECK(fs::exists(f.musicDir() / "另一位" / "另一张" / "歌三.mp3"));

  CHECK(withDb(f.ctx, [&] {
    return db::listDownloadsByAlbum(f.ctx.db(), "艺术家", "专辑").empty();
  }));
  // 下载目录被自动登记成库根（FR-3.1），三首都入过库。整组删除给这一组的两首
  // 打墓碑，和入库时一样发 library.changed。到这里一共 5 条：第一首下完时登记
  // 库根 1 条（scope = roots）+ 入库 3 条 + 墓碑 1 条。
  REQUIRE(waitFor([&] { return f.sink.ofType("library.changed").size() == 5; }));
  CHECK(f.sink.ofType("library.changed").back()["scope"] == "tracks");
  // 另一组的那首还在库里。
  CHECK(withDb(f.ctx, [&] {
    return db::queryPage(f.ctx.db(), db::TrackFilter{}, db::TrackSort{}, 0, 10).total;
  }) == 1);
}

TEST_CASE("removeAlbum tombstones imported tracks and announces library.changed",
          "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(2000));
  const auto musicDir = f.musicDir();
  fs::create_directories(musicDir);
  withDb(f.ctx, [&] {
    auto tx = f.ctx.db().begin();
    db::addRoot(f.ctx.db(), musicDir.string(), core::CoreContext::nowMs());
    tx.commit();
    return 0;
  });

  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();
  REQUIRE(f.record(id).state == DownloadState::kDone);
  REQUIRE(waitFor([&] { return !f.sink.ofType("download.done").empty(); }));
  const auto trackId = f.sink.ofType("download.done")[0]["trackId"].get<std::string>();
  REQUIRE_FALSE(trackId.empty());
  // 下载入库的那一条 library.changed 先记下数，好区分墓碑这条。
  const auto changedAfterImport = f.sink.ofType("library.changed").size();
  REQUIRE(changedAfterImport == 1);

  const auto out = withDb(f.ctx, [&] { return f.mgr->removeAlbum("艺术家", "专辑"); });
  CHECK(out.removed == 1);

  // 入过库的那行被打上墓碑：queryPage 只回活行，数目归零；getById 查得到、
  // deletedAt 有值（墓碑不藏单查，repo_tracks 的约定）。
  CHECK(withDb(f.ctx, [&] {
    return db::queryPage(f.ctx.db(), db::TrackFilter{}, db::TrackSort{}, 0, 10).total;
  }) == 0);
  const auto track = withDb(f.ctx, [&] { return db::getById(f.ctx.db(), trackId); });
  REQUIRE(track.has_value());
  CHECK(track->deletedAt.has_value());
  // 文件和目录也照删。
  CHECK_FALSE(fs::exists(f.musicDir() / "艺术家" / "专辑" / "歌名.mp3"));
  CHECK_FALSE(fs::exists(f.musicDir() / "艺术家"));
  // 墓碑这条 library.changed 也发出来了（等一拍：事件先于返回值落进 sink
  // 没有保证，waitFor 兜底）。
  REQUIRE(waitFor([&] { return f.sink.ofType("library.changed").size() == 2; }));

  // 重新下载同一首：行是新的（旧行被物理删了），路径还是那个路径，入库
  // upsert 走 (rootId, path) 复用——文件复现等于撤销墓碑（§6.1）。
  f.http->addFile("http://x/again", payload(2000));
  const auto id2 = withDb(f.ctx, [&] {
    return f.mgr->enqueue(albumRequest("歌名", "http://x/again", "艺术家", "专辑"));
  });
  f.settle();
  REQUIRE(f.record(id2).state == DownloadState::kDone);
  const auto revived = withDb(f.ctx, [&] { return db::getById(f.ctx.db(), trackId); });
  REQUIRE(revived.has_value());
  CHECK_FALSE(revived->deletedAt.has_value());
  CHECK(withDb(f.ctx, [&] {
    return db::queryPage(f.ctx.db(), db::TrackFilter{}, db::TrackSort{}, 0, 10).total;
  }) == 1);
}

TEST_CASE("removeAlbum on queued tasks needs no worker", "[download][manager]") {
  // start 栅栏关着（Fixture 第二参）：行稳稳排着，整组删除纯走同步路径，
  // filesDeleted 自然是 0——没下过就没有文件。
  Fixture f(/*withHttp=*/true, /*autoStart=*/false);
  withDb(f.ctx, [&] {
    f.mgr->enqueue(albumRequest("歌一", "http://x/a", "甲", "乙"));
    f.mgr->enqueue(albumRequest("歌二", "http://x/b", "甲", "乙"));
    f.mgr->enqueue(albumRequest("别组的", "http://x/c", "丙", "丁"));
    return 0;
  });

  const auto out = withDb(f.ctx, [&] { return f.mgr->removeAlbum("甲", "乙"); });
  CHECK(out.removed == 2);
  CHECK(out.filesDeleted == 0);
  CHECK(out.bytesFreed == 0);
  CHECK(withDb(f.ctx, [&] { return db::listDownloadsByAlbum(f.ctx.db(), "甲", "乙").empty(); }));
  CHECK(withDb(f.ctx, [&] { return f.mgr->list(std::nullopt, 0, 10).size(); }) == 1);
}

TEST_CASE("removeAlbum during the final chunk deletes the file without importing it",
          "[download][manager]") {
  // 最后一块交付后请求整组删除。即使文件已改名，worker 也应先收尾删除。
  Fixture f;
  const std::string body = payload(10000);
  const auto musicDir = f.musicDir();
  fs::create_directories(musicDir);
  withDb(f.ctx, [&] {
    auto tx = f.ctx.db().begin();
    db::addRoot(f.ctx.db(), musicDir.string(), core::CoreContext::nowMs());
    tx.commit();
    return 0;
  });

  int64_t seen = 0;
  yxtest::FakeHttp::Route route;
  route.body = body;
  route.chunkSize = 500;
  route.afterChunk = [&] {
    // worker 自己的线程在调，此刻两把锁都没拿着，和真实调用路径一致
    //（同"pausing a running download"用例的注）。
    seen += 500;
    if (seen != static_cast<int64_t>(body.size())) return;
    withDb(f.ctx, [&] { return f.mgr->removeAlbum("艺术家", "专辑"); });
  };
  f.http->addRoute("http://x/a", route);

  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();

  // 记录没了（worker 的 finish 顺 removeAfter 删的）；文件落地即被删；目录
  // 也清干净——这就是 removeFilesAfter 存在的理由：remove() 的语义是文件
  // 保留，这条路要是没有它，刚下完的文件就成了没人认领的孤儿。
  CHECK_FALSE(withDb(f.ctx, [&] { return db::getDownloadById(f.ctx.db(), id).has_value(); }));
  CHECK_FALSE(fs::exists(f.musicDir() / "艺术家" / "专辑" / "歌名.mp3"));
  CHECK_FALSE(fs::exists(f.musicDir() / "艺术家"));
  const auto events = f.sink.ofType("download.done");
  REQUIRE(events.size() == 1);
  CHECK(events[0]["state"] == "cancelled");
  CHECK(f.sink.ofType("library.changed").empty());
  CHECK(withDb(f.ctx, [&] {
    return db::queryPage(f.ctx.db(), db::TrackFilter{}, db::TrackSort{}, 0, 10).total;
  }) == 0);
}

TEST_CASE("removeAlbum with no match is a quiet no-op", "[download][manager]") {
  Fixture f;
  const auto out = withDb(f.ctx, [&] { return f.mgr->removeAlbum("没有", "没有"); });
  CHECK(out.removed == 0);
  CHECK(out.filesDeleted == 0);
  CHECK(out.bytesFreed == 0);
}

TEST_CASE("removeAlbum deletes the file a row landed on, not the one the rule would name",
          "[download][manager]") {
  // remove() 说好了留文件；同一首再下一遍，uniquePath 让它落成 "歌名 (2).mp3"。
  // 按落盘规则重算会算回 "歌名.mp3"——那正是该留下的那份。
  Fixture f;
  f.http->addFile("http://x/a", payload(1000));
  const auto first = f.enqueue("歌名", "http://x/a");
  f.settle();
  const fs::path kept = *f.record(first).filePath;
  REQUIRE(withDb(f.ctx, [&] { return f.mgr->remove(first); }));

  const auto second = f.enqueue("歌名", "http://x/a");
  f.settle();
  const fs::path again = *f.record(second).filePath;
  REQUIRE(again != kept);

  const auto out = withDb(f.ctx, [&] { return f.mgr->removeAlbum("艺术家", "专辑"); });
  CHECK(out.removed == 1);
  CHECK(out.filesDeleted == 1);
  CHECK(fs::exists(kept));
  CHECK_FALSE(fs::exists(again));
}

TEST_CASE("removeAlbum on a failed row leaves a same-named file alone", "[download][manager]") {
  // 没下成的行没有成品可删——同名文件是用户自己放的。
  Fixture f;
  yxtest::FakeHttp::Route route;
  route.status = 404;
  f.http->addRoute("http://x/gone", route);
  const fs::path mine = f.musicDir() / "艺术家" / "专辑" / "歌名.mp3";
  fs::create_directories(mine.parent_path());
  std::ofstream(mine, std::ios::binary) << "mine";

  const auto id = f.enqueue("歌名", "http://x/gone");
  f.settle();
  REQUIRE(f.record(id).state == DownloadState::kFailed);

  const auto out = withDb(f.ctx, [&] { return f.mgr->removeAlbum("艺术家", "专辑"); });
  CHECK(out.removed == 1);
  // 404 那次留下了一个空的 `.part`（它会被删、计进 filesDeleted），字节数是 0。
  CHECK(out.bytesFreed == 0);
  CHECK(fs::exists(mine));
  CHECK(readAll(mine) == "mine");
}

TEST_CASE("re-enqueueing with a new url discards the stale part file", "[download][manager]") {
  Fixture f;
  int64_t seen = 0;
  yxtest::FakeHttp::Route route;
  route.body = payload(10000);
  route.chunkSize = 500;
  route.afterChunk = [&] {
    seen += 500;
    if (seen != 2000) return;
    withDb(f.ctx, [&] {
      for (const auto& row : f.mgr->list(DownloadState::kRunning, 0, 10)) f.mgr->pause(row.id);
      return 0;
    });
  };
  f.http->addRoute("http://x/old", route);
  const auto id = f.enqueue("歌名", "http://x/old");
  f.settle();
  REQUIRE(f.record(id).state == DownloadState::kPaused);

  // 曲源换了一份内容（新 URL）。拿旧 `.part` 续传会拼出前半旧后半新的坏文件。
  std::string fresh(6000, 'z');
  f.http->addFile("http://x/new", fresh);
  CHECK(f.enqueue("歌名", "http://x/new") == id);
  f.settle();

  const auto row = f.record(id);
  REQUIRE(row.state == DownloadState::kDone);
  CHECK(f.http->rangeStarts().back() == 0);
  const auto bytes = readAll(*row.filePath);
  CHECK(bytes.find(fresh) != std::string::npos);
  CHECK(bytes.find("ABCDEF") == std::string::npos);
}

TEST_CASE("enqueueing again after removing a running task brings it back",
          "[download][manager]") {
  // 删除落在正在跑的任务上时，记录要等 worker 收尾才删。这个缝里用户又点了
  // 一次下载：db::enqueue 复用的是那行，worker 收尾不能再把它删掉。
  Fixture f;
  const std::string body = payload(10000);
  int64_t seen = 0;
  std::string again;
  yxtest::FakeHttp::Route route;
  route.body = body;
  route.chunkSize = 500;
  route.afterChunk = [&] {
    seen += 500;
    if (seen != 2000) return;
    withDb(f.ctx, [&] {
      for (const auto& row : f.mgr->list(DownloadState::kRunning, 0, 10)) {
        f.mgr->remove(row.id);
        db::DownloadRequest req = albumRequest("歌名", "http://x/a", "艺术家", "专辑");
        again = f.mgr->enqueue(req);
      }
      return 0;
    });
  };
  f.http->addRoute("http://x/a", route);

  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();

  CHECK(again == id);
  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kDone);
  REQUIRE(row.filePath.has_value());
  CHECK(readAll(*row.filePath).find(body) != std::string::npos);
  // 停下时的 `.part` 是同一个源的，重排之后接着下。
  CHECK(f.http->rangeStarts().back() == 2500);
}

TEST_CASE("replacing a url on the final chunk downloads only the new content",
          "[download][manager]") {
  Fixture f;
  const std::string fresh(230, 'z');
  yxtest::FakeHttp::Route route;
  route.body = payload(100);
  std::string replacementId;
  route.afterChunk = [&] { replacementId = f.enqueue("歌名", "http://x/new"); };
  f.http->addRoute("http://x/old", route);
  f.http->addFile("http://x/new", fresh);
  const auto id = f.enqueue("歌名", "http://x/old");
  f.settle();

  const auto row = f.record(id);
  CHECK(replacementId == id);
  CHECK(row.state == DownloadState::kDone);
  REQUIRE(row.filePath);
  // 曲源文件可能被补写 ID3 标签，正文仍应完整且没有旧请求的内容。
  const auto bytes = readAll(*row.filePath);
  CHECK(bytes.find(fresh) != std::string::npos);
  CHECK(bytes.find(payload(100)) == std::string::npos);
  CHECK(fs::path(*row.filePath).filename() == "歌名.mp3");
  CHECK(f.http->rangeStarts() == std::vector<int64_t>{0, 0});
  CHECK(f.sink.ofType("download.done").size() == 1);
}

TEST_CASE("a format that is not a plain extension is not used as one", "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(100));
  const auto id = f.enqueue("歌名", "http://x/a", "../../evil");
  f.settle();
  const auto row = f.record(id);
  REQUIRE(row.state == DownloadState::kDone);
  CHECK(fs::path(*row.filePath) == f.musicDir() / "艺术家" / "专辑" / "歌名");

  CHECK(isSafeFormat("mp3"));
  CHECK(isSafeFormat("mp31"));
  CHECK_FALSE(isSafeFormat(""));
  CHECK_FALSE(isSafeFormat("m.p3"));
  CHECK_FALSE(isSafeFormat("flac/"));
  CHECK_FALSE(isSafeFormat("abcdefghijk"));
}

TEST_CASE("the concurrency setting caps how many run at once", "[download][manager]") {
  Fixture f;

  std::atomic<int> inFlight{0};
  std::atomic<int> peak{0};
  f.http->onFetchEnter = [&] {
    const int now = ++inFlight;
    int was = peak.load();
    while (now > was && !peak.compare_exchange_weak(was, now)) {
    }
  };
  f.http->onFetchExit = [&] { --inFlight; };

  yxtest::FakeHttp::Route route;
  route.body = payload(4000);
  route.chunkSize = 200;
  // 块与块之间让一让：真并发了就一定会在 peak 上留下痕迹，串行则永远是 1。
  route.afterChunk = [] { std::this_thread::sleep_for(std::chrono::milliseconds(1)); };

  SECTION("concurrency = 1 runs them one at a time") {
    Settings settings;
    settings.dir = f.musicDir();
    settings.concurrency = 1;
    f.mgr->configure(settings);

    std::vector<std::string> ids;
    for (int i = 0; i < 4; ++i) {
      f.http->addRoute("http://x/" + std::to_string(i), route);
      ids.push_back(f.enqueue("歌" + std::to_string(i), "http://x/" + std::to_string(i)));
    }
    f.settle();

    CHECK(peak.load() == 1);
    for (const auto& id : ids) {
      const auto row = f.record(id);
      CHECK(row.state == DownloadState::kDone);
      CHECK(row.bytesDone == 4000);
    }
  }

  SECTION("concurrency = 3 lets more than one fly") {
    Settings settings;
    settings.dir = f.musicDir();
    settings.concurrency = 3;
    f.mgr->configure(settings);

    std::vector<std::string> ids;
    for (int i = 0; i < 4; ++i) {
      f.http->addRoute("http://x/" + std::to_string(i), route);
      ids.push_back(f.enqueue("歌" + std::to_string(i), "http://x/" + std::to_string(i)));
    }
    f.settle();

    // 不断言 peak == 3：调度什么时候重叠不归我们管，机器够慢的话四个任务也
    // 可能排成一队。但**不能超过 3**，那是闸门的全部承诺。
    CHECK(peak.load() <= 3);
    for (const auto& id : ids) CHECK(f.record(id).state == DownloadState::kDone);
  }
}

TEST_CASE("reopening the database parks leftover running rows", "[download][manager]") {
  // 上次是被强杀的：库里留着 running，却没有任何线程在跑它。不处理的话 UI
  // 会永远转圈（§6.5）。这条用例走真实路径——openDatabase() 里的 restore()。
  yxtest::TempDir dir;
  db::DownloadRequest running;
  running.sourceId = "fake";
  running.remoteId = "r1";
  running.title = "下到一半的";
  running.url = "http://x/a";
  running.format = "mp3";
  db::DownloadRequest queued = running;
  queued.remoteId = "r2";
  queued.title = "还排着的";

  std::string runningId, queuedId;
  {
    core::CoreContext first;
    first.paths.dataDir = dir.path.string();
    first.paths.dbPath = dir.dbPath();
    first.openDatabase();
    std::lock_guard<std::mutex> lock(first.dbMutex());
    runningId = db::enqueue(first.db(), running, 1000);
    db::setState(first.db(), runningId, DownloadState::kRunning, std::nullopt, 1000);
    queuedId = db::enqueue(first.db(), queued, 1001);
  }

  core::CoreContext second;
  second.paths.dataDir = dir.path.string();
  second.paths.dbPath = dir.dbPath();
  second.openDatabase();

  const auto after = [&](const std::string& id) {
    auto row = withDb(second, [&] { return db::getDownloadById(second.db(), id); });
    REQUIRE(row.has_value());
    return row->state;
  };
  // 改成 paused，而**不是**自动续传——要不要接着下是用户的决定。
  CHECK(after(runningId) == DownloadState::kPaused);
  // 排队中的不动：它从没开始过，没有"被打断"这层含义。但在 App 调
  // download.configure（→ start()）把下载目录告诉核心之前，它也不会开跑。
  CHECK(after(queuedId) == DownloadState::kQueued);
}

TEST_CASE("start releases the queue that survived a restart", "[download][manager]") {
  Fixture f(/*withHttp=*/true, /*autoStart=*/false);
  f.http->addFile("http://x/a", payload(600));

  db::DownloadRequest req;
  req.sourceId = "fake";
  req.remoteId = "r";
  req.title = "歌名";
  req.artist = "艺术家";
  req.album = "专辑";
  req.url = "http://x/a";
  req.format = "mp3";
  std::string id;
  {
    std::lock_guard<std::mutex> lock(f.ctx.dbMutex());
    id = db::enqueue(f.ctx.db(), req, core::CoreContext::nowMs());
  }
  // 还没 start，worker 都睡着。
  CHECK(f.record(id).state == DownloadState::kQueued);

  f.mgr->start();
  f.settle();
  CHECK(f.record(id).state == DownloadState::kDone);
}

TEST_CASE("pauseAll parks the queue for shutdown", "[download][manager]") {
  Fixture f(/*withHttp=*/false, /*autoStart=*/false);
  db::DownloadRequest req;
  req.sourceId = "fake";
  req.url = "http://x/a";
  req.format = "mp3";

  std::vector<std::string> ids;
  {
    std::lock_guard<std::mutex> lock(f.ctx.dbMutex());
    for (int i = 0; i < 3; ++i) {
      req.remoteId = "r" + std::to_string(i);
      req.title = "歌" + std::to_string(i);
      ids.push_back(db::enqueue(f.ctx.db(), req, 1000 + i));
    }
  }
  withDb(f.ctx, [&] { f.mgr->pauseAll(); });
  for (const auto& id : ids) CHECK(f.record(id).state == DownloadState::kPaused);
}

TEST_CASE("a finished download joins the library when it lands under a root",
          "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(2000));

  // 把下载目录登记成音乐库根（§6.5 的"下载即入库"）。
  const auto musicDir = f.musicDir();
  fs::create_directories(musicDir);
  withDb(f.ctx, [&] {
    auto tx = f.ctx.db().begin();
    db::addRoot(f.ctx.db(), musicDir.string(), core::CoreContext::nowMs());
    tx.commit();
  });

  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();
  REQUIRE(f.record(id).state == DownloadState::kDone);

  REQUIRE(waitFor([&] { return !f.sink.ofType("download.done").empty(); }));
  const auto trackId = f.sink.ofType("download.done")[0]["trackId"].get<std::string>();
  REQUIRE_FALSE(trackId.empty());

  const auto track = withDb(f.ctx, [&] { return db::getById(f.ctx.db(), trackId); });
  REQUIRE(track.has_value());
  // 来源要跟着走，UI 才能显示"来自 fake"并跳回原页面。
  REQUIRE(track->sourceId.has_value());
  CHECK(*track->sourceId == "fake");
  REQUIRE(track->remoteId.has_value());
  CHECK(*track->remoteId == "歌名-id");
}

TEST_CASE("a download outside every root registers the download dir and joins the library",
          "[download][manager]") {
  // 用户没把下载目录加成音乐库根——手机上是应用私有目录，想加也加不了。核心
  // 自己登记（FR-3.1「下载完成即入库」，design.md §18.8 落地注），歌照样入库；
  // Windows 上音乐目录不包含下载目录时走的是同一条路。
  Fixture f;
  f.http->addFile("http://x/a", payload(2000));
  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();

  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kDone);
  REQUIRE(row.filePath.has_value());
  CHECK(fs::exists(*row.filePath));
  REQUIRE(waitFor([&] { return !f.sink.ofType("download.done").empty(); }));
  const auto trackId = f.sink.ofType("download.done")[0]["trackId"].get<std::string>();
  REQUIRE_FALSE(trackId.empty());

  // 登记的就是下载目录（规范化之后的写法），曲目挂在它下面，相对路径是
  // <艺术家>/<专辑>/<文件名>——和扫描器走出来的口径一致，之后重新扫描不会把它
  // 当成另一首。
  const auto roots = withDb(f.ctx, [&] { return db::listRoots(f.ctx.db()); });
  REQUIRE(roots.size() == 1);
  CHECK(roots[0].kind == "local");
  CHECK(roots[0].enabled);
  CHECK(fs::weakly_canonical(util::pathFromUtf8(roots[0].path)) ==
        fs::weakly_canonical(f.musicDir()));
  const auto track = withDb(f.ctx, [&] { return db::getById(f.ctx.db(), trackId); });
  REQUIRE(track.has_value());
  CHECK(track->rootId == roots[0].id);
  CHECK(track->path == "艺术家/专辑/歌名.mp3");
  CHECK(track->sourceId == std::optional<std::string>("fake"));
  CHECK(track->remoteId == std::optional<std::string>("歌名-id"));

  // 先广播多了一个音乐目录（scope = roots，设置页的目录清单据此刷新），再是
  // 入库那一条（它排在 download.done 之后，等一拍）。
  REQUIRE(waitFor([&] { return f.sink.ofType("library.changed").size() == 2; }));
  const auto changed = f.sink.ofType("library.changed");
  CHECK(changed[0]["scope"] == "roots");
  CHECK(changed[1]["scope"] == "tracks");
}

TEST_CASE("ensureLibraryRoot only registers a download dir that is on disk",
          "[download][manager]") {
  // 新装机：启动时 download.configure 调它，那时目录还没建出来。登记一个不存在
  // 的目录只会让之后每次扫描都以失败收场，所以什么都不做。
  Fixture f(/*withHttp=*/false, /*autoStart=*/false);
  bool added = true;
  CHECK_FALSE(withDb(f.ctx, [&] { return f.mgr->ensureLibraryRoot(&added).has_value(); }));
  CHECK_FALSE(added);
  CHECK(withDb(f.ctx, [&] { return db::listRoots(f.ctx.db()).empty(); }));

  // 目录有了就登记；再调不会重复登记，返回同一行。
  fs::create_directories(f.musicDir());
  const auto root = withDb(f.ctx, [&] { return f.mgr->ensureLibraryRoot(&added); });
  REQUIRE(root.has_value());
  CHECK(added);
  const auto again = withDb(f.ctx, [&] { return f.mgr->ensureLibraryRoot(&added); });
  REQUIRE(again.has_value());
  CHECK_FALSE(added);
  CHECK(again->id == root->id);
  CHECK(withDb(f.ctx, [&] { return db::listRoots(f.ctx.db()).size(); }) == 1);
}

TEST_CASE("ensureLibraryRoot leaves the download dir under an existing root alone",
          "[download][manager]") {
  // Windows 的默认布局：音乐目录已经包含了下载目录。不另登记一个库根，歌记在
  // 原来那个根下面（相对路径带着下载目录那一段）。
  Fixture f;
  fs::create_directories(f.musicDir());
  withDb(f.ctx, [&] { return db::addRoot(f.ctx.db(), f.dir.path.string(), 1); });

  bool added = true;
  const auto root = withDb(f.ctx, [&] { return f.mgr->ensureLibraryRoot(&added); });
  REQUIRE(root.has_value());
  CHECK_FALSE(added);
  CHECK(root->path == f.dir.path.string());
  CHECK(withDb(f.ctx, [&] { return db::listRoots(f.ctx.db()).size(); }) == 1);

  f.http->addFile("http://x/a", payload(2000));
  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();
  REQUIRE(f.record(id).state == DownloadState::kDone);
  REQUIRE(waitFor([&] { return !f.sink.ofType("download.done").empty(); }));
  const auto trackId = f.sink.ofType("download.done")[0]["trackId"].get<std::string>();
  REQUIRE_FALSE(trackId.empty());
  const auto track = withDb(f.ctx, [&] { return db::getById(f.ctx.db(), trackId); });
  REQUIRE(track.has_value());
  CHECK(track->rootId == root->id);
  CHECK(track->path == "Music/艺术家/专辑/歌名.mp3");
  // 没有新库根，只有入库那一条。
  REQUIRE(waitFor([&] { return f.sink.ofType("library.changed").size() == 1; }));
  CHECK(f.sink.ofType("library.changed")[0]["scope"] == "tracks");
}

TEST_CASE("a download under a library root with a non-ASCII path joins that root",
          "[download][manager]") {
  // 库里的路径是 UTF-8（Dart 传进来时就是），中文目录名又是常态：比路径时得按
  // UTF-8 解（util::pathFromUtf8），歌才挂得对库根，相对路径才和扫描器拼的一致。
  Fixture f(/*withHttp=*/true, /*autoStart=*/false);
  const fs::path musicDir = f.dir.path / "音乐";
  const fs::path downloadDir = musicDir / "下载";
  fs::create_directories(downloadDir);
  withDb(f.ctx, [&] {
    auto tx = f.ctx.db().begin();
    db::addRoot(f.ctx.db(), util::pathToUtf8(musicDir), core::CoreContext::nowMs());
    tx.commit();
  });
  Settings settings;
  settings.dir = downloadDir;
  withDb(f.ctx, [&] {
    f.mgr->configure(settings);
    f.mgr->start();
  });

  f.http->addFile("http://x/a", payload(2000));
  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();
  REQUIRE(f.record(id).state == DownloadState::kDone);
  REQUIRE(waitFor([&] { return !f.sink.ofType("download.done").empty(); }));
  const auto trackId = f.sink.ofType("download.done")[0]["trackId"].get<std::string>();
  REQUIRE_FALSE(trackId.empty());

  // 挂在原来那个库根下（没有另登记一个），相对路径带着「下载」那一段。
  const auto roots = withDb(f.ctx, [&] { return db::listRoots(f.ctx.db()); });
  REQUIRE(roots.size() == 1);
  CHECK(roots[0].path == util::pathToUtf8(musicDir));
  const auto track = withDb(f.ctx, [&] { return db::getById(f.ctx.db(), trackId); });
  REQUIRE(track.has_value());
  CHECK(track->rootId == roots[0].id);
  CHECK(track->path == "下载/艺术家/专辑/歌名.mp3");
}

TEST_CASE("ensureLibraryRoot ignores remote roots even when their path looks local",
          "[download][manager]") {
  // 远程根的 path 是服务器上的路径。它碰巧和本机目录长得一样时不能算「下载目录
  // 已经有库根管着」——否则这一首下完还是入不了库。
  Fixture f(/*withHttp=*/false, /*autoStart=*/false);
  fs::create_directories(f.musicDir());
  withDb(f.ctx, [&] {
    auto st = f.ctx.db().prepare(
        "INSERT INTO roots (id, path, enabled, added_at, kind, priority) "
        "VALUES ('r-remote', ?, 1, 0, 'webdav', 100)");
    st.bindText(1, f.dir.path.string());
    st.step();
    return 0;
  });

  bool added = false;
  const auto root = withDb(f.ctx, [&] { return f.mgr->ensureLibraryRoot(&added); });
  REQUIRE(root.has_value());
  CHECK(added);
  CHECK(root->id != "r-remote");
  CHECK(root->kind == "local");
}

TEST_CASE("retrying a failed database commit reuses the file and imports once",
          "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(2000));
  fs::create_directories(f.musicDir());
  withDb(f.ctx, [&] {
    db::addRoot(f.ctx.db(), f.musicDir().string(), core::CoreContext::nowMs());
    f.ctx.db().prepare(
        "CREATE TRIGGER reject_download_done BEFORE UPDATE OF state ON downloads "
        "WHEN NEW.state = 'done' BEGIN SELECT RAISE(ABORT, 'test'); END").step();
  });
  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();

  const auto failed = f.record(id);
  CHECK(failed.state == DownloadState::kFailed);
  REQUIRE(failed.filePath);
  CHECK(fs::exists(*failed.filePath));
  CHECK(f.sink.ofType("download.done").empty());
  CHECK(withDb(f.ctx, [&] {
    return db::queryPage(f.ctx.db(), {}, {}, 0, 10).total;
  }) == 0);

  withDb(f.ctx, [&] { f.ctx.db().prepare("DROP TRIGGER reject_download_done").step(); });
  REQUIRE(withDb(f.ctx, [&] { return f.mgr->resume(id); }));
  f.settle();
  const auto done = f.record(id);
  CHECK(done.state == DownloadState::kDone);
  CHECK(done.filePath == failed.filePath);
  CHECK(f.http->rangeStarts().size() == 1);
  CHECK(withDb(f.ctx, [&] {
    return db::queryPage(f.ctx.db(), {}, {}, 0, 10).total;
  }) == 1);
  CHECK(f.sink.ofType("download.done").size() == 1);
}

TEST_CASE("the license sidecar is written next to the file", "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(500));

  db::DownloadRequest req;
  req.sourceId = "jamendo";
  req.remoteId = "123";
  req.title = "歌名";
  req.artist = "艺术家";
  req.album = "专辑";
  req.url = "http://x/a";
  req.format = "mp3";
  req.license = std::string("CC BY-SA 3.0");
  req.pageUrl = std::string("https://example.invalid/track/123");
  const auto id = withDb(f.ctx, [&] { return f.mgr->enqueue(req); });
  f.settle();

  const auto row = f.record(id);
  REQUIRE(row.filePath.has_value());
  // 名字是在完整文件名后面追加，不是换扩展名——`a.mp3` 和 `a.flac` 同目录
  // 共存时换扩展名会让两者共用一个 sidecar。
  const fs::path sidecar = fs::path(*row.filePath + ".license.json");
  REQUIRE(fs::exists(sidecar));
  const auto parsed = nlohmann::json::parse(readAll(sidecar));
  CHECK(parsed["license"] == "CC BY-SA 3.0");
  CHECK(parsed["pageUrl"] == "https://example.invalid/track/123");
  CHECK(parsed["sourceId"] == "jamendo");
}

TEST_CASE("no license means no empty sidecar", "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(500));
  const auto id = f.enqueue("歌名", "http://x/a");
  f.settle();
  const auto row = f.record(id);
  REQUIRE(row.filePath.has_value());
  CHECK_FALSE(fs::exists(fs::path(*row.filePath + ".license.json")));
}

TEST_CASE("path components with separators cannot escape the download dir",
          "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/a", payload(300));

  db::DownloadRequest req;
  req.sourceId = "fake";
  req.remoteId = "r";
  req.title = "../../逃逸";
  req.artist = "a/b";
  req.album = "c:d";
  req.url = "http://x/a";
  req.format = "mp3";
  const auto id = withDb(f.ctx, [&] { return f.mgr->enqueue(req); });
  f.settle();

  const auto row = f.record(id);
  REQUIRE(row.filePath.has_value());
  const auto written = fs::weakly_canonical(fs::path(*row.filePath));
  const auto root = fs::weakly_canonical(f.musicDir());
  const auto rel = written.lexically_relative(root);
  INFO("落盘到 " << written.string());
  CHECK_FALSE(rel.empty());
  CHECK(rel.native().rfind(fs::path("..").native(), 0) != 0);
}

TEST_CASE("listing downloads filters by state", "[download][manager]") {
  Fixture f;
  f.http->addFile("http://x/ok", payload(100));
  yxtest::FakeHttp::Route bad;
  bad.status = 404;
  f.http->addRoute("http://x/bad", bad);

  f.enqueue("好的", "http://x/ok");
  f.enqueue("坏的", "http://x/bad");
  f.settle();

  const auto all = withDb(f.ctx, [&] { return f.mgr->list(std::nullopt, 0, 100); });
  CHECK(all.size() == 2);
  const auto done = withDb(f.ctx, [&] { return f.mgr->list(DownloadState::kDone, 0, 100); });
  REQUIRE(done.size() == 1);
  CHECK(done[0].title == "好的");
  const auto failed = withDb(f.ctx, [&] { return f.mgr->list(DownloadState::kFailed, 0, 100); });
  REQUIRE(failed.size() == 1);
  CHECK(failed[0].title == "坏的");
}

TEST_CASE("the concurrency setting is clamped to the documented range",
          "[download][manager]") {
  Fixture f(/*withHttp=*/false);
  Settings settings;
  settings.dir = f.musicDir();

  settings.concurrency = 0;
  f.mgr->configure(settings);
  CHECK(f.mgr->settings().concurrency == kMinConcurrency);

  settings.concurrency = 99;
  f.mgr->configure(settings);
  CHECK(f.mgr->settings().concurrency == kMaxConcurrency);
}

// —— §6.5 "完成后：TagLib 写入完整标签 + 内嵌封面" ——
//
// 落盘的必须是真音频（wavBytes），否则 FileRef 直接 isNull，这几条就只是在
// 测"写不进去的时候不炸"。

#ifndef YINXIA_NO_TAGLIB

TEST_CASE("a finished download carries the source metadata in its tags",
          "[download][manager][tags]") {
  // 曲源 API 返回的那一行才是用户在搜索结果里点下去的东西。服务器上那个文件
  // 的 ID3 经常是空的，不写回去的话入库之后库里显示的名字和用户点的对不上。
  Fixture f;
  f.http->addFile("http://x/a", wavBytes(f.dir.path / "src.wav"));
  const auto id = f.enqueue("歌名", "http://x/a", "wav");
  f.settle();

  const auto row = f.record(id);
  REQUIRE(row.state == DownloadState::kDone);
  REQUIRE(row.filePath.has_value());

  auto tags = meta::readTags(*row.filePath);
  REQUIRE(tags.has_value());
  CHECK(tags->title == "歌名");
  CHECK(tags->artist == "艺术家");
  CHECK(tags->album == "专辑");
}

TEST_CASE("tags already in the downloaded file win over the source metadata",
          "[download][manager][tags]") {
  // 上传者自己写的标签通常比 API 的摘要字段更细，曲源元数据只补缺的那几项。
  Fixture f;
  const auto src = f.dir.path / "src.wav";
  yxtest::TagFields original;
  original.title = "Uploader Title";
  REQUIRE(yxtest::writeTaggedWav(src, original));
  f.http->addFile("http://x/a", readAll(src));

  const auto id = f.enqueue("歌名", "http://x/a", "wav");
  f.settle();

  auto tags = meta::readTags(*f.record(id).filePath);
  REQUIRE(tags.has_value());
  CHECK(tags->title == "Uploader Title"); // 原样留着
  CHECK(tags->artist == "艺术家");        // 文件里没有，补上
}

TEST_CASE("the cover url is fetched and embedded", "[download][manager][tags][cover]") {
  Fixture f;
  f.http->addFile("http://x/a", wavBytes(f.dir.path / "src.wav"));
  const auto png = yxtest::makePng(8, 8);
  f.http->addFile("http://x/cover.png", png);

  db::DownloadRequest req;
  req.sourceId = "fake";
  req.remoteId = "r1";
  req.title = "歌名";
  req.artist = "艺术家";
  req.album = "专辑";
  req.url = "http://x/a";
  req.format = "wav";
  req.coverUrl = std::string("http://x/cover.png");
  const auto id = withDb(f.ctx, [&] { return f.mgr->enqueue(req); });
  f.settle();

  const auto row = f.record(id);
  REQUIRE(row.state == DownloadState::kDone);
  auto embedded = cover::extractEmbedded(*row.filePath);
  REQUIRE(embedded.has_value());
  CHECK(embedded->bytes == png);
  // 封面走的是同一个 HttpClient、同一份限速设置，所以总共两次请求。
  CHECK(f.http->requests() == 2);
}

TEST_CASE("a cover url that does not serve an image is ignored",
          "[download][manager][tags][cover]") {
  // 封面链接指向一页 HTML（失效的 CDN、被改成登录页）在真实曲源里很常见。
  // 把它塞进 APIC 只会让播放器显示一个破图标，而下载本身是成功的。
  Fixture f;
  f.http->addFile("http://x/a", wavBytes(f.dir.path / "src.wav"));
  f.http->addFile("http://x/cover.png", "<html>sorry</html>");

  db::DownloadRequest req;
  req.sourceId = "fake";
  req.remoteId = "r1";
  req.title = "歌名";
  req.url = "http://x/a";
  req.format = "wav";
  req.coverUrl = std::string("http://x/cover.png");
  const auto id = withDb(f.ctx, [&] { return f.mgr->enqueue(req); });
  f.settle();

  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kDone);
  CHECK_FALSE(cover::extractEmbedded(*row.filePath).has_value());
  // 文字标签该写的还是写了。
  CHECK(meta::readTags(*row.filePath)->title == "歌名");
}

TEST_CASE("a cover url that 404s does not fail the download",
          "[download][manager][tags][cover]") {
  Fixture f;
  f.http->addFile("http://x/a", wavBytes(f.dir.path / "src.wav"));
  // 没给 cover.png 注册路由，FakeHttp 会回 404。

  db::DownloadRequest req;
  req.sourceId = "fake";
  req.remoteId = "r1";
  req.title = "歌名";
  req.url = "http://x/a";
  req.format = "wav";
  req.coverUrl = std::string("http://x/missing.png");
  const auto id = withDb(f.ctx, [&] { return f.mgr->enqueue(req); });
  f.settle();

  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kDone);
  CHECK_FALSE(row.errorCode.has_value());
  CHECK(f.sink.ofType("download.error").empty());
}

TEST_CASE("an existing embedded cover is kept and not re-fetched",
          "[download][manager][tags][cover]") {
  // 文件里那张通常是完整尺寸的专辑图，API 那个链接多半只是列表缩略图。
  Fixture f;
  const auto src = f.dir.path / "src.wav";
  yxtest::writeWav(src);
  const auto big = yxtest::makePng(16, 16);
  REQUIRE(yxtest::embedPicture(src, big));
  f.http->addFile("http://x/a", readAll(src));
  f.http->addFile("http://x/cover.png", yxtest::makePng(4, 4));

  db::DownloadRequest req;
  req.sourceId = "fake";
  req.remoteId = "r1";
  req.title = "歌名";
  req.url = "http://x/a";
  req.format = "wav";
  req.coverUrl = std::string("http://x/cover.png");
  const auto id = withDb(f.ctx, [&] { return f.mgr->enqueue(req); });
  f.settle();

  CHECK(cover::extractEmbedded(*f.record(id).filePath)->bytes == big);
  // 已经有封面就根本不该去发那次请求——省一次往返，也省用户的流量。
  CHECK(f.http->requests() == 1);
}

TEST_CASE("the library row shows the source metadata after import",
          "[download][manager][tags]") {
  // 整条链路的落点：曲源元数据 → 写进文件 → 扫描读回来 → 库里那一行。
  // 中间任何一环断了，用户看到的都是"我下的歌不见了"。
  Fixture f;
  f.http->addFile("http://x/a", wavBytes(f.dir.path / "src.wav"));

  const auto musicDir = f.musicDir();
  fs::create_directories(musicDir);
  withDb(f.ctx, [&] {
    auto tx = f.ctx.db().begin();
    db::addRoot(f.ctx.db(), musicDir.string(), core::CoreContext::nowMs());
    tx.commit();
  });

  const auto id = f.enqueue("歌名", "http://x/a", "wav");
  f.settle();
  REQUIRE(f.record(id).state == DownloadState::kDone);

  REQUIRE(waitFor([&] { return !f.sink.ofType("download.done").empty(); }));
  const auto trackId = f.sink.ofType("download.done")[0]["trackId"].get<std::string>();
  REQUIRE_FALSE(trackId.empty());

  const auto track = withDb(f.ctx, [&] { return db::getById(f.ctx.db(), trackId); });
  REQUIRE(track.has_value());
  CHECK(track->title == "歌名");
  CHECK(track->artist == "艺术家");
  CHECK(track->album == "专辑");
  // mtime 和扫描器同一口径，否则下次扫描会把它当成"改过了"重新解析。
  const auto row = f.record(id);
  REQUIRE(row.filePath.has_value());
  CHECK(track->mtime == yinxia::scan::toUnixSeconds(fs::last_write_time(*row.filePath)));
}

#else

TEST_CASE("without TagLib a download still completes, just untagged",
          "[download][manager][tags]") {
  Fixture f;
  f.http->addFile("http://x/a", wavBytes(f.dir.path / "src.wav"));
  const auto id = f.enqueue("歌名", "http://x/a", "wav");
  f.settle();

  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kDone);
  CHECK_FALSE(row.errorCode.has_value());
  REQUIRE(row.filePath.has_value());
  CHECK(fs::exists(*row.filePath));
}

#endif // YINXIA_NO_TAGLIB

// ---- L2（design.md §6.7：从同步服务器拉文件，复用这个队列）----

TEST_CASE("download manager: l2 downloads carry the Authorization header and leave the file alone",
          "[download][l2]") {
  Fixture f;
  const fs::path scratch = f.dir.path / "scratch.wav";
  const auto wav = wavBytes(scratch);
  f.http->addFile("http://nas:8720/api/v1/tracks/t1/stream", wav);
  // 下载目录得是音乐库根，入库那一步才会真的插 tracks 行（importToLibrary 的规则）。
  fs::create_directories(f.musicDir());
  withDb(f.ctx, [&] {
    auto tx = f.ctx.db().begin();
    db::addRoot(f.ctx.db(), f.musicDir().string(), core::CoreContext::nowMs());
    tx.commit();
    return 0;
  });

  db::DownloadRequest req;
  req.sourceId = "yinxia-l2";
  req.remoteId = "t1";
  req.title = "Song";
  req.artist = "Artist";
  req.album = "Album";
  req.url = "http://nas:8720/api/v1/tracks/t1/stream";
  req.format = "wav";
  req.kind = db::kDownloadKindL2;
  // 故意带许可信息：L2 不该写 sidecar。
  req.license = "CC-BY";
  req.headers = R"({"Authorization": "Bearer tok-123"})";
  const auto id = withDb(f.ctx, [&] { return f.mgr->enqueue(req); });
  f.settle();

  const auto row = f.record(id);
  CHECK(row.state == DownloadState::kDone);
  CHECK(row.kind == db::kDownloadKindL2);
  REQUIRE(row.filePath.has_value());
  const fs::path file = *row.filePath;
  CHECK(readAll(file) == wav); // 一个字节都没改：没写标签
  CHECK_FALSE(fs::exists(fs::path(file.string() + ".license.json")));
  const auto headers = f.http->lastHeaders();
  REQUIRE(headers.size() == 1);
  CHECK(headers[0].first == "Authorization");
  CHECK(headers[0].second == "Bearer tok-123");

  // 入库了，来源记的是 l2 + 服务器上的曲目 id。
  auto tracks = withDb(f.ctx, [&] { return db::queryPage(f.ctx.db(), db::TrackFilter{}, db::TrackSort{}, 0, 10).items; });
  REQUIRE(tracks.size() == 1);
  CHECK(tracks[0].sourceId == std::optional<std::string>("yinxia-l2"));
  CHECK(tracks[0].remoteId == std::optional<std::string>("t1"));
}

TEST_CASE("download manager: an l2 file landing resolves sync placeholders for that song",
          "[download][l2]") {
  Fixture f;
  const fs::path scratch = f.dir.path / "scratch.wav";
  const auto wav = wavBytes(scratch);
  f.http->addFile("http://nas:8720/api/v1/tracks/t1/stream", wav);
  // 下载目录得是音乐库根，入库那一步才会真的插 tracks 行（importToLibrary 的规则）。
  fs::create_directories(f.musicDir());
  withDb(f.ctx, [&] {
    auto tx = f.ctx.db().begin();
    db::addRoot(f.ctx.db(), f.musicDir().string(), core::CoreContext::nowMs());
    tx.commit();
    return 0;
  });

  // 挂起一条「别的设备收藏了这首歌」的变更：hint 按落盘后的身份给——没标签的
  // WAV，标题来自文件名（title），艺术家 / 专辑空，时长 500ms。
  Json payload = Json{{"trackId", "x"},
                      {"trackRef", nullptr},
                      {"addedAt", 1000},
                      {"track",
                       {{"title", "Song"},
                        {"artist", ""},
                        {"album", ""},
                        {"albumArtist", ""},
                        {"durationMs", 500}}}};
  {
    std::lock_guard<std::mutex> lock(f.ctx.dbMutex());
    auto& db = f.ctx.db();
    auto ins = db.prepare(
        "INSERT INTO sync_pending (entity, entity_id, updated_at, device_id, payload, created_at) "
        "VALUES ('favorites', 'x', 1000, 'dev-a', ?, 1)");
    ins.bindText(1, Json{{"entity", "favorites"},
                         {"entityId", "x"},
                         {"op", "upsert"},
                         {"rev", 1},
                         {"updatedAt", 1000},
                         {"deviceId", "dev-a"},
                         {"payload", payload}}
                     .dump());
    ins.step();
  }
  REQUIRE(withDb(f.ctx, [&] { return yinxia::sync::pendingCount(f.ctx.db()); }) == 1);

  db::DownloadRequest req;
  req.sourceId = "yinxia-l2";
  req.remoteId = "t1";
  req.title = "Song";
  req.url = "http://nas:8720/api/v1/tracks/t1/stream";
  req.format = "wav";
  req.kind = db::kDownloadKindL2;
  req.headers = R"({"Authorization": "Bearer tok"})";
  withDb(f.ctx, [&] { return f.mgr->enqueue(req); });
  f.settle();

  CHECK(withDb(f.ctx, [&] { return yinxia::sync::pendingCount(f.ctx.db()); }) == 0);
  auto tracks = withDb(f.ctx, [&] { return db::queryPage(f.ctx.db(), db::TrackFilter{}, db::TrackSort{}, 0, 10).items; });
  REQUIRE(tracks.size() == 1);
  CHECK(withDb(f.ctx, [&] { return db::isFavorite(f.ctx.db(), tracks[0].id); }));
}
