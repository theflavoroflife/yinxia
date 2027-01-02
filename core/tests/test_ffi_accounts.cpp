// design.md §19.3 / §19.5.3：三种存储账号的 account.upsert 校验和远程根的路径
// 规则（WebDAV 的在 test_ffi_scan.cpp 里随扫描一起测，这里管 Google Drive 和
// 百度网盘）。
#include <catch2/catch_test_macros.hpp>

#include <string>

#include "ffi_test_util.h"

using nlohmann::json;
using yxtest::Ctx;
using yxtest::TempDir;
using yxtest::data;
using yxtest::errorCode;
using yxtest::openCtx;

namespace {

json upsert(const char* kind, const std::string& identity, const json& config,
            const std::string& displayName = "Cloud") {
  return json{{"kind", kind}, {"identity", identity}, {"displayName", displayName},
              {"config", config}};
}

} // namespace

TEST_CASE("baidu accounts keep only the app name and roots are relative to the app folder", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  // 身份必须是 uk（纯数字）；config 只留应用名，别的键（哪怕是令牌）一概不存。
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("baidu", "not-a-uk", {{"appName", "yinxia"}}).dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("baidu", "123456", {{"appName", "a/b"}}).dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("baidu", "123456", json::object()).dump()) == "invalid_arg");
  const auto account = data(ctx.ptr, "account.upsert",
                            upsert("baidu", "123456",
                                   {{"appName", "yinxia"}, {"accessToken", "exclude-me"}})
                                .dump())["id"].get<std::string>();
  const auto listed = data(ctx.ptr, "account.list").dump();
  CHECK(listed.find("exclude-me") == std::string::npos);
  const auto saved = data(ctx.ptr, "account.list")["accounts"][0];
  CHECK(saved["config"] == json{{"appName", "yinxia"}, {"useProxy", false}});
  CHECK(saved["identity"] == "123456");

  // 根路径 = baidu://<uk>/<应用目录下的相对路径>（和 WebDAV 一样分段后百分号
  // 编码）；locator 是没编码的那段相对路径。
  const std::string music = "Music/\xE5\x8D\x8E\xE8\xAF\xAD";
  const std::string encoded = "baidu://123456/Music/%E5%8D%8E%E8%AF%AD";
  const auto root = data(ctx.ptr, "library.addRoot",
                         json{{"kind", "baidu"}, {"accountId", account},
                              {"path", encoded},
                              {"locator", music},
                              {"displayName", "\xE5\x8D\x8E\xE8\xAF\xAD"}}
                             .dump())["rootId"];
  const auto row = data(ctx.ptr, "library.roots")["items"][0];
  CHECK(row["id"] == root);
  CHECK(row["kind"] == "baidu");
  CHECK(row["priority"] == 40);
  CHECK(row["locator"] == music);
  CHECK(row["path"] == encoded);

  // 账号根（应用目录本身）：locator 为空，路径没有尾斜杠。
  CHECK_NOTHROW(data(ctx.ptr, "library.addRoot",
                     json{{"kind", "baidu"}, {"accountId", account},
                          {"path", "baidu://123456"}, {"locator", ""}}
                         .dump()));

  // 路径和 locator 对不上、或是别的账号（uk 不同）的路径：拒绝。
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "baidu"}, {"accountId", account},
                       {"path", "baidu://123456/Other"}, {"locator", "Music"}}
                      .dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "baidu"}, {"accountId", account},
                       {"path", "baidu://999/Music"}, {"locator", "Music"}}
                      .dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "baidu"}, {"accountId", account},
                       {"path", "baidu://123456/../x"}, {"locator", "../x"}}
                      .dump()) == "invalid_arg");

  // 同一路径再添加返回同一个根；移除账号后根变成待授权，绑回同 uk 的账号即可恢复。
  const auto again = data(ctx.ptr, "library.addRoot",
                          json{{"kind", "baidu"}, {"accountId", account},
                               {"path", encoded}, {"locator", music}}
                              .dump())["rootId"];
  CHECK(again == root);
  data(ctx.ptr, "account.remove", json{{"id", account}}.dump());
  CHECK(data(ctx.ptr, "library.roots")["items"][0]["state"] == "needs_auth");
  const auto other = data(ctx.ptr, "account.upsert",
                          upsert("baidu", "123456", {{"appName", "yinxia"}}).dump())["id"];
  CHECK_NOTHROW(data(ctx.ptr, "library.updateRoot",
                     json{{"id", root}, {"accountId", other}}.dump()));
  CHECK(data(ctx.ptr, "library.roots")["items"][0]["state"] == "ready");

  // 身份不能改：同一行 upsert 时换了 uk 会被拒。
  auto renamed = upsert("baidu", "654321", {{"appName", "yinxia"}});
  renamed["id"] = other;
  CHECK(errorCode(ctx.ptr, "account.upsert", renamed.dump()) == "invalid_arg");
}

