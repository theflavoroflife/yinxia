// 覆盖远程根的同步（design.md §19.10.7，实体 roots）和 root: 身份：
//   1) handler 侧：只发布同步开着的远程根、只在定义真的变了时发布、从不带凭证；
//      本地根永不发布；移除写 delete 行 + 墓碑；
//   2) apply 侧：新根按本机有没有账号落 ready / needs_auth；改名走 LWW；删除按
//      §19.2 #21；墓碑挡住更早的改名；
//   3) 两台设备各自挂了同一个文件夹（id 不同）时收敛到同一个 id；
//   4) 远程根的曲目带 root: 引用，接收方按 (root id, path) 找回自己的行。
//
// 注意：TEST_CASE 名字一律 ASCII（design.md §16.7 第 4 条踩坑记录）。
#include "ffi_test_util.h"

#include <optional>
#include <string>
#include <vector>

#include "db/migrations.h"
#include "db/repo_changelog.h"
#include "db/repo_favorites.h"
#include "db/repo_meta.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"
#include "db/track_identity.h"
#include "sync/apply.h"
#include "sync/mailbox.h"

using yinxia::Json;
using namespace yinxia::db;
using namespace yinxia::sync;
using namespace yxtest;

namespace {

constexpr const char* kNasPath = "webdav+https://nas.test/dav/music";

void addAccount(Database& db, const std::string& id, const std::string& kind,
                 const std::string& identity) {
  auto st = db.prepare(
      "INSERT INTO accounts (id, kind, display_name, identity, config, use_for_sync, created_at) "
      "VALUES (?, ?, 'NAS', ?, '{}', 1, 1)");
  st.bindText(1, id);
  st.bindText(2, kind);
  st.bindText(3, identity);
  st.step();
}

// 一个带 NAS 账号的库；设备 id 固定，断言里要用。r1 是本地根。
Database rootsDb() {
  Database db = Database::open(":memory:");
  migrate(db);
  setMeta(db, kMetaDeviceId, "dev-b");
  addAccount(db, "acct-1", "webdav", "https://nas.test/dav/|listener");
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('r1', '/m', 1, 0)").step();
  return db;
}

// 一条 roots upsert：NAS 上的一个文件夹（每个 id 一个路径，免得用例之间撞上）、带
// NAS 账号提示。[extra] 覆盖 payload 的键。
Change rootUpsert(const std::string& id, int64_t at, const std::string& dev, int64_t rev = 1,
                  const Json& extra = Json::object()) {
  Change c;
  c.entity = std::string(kEntityRoots);
  c.entityId = id;
  c.op = "upsert";
  c.rev = rev;
  c.updatedAt = at;
  c.deviceId = dev;
  c.payload = Json{{"kind", "webdav"},
                   {"path", "webdav+https://nas.test/dav/" + id},
                   {"locator", "music"},
                   {"displayName", "Folder " + id},
                   {"priority", 20},
                   {"accountHint", {{"kind", "webdav"}, {"identity", "https://nas.test/dav/|listener"}}}};
  for (auto it = extra.begin(); it != extra.end(); ++it) (*c.payload)[it.key()] = it.value();
  return c;
}

Change rootDelete(const std::string& id, int64_t at, const std::string& dev, int64_t rev = 1) {
  Change c;
  c.entity = std::string(kEntityRoots);
  c.entityId = id;
  c.op = "delete";
  c.rev = rev;
  c.updatedAt = at;
  c.deviceId = dev;
  return c;
}

ApplyReport apply(Database& db, std::initializer_list<Change> changes) {
  return applyChanges(db, std::vector<Change>(changes));
}

int64_t count(Database& db, const std::string& sql) {
  auto st = db.prepare(sql);
  st.step();
  return st.columnInt64(0);
}

int64_t loggedRoots(Database& db, const std::string& rootId, const std::string& op) {
  auto st = db.prepare("SELECT COUNT(*) FROM change_log WHERE entity = 'roots' AND entity_id = ? AND op = ?");
  st.bindText(1, rootId);
  st.bindText(2, op);
  st.step();
  return st.columnInt64(0);
}

// 本机自己挂的远程根（不经 handler，直接造行；id / 时间戳由用例指定）。
void mountLocally(Database& db, const std::string& id, const std::string& path, int64_t rev,
                  int64_t updatedAt, const std::string& displayName) {
  auto st = db.prepare(
      "INSERT INTO roots (id, path, enabled, added_at, kind, account_id, display_name, locator, "
      "priority, sync_enabled, state, updated_at, device_id, rev) "
      "VALUES (?, ?, 1, 1, 'webdav', 'acct-1', ?, 'music', 20, 1, 'ready', ?, 'dev-b', ?)");
  st.bindText(1, id);
  st.bindText(2, path);
  st.bindText(3, displayName);
  st.bindInt64(4, updatedAt);
  st.bindInt64(5, rev);
  st.step();
}

std::string addTrack(Database& db, const std::string& rootId, const std::string& path,
                     const std::string& title) {
  ScanTrackInput in;
  in.rootId = rootId;
  in.path = path;
  in.title = title;
  in.artist = "Artist";
  in.album = "Album";
  in.albumArtist = "Artist";
  in.durationMs = 180'000;
  in.size = 10;
  in.mtime = 10;
  auto txn = db.begin();
  auto id = upsertFromScan(db, in, 1, "dev-seed");
  txn.commit();
  return id;
}

SyncKey testKey() {
  SyncKey k{};
  for (size_t i = 0; i < k.size(); ++i) k[i] = static_cast<unsigned char>(i * 5 + 11);
  return k;
}

Mailbox mailboxFor(const std::string& deviceId) {
  Mailbox mb;
  mb.key = testKey();
  mb.libraryId = "lib-1";
  mb.deviceId = deviceId;
  mb.appVersion = "0.2.0";
  return mb;
}

} // namespace

