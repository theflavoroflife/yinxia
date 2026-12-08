// design.md §4.2 的 download.* 七个方法（六个契约方法 + download.configure），
// 加上 §7.2「按专辑删除」的 download.removeAlbum。
//
// 这一层没有注入点：yx_init 建出来的 DownloadManager 用的是真实的 HttpClient
// （没 vendor libcurl 的构建里是 nullptr）。所以这里**一条都不测"下载成功"**
// ——那是 test_download_manager.cpp 的活。这里只测 FFI 该负责的事：参数校验、
// JSON 形状、错误码、以及"不碰网络也成立"的那些状态流转。
#include <catch2/catch_test_macros.hpp>

#include <filesystem>
#include <string>

#include "download/http_client.h"
#include "ffi_test_util.h"

using namespace yxtest;

namespace {

// 入队一首不会被真正下载的歌：URL 指向一个不存在的本地端口，就算这个构建
// 链接了 libcurl，它也只会很快失败，不会产生对外的网络流量。
std::string enqueueOne(yx_ctx* ctx, const std::string& remoteId = "r1") {
  auto res = data(ctx, "download.enqueue",
                  json{{"sourceId", "fake"},
                       {"remoteId", remoteId},
                       {"title", "歌名"},
                       {"artist", "艺术家"},
                       {"album", "专辑"},
                       {"url", "http://127.0.0.1:1/never"},
                       {"format", "mp3"}}
                      .dump());
  return res["id"].get<std::string>();
}

} // namespace

TEST_CASE("download.enqueue validates its arguments", "[ffi][download]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  const std::string base =
      json{{"sourceId", "fake"}, {"remoteId", "r"}, {"url", "http://x/a"}, {"format", "mp3"}}
          .dump();

  SECTION("the four required fields really are required") {
    for (const char* key : {"sourceId", "remoteId", "url", "format"}) {
      auto args = json::parse(base);
      args.erase(key);
      INFO("缺少 " << key);
      CHECK(errorCode(ctx.ptr, "download.enqueue", args.dump()) == "invalid_arg");
    }
  }

  SECTION("a negative bytesTotal is rejected") {
    auto args = json::parse(base);
    args["bytesTotal"] = -1;
    CHECK(errorCode(ctx.ptr, "download.enqueue", args.dump()) == "invalid_arg");
  }

  SECTION("a non-string title is rejected rather than coerced") {
    auto args = json::parse(base);
    args["title"] = 42;
    CHECK(errorCode(ctx.ptr, "download.enqueue", args.dump()) == "invalid_arg");
  }

  SECTION("a format that would leave the album dir is rejected") {
    // format 是远端数据，要当扩展名拼进文件名。
    for (const char* bad : {"../../x", "mp3/..", "", "m p3", "abcdefghijk"}) {
      auto args = json::parse(base);
      args["format"] = bad;
      INFO("format = " << bad);
      CHECK(errorCode(ctx.ptr, "download.enqueue", args.dump()) == "invalid_arg");
    }
  }

  SECTION("the optional metadata really is optional") {
    // 曲源能给多少给多少。标题都没有也要能入队——落盘规则会用 remoteId 兜底。
    auto res = data(ctx.ptr, "download.enqueue", base);
    CHECK_FALSE(res["id"].get<std::string>().empty());
  }
}

TEST_CASE("download.list returns the documented record shape", "[ffi][download]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto id = enqueueOne(ctx.ptr);

  auto items = data(ctx.ptr, "download.list")["items"];
  REQUIRE(items.size() == 1);
  const auto row = items[0];

  CHECK(row["id"] == id);
  CHECK(row["sourceId"] == "fake");
  CHECK(row["remoteId"] == "r1");
  CHECK(row["title"] == "歌名");
  CHECK(row["artist"] == "艺术家");
  CHECK(row["album"] == "专辑");
  CHECK(row["format"] == "mp3");
  CHECK(row["bytesDone"] == 0);
  CHECK(row["createdAt"].is_number_integer());
  CHECK(row["updatedAt"].is_number_integer());

  // 可选字段落成 null 而不是消失：前端拿到的形状固定，不用逐字段判存在。
  for (const char* key : {"quality", "bytesTotal", "errorCode", "license", "pageUrl",
                          "coverUrl", "filePath"}) {
    INFO(key);
    CHECK(row.contains(key));
  }
  // 没有 Content-Length 时是 null 而不是 0——0 会被进度条算成 0%，而真相是
  // "不知道总共多大"。
  CHECK(row["bytesTotal"].is_null());
}