TEST_CASE("google drive accounts reject identities without an email and roots without a folder id", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("gdrive", "not-an-email", json::object()).dump()) == "invalid_arg");
  const auto account = data(ctx.ptr, "account.upsert",
                            upsert("gdrive", "someone@example.com",
                                   {{"accessToken", "exclude-me"}})
                                .dump())["id"].get<std::string>();
  CHECK(data(ctx.ptr, "account.list").dump().find("exclude-me") == std::string::npos);
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "gdrive"}, {"accountId", account},
                       {"path", "gdrive://folder/not a real id"}, {"locator", "not a real id"}}
                      .dump()) == "invalid_arg");
  const auto root = data(ctx.ptr, "library.addRoot",
                         json{{"kind", "gdrive"}, {"accountId", account},
                              {"path", "gdrive://folder/abc-_123"}, {"locator", "abc-_123"}}
                             .dump())["rootId"];
  CHECK(data(ctx.ptr, "library.roots")["items"][0]["priority"] == 30);
  CHECK(root == data(ctx.ptr, "library.roots")["items"][0]["id"].get<std::string>());
}

TEST_CASE("accounts keep the per-account proxy switch and default to on only for google drive", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto id = [](const json& result) { return result["id"].get<std::string>(); };
  // 账号列表按创建时刻排，同一毫秒里建的几个先后不一定：按 id 找。
  const auto configOf = [&](const std::string& accountId) {
    // 列表先落在局部变量上：直接拿 data(...)["accounts"] 当 range，临时对象
    // 在第一轮循环之前就析构了。
    const auto accounts = data(ctx.ptr, "account.list")["accounts"];
    for (const auto& row : accounts) {
      if (row["id"] == accountId) return row["config"];
    }
    return json();
  };

  // design.md §19.2 #23：走不走代理记在账号 config 的 useProxy 里。Google Drive
  // 缺省走，百度网盘和 WebDAV 缺省不走；没带这个键的 upsert 按缺省补上。
  const auto drive = id(data(ctx.ptr, "account.upsert",
                             upsert("gdrive", "someone@example.com", json::object())
                                 .dump()));
  const auto baidu = id(data(ctx.ptr, "account.upsert",
                             upsert("baidu", "123456", {{"appName", "yinxia"}}).dump()));
  const auto dav = id(data(ctx.ptr, "account.upsert",
                           upsert("webdav", "https://dav.example.com/|alice",
                                  {{"baseUrl", "https://dav.example.com/"}})
                               .dump()));
  CHECK(configOf(drive) == json{{"useProxy", true}});
  CHECK(configOf(baidu) == json{{"appName", "yinxia"}, {"useProxy", false}});
  CHECK(configOf(dav) == json{{"baseUrl", "https://dav.example.com/"},
                              {"allowCleartext", false},
                              {"useProxy", false}});
  CHECK(data(ctx.ptr, "account.list")["accounts"].size() == 3);

  // 整行覆盖：重新 upsert 时带上 useProxy=false 才关得上；再 upsert 一次不带
  // 这个键，就回到缺省（所以客户端换别的字段时必须把它原样再发一遍）。
  CHECK(id(data(ctx.ptr, "account.upsert",
                upsert("gdrive", "someone@example.com", {{"useProxy", false}}).dump())) ==
        drive);
  CHECK(configOf(drive) == json{{"useProxy", false}});
  data(ctx.ptr, "account.upsert",
       upsert("gdrive", "someone@example.com", json::object()).dump());
  CHECK(configOf(drive) == json{{"useProxy", true}});

  // 不是布尔值：拒绝。令牌之类的别的键照旧不存。
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("baidu", "999", {{"appName", "yinxia"}, {"useProxy", "yes"}})
                      .dump()) == "invalid_arg");
  const auto proxied = id(data(ctx.ptr, "account.upsert",
                               upsert("baidu", "999",
                                      {{"appName", "yinxia"},
                                       {"useProxy", true},
                                       {"accessToken", "exclude-me"}})
                                   .dump()));
  CHECK(proxied != baidu);
  CHECK(configOf(proxied) == json{{"appName", "yinxia"}, {"useProxy", true}});
  CHECK(data(ctx.ptr, "account.list").dump().find("exclude-me") == std::string::npos);
}

