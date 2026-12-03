// design.md §19.3 / §19.12：账号只存配置，凭证由客户端的系统库保管。
#include "handlers_sources.h"

#include <array>

#include "db/repo_roots.h"
#include "handlers_common.h"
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
  auto st = ctx.db().prepare(
      "INSERT INTO roots(id,path,enabled,added_at,kind,account_id,display_name,locator,priority,"
      "sync_enabled,updated_at,device_id) VALUES(?,?,1,?,?,?,?,?,?,?,?,?)");
  const auto now = CoreContext::nowMs();
  st.bindText(1, id);
  st.bindText(2, path);
  st.bindInt64(3, now);
  st.bindText(4, kind);
  st.bindText(5, account);
  bindOpt(st, 6, optString(args, "displayName"));
  st.bindText(7, locator);
  st.bindInt64(8, optInt(args, "priority").value_or(kind == "gdrive" ? 30 : 20));
  st.bindInt64(9, boolOr(args, "syncEnabled", false));
  st.bindInt64(10, now);
  st.bindText(11, ctx.deviceId());
  st.step();
  return Json{{"rootId", id}};
}

Json handleRootUpdate(CoreContext& ctx, const Json& args) {
  auto root = db::getRootById(ctx.db(), requireString(args, "id"));
  if (!root) throw std::runtime_error("not_found: root");
  if (auto name = optString(args, "displayName")) root->displayName = *name;
  if (auto id = optString(args, "accountId")) {
    const auto base = requireAccount(ctx, *id, root->kind);
    const bool valid = root->kind == "gdrive" ?
        driveFolder(root->path, root->locator.value_or("")) :
        root->kind == "webdav" && root->path == "webdav+" + base + encodeLocator(root->locator.value_or(""));
    if (!valid)
      throw std::runtime_error("invalid_arg: remote root is outside its account");
    root->accountId = *id;
    root->state = "ready";
  }
  auto state = optString(args, "state").value_or(root->state);
  if (state != "ready" && state != "needs_auth" && state != "removed_elsewhere")
    throw std::runtime_error("invalid_arg: invalid root state");
  if (root->kind != "local" && state == "ready" && !root->accountId)
    throw std::runtime_error("invalid_arg: root needs an account");
  auto st = ctx.db().prepare(
      "UPDATE roots SET display_name=?,priority=?,enabled=?,sync_enabled=?,account_id=?,"
      "state=?,updated_at=?,device_id=? WHERE id=?");
  bindOpt(st, 1, root->displayName);
  st.bindInt64(2, optInt(args, "priority").value_or(root->priority));
  st.bindInt64(3, boolOr(args, "enabled", root->enabled));
  st.bindInt64(4, root->kind != "local" && boolOr(args, "syncEnabled", root->syncEnabled));
  bindOpt(st, 5, root->accountId);
  st.bindText(6, state);
  st.bindInt64(7, CoreContext::nowMs());
  st.bindText(8, ctx.deviceId());
  st.bindText(9, root->id);
  st.step();
  return Json::object();
}
}