TEST_CASE("roots: handlers publish remote roots only while sync is on and never credentials",
          "[sync][roots][ffi]") {
  TempDir dir;
  Ctx ctx;
  openCtx(ctx, dir);
  const auto call = [&](const char* method, const json& args) {
    return data(ctx.ptr, method, args.dump());
  };
  const auto allChanges = [&] { return data(ctx.ptr, "sync.changes", json{{"afterSeq", 0}}.dump()); };
  const auto rootsRows = [&] {
    std::vector<json> out;
    auto all = allChanges(); // 先接住：不能对着临时对象的子引用做范围 for
    for (const auto& c : all["changes"]) {
      if (c["entity"] == "roots") out.push_back(c);
    }
    return out;
  };
  const auto published = [&] {
    return data(ctx.ptr, "sync.mailbox.build", json{{"afterSeq", 0}}.dump())["count"].get<int64_t>();
  };

  const auto account = call("account.upsert",
                            {{"kind", "webdav"}, {"identity", "https://nas.test/dav/|listener"},
                             {"displayName", "NAS"},
                             {"config", {{"baseUrl", "https://nas.test/dav/"}, {"password", "exclude-me"}}}})["id"];
  const auto rootId = call("library.addRoot",
                           {{"kind", "webdav"}, {"accountId", account}, {"path", kNasPath},
                            {"locator", "music"}, {"displayName", "NAS music"}})["rootId"];
  const auto deviceId = data(ctx.ptr, "sync.status")["deviceId"];

  // 远程根缺省参与同步（§19.11）；payload 是定义 + 账号提示，没有密码。
  CHECK(data(ctx.ptr, "library.roots")["items"][0]["syncEnabled"] == true);
  auto rows = rootsRows();
  REQUIRE(rows.size() == 1);
  CHECK(rows[0]["op"] == "upsert");
  CHECK(rows[0]["rev"] == 1);
  CHECK(rows[0]["deviceId"] == deviceId);
  CHECK(rows[0]["payload"]["kind"] == "webdav");
  CHECK(rows[0]["payload"]["path"] == kNasPath);
  CHECK(rows[0]["payload"]["locator"] == "music");
  CHECK(rows[0]["payload"]["displayName"] == "NAS music");
  CHECK(rows[0]["payload"]["accountHint"]["kind"] == "webdav");
  CHECK(rows[0]["payload"]["accountHint"]["identity"] == "https://nas.test/dav/|listener");
  CHECK(allChanges().dump().find("exclude-me") == std::string::npos);
  CHECK(allChanges().dump().find("baseUrl") == std::string::npos);

  // 改名是定义变了：发布，rev +1。
  call("library.updateRoot", {{"id", rootId}, {"displayName", "Jazz"}});
  rows = rootsRows();
  REQUIRE(rows.size() == 2);
  CHECK(rows[1]["payload"]["displayName"] == "Jazz");
  CHECK(rows[1]["rev"] == 2);
  const auto updatedAt = rows[1]["updatedAt"].get<int64_t>();

  // 启用开关、同步开关不是定义：不发布，updated_at / rev 也不动——不然本机点一下
  // 开关的时间戳会在接收方的 LWW 里压过别的设备真正的改名。
  call("library.updateRoot", {{"id", rootId}, {"enabled", false}});
  call("library.updateRoot", {{"id", rootId}, {"syncEnabled", false}});
  call("library.updateRoot", {{"id", rootId}, {"displayName", "Quiet"}});
  CHECK(rootsRows().size() == 2);
  {
    auto item = data(ctx.ptr, "library.roots")["items"][0];
    CHECK(item["displayName"] == "Quiet");
    CHECK(item["enabled"] == false);
    CHECK(item["syncEnabled"] == false);
    CHECK(item["updatedAt"] == updatedAt);
  }

  auto created = data(ctx.ptr, "sync.library.create", json{{"passphrase", "roots pass"}}.dump());
  data(ctx.ptr, "sync.key.set",
       json{{"key", created["key"]}, {"libraryId", created["libraryId"]}}.dump());
  // 关着同步的根：以前的改名也不再出现在新的发布里。
  CHECK(published() == 0);

  // 重新打开同步：发一份完整定义，之前的行也重新可发。
  call("library.updateRoot", {{"id", rootId}, {"syncEnabled", true}});
  rows = rootsRows();
  REQUIRE(rows.size() == 3);
  CHECK(rows[2]["payload"]["displayName"] == "Quiet");
  CHECK(rows[2]["rev"] == 3);
  CHECK(published() == 3);

  // 本地根永不发布。
  const auto local = call("library.addRoot", {{"path", (dir.path / "music").string()}})["rootId"];
  CHECK(rootsRows().size() == 3);

  // 移除：delete 行带着整份定义；三条 upsert 随之行被删而不再发布。
  call("library.removeRoot", {{"rootId", rootId}});
  rows = rootsRows();
  REQUIRE(rows.size() == 4);
  CHECK(rows[3]["op"] == "delete");
  CHECK(rows[3]["rev"] == 4);
  CHECK(rows[3]["payload"]["displayName"] == "Quiet");
  CHECK(rows[3]["payload"]["path"] == kNasPath);
  CHECK(published() == 1);
  {
    auto items = data(ctx.ptr, "library.roots")["items"];
    REQUIRE(items.size() == 1);
    CHECK(items[0]["id"] == local.get<std::string>());
  }

  // 删过的根不能被更早的 upsert 复活（墓碑）。
  auto replay = data(ctx.ptr, "sync.apply", json{{"changes", json::array({rows[2]})}}.dump());
  CHECK(replay["stale"] == 1);
  CHECK(data(ctx.ptr, "library.roots")["items"].size() == 1);
}

