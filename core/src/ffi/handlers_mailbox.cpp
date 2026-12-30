#include "handlers_mailbox.h"

#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

#include "handlers_common.h"
#include "db/repo_meta.h"
#include "sync/library.h"
#include "sync/mailbox.h"
#include "sync/pull.h"
#include "util/base64.h"

namespace yinxia::core::ffi {
namespace {

// 没设密钥就是「同步没开」：按参数错误报，而不是 internal。
sync::Mailbox mailboxOf(CoreContext& ctx) {
  if (!ctx.hasSyncKey()) throw std::runtime_error("invalid_arg: sync key is not set");
  sync::Mailbox mb;
  mb.key = ctx.syncKey();
  mb.libraryId = ctx.syncLibraryId();
  mb.deviceId = ctx.deviceId();
  mb.appVersion = ctx.appVersion();
  return mb;
}

std::vector<std::string> excludeEntitiesArg(const Json& args) {
  std::vector<std::string> out;
  if (!args.is_object()) return out;
  auto it = args.find("excludeEntities");
  if (it == args.end() || it->is_null()) return out;
  if (!it->is_array()) throw std::runtime_error("invalid_arg: excludeEntities must be an array of strings");
  for (const auto& v : *it) {
    if (!v.is_string() || v.get<std::string>().empty()) {
      throw std::runtime_error("invalid_arg: excludeEntities must be an array of strings");
    }
    out.push_back(v.get<std::string>());
  }
  return out;
}

// `sync.peers.touch` 的 locations：账号 id 的数组，整份替换对端台账里的记录。
// 缺省 / null = 不动；空数组合法（清掉）；元素必须是**非空**字符串。
std::optional<std::vector<std::string>> locationsArg(const Json& args) {
  if (!args.is_object()) return std::nullopt;
  auto it = args.find("locations");
  if (it == args.end() || it->is_null()) return std::nullopt;
  if (!it->is_array()) {
    throw std::runtime_error("invalid_arg: locations must be an array of strings");
  }
  std::vector<std::string> out;
  out.reserve(it->size());
  for (const auto& v : *it) {
    if (!v.is_string() || v.get<std::string>().empty()) {
      throw std::runtime_error("invalid_arg: locations must be an array of strings");
    }
    out.push_back(v.get<std::string>());
  }
  return out;
}

std::string requireBase64(const Json& args, const char* key) {
  auto text = requireString(args, key);
  if (!util::base64Decode(text)) {
    throw std::runtime_error(std::string("invalid_arg: ") + key + " must be base64");
  }
  return text;
}

sync::SyncKey keyFromBase64(const std::string& text) {
  auto raw = util::base64Decode(text);
  if (!raw || raw->size() != sync::SyncKey{}.size()) {
    throw std::runtime_error("invalid_arg: key must be the base64 of 32 bytes");
  }
  sync::SyncKey key;
  std::memcpy(key.data(), raw->data(), key.size());
  return key;
}

// 解文件的两条路（ingest / openMeta）把 CryptoError 翻成错误码。坏格式（魔数 / 长度
// 不对）和认证失败对调用方的处置一样——跳过这个文件、不推进游标、记日志（§19.10.4
// 落地注），所以都报 tampered，只在消息里保留区别；invalid_arg 留给「参数本身不对」。
template <typename F>
auto openGuarded(F&& f) -> decltype(f()) {
  try {
    return f();
  } catch (const sync::CryptoError& e) {
    const bool badFormat = e.reason() == sync::CryptoError::Reason::kBadFormat;
    throw std::runtime_error(std::string("tampered: ") + (badFormat ? "not a yxs file: " : "") +
                             e.what());
  }
}

} // namespace

Json handleSyncLibraryCreate(CoreContext& ctx, const Json& args) {
  auto created = sync::createLibrary(requireString(args, "passphrase"), ctx.deviceId());
  return Json{{"libraryJson", created.json},
              {"libraryId", created.header.libraryId},
              {"key", util::base64Encode(std::string_view(
                          reinterpret_cast<const char*>(created.key.data()), created.key.size()))}};
}

Json handleSyncLibraryUnlock(CoreContext& /*ctx*/, const Json& args) {
  const auto text = requireString(args, "libraryJson");
  auto header = sync::parseLibraryJson(text); // 坏文件在这里就抛 invalid_arg
  auto key = sync::unlockLibrary(text, requireString(args, "passphrase"));
  if (!key) return Json{{"ok", false}, {"key", nullptr}, {"libraryId", header.libraryId}};
  return Json{{"ok", true},
              {"key", util::base64Encode(std::string_view(
                          reinterpret_cast<const char*>(key->data()), key->size()))},
              {"libraryId", header.libraryId}};
}

Json handleSyncKeySet(CoreContext& ctx, const Json& args) {
  auto key = keyFromBase64(requireString(args, "key"));
  const auto libraryId = requireString(args, "libraryId");
  const auto appVersion = optString(args, "appVersion").value_or("");
  auto& db = ctx.db();
  auto txn = db.begin();
  const auto previous = db::getMeta(db, sync::kMetaLibraryId);
  if (previous && *previous != libraryId) {
    // 换了库：旧库的发布进度、对端台账和接力行都不再有意义。
    sync::clearPublishCursors(db);
    db.prepare("DELETE FROM sync_peers").step();
    db.prepare("DELETE FROM now_playing").step();
  }
  db::setMeta(db, sync::kMetaLibraryId, libraryId);
  txn.commit();
  ctx.setSyncKey(key, libraryId, appVersion);
  return Json{{"ok", true}, {"libraryId", libraryId}};
}

Json handleSyncKeyClear(CoreContext& ctx, const Json& /*args*/) {
  ctx.clearSyncKey();
  return Json{{"ok", true}};
}

Json handleSyncMailboxBuild(CoreContext& ctx, const Json& args) {
  const int64_t afterSeq = requireInt(args, "afterSeq");
  if (afterSeq < 0) throw std::runtime_error("invalid_arg: afterSeq must be >= 0");
  const int64_t limit = intOr(args, "limit", sync::kSegmentDefault);
  auto seg = sync::buildSegment(ctx.db(), mailboxOf(ctx), afterSeq, limit, excludeEntitiesArg(args));
  if (seg.count == 0) return Json{{"name", nullptr}, {"data", nullptr}, {"from", 0}, {"to", 0}, {"count", 0}};
  return Json{{"name", seg.name},
              {"data", util::base64Encode(seg.data)},
              {"from", seg.from},
              {"to", seg.to},
              {"count", seg.count}};
}

Json handleSyncMailboxSnapshot(CoreContext& ctx, const Json& args) {
  int64_t upTo = optInt(args, "upTo").value_or(sync::latestSeq(ctx.db()));
  if (upTo < 0) throw std::runtime_error("invalid_arg: upTo must be >= 0");
  auto snap = sync::buildSnapshot(ctx.db(), mailboxOf(ctx), upTo, excludeEntitiesArg(args));
  return Json{{"name", snap.name},
              {"data", util::base64Encode(snap.data)},
              {"upTo", snap.upTo},
              {"count", snap.count}};
}

Json handleSyncMailboxIngest(CoreContext& ctx, const Json& args) {
  const auto author = requireString(args, "author");
  const auto name = requireString(args, "name");
  auto bytes = util::base64Decode(requireBase64(args, "data"));
  auto result = openGuarded([&] {
    return sync::ingest(ctx.db(), mailboxOf(ctx), author, name,
                        std::string_view(reinterpret_cast<const char*>(bytes->data()), bytes->size()));
  });
  Json results = Json::array();
  for (const auto& o : result.report.outcomes) {
    Json j{{"index", o.index}, {"entityId", o.entityId}, {"status", sync::toString(o.status)}};
    if (o.status == sync::ApplyStatus::kFailed) j["error"] = o.error;
    results.push_back(std::move(j));
  }
  return Json{{"applied", result.report.applied},
              {"stale", result.report.stale},
              {"duplicate", result.report.duplicate},
              {"unresolved", result.report.unresolved},
              {"failed", result.report.failed},
              {"from", result.from},
              {"to", result.to},
              {"total", result.total},
              {"skipped", result.skipped},
              {"results", std::move(results)}};
}

Json handleSyncMailboxSealMeta(CoreContext& ctx, const Json& args) {
  const auto name = requireString(args, "name");
  if (!args.is_object() || !args.contains("body") || !args.at("body").is_object()) {
    throw std::runtime_error("invalid_arg: body must be an object");
  }
  return Json{{"data", util::base64Encode(sync::sealMeta(mailboxOf(ctx), name, args.at("body")))}};
}

Json handleSyncMailboxOpenMeta(CoreContext& ctx, const Json& args) {
  const auto author = requireString(args, "author");
  const auto name = requireString(args, "name");
  auto bytes = util::base64Decode(requireBase64(args, "data"));
  Json body = openGuarded([&] {
    return sync::openMeta(mailboxOf(ctx), author, name,
                          std::string_view(reinterpret_cast<const char*>(bytes->data()), bytes->size()));
  });
  return Json{{"body", std::move(body)}};
}

Json handleSyncPubCursor(CoreContext& ctx, const Json& args) {
  return Json{{"seq", sync::getPublishCursor(ctx.db(), requireString(args, "accountId"))},
              {"latestSeq", sync::latestSeq(ctx.db())},
              {"logRows", sync::syncLogRows(ctx.db())}};
}

Json handleSyncPubCursorSet(CoreContext& ctx, const Json& args) {
  const auto accountId = requireString(args, "accountId");
  const int64_t seq = requireInt(args, "seq");
  if (seq < 0) throw std::runtime_error("invalid_arg: seq must be >= 0");
  auto txn = ctx.db().begin();
  sync::setPublishCursor(ctx.db(), accountId, seq);
  txn.commit();
  return Json{{"ok", true}, {"seq", seq}};
}

Json handleSyncPubCursorClear(CoreContext& ctx, const Json& /*args*/) {
  auto txn = ctx.db().begin();
  const int64_t removed = sync::clearPublishCursors(ctx.db());
  txn.commit();
  return Json{{"removed", removed}};
}

Json handleSyncPeersList(CoreContext& ctx, const Json& /*args*/) {
  Json items = Json::array();
  for (const auto& p : sync::listPeers(ctx.db())) {
    Json locations = Json::array();
    for (const auto& id : p.locations) locations.push_back(id);
    items.push_back(Json{{"deviceId", p.deviceId},
                         {"name", p.name},
                         {"platform", p.platform},
                         {"lastSeq", p.lastSeq},
                         {"ackedSeq", p.ackedSeq},
                         {"lastSeenAt", p.lastSeenAt},
                         {"hidden", p.hidden},
                         {"locations", std::move(locations)}});
  }
  return Json{{"items", std::move(items)}};
}

Json handleSyncPeersTouch(CoreContext& ctx, const Json& args) {
  sync::PeerInfo info;
  info.deviceId = requireString(args, "deviceId");
  info.name = optString(args, "name");
  info.platform = optString(args, "platform");
  info.lastSeenAt = optInt(args, "lastSeenAt");
  info.ackedSeq = optInt(args, "ackedSeq");
  info.locations = locationsArg(args);
  auto txn = ctx.db().begin();
  sync::touchPeer(ctx.db(), info);
  txn.commit();
  return Json{{"ok", true}};
}

Json handleSyncPeersHide(CoreContext& ctx, const Json& args) {
  auto txn = ctx.db().begin();
  sync::setPeerHidden(ctx.db(), requireString(args, "deviceId"), requireBool(args, "hidden"));
  txn.commit();
  return Json{{"ok", true}};
}

Json handleSyncPeersRemove(CoreContext& ctx, const Json& args) {
  auto txn = ctx.db().begin();
  sync::removePeer(ctx.db(), requireString(args, "deviceId"));
  txn.commit();
  return Json{{"ok", true}};
}

Json handleSyncRotateDeviceId(CoreContext& ctx, const Json& /*args*/) {
  sync::RotatedDevice rotated;
  {
    auto txn = ctx.db().begin();
    rotated = sync::rotateDeviceId(ctx.db());
    txn.commit();
  }
  ctx.setDeviceId(rotated.deviceId);
  return Json{{"deviceId", rotated.deviceId}, {"previous", rotated.previous}};
}

} // namespace yinxia::core::ffi
