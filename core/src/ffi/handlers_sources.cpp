// design.md §19.3 / §19.12：账号只存配置，凭证由客户端的系统库保管。
#include "handlers_sources.h"

#include <array>
#include <optional>

#include "db/repo_changelog.h"
#include "db/repo_roots.h"
#include "handlers_common.h"
#include "sync/change.h"
#include "sync/clock.h"
#include "util/uuidv7.h"

namespace yinxia::core::ffi {
namespace {

std::string requireAccount(CoreContext& ctx, const std::string& id, const std::string& kind) {
  auto st = ctx.db().prepare("SELECT kind,config FROM accounts WHERE id=?");
  st.bindText(1, id);
  if (!st.step() || st.columnText(0) != kind)
    throw std::runtime_error("invalid_arg: incompatible storage account");
  return Json::parse(st.columnText(1)).value("baseUrl", std::string{});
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
  st.bindInt64(6, boolOr(args, "useForSync", true));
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
  const auto base = requireAccount(ctx, account, kind);
  const auto locator = optString(args, "locator").value_or("");
  const bool valid = kind == "gdrive" ? driveFolder(path, locator) :
      kind == "webdav" && path.starts_with("webdav+") && webUrl(path.substr(7)) &&
          path == "webdav+" + base + encodeLocator(locator);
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
  st.bindInt64(8, optInt(args, "priority").value_or(kind == "gdrive" ? 30 : 20));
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
    const auto base = requireAccount(ctx, *id, root->kind);
    const bool valid = root->kind == "gdrive" ?
        driveFolder(root->path, root->locator.value_or("")) :
        root->kind == "webdav" && root->path == "webdav+" + base + encodeLocator(root->locator.value_or(""));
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
}