TEST_CASE("roots: apply creates ready or needs_auth roots, merges renames by LWW and honors tombstones",
          "[sync][roots]") {
  auto db = rootsDb();

  // 本机有提示所指的账号：直接可扫。
  auto c = rootUpsert("r-ready", 1000, "dev-a", 3);
  CHECK(apply(db, {c}).applied == 1);
  auto ready = getRootById(db, "r-ready");
  REQUIRE(ready);
  CHECK(ready->kind == "webdav");
  CHECK(ready->path == "webdav+https://nas.test/dav/r-ready");
  CHECK(ready->locator == std::optional<std::string>("music"));
  CHECK(ready->state == "ready");
  CHECK(ready->enabled);
  CHECK(ready->syncEnabled);
  CHECK(ready->accountId == std::optional<std::string>("acct-1"));
  CHECK(ready->displayName == std::optional<std::string>("Folder r-ready"));
  CHECK(ready->priority == 20);
  CHECK(ready->rev == 3);
  CHECK(ready->updatedAt == 1000);
  CHECK(ready->deviceId == "dev-a");
  CHECK(ready->addedAt == 1000);

  // 本机没有那个账号：待授权、停用，等用户授权。
  c = rootUpsert("r-auth", 1001, "dev-a");
  (*c.payload)["accountHint"] = {{"kind", "gdrive"}, {"identity", "someone@gmail.com"}};
  CHECK(apply(db, {c}).applied == 1);
  auto auth = getRootById(db, "r-auth");
  REQUIRE(auth);
  CHECK(auth->state == "needs_auth");
  CHECK_FALSE(auth->enabled);
  CHECK_FALSE(auth->accountId.has_value());

  // 改名：新的赢（rev 取大 +1），旧的输，一模一样的是重复。
  c = rootUpsert("r-ready", 2000, "dev-a", 1, {{"displayName", "Renamed"}});
  c.rev = 2;
  CHECK(apply(db, {c}).applied == 1);
  ready = getRootById(db, "r-ready");
  REQUIRE(ready);
  CHECK(ready->displayName == std::optional<std::string>("Renamed"));
  CHECK(ready->rev == 4);
  c = rootUpsert("r-ready", 1500, "dev-a", 9, {{"displayName", "Old"}});
  CHECK(apply(db, {c}).stale == 1);
  c = rootUpsert("r-ready", 2000, "dev-a", 2, {{"displayName", "Renamed"}});
  CHECK(apply(db, {c}).duplicate == 1);
  CHECK(getRootById(db, "r-ready")->displayName == std::optional<std::string>("Renamed"));
  CHECK(getRootById(db, "r-ready")->rev == 4);

  // 本机已经授权（UI 绑了账号）的根收到远端改名：账号、启用、同步开关都不动。
  db.prepare("UPDATE roots SET account_id = 'acct-1', state = 'ready', enabled = 1, sync_enabled = 0 "
             "WHERE id = 'r-auth'").step();
  c = rootUpsert("r-auth", 3000, "dev-a", 1, {{"displayName", "Authorized"}});
  CHECK(apply(db, {c}).applied == 1);
  auth = getRootById(db, "r-auth");
  REQUIRE(auth);
  CHECK(auth->accountId == std::optional<std::string>("acct-1"));
  CHECK(auth->enabled);
  CHECK(auth->state == "ready");
  CHECK_FALSE(auth->syncEnabled);
  CHECK(auth->displayName == std::optional<std::string>("Authorized"));

  // 本机后来加了账号：下一条 upsert 顺手把待授权的根绑上、启用。
  c = rootUpsert("r-late", 4000, "dev-a");
  (*c.payload)["accountHint"] = {{"kind", "gdrive"}, {"identity", "someone@gmail.com"}};
  REQUIRE(apply(db, {c}).applied == 1);
  REQUIRE(getRootById(db, "r-late")->state == "needs_auth");
  addAccount(db, "acct-g", "gdrive", "someone@gmail.com");
  c = rootUpsert("r-late", 5000, "dev-a");
  (*c.payload)["accountHint"] = {{"kind", "gdrive"}, {"identity", "someone@gmail.com"}};
  CHECK(apply(db, {c}).applied == 1);
  auto late = getRootById(db, "r-late");
  REQUIRE(late);
  CHECK(late->state == "ready");
  CHECK(late->enabled);
  CHECK(late->accountId == std::optional<std::string>("acct-g"));

  // 形状不对：缺 path、或者本地根的路径。
  c = rootUpsert("r-bad", 1, "dev-a");
  *c.payload = Json{{"kind", "webdav"}};
  auto bad = apply(db, {c});
  CHECK(bad.failed == 1);
  CHECK(bad.outcomes[0].error == "root upsert without kind/path payload");
  c = rootUpsert("r-local", 1, "dev-a");
  (*c.payload)["kind"] = "local";
  CHECK(apply(db, {c}).failed == 1);
  CHECK_FALSE(getRootById(db, "r-bad").has_value());
  CHECK_FALSE(getRootById(db, "r-local").has_value());

  // 删除一个没绑账号、也没扫出过曲目的根：行直接删掉，并记墓碑。
  c = rootUpsert("r-gone", 1000, "dev-a");
  (*c.payload)["accountHint"] = nullptr;
  REQUIRE(apply(db, {c}).applied == 1);
  CHECK(apply(db, {rootDelete("r-gone", 2000, "dev-a", 2)}).applied == 1);
  CHECK_FALSE(getRootById(db, "r-gone").has_value());
  REQUIRE(rootTombstone(db, "r-gone").has_value());
  CHECK(rootTombstone(db, "r-gone")->rev == 2);
  // 更早的改名不许把它复活；同一笔删除再来是重复；比墓碑新的变更照常落地。
  CHECK(apply(db, {rootUpsert("r-gone", 1500, "dev-a", 5)}).stale == 1);
  CHECK_FALSE(getRootById(db, "r-gone").has_value());
  CHECK(apply(db, {rootDelete("r-gone", 2000, "dev-a", 2)}).duplicate == 1);
  CHECK(apply(db, {rootUpsert("r-gone", 3000, "dev-a", 6)}).applied == 1);
  REQUIRE(getRootById(db, "r-gone").has_value());
  CHECK_FALSE(rootTombstone(db, "r-gone").has_value());

  // 删除一个绑了账号的根：留着，只标「其他设备已移除」；之后更早的删除输。
  CHECK(apply(db, {rootDelete("r-ready", 6000, "dev-a", 7)}).applied == 1);
  ready = getRootById(db, "r-ready");
  REQUIRE(ready);
  CHECK(ready->state == "removed_elsewhere");
  CHECK(ready->rev == 8);
  CHECK(ready->enabled);
  CHECK(apply(db, {rootDelete("r-ready", 5500, "dev-a", 9)}).stale == 1);
  // 别的设备没见过这次删除、之后又改了名：名字跟着改，状态仍是已移除。
  CHECK(apply(db, {rootUpsert("r-ready", 7000, "dev-a", 1, {{"displayName", "Late edit"}})}).applied == 1);
  ready = getRootById(db, "r-ready");
  REQUIRE(ready);
  CHECK(ready->state == "removed_elsewhere");
  CHECK(ready->displayName == std::optional<std::string>("Late edit"));
  // 本机没有这个根时收到删除：只记墓碑，挡住更早的 upsert。
  CHECK(apply(db, {rootDelete("r-never", 8000, "dev-a")}).duplicate == 1);
  REQUIRE(rootTombstone(db, "r-never").has_value());
  CHECK(apply(db, {rootUpsert("r-never", 7000, "dev-a")}).stale == 1);
  CHECK_FALSE(getRootById(db, "r-never").has_value());

  // 同一个 id 在两边指的不是同一个文件夹：不动本机的行，也不算失败。
  c = rootUpsert("r-late", 9000, "dev-a");
  (*c.payload)["path"] = "webdav+https://nas.test/dav/elsewhere";
  auto collide = apply(db, {c});
  CHECK(collide.stale == 1);
  CHECK(collide.failed == 0);
  CHECK(getRootById(db, "r-late")->path == "webdav+https://nas.test/dav/r-late");
}

