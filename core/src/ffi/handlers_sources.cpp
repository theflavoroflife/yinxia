// design.md §19.3 / §19.12：账号只存配置，凭证由客户端的系统库保管。三种账号：
// WebDAV（身份 = baseUrl|用户名，配置带 baseUrl）、Google Drive（身份 = 邮箱）、
// 百度网盘（§19.5.3 落地注：身份 = uk，配置只带应用名；根路径 `baidu://<uk>/…`）。
#include "handlers_sources.h"

#include <algorithm>
#include <array>
#include <optional>
#include <unordered_map>
#include <unordered_set>

#include "db/repo_changelog.h"
#include "db/repo_roots.h"
#include "db/repo_tracks.h"
#include "ffi/event_bus.h"
#include "handlers_common.h"
#include "sync/change.h"
#include "sync/clock.h"
#include "util/uuidv7.h"

namespace yinxia::core::ffi {
namespace {

// design.md §19.3：账号行里和根校验有关的两样——身份（WebDAV 是 baseUrl|用户名，
// Google 是邮箱，百度是 uk）和非机密配置（WebDAV 的 baseUrl、百度的应用名）。
struct AccountRef {
  std::string identity;
  Json config = Json::object();
};

AccountRef requireAccount(CoreContext& ctx, const std::string& id, const std::string& kind) {
  auto st = ctx.db().prepare("SELECT kind,identity,config FROM accounts WHERE id=?");
  st.bindText(1, id);
  if (!st.step() || st.columnText(0) != kind)
    throw std::runtime_error("invalid_arg: incompatible storage account");
  return {st.columnText(1), Json::parse(st.columnText(2))};
}

void bindOpt(db::Statement& st, int index, const std::optional<std::string>& value) {
  if (value) st.bindText(index, *value); else st.bindNull(index);
}

bool webUrl(const std::string& url) {
  const size_t scheme = url.starts_with("https://") ? 8 : url.starts_with("http://") ? 7 : 0;
  const auto authority = url.substr(scheme, url.find('/', scheme) - scheme);
  return scheme && !authority.empty() && authority.find('@') == std::string::npos &&
         url.find_first_of(" ?#\\\r\n\t") == std::string::npos &&
         url.find('\0') == std::string::npos;
}

bool driveFolder(const std::string& path, const std::string& locator) {
  return !locator.empty() && locator != "root" &&
         locator.find_first_not_of(
             "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-") == std::string::npos &&
         path == "gdrive://folder/" + locator;
}

// 百度网盘账号的身份是 uk（用户 ID，一串数字）。根路径 `baidu://<uk>/<应用目录下的
// 相对路径>`：账号根固定是 `/apps/<应用名>`（开放平台只让第三方应用碰这一层，
// design.md §19.5.3），应用名本身记在账号 config 里，不进路径——换一个应用
// 注册（AppKey 变、应用名变）不会让已入库的根对不上。
bool baiduUser(const std::string& uk) {
  return !uk.empty() && uk.size() <= 32 &&
         uk.find_first_not_of("0123456789") == std::string::npos;
}

// 应用名就是开放平台建应用时填的产品名（`/apps/<它>`）。官方限制 0–12 个字
// （汉字 / 字母 / 数字 / 空格 / - / _）；这里只拦住会拼坏路径的字符，合不合法
// 最终由百度说了算——这个值是构建期填的，不是用户现敲的。
bool baiduAppName(const std::string& name) {
  return !name.empty() && name.size() <= 64 && name != "." && name != ".." &&
         name.find_first_of("/\\") == std::string::npos &&
         std::none_of(name.begin(), name.end(), [](unsigned char c) {
           return c < 0x20 || c == 0x7F;
         });
}

std::string baiduRoot(const std::string& uk, const std::string& encodedLocator) {
  return encodedLocator.empty() ? "baidu://" + uk : "baidu://" + uk + "/" + encodedLocator;
}

std::string encodeLocator(std::string_view locator) {
  static constexpr std::string_view safe = "-._~!$&'()*+,;=@";
  static constexpr char hex[] = "0123456789ABCDEF";
  std::string encoded;
  while (!locator.empty()) {
    const auto slash = locator.find('/');
    const auto part = locator.substr(0, slash);
    if (part.empty() || part == "." || part == "..")
      throw std::runtime_error("invalid_arg: invalid remote folder locator");
    for (const unsigned char byte : part) {
      if (byte < 32 || byte == ':' || byte == '\\')
        throw std::runtime_error("invalid_arg: invalid remote folder locator");
      if ((byte >= 'a' && byte <= 'z') || (byte >= 'A' && byte <= 'Z') ||
          (byte >= '0' && byte <= '9') || safe.find(byte) != safe.npos) {
        encoded += static_cast<char>(byte);
      } else {
        encoded += '%';
        encoded += hex[byte >> 4];
        encoded += hex[byte & 15];
      }
    }
    if (slash == locator.npos) break;
    if (slash + 1 == locator.size())
      throw std::runtime_error("invalid_arg: invalid remote folder locator");
    encoded += '/';
    locator.remove_prefix(slash + 1);
  }
  return encoded;
}
}

Json handleAccounts(CoreContext& ctx, const Json&) {
  auto st = ctx.db().prepare(
      "SELECT id,kind,display_name,identity,config,use_for_sync,created_at FROM accounts "
      "ORDER BY created_at,id");
  auto accounts = Json::array();
  while (st.step()) {
    accounts.push_back({{"id", st.columnText(0)}, {"kind", st.columnText(1)},
        {"displayName", st.columnText(2)}, {"identity", st.columnText(3)},
        {"config", Json::parse(st.columnText(4))}, {"useForSync", st.columnInt64(5) != 0},
        {"createdAt", st.columnInt64(6)}});
  }
  return Json{{"accounts", std::move(accounts)}};
}

Json handleAccountUpsert(CoreContext& ctx, const Json& args) {
  const auto kind = requireString(args, "kind");
  const auto identity = requireString(args, "identity");
  const auto name = requireString(args, "displayName");
  const auto cfg = args.value("config", Json::object());
  if (!cfg.is_object()) throw std::runtime_error("invalid_arg: config must be an object");
  Json safe = Json::object();
  if (kind == "webdav") {
    const auto base = requireString(cfg, "baseUrl");
    if (!webUrl(base) || !base.ends_with('/') || !identity.starts_with(base + "|"))
      throw std::runtime_error("invalid_arg: invalid WebDAV identity");
    safe = {{"baseUrl", base}, {"allowCleartext", boolOr(cfg, "allowCleartext", false)},
            {"useProxy", boolOr(cfg, "useProxy", false)}};
    if (const auto pin = optString(cfg, "certFingerprint")) safe["certFingerprint"] = *pin;
  } else if (kind == "gdrive") {
    if (identity.find('@') == std::string::npos)
      throw std::runtime_error("invalid_arg: invalid Google Drive identity");
    // 这个账号的连接走不走代理由客户端定（design.md §19.2 #23，FR-7.7）。
    // Google Drive 在国内基本要代理，缺省走。
    safe = {{"useProxy", boolOr(cfg, "useProxy", true)}};
  } else if (kind == "baidu") {
    // 身份 = uk；config 只留应用名和「走不走代理」（AppKey / SecretKey / 令牌
    // 都在客户端的凭证库里，和 WebDAV 的密码一样不进 accounts 表）。百度网盘
    // 是国内服务，缺省不走代理。
    const auto appName = requireString(cfg, "appName");
    if (!baiduUser(identity) || !baiduAppName(appName))
      throw std::runtime_error("invalid_arg: invalid Baidu Netdisk identity");
    safe = {{"appName", appName}, {"useProxy", boolOr(cfg, "useProxy", false)}};
  } else if (kind == "synology") {
    // 群晖 QuickConnect 只读音乐源：身份 = <qcId>|<username>；密码放客户端凭证库，
    // 这里只保存 qcId 和代理开关，useForSync 强制 false（仅用于浏览和播放）。
    const auto qcId = requireString(cfg, "qcId");
    if (qcId.empty() || qcId.find('/') != std::string::npos ||
        qcId.find('|') != std::string::npos || !identity.starts_with(qcId + "|"))
      throw std::runtime_error("invalid_arg: invalid Synology QuickConnect identity");
    safe = {{"qcId", qcId}, {"useProxy", boolOr(cfg, "useProxy", false)}};
  } else if (kind == "icloud") {
    // iOS 专属 iCloud Drive（方案 A2：Security-Scoped Bookmark + 按需缓存）：
    // identity = 本机书签 ID（UUID），不进跨平台同步（useForSync 强制 false）。
    if (identity.empty() || identity.find('/') != std::string::npos ||
        identity.find('|') != std::string::npos)
      throw std::runtime_error("invalid_arg: invalid iCloud bookmark identity");
    safe = {{"useProxy", false}};
  } else {
    throw std::runtime_error("invalid_arg: unsupported storage kind");
  }
  auto id = optString(args, "id");
  if (id) {
    auto lookup = ctx.db().prepare("SELECT kind,identity FROM accounts WHERE id=?");
    lookup.bindText(1, *id);
    if (!lookup.step() || lookup.columnText(0) != kind || lookup.columnText(1) != identity)
      throw std::runtime_error("invalid_arg: account identity cannot change");
  }
  auto st = ctx.db().prepare(
      "INSERT INTO accounts(id,kind,display_name,identity,config,use_for_sync,created_at) "
      "VALUES(?,?,?,?,?,?,?) ON CONFLICT(kind,identity) DO UPDATE SET "
      "display_name=excluded.display_name,config=excluded.config,use_for_sync=excluded.use_for_sync "
      "RETURNING id");
  st.bindText(1, id.value_or(util::uuidv7()));
  st.bindText(2, kind);
  st.bindText(3, name);
  st.bindText(4, identity);
  st.bindText(5, safe.dump());
  st.bindInt64(6, (kind == "synology" || kind == "icloud") ? 0 : boolOr(args, "useForSync", true));
  st.bindInt64(7, CoreContext::nowMs());
  st.step();
  return Json{{"id", st.columnText(0)}};
}

Json handleAccountRemove(CoreContext& ctx, const Json& args) {
  const auto id = requireString(args, "id");
  auto tx = ctx.db().begin();
  auto roots = ctx.db().prepare("UPDATE roots SET account_id=NULL,state='needs_auth' WHERE account_id=?");
  roots.bindText(1, id);
  roots.step();
  auto account = ctx.db().prepare("DELETE FROM accounts WHERE id=?");
  account.bindText(1, id);
  account.step();
  tx.commit();
  return Json::object();
}

// design.md §19.10.7：远程根的定义进 change_log。调用方已经把 roots 行写好（和这次
// append 在同一个事务里），[before] 是写入前的行（新添加的根传 nullopt）。
//   - 只有 kind≠local 且 sync_enabled=1 的根才发布（§19.10.5）；
//   - 发布的字段（账号提示 / 显示名 / 优先级）和写入前一样、而且之前就在发布的，
//     不写行——启用开关、同步开关本身不是「定义」，不该每点一下就推给别的设备；
//   - 调用方负责在这种「没发布」的写入里保持 updated_at / device_id / rev 不动：
//     否则本机点一下开关的时间戳会在接收方的 LWW 里压过别的设备真正的改名。
// 返回是否写了行。
bool logRootChange(CoreContext& ctx,
                   const std::optional<db::RootRecord>& before,
                   const db::RootRecord& after,
                   db::ChangeOp op) {
  if (after.kind == "local" || !after.syncEnabled) return false;
  if (op == db::ChangeOp::kUpsert && before && before->kind != "local" && before->syncEnabled &&
      db::rootSyncPayload(ctx.db(), *before) == db::rootSyncPayload(ctx.db(), after)) {
    return false;
  }
  db::append(ctx.db(), std::string(sync::kEntityRoots), after.id, op, after.rev, after.updatedAt,
             ctx.deviceId(), db::rootSyncPayload(ctx.db(), after));
  return true;
}

Json addRemoteRoot(CoreContext& ctx, const Json& args) {
  const auto kind = requireString(args, "kind");
  const auto account = requireString(args, "accountId");
  const auto path = requireString(args, "path");
  const auto owner = requireAccount(ctx, account, kind);
  const auto locator = optString(args, "locator").value_or("");
  const bool valid = kind == "gdrive" ? driveFolder(path, locator) :
      kind == "baidu" ? path == baiduRoot(owner.identity, encodeLocator(locator)) :
      kind == "synology" ? path == "synology://" + owner.config.value("qcId", std::string{}) + "/" + encodeLocator(locator) :
      kind == "icloud" ? path == "icloud://" + owner.identity + "/" + encodeLocator(locator) :
      kind == "webdav" && path.starts_with("webdav+") && webUrl(path.substr(7)) &&
          path == "webdav+" + owner.config.value("baseUrl", std::string{}) + encodeLocator(locator);
  if (!valid)
    throw std::runtime_error("invalid_arg: remote root URI does not match folder locator");
  if (auto existing = db::getRootByPath(ctx.db(), path)) {
    if (existing->kind != kind || (existing->accountId && existing->accountId != account))
      throw std::runtime_error("invalid_arg: root belongs to a different account");
    if (!existing->accountId)
      handleRootUpdate(ctx, Json{{"id", existing->id}, {"accountId", account}});
    return Json{{"rootId", existing->id}};
  }
  const auto id = util::uuidv7();
  auto& db = ctx.db();
  auto txn = db.begin();
  auto st = db.prepare(
      "INSERT INTO roots(id,path,enabled,added_at,kind,account_id,display_name,locator,priority,"
      "sync_enabled,state,updated_at,device_id,rev) VALUES(?,?,1,?,?,?,?,?,?,?,'ready',?,?,?)");
  const auto now = sync::nowMs(db);
  // §19.11：远程根缺省参与同步（别的设备看得到这个文件夹，授权后就能播）。
  const bool syncEnabled = boolOr(args, "syncEnabled", true);
  st.bindText(1, id);
  st.bindText(2, path);
  st.bindInt64(3, now);
  st.bindText(4, kind);
  st.bindText(5, account);
  bindOpt(st, 6, optString(args, "displayName"));
  st.bindText(7, locator);
  // 同曲去重按 priority 升序挑（§19.10）：本地 < WebDAV < Google Drive < 百度
  // （非会员限速，能不选它就不选）。
  st.bindInt64(8, optInt(args, "priority").value_or(kind == "gdrive" ? 30 : kind == "baidu" ? 40 : kind == "synology" ? 25 : kind == "icloud" ? 22 : 20));
  st.bindInt64(9, syncEnabled ? 1 : 0);
  st.bindInt64(10, now);
  st.bindText(11, ctx.deviceId());
  st.bindInt64(12, syncEnabled ? 1 : 0); // rev：发布出去的才算一个版本
  st.step();
  logRootChange(ctx, std::nullopt, *db::getRootById(db, id), db::ChangeOp::kUpsert);
  txn.commit();
  return Json{{"rootId", id}};
}

Json handleRootUpdate(CoreContext& ctx, const Json& args) {
  auto root = db::getRootById(ctx.db(), requireString(args, "id"));
  if (!root) throw std::runtime_error("not_found: root");
  const db::RootRecord before = *root;
  if (auto name = optString(args, "displayName")) root->displayName = *name;
  if (auto id = optString(args, "accountId")) {
    const auto owner = requireAccount(ctx, *id, root->kind);
    const auto locator = root->locator.value_or("");
    const bool valid = root->kind == "gdrive" ?
        driveFolder(root->path, locator) :
        root->kind == "baidu" ? root->path == baiduRoot(owner.identity, encodeLocator(locator)) :
        root->kind == "synology" ? root->path == "synology://" + owner.config.value("qcId", std::string{}) + "/" + encodeLocator(locator) :
        root->kind == "icloud" ? root->path == "icloud://" + owner.identity + "/" + encodeLocator(locator) :
        root->kind == "webdav" &&
            root->path == "webdav+" + owner.config.value("baseUrl", std::string{}) + encodeLocator(locator);
    if (!valid)
      throw std::runtime_error("invalid_arg: remote root is outside its account");
    const bool newlyBound = !root->accountId || root->accountId != *id;
    root->accountId = *id;
    root->state = "ready";
    // 绑上账号就能扫：别的设备同步过来的根是「待授权、停用」的，授权完不用再手动
    // 启用一次（§19.10.7 的「授权后可播」）。
    if (newlyBound) root->enabled = true;
  }
  auto state = optString(args, "state").value_or(root->state);
  if (state != "ready" && state != "needs_auth" && state != "removed_elsewhere")
    throw std::runtime_error("invalid_arg: invalid root state");
  if (root->kind != "local" && state == "ready" && !root->accountId)
    throw std::runtime_error("invalid_arg: root needs an account");

  // 先在内存里算出写完之后的那一行，再决定这次写入算不算「定义变了」。
  root->priority = optInt(args, "priority").value_or(root->priority);
  root->syncEnabled = root->kind != "local" && boolOr(args, "syncEnabled", root->syncEnabled);
  const bool publish = (root->kind != "local" && root->syncEnabled) &&
                       (!(before.kind != "local" && before.syncEnabled) ||
                        db::rootSyncPayload(ctx.db(), before) != db::rootSyncPayload(ctx.db(), *root));
  auto& db = ctx.db();
  auto txn = db.begin();
  const auto now = sync::nowMs(db);
  root->rev = publish ? before.rev + 1 : before.rev;
  root->updatedAt = publish ? now : before.updatedAt;
  auto st = db.prepare(
      "UPDATE roots SET display_name=?,priority=?,enabled=?,sync_enabled=?,account_id=?,"
      "state=?,updated_at=?,device_id=?,rev=? WHERE id=?");
  bindOpt(st, 1, root->displayName);
  st.bindInt64(2, root->priority);
  st.bindInt64(3, boolOr(args, "enabled", root->enabled));
  st.bindInt64(4, root->syncEnabled ? 1 : 0);
  bindOpt(st, 5, root->accountId);
  st.bindText(6, state);
  st.bindInt64(7, root->updatedAt);
  st.bindText(8, publish ? ctx.deviceId() : before.deviceId);
  st.bindInt64(9, root->rev);
  st.bindText(10, root->id);
  st.step();
  root->state = state;
  logRootChange(ctx, before, *root, db::ChangeOp::kUpsert);
  txn.commit();
  return Json::object();
}

namespace {
bool isValidRelativeTrackPath(std::string_view path) {
  if (path.empty()) return false;
  if (path.find_first_of("\\:") != path.npos || path.find('\0') != path.npos ||
      path.ends_with('/')) {
    return false;
  }
  while (!path.empty()) {
    const auto slash = path.find('/');
    const auto part = path.substr(0, slash);
    if (part.empty() || part == "." || part == "..") return false;
    if (slash == path.npos) break;
    path.remove_prefix(slash + 1);
  }
  return true;
}

std::optional<std::string> optNonEmptyString(const Json& obj, const char* key) {
  auto v = optString(obj, key);
  if (v && v->empty()) return std::nullopt;
  return v;
}

std::optional<int64_t> optPositiveInt(const Json& obj, const char* key) {
  auto v = optInt(obj, key);
  if (v && *v <= 0) return std::nullopt;
  return v;
}
} // namespace

// 从对端同步的 Google Drive `catalog.yxs` 批量导入远程目录和曲目元数据：
// 让新设备连上 Google Drive 同步后直接拿到已扫好的全量曲库（无需全量重扫），
// 后续远程扫描按 (path, size, mtime) 增量比对即可直接跳过老歌。
// 绝不回声写进 change_log。每个目录按扫描时间戳（root.lastScanAt，缺省回退 catalog.updatedAt）
// 与本机 roots.last_scan_at 比对：
//   - 对端更旧（rootScanAt < existing.lastScanAt，或本机已扫过而对端无时间戳）：整根跳过，
//     绝不复活本机刚删掉的曲目；
//   - 同时间戳（rootScanAt == existing.lastScanAt）：允许更新存活曲目，不复活墓碑也不删；
//   - 对端更新（rootScanAt > existing.lastScanAt，或本机尚未扫过）：导入新增/更新，并把
//     本机该根下已不在新清单中的旧曲目同步软删除（不写 change_log）。
Json handleRemoteImportCatalog(CoreContext& ctx, const Json& args) {
  const auto accountId = requireString(args, "accountId");
  requireAccount(ctx, accountId, "gdrive");
  const auto rootsIt = args.find("roots");
  const auto tracksIt = args.find("tracks");
  if (rootsIt == args.end() || !rootsIt->is_array() ||
      tracksIt == args.end() || !tracksIt->is_array()) {
    throw std::runtime_error("invalid_arg: roots and tracks must be arrays");
  }
  const int64_t updatedAt = optInt(args, "updatedAt").value_or(0);

  auto& db = ctx.db();
  auto txn = db.begin();
  const int64_t now = sync::nowMs(db);

  struct TargetRoot {
    std::string localId;
    int64_t scanAt = 0;
    bool allowRevive = false;
    bool syncDeletes = false;
  };
  std::unordered_map<std::string, TargetRoot> rootMap;
  std::unordered_map<std::string, std::unordered_set<std::string>> seenByLocalRoot;
  int64_t rootsAdded = 0;
  int64_t rootsMatched = 0;
  int64_t staleRoots = 0;

  for (const auto& r : *rootsIt) {
    if (!r.is_object()) continue;
    const auto remoteId = optNonEmptyString(r, "id");
    const auto kind = optString(r, "kind").value_or("gdrive");
    const auto locator = optNonEmptyString(r, "locator");
    if (!remoteId || kind != "gdrive" || !locator) continue;
    const auto path = optNonEmptyString(r, "path").value_or("gdrive://folder/" + *locator);
    if (!driveFolder(path, *locator)) continue;
    const int64_t rootScanAt = optPositiveInt(r, "lastScanAt").value_or(updatedAt);

    if (auto existing = db::getRootByPath(db, path)) {
      if (existing->kind != "gdrive" ||
          (existing->accountId && *existing->accountId != accountId)) {
        continue;
      }
      // 同步过来的根可能还处于「待授权」状态：绑上本机 Google Drive 账号并启用。
      if (!existing->accountId) {
        auto upd = db.prepare(
            "UPDATE roots SET account_id=?, state='ready', enabled=1 WHERE id=?");
        upd.bindText(1, accountId);
        upd.bindText(2, existing->id);
        upd.step();
      }
      if (existing->lastScanAt > 0 && (rootScanAt <= 0 || rootScanAt < existing->lastScanAt)) {
        // 对端清单比本机上次扫描更旧：直接跳过，避免复活本机刚删掉的歌曲。
        ++staleRoots;
        continue;
      }
      const bool strictlyNewer = existing->lastScanAt == 0 || rootScanAt > existing->lastScanAt;
      const bool syncDeletes = existing->lastScanAt > 0 && rootScanAt > existing->lastScanAt;
      rootMap[*remoteId] = TargetRoot{
          existing->id,
          rootScanAt,
          strictlyNewer,
          syncDeletes,
      };
      if (syncDeletes) {
        seenByLocalRoot.try_emplace(existing->id);
      }
      ++rootsMatched;
      continue;
    }

    // 若本机已删除过该远程目录，且对端清单里的添加/扫描时间不比删除更晚，
    // 直接跳过，避免同步旧 catalog 把已删目录重新插入「复活」。
    const int64_t remoteAddedAt = optPositiveInt(r, "addedAt").value_or(0);
    const int64_t remoteFreshAt = std::max(remoteAddedAt, rootScanAt);
    bool deletedLocally = false;
    {
      auto tomb = db.prepare(
          "SELECT updated_at, payload FROM change_log "
          "WHERE entity='roots' AND op='delete' ORDER BY seq DESC");
      while (tomb.step()) {
        const auto tombAt = tomb.columnInt64(0);
        if (remoteFreshAt > 0 && tombAt < remoteFreshAt) continue;
        const auto raw = tomb.columnText(1);
        if (raw.find(path) != std::string::npos ||
            raw.find(*locator) != std::string::npos) {
          deletedLocally = true;
          break;
        }
      }
    }
    if (deletedLocally) {
      ++staleRoots;
      continue;
    }

    const auto newId = util::uuidv7();
    const int64_t addedAt = remoteAddedAt > 0 ? remoteAddedAt : now;
    const int64_t priority = optInt(r, "priority").value_or(30);
    const auto displayName = optNonEmptyString(r, "displayName");
    auto ins = db.prepare(
        "INSERT INTO roots(id,path,enabled,added_at,kind,account_id,display_name,locator,priority,"
        "sync_enabled,state,updated_at,last_scan_at,device_id,rev) "
        "VALUES(?,?,1,?,'gdrive',?,?,?,?,1,'ready',?,?,?,0)");
    ins.bindText(1, newId);
    ins.bindText(2, path);
    ins.bindInt64(3, addedAt);
    ins.bindText(4, accountId);
    bindOpt(ins, 5, displayName);
    ins.bindText(6, *locator);
    ins.bindInt64(7, priority);
    ins.bindInt64(8, now);
    ins.bindInt64(9, rootScanAt > 0 ? rootScanAt : now);
    ins.bindText(10, ctx.deviceId());
    ins.step();
    rootMap[*remoteId] = TargetRoot{newId, rootScanAt > 0 ? rootScanAt : now, true, false};
    ++rootsAdded;
  }

  int64_t imported = 0;
  int64_t skipped = 0;
  for (const auto& t : *tracksIt) {
    if (!t.is_object()) continue;
    const auto remoteRootId = optNonEmptyString(t, "rootId");
    if (!remoteRootId) continue;
    const auto mapIt = rootMap.find(*remoteRootId);
    if (mapIt == rootMap.end()) continue;

    const auto path = optNonEmptyString(t, "path");
    const auto locator = optNonEmptyString(t, "locator");
    if (!path || !locator || !isValidRelativeTrackPath(*path)) continue;

    const auto& target = mapIt->second;
    if (target.syncDeletes) {
      seenByLocalRoot[target.localId].insert(*path);
    }

    db::ScanTrackInput in;
    in.rootId = target.localId;
    in.path = *path;
    in.contentId = optNonEmptyString(t, "contentId");
    in.title = optString(t, "title").value_or("");
    in.artist = optString(t, "artist").value_or("");
    in.album = optString(t, "album").value_or("");
    in.albumArtist = optString(t, "albumArtist").value_or("");
    in.trackNo = optPositiveInt(t, "trackNo");
    in.discNo = optPositiveInt(t, "discNo");
    in.year = optPositiveInt(t, "year");
    in.genre = optNonEmptyString(t, "genre");
    in.durationMs = std::max<int64_t>(0, intOr(t, "durationMs", 0));
    in.bitrate = optPositiveInt(t, "bitrate");
    in.sampleRate = optPositiveInt(t, "sampleRate");
    in.channels = optPositiveInt(t, "channels");
    in.format = optNonEmptyString(t, "format");
    in.size = std::max<int64_t>(0, intOr(t, "size", 0));
    in.mtime = std::max<int64_t>(0, intOr(t, "mtime", 0));
    in.sourceId = optNonEmptyString(t, "sourceId");
    in.remoteId = optNonEmptyString(t, "remoteId");

    if (db::upsertFromCatalog(db, in, *locator, now, ctx.deviceId(), target.allowRevive)) {
      ++imported;
    } else {
      ++skipped;
    }
  }

  int64_t removed = 0;
  for (const auto& [_, target] : rootMap) {
    if (target.syncDeletes) {
      const auto it = seenByLocalRoot.find(target.localId);
      const auto& seen =
          it != seenByLocalRoot.end() ? it->second : std::unordered_set<std::string>{};
      const auto deletedIds = db::softDeleteMissing(
          db, target.localId, seen, now, ctx.deviceId(), /*writeChangelog=*/false);
      removed += static_cast<int64_t>(deletedIds.size());
    }
    if (target.scanAt > 0) {
      auto st = db.prepare("UPDATE roots SET last_scan_at = MAX(last_scan_at, ?) WHERE id = ?");
      st.bindInt64(1, target.scanAt);
      st.bindText(2, target.localId);
      st.step();
    }
  }

  txn.commit();
  if (imported > 0 || removed > 0 || rootsAdded > 0) {
    ctx.events().emit("library.changed", "", Json{{"scope", "tracks"}});
  }
  return Json{{"rootsAdded", rootsAdded},
              {"rootsMatched", rootsMatched},
              {"staleRoots", staleRoots},
              {"imported", imported},
              {"removed", removed},
              {"skipped", skipped}};
}
}