TEST_CASE("library.remote.importCatalog imports gdrive roots and tracks without changelog echo and skips unchanged rows", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto drive = data(ctx.ptr, "account.upsert",
                          upsert("gdrive", "music@example.com", json::object()).dump())["id"]
                         .get<std::string>();
  const auto dav = data(ctx.ptr, "account.upsert",
                        upsert("webdav", "https://dav.example.com/|u",
                               {{"baseUrl", "https://dav.example.com/"}})
                            .dump())["id"]
                       .get<std::string>();

  // 非 gdrive 账号必须拒绝。
  CHECK(errorCode(ctx.ptr, "library.remote.importCatalog",
                  json{{"accountId", dav}, {"roots", json::array()}, {"tracks", json::array()}}
                      .dump()) == "invalid_arg");

  const json catalog = {
      {"accountId", drive},
      {"updatedAt", 1700000100000},
      {"roots",
       json::array({{{"id", "remote-r1"},
                     {"kind", "gdrive"},
                     {"path", "gdrive://folder/folder_abc"},
                     {"displayName", "云端曲库"},
                     {"locator", "folder_abc"},
                     {"priority", 30},
                     {"addedAt", 1700000000000}}})},
      {"tracks",
       json::array({{{"id", "remote-t1"},
                     {"rootId", "remote-r1"},
                     {"path", "Artist/01.flac"},
                     {"locator", "file_001"},
                     {"title", "晴天"},
                     {"artist", "周杰伦"},
                     {"album", "叶惠美"},
                     {"albumArtist", "周杰伦"},
                     {"trackNo", 1},
                     {"durationMs", 269000},
                     {"format", "flac"},
                     {"size", 32000000},
                     {"mtime", 1700000050000}},
                    // 非法路径应被安全跳过，不中断事务。
                    {{"id", "remote-bad"},
                     {"rootId", "remote-r1"},
                     {"path", "../escape.mp3"},
                     {"locator", "file_bad"},
                     {"title", "坏路径"}}})},
  };

  const auto first = data(ctx.ptr, "library.remote.importCatalog", catalog.dump());
  CHECK(first["rootsAdded"] == 1);
  CHECK(first["imported"] == 1);
  CHECK(first["skipped"] == 0);

  // 导入不写 change_log（不会回声推送给其他设备）。
  CHECK(data(ctx.ptr, "sync.changes", R"({"afterSeq":0,"limit":100})")["changes"].empty());

  const auto roots = data(ctx.ptr, "library.roots")["items"];
  REQUIRE(roots.size() == 1);
  CHECK(roots[0]["locator"] == "folder_abc");
  CHECK(roots[0]["displayName"] == "云端曲库");
  CHECK(roots[0]["count"] == 1);

  const auto tracks = data(ctx.ptr, "library.tracks.query", R"({"limit":10})")["items"];
  REQUIRE(tracks.size() == 1);
  CHECK(tracks[0]["title"] == "晴天");
  CHECK(tracks[0]["locator"] == "file_001");
  CHECK(tracks[0]["size"] == 32000000);
  CHECK(tracks[0]["mtime"] == 1700000050000);

  // 重复导入同一份清单：根已命中，曲目全部跳过。
  const auto second = data(ctx.ptr, "library.remote.importCatalog", catalog.dump());
  CHECK(second["rootsAdded"] == 0);
  CHECK(second["rootsMatched"] == 1);
  CHECK(second["imported"] == 0);
  CHECK(second["skipped"] == 1);

  // 对端更新了曲目 mtime 与标题后再次导入：原地更新且不新增重复行。
  auto updated = catalog;
  updated["tracks"][0]["mtime"] = 1700000090000;
  updated["tracks"][0]["title"] = "晴天 (Remastered)";
  const auto third = data(ctx.ptr, "library.remote.importCatalog", updated.dump());
  CHECK(third["imported"] == 1);
  const auto afterUpdate = data(ctx.ptr, "library.tracks.query", R"({"limit":10})")["items"];
  REQUIRE(afterUpdate.size() == 1);
  CHECK(afterUpdate[0]["title"] == "晴天 (Remastered)");
}