TEST_CASE("roots: a remote root colliding with a local mount converges on a single id",
          "[sync][roots]") {
  auto db = rootsDb();

  // 本机先挂了同一个文件夹，id 比远端的大：改成远端的，曲目跟着挪，收藏不受影响。
  mountLocally(db, "zzz-local", kNasPath, 1, 500, "Mine");
  auto track = addTrack(db, "zzz-local", "a.flac", "Song");
  {
    auto txn = db.begin();
    addFavorite(db, track, trackRefOf(db, track), 600, "dev-b");
    txn.commit();
  }
  auto remote = rootUpsert("aaa-remote", 1000, "dev-a", 2, {{"path", kNasPath}, {"displayName", "Theirs"}});
  CHECK(apply(db, {remote}).applied == 1);
  CHECK_FALSE(getRootById(db, "zzz-local").has_value());
  auto adopted = getRootById(db, "aaa-remote");
  REQUIRE(adopted);
  CHECK(adopted->path == kNasPath);
  CHECK(adopted->kind == "webdav");
  CHECK(adopted->displayName == std::optional<std::string>("Mine")); // 本机起过名字就留着
  CHECK(adopted->accountId == std::optional<std::string>("acct-1"));
  CHECK(adopted->enabled);
  CHECK(adopted->syncEnabled);
  CHECK(adopted->rev == 2);
  CHECK(adopted->updatedAt == 1000);
  CHECK(adopted->deviceId == "dev-a");
  CHECK(count(db, "SELECT COUNT(*) FROM roots WHERE kind <> 'local'") == 1);
  {
    auto st = db.prepare("SELECT root_id FROM tracks WHERE id = ?");
    st.bindText(1, track);
    REQUIRE(st.step());
    CHECK(st.columnText(0) == "aaa-remote");
  }
  CHECK(isFavorite(db, track));
  CHECK(trackRefOf(db, track) == std::optional<std::string>("root:aaa-remote:a.flac"));
  // 收敛完再收到同一份定义：重复。
  CHECK(apply(db, {remote}).duplicate == 1);

  // 本机的 id 更小：留着它，并把本机的定义再发一遍，挂了远端那个 id 的设备会改过来。
  const std::string jazz = "webdav+https://nas.test/dav/jazz";
  mountLocally(db, "aaa-local", jazz, 1, 500, "Local jazz");
  auto bigger = rootUpsert("zzz-remote", 1000, "dev-a", 1, {{"path", jazz}});
  CHECK(apply(db, {bigger}).stale == 1);
  CHECK_FALSE(getRootById(db, "zzz-remote").has_value());
  auto kept = getRootById(db, "aaa-local");
  REQUIRE(kept);
  CHECK(kept->displayName == std::optional<std::string>("Local jazz"));
  CHECK(kept->rev == 2);
  CHECK(kept->updatedAt > 500);
  CHECK(loggedRoots(db, "aaa-local", "upsert") == 1);
  {
    auto st = db.prepare(
        "SELECT rev, device_id, payload FROM change_log WHERE entity = 'roots' AND entity_id = 'aaa-local'");
    REQUIRE(st.step());
    CHECK(st.columnInt64(0) == 2);
    CHECK(st.columnText(1) == "dev-b");
    CHECK(Json::parse(st.columnText(2))["displayName"] == "Local jazz");
  }

  // 本机那行已经是「其他设备已移除」：id 再小也让位给还在用的那个。
  db.prepare("UPDATE roots SET state = 'removed_elsewhere' WHERE id = 'aaa-local'").step();
  auto revive = rootUpsert("zzz-remote", 1500, "dev-a", 3, {{"path", jazz}});
  CHECK(apply(db, {revive}).applied == 1);
  CHECK_FALSE(getRootById(db, "aaa-local").has_value());
  auto revived = getRootById(db, "zzz-remote");
  REQUIRE(revived);
  CHECK(revived->path == jazz);
  CHECK(revived->displayName == std::optional<std::string>("Local jazz"));
  CHECK(revived->state == "removed_elsewhere");

  // 同步关着的本机根撞上远端的：照样改成远端的 id，但保持不同步（本机的选择）。
  mountLocally(db, "mmm-local", "webdav+https://nas.test/dav/off", 0, 500, "Off");
  db.prepare("UPDATE roots SET sync_enabled = 0 WHERE id = 'mmm-local'").step();
  auto off = rootUpsert("bbb-remote", 1000, "dev-a", 1, {{"path", "webdav+https://nas.test/dav/off"}});
  CHECK(apply(db, {off}).applied == 1);
  auto offRoot = getRootById(db, "bbb-remote");
  REQUIRE(offRoot);
  CHECK_FALSE(offRoot->syncEnabled);
  CHECK(loggedRoots(db, "bbb-remote", "upsert") == 0);
  // 同一个路径本机挂着的是别的东西（这里是碰巧同名的本地根）：插不进去，也不该插。
  db.prepare("INSERT INTO roots (id, path, enabled, added_at) VALUES ('lll-local', 'gdrive://folder/x', 1, 1)")
      .step();
  auto gdrive = rootUpsert("aaa-g", 1000, "dev-a");
  (*gdrive.payload)["kind"] = "gdrive";
  (*gdrive.payload)["path"] = "gdrive://folder/x";
  (*gdrive.payload)["accountHint"] = nullptr;
  auto blocked = apply(db, {gdrive});
  CHECK(blocked.stale == 1);
  CHECK(blocked.failed == 0);
  REQUIRE(getRootById(db, "lll-local").has_value());
  CHECK(getRootById(db, "lll-local")->kind == "local");
  CHECK_FALSE(getRootById(db, "aaa-g").has_value());
}