TEST_CASE("download.list filters and pages", "[ffi][download]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  for (int i = 0; i < 3; ++i) enqueueOne(ctx.ptr, "r" + std::to_string(i));

  CHECK(data(ctx.ptr, "download.list")["items"].size() == 3);
  CHECK(data(ctx.ptr, "download.list", json{{"limit", 2}}.dump())["items"].size() == 2);
  CHECK(data(ctx.ptr, "download.list", json{{"offset", 2}}.dump())["items"].size() == 1);

  // 状态筛选用的是 §4.2 的字符串枚举，不是数字。
  const auto done =
      data(ctx.ptr, "download.list", json{{"state", "done"}}.dump())["items"];
  CHECK(done.empty());

  CHECK(errorCode(ctx.ptr, "download.list", json{{"state", "既不是队列也不是完成"}}.dump()) ==
        "invalid_arg");
  CHECK(errorCode(ctx.ptr, "download.list", json{{"limit", 0}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "download.list", json{{"limit", 10000}}.dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "download.list", json{{"offset", -1}}.dump()) == "invalid_arg");
}

TEST_CASE("enqueueing the same track twice reuses the row", "[ffi][download]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto first = enqueueOne(ctx.ptr, "same");
  const auto second = enqueueOne(ctx.ptr, "same");
  CHECK(first == second);
  CHECK(data(ctx.ptr, "download.list")["items"].size() == 1);
}

TEST_CASE("pause resume cancel and remove take an id", "[ffi][download]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  for (const char* method :
       {"download.pause", "download.resume", "download.cancel", "download.remove"}) {
    INFO(method);
    CHECK(errorCode(ctx.ptr, method, "{}") == "invalid_arg");
    CHECK(errorCode(ctx.ptr, method, json{{"id", ""}}.dump()) == "invalid_arg");
    // 不存在的 id 是 {ok:false}，不是错误——取消按钮和任务自然结束之间天然
    // 有竞态，报错会让 UI 弹出一个用户无法理解的框。
    auto res = data(ctx.ptr, method, json{{"id", "没有这个任务"}}.dump());
    CHECK(res["ok"] == false);
  }
}

TEST_CASE("cancelling a queued download sticks", "[ffi][download]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto id = enqueueOne(ctx.ptr);

  CHECK(data(ctx.ptr, "download.cancel", json{{"id", id}}.dump())["ok"] == true);
  auto items = data(ctx.ptr, "download.list")["items"];
  REQUIRE(items.size() == 1);
  CHECK(items[0]["state"] == "cancelled");

  // 取消过的可以重新排队。
  CHECK(data(ctx.ptr, "download.resume", json{{"id", id}}.dump())["ok"] == true);
  items = data(ctx.ptr, "download.list")["items"];
  CHECK(items[0]["state"] == "queued");
}

TEST_CASE("removing a download drops it from the list", "[ffi][download]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto id = enqueueOne(ctx.ptr);
  CHECK(data(ctx.ptr, "download.remove", json{{"id", id}}.dump())["ok"] == true);
  CHECK(data(ctx.ptr, "download.list")["items"].empty());
}

TEST_CASE("download.removeAlbum clears a whole group", "[ffi][download]") {
  // §7.2 下载页「按专辑删除」的 FFI 面：键必填（空串合法——那是「未知
  // 艺术家/未知专辑」分组）、整组清掉、没匹配是全 0 而不是错误。文件删除
  // 那条路走不到（这层没有注入点、也不放真网络）——test_download_manager.cpp
  // 用假 HTTP 钉过，这里只验 JSON 契约。
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  enqueueOne(ctx.ptr, "r1");
  enqueueOne(ctx.ptr, "r2");
  // enqueueOne 固定 artist=艺术家 album=专辑，正好同一组。

  SECTION("both keys are required, but empty ones are valid group keys") {
    CHECK(errorCode(ctx.ptr, "download.removeAlbum", "{}") == "invalid_arg");
    CHECK(errorCode(ctx.ptr, "download.removeAlbum", json{{"artist", "艺术家"}}.dump()) ==
          "invalid_arg");
    CHECK(errorCode(ctx.ptr, "download.removeAlbum", json{{"album", "专辑"}}.dump()) ==
          "invalid_arg");
    // 空串不是缺失：那是「未知艺术家/未知专辑」分组，照样受理（这里没
    // 这个分组，所以是全 0 的 ok）。
    auto res = data(ctx.ptr, "download.removeAlbum", json{{"artist", ""}, {"album", ""}}.dump());
    CHECK(res["ok"] == true);
    CHECK(res["removed"] == 0);
  }

  SECTION("a matching group is removed and counted") {
    auto res = data(ctx.ptr, "download.removeAlbum",
                    json{{"artist", "艺术家"}, {"album", "专辑"}}.dump());
    CHECK(res["ok"] == true);
    CHECK(res["removed"] == 2);
    CHECK(res["filesDeleted"] == 0); // 排着队，没下过，没有文件可删
    CHECK(res["bytesFreed"] == 0);
    CHECK(data(ctx.ptr, "download.list")["items"].empty());
  }

  SECTION("a group nobody has is all zeros, not an error") {
    auto res = data(ctx.ptr, "download.removeAlbum",
                    json{{"artist", "没有"}, {"album", "没有"}}.dump());
    CHECK(res["ok"] == true);
    CHECK(res["removed"] == 0);
    CHECK(data(ctx.ptr, "download.list")["items"].size() == 2);
  }
}