TEST_CASE("library.remote.importCatalog syncs deletions from newer catalogs and never resurrects tracks from stale catalogs", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto drive = data(ctx.ptr, "account.upsert",
                          upsert("gdrive", "music@example.com", json::object()).dump())["id"]
                         .get<std::string>();

  auto makeCatalog = [&](int64_t scanAt, const json& tracks) {
    return json{
        {"accountId", drive},
        {"updatedAt", scanAt},
        {"roots",
         json::array({{{"id", "remote-r1"},
                       {"kind", "gdrive"},
                       {"path", "gdrive://folder/folder_sync"},
                       {"displayName", "music"},
                       {"locator", "folder_sync"},
                       {"lastScanAt", scanAt},
                       {"priority", 30},
                       {"addedAt", 1700000000000}}})},
        {"tracks", tracks},
    };
  };
  auto makeTrack = [](const std::string& path, const std::string& loc, const std::string& title) {
    return json{
        {"id", "id-" + loc},
        {"rootId", "remote-r1"},
        {"path", path},
        {"locator", loc},
        {"title", title},
        {"artist", "周杰伦"},
        {"album", "专辑"},
        {"durationMs", 200000},
        {"format", "flac"},
        {"size", 10000000},
        {"mtime", 1700000010000},
    };
  };

  // 1. 初始导入（T=2000）：01.flac 与 02.flac。
  const auto c1 = makeCatalog(2000, json::array({
                                        makeTrack("01.flac", "f1", "晴天"),
                                        makeTrack("02.flac", "f2", "Mojito"),
                                    }));
  const auto r1 = data(ctx.ptr, "library.remote.importCatalog", c1.dump());
  CHECK(r1["rootsAdded"] == 1);
  CHECK(r1["imported"] == 2);
  CHECK(r1["removed"] == 0);
  CHECK(r1["staleRoots"] == 0);

  // 2. 更新的清单（T=3000）：02.flac 已在云端删除，新增 03.flac。
  const auto c2 = makeCatalog(3000, json::array({
                                        makeTrack("01.flac", "f1", "晴天"),
                                        makeTrack("03.flac", "f3", "七里香"),
                                    }));
  const auto r2 = data(ctx.ptr, "library.remote.importCatalog", c2.dump());
  CHECK(r2["rootsMatched"] == 1);
  CHECK(r2["imported"] == 1);
  CHECK(r2["removed"] == 1);
  CHECK(r2["staleRoots"] == 0);
  // 同步删除不写 change_log 回声。
  CHECK(data(ctx.ptr, "sync.changes", R"({"afterSeq":0,"limit":100})")["changes"].empty());

  const auto afterNewer = data(ctx.ptr, "library.tracks.query", R"({"limit":10})")["items"];
  REQUIRE(afterNewer.size() == 2);

  // 3. 过时的清单（T=1500，模拟未重扫的旧手机）：仍含 02.flac，必须整根跳过、绝不复活！
  const auto stale = makeCatalog(1500, json::array({
                                           makeTrack("01.flac", "f1", "晴天"),
                                           makeTrack("02.flac", "f2", "Mojito"),
                                       }));
  const auto r3 = data(ctx.ptr, "library.remote.importCatalog", stale.dump());
  CHECK(r3["staleRoots"] == 1);
  CHECK(r3["imported"] == 0);
  CHECK(r3["removed"] == 0);

  const auto afterStale = data(ctx.ptr, "library.tracks.query", R"({"limit":10})")["items"];
  REQUIRE(afterStale.size() == 2);
  for (const auto& item : afterStale) {
    CHECK(item["path"] != "02.flac");
  }

  // 4. 缺少时间戳的旧清单（updatedAt=0）：本机已扫过，同样跳过不复活。
  auto noTs = c1;
  noTs["updatedAt"] = 0;
  noTs["roots"][0].erase("lastScanAt");
  const auto r4 = data(ctx.ptr, "library.remote.importCatalog", noTs.dump());
  CHECK(r4["staleRoots"] == 1);
  CHECK(r4["imported"] == 0);
  CHECK(data(ctx.ptr, "library.tracks.query", R"({"limit":10})")["items"].size() == 2);
}