TEST_CASE("roots: remote tracks resolve across devices by root id and path", "[sync][roots][identity]") {
  auto a = rootsDb();
  auto b = rootsDb();
  for (auto* db : {&a, &b}) {
    // 两台设备各自扫出来的 NAS 文件夹：根的 id 相同（随 roots 实体同步过来的）。
    mountLocally(*db, "nas", kNasPath, 1, 1, "NAS");
  }
  auto ta = addTrack(a, "nas", "a.flac", "Song A");
  auto tb = addTrack(b, "nas", "a.flac", "Song B"); // 两边读出来的标签可以不一样
  auto local = addTrack(a, "r1", "a.flac", "Song A");

  // 远程根的曲目：第零级身份。
  CHECK(trackRefOf(a, ta) == std::optional<std::string>("root:nas:a.flac"));
  auto hint = trackHintOf(a, ta);
  REQUIRE(hint);
  CHECK((*hint)["rootId"] == "nas");
  CHECK((*hint)["path"] == "a.flac");
  CHECK((*hint)["title"] == "Song A");
  CHECK(resolveTrack(b, *hint) == std::optional<std::string>(tb));
  auto noRoot = *hint;
  noRoot["rootId"] = "not-here";
  CHECK_FALSE(resolveTrack(b, noRoot).has_value());
  auto noPath = *hint;
  noPath.erase("path");
  CHECK_FALSE(resolveTrack(b, noPath).has_value()); // 标题不同，三级也对不上，不会误落

  // 本地根的曲目不出 root:，hint 里也没有这两个键。
  auto localHint = trackHintOf(a, local);
  REQUIRE(localHint);
  CHECK_FALSE(localHint->contains("rootId"));
  CHECK_FALSE(localHint->contains("path"));
  CHECK(trackRefOf(a, local)->starts_with("fp:"));

  // 收藏往返：A 收藏了 NAS 上的歌，B 落到自己的那一行上。
  {
    auto txn = a.begin();
    addFavorite(a, ta, trackRefOf(a, ta), 1000, "dev-a");
    txn.commit();
  }
  auto seg = buildSegment(a, mailboxFor("dev-a"), 0, kSegmentDefault);
  REQUIRE(seg.count == 1);
  auto result = ingest(b, mailboxFor("dev-b"), "dev-a", seg.name, seg.data);
  CHECK(result.report.applied == 1);
  CHECK(result.report.failed == 0);
  CHECK(isFavorite(b, tb));
}