TEST_CASE("download.configure echoes what was applied", "[ffi][download]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  const auto target = (dir.path / "Yinxia").string();
  auto res = data(ctx.ptr, "download.configure",
                  json{{"dir", target},
                       {"concurrency", 5},
                       {"maxBytesPerSecond", 1024},
                       {"userAgent", "yinxia/test"}}
                      .dump());
  CHECK(res["dir"] == target);
  CHECK(res["concurrency"] == 5);
  CHECK(res["maxBytesPerSecond"] == 1024);
  CHECK(res["userAgent"] == "yinxia/test");
  // 这个构建到底有没有网络能力，设置页据此决定要不要把在线曲源灰掉。
  CHECK(res["httpAvailable"] == yinxia::download::hasHttpSupport());

  SECTION("out of range concurrency is clamped, not refused") {
    // 设置页滑块范围变了、或者旧配置里存着别的值时，纠正成合法值比让启动
    // 失败好（§6.5 的 1–6）。
    CHECK(data(ctx.ptr, "download.configure", json{{"concurrency", 0}}.dump())["concurrency"] ==
          1);
    CHECK(data(ctx.ptr, "download.configure", json{{"concurrency", 99}}.dump())["concurrency"] ==
          6);
  }

  SECTION("omitted keys keep their previous value") {
    auto again = data(ctx.ptr, "download.configure", json{{"concurrency", 2}}.dump());
    CHECK(again["dir"] == target);
    CHECK(again["userAgent"] == "yinxia/test");
    CHECK(again["maxBytesPerSecond"] == 1024);
  }

  SECTION("a custom Unicode folder is returned as UTF-8") {
    const std::string unicodeTarget = target + "/\xe9\x9f\xb3\xe4\xb9\x90";
    auto result = data(ctx.ptr, "download.configure",
                       json{{"dir", unicodeTarget}}.dump());
    CHECK(result["dir"] == unicodeTarget);
  }

  SECTION("a negative rate limit is a parameter error") {
    CHECK(errorCode(ctx.ptr, "download.configure",
                    json{{"maxBytesPerSecond", -1}}.dump()) == "invalid_arg");
  }
}

TEST_CASE("download.configure registers an existing download dir as a music folder",
          "[ffi][download]") {
  // FR-3.1「下载完成即入库」：下载目录在盘上、却不在任何音乐目录之下时，启动时
  // 的这一步把它登记成库根（design.md §18.8 落地注）。手机上的下载目录是应用
  // 私有目录，用户没法自己加；Windows 上音乐目录不包含下载目录时是同一条路。
  TempDir dir;
  Ctx ctx;
  EventSink sink;
  openCtx(ctx, dir, sink);

  const auto target = (dir.path / "Yinxia").string();
  // 新装机：目录还没建出来，不登记（之后每次扫描都会因为根目录不存在而失败）。
  CHECK(data(ctx.ptr, "download.configure", json{{"dir", target}}.dump())["dir"] == target);
  CHECK(data(ctx.ptr, "library.roots")["items"].empty());
  CHECK(sink.ofType("library.changed").empty());

  SECTION("once the folder exists the next configure registers it once") {
    std::filesystem::create_directories(target);
    data(ctx.ptr, "download.configure", json{{"dir", target}}.dump());
    const auto roots = data(ctx.ptr, "library.roots")["items"];
    REQUIRE(roots.size() == 1);
    CHECK(roots[0]["kind"] == "local");
    CHECK(roots[0]["enabled"] == true);
    CHECK(std::filesystem::weakly_canonical(roots[0]["path"].get<std::string>()) ==
          std::filesystem::weakly_canonical(target));
    // 设置页的目录清单靠这条事件刷新。
    const auto changed = sink.ofType("library.changed");
    REQUIRE(changed.size() == 1);
    CHECK(changed[0]["scope"] == "roots");

    // 每次启动都会再 configure 一遍：不会重复登记，也不再发事件。
    data(ctx.ptr, "download.configure", json{{"dir", target}}.dump());
    CHECK(data(ctx.ptr, "library.roots")["items"].size() == 1);
    CHECK(sink.ofType("library.changed").size() == 1);
  }

  SECTION("a download dir already inside a music folder adds no second root") {
    data(ctx.ptr, "library.addRoot", json{{"path", dir.path.string()}}.dump());
    std::filesystem::create_directories(target);
    data(ctx.ptr, "download.configure", json{{"dir", target}}.dump());
    const auto roots = data(ctx.ptr, "library.roots")["items"];
    REQUIRE(roots.size() == 1);
    CHECK(roots[0]["path"] == dir.path.string());
    CHECK(sink.ofType("library.changed").empty());
  }
}