TEST_CASE("synology account is read-only and validates QuickConnect identity and roots", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  // 非法 identity（不以 qcId| 开头）必须拒绝。
  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("synology", "other|alice", {{"qcId", "mynas"}}).dump()) == "invalid_arg");

  // 即使传 useForSync: true，核心也强制设为 false。
  auto req = upsert("synology", "mynas|alice", {{"qcId", "mynas"}});
  req["useForSync"] = true;
  const auto id = data(ctx.ptr, "account.upsert", req.dump())["id"].get<std::string>();
  const auto accounts = data(ctx.ptr, "account.list")["accounts"];
  REQUIRE(accounts.size() == 1);
  CHECK(accounts[0]["kind"] == "synology");
  CHECK(accounts[0]["useForSync"] == false);
  CHECK(accounts[0]["config"]["qcId"] == "mynas");

  // 合法根路径通过，且缺省优先级为 25（介于 WebDAV 20 和 Google Drive 30 之间）。
  const auto rootId = data(ctx.ptr, "library.addRoot",
                           json{{"kind", "synology"},
                                {"accountId", id},
                                {"path", "synology://mynas/music/Rock"},
                                {"locator", "music/Rock"},
                                {"displayName", "Rock"}}
                               .dump())["rootId"]
                          .get<std::string>();
  const auto roots = data(ctx.ptr, "library.roots")["items"];
  REQUIRE(roots.size() == 1);
  CHECK(roots[0]["id"] == rootId);
  CHECK(roots[0]["kind"] == "synology");
  CHECK(roots[0]["priority"] == 25);

  // 前导斜杠的 locator 或不匹配的 path 必须拒绝。
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "synology"},
                       {"accountId", id},
                       {"path", "synology://mynas/music"},
                       {"locator", "/music"}}
                      .dump()) == "invalid_arg");
  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "synology"},
                       {"accountId", id},
                       {"path", "synology://other/music"},
                       {"locator", "music"}}
                      .dump()) == "invalid_arg");
}

TEST_CASE("icloud account forces useForSync false and validates bookmark root URI", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);

  CHECK(errorCode(ctx.ptr, "account.upsert",
                  upsert("icloud", "bad/id", json::object()).dump()) == "invalid_arg");

  auto req = upsert("icloud", "bm-1234", json::object());
  req["useForSync"] = true;
  const auto id = data(ctx.ptr, "account.upsert", req.dump())["id"].get<std::string>();
  const auto accounts = data(ctx.ptr, "account.list")["accounts"];
  REQUIRE(accounts.size() == 1);
  CHECK(accounts[0]["kind"] == "icloud");
  CHECK(accounts[0]["useForSync"] == false);

  const auto rootId = data(ctx.ptr, "library.addRoot",
                           json{{"kind", "icloud"},
                                {"accountId", id},
                                {"path", "icloud://bm-1234/Music/Fav"},
                                {"locator", "Music/Fav"},
                                {"displayName", "Fav"},
                                {"syncEnabled", false}}
                               .dump())["rootId"]
                          .get<std::string>();
  const auto roots = data(ctx.ptr, "library.roots")["items"];
  REQUIRE(roots.size() == 1);
  CHECK(roots[0]["id"] == rootId);
  CHECK(roots[0]["kind"] == "icloud");
  CHECK(roots[0]["priority"] == 22);

  CHECK(errorCode(ctx.ptr, "library.addRoot",
                  json{{"kind", "icloud"},
                       {"accountId", id},
                       {"path", "icloud://other/Music"},
                       {"locator", "Music"}}
                      .dump()) == "invalid_arg");
}

TEST_CASE("library.remote.importCatalog does not resurrect a locally deleted gdrive root", "[ffi][accounts]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto drive = data(ctx.ptr, "account.upsert",
                          upsert("gdrive", "music@example.com", json::object()).dump())["id"]
                         .get<std::string>();

  const auto rootId = data(ctx.ptr, "library.addRoot",
                           json{{"kind", "gdrive"},
                                {"accountId", drive},
                                {"path", "gdrive://folder/old_empty"},
                                {"locator", "old_empty"},
                                {"displayName", "music"}}
                               .dump())["rootId"]
                          .get<std::string>();

  // 在本机移除该远程目录（会在 change_log 里写一条 entity='roots' op='delete' 墓碑）。
  data(ctx.ptr, "library.removeRoot",
       json{{"rootId", rootId}, {"deleteTracks", true}}.dump());
  REQUIRE(data(ctx.ptr, "library.roots")["items"].empty());

  // 模拟另一台设备带着删除前的旧 catalog.yxs 同步过来：必须跳过，绝不复活！
  const json staleCatalog = {
      {"accountId", drive},
      {"updatedAt", 1000},
      {"roots",
       json::array({{{"id", "remote-old"},
                     {"kind", "gdrive"},
                     {"path", "gdrive://folder/old_empty"},
                     {"displayName", "music"},
                     {"locator", "old_empty"},
                     {"lastScanAt", 1000},
                     {"addedAt", 900}}})},
      {"tracks", json::array()},
  };
  const auto res = data(ctx.ptr, "library.remote.importCatalog", staleCatalog.dump());
  CHECK(res["rootsAdded"] == 0);
  CHECK(res["staleRoots"] == 1);
  CHECK(data(ctx.ptr, "library.roots")["items"].empty());
}