TEST_CASE("the download methods are all registered", "[ffi][download]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  for (const char* method :
       {"download.enqueue", "download.pause", "download.resume", "download.cancel",
        "download.remove", "download.list", "download.configure"}) {
    INFO(method);
    // 没注册的话错误码是 method_not_found；这里只要不是它就说明接上了。
    auto res = call(ctx.ptr, method, "{}");
    if (res["ok"] == false) {
      CHECK(res["error"]["code"] != "method_not_found");
    }
  }
}

TEST_CASE("download.enqueue accepts kind=l2 with headers and validates both", "[ffi][download][l2]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  data(ctx.ptr, "download.configure", json{{"dir", (dir.path / "Music").string()}}.dump());

  auto enq = data(ctx.ptr, "download.enqueue",
                  json{{"sourceId", "yinxia-l2"},
                       {"remoteId", "srv-track-1"},
                       {"url", "http://nas:8720/api/v1/tracks/srv-track-1/stream"},
                       {"format", "flac"},
                       {"title", "Song"},
                       {"kind", "l2"},
                       {"headers", {{"Authorization", "Bearer tok"}}}}
                      .dump());
  auto list = data(ctx.ptr, "download.list");
  REQUIRE(list["items"].size() == 1);
  CHECK(list["items"][0]["id"] == enq["id"]);
  CHECK(list["items"][0]["kind"] == "l2");
  CHECK(list["items"][0]["sourceId"] == "yinxia-l2");
  CHECK_FALSE(list["items"][0].contains("headers")); // token 不回显

  // 缺省 kind 是 source；headers 不要求。
  data(ctx.ptr, "download.enqueue",
       json{{"sourceId", "jamendo"},
            {"remoteId", "42"},
            {"url", "http://x/42.mp3"},
            {"format", "mp3"},
            {"title", "T"}}
           .dump());
  list = data(ctx.ptr, "download.list");
  REQUIRE(list["items"].size() == 2);
  // 列表按入队时间倒序，按 sourceId 找。
  auto bySource = [&](const char* sid) -> json {
    for (const auto& it : list["items"]) {
      if (it["sourceId"] == sid) return it;
    }
    FAIL("no download with sourceId " << sid);
    return json::object();
  };
  CHECK(bySource("jamendo")["kind"] == "source");
  CHECK(bySource("yinxia-l2")["kind"] == "l2");

  CHECK(errorCode(ctx.ptr, "download.enqueue",
                  json{{"sourceId", "yinxia-l2"},
                       {"remoteId", "r"},
                       {"url", "http://nas/x"},
                       {"format", "flac"},
                       {"title", "T"},
                       {"kind", "l2"}}
                      .dump()) == "invalid_arg"); // 没带 headers
  CHECK(errorCode(ctx.ptr, "download.enqueue",
                  json{{"sourceId", "s"},
                       {"remoteId", "r"},
                       {"url", "http://nas/x"},
                       {"format", "flac"},
                       {"title", "T"},
                       {"kind", "weird"}}
                      .dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "download.enqueue",
                  json{{"sourceId", "s"},
                       {"remoteId", "r"},
                       {"url", "http://nas/x"},
                       {"format", "flac"},
                       {"title", "T"},
                       {"headers", {{"Authorization", 1}}}}
                      .dump()) == "invalid_arg");
  // 下载页和 removeAlbum 按这个分组照常可用。
  auto removed = data(ctx.ptr, "download.removeAlbum", json{{"artist", ""}, {"album", ""}}.dump());
  CHECK(removed["removed"] == 2);
}
