#include "handlers_playlist.h"

#include <algorithm>
#include <stdexcept>
#include <string>
#include <vector>

#include "db/fractional_index.h"
#include "db/repo_favorites.h"
#include "db/repo_playlists.h"
#include "db/repo_tracks.h"
#include "db/track_identity.h"
#include "handlers_common.h"
#include "sync/clock.h"

namespace yinxia::core::ffi {
namespace {

Json playlistToJson(const db::PlaylistRecord& p) {
  return Json{
      {"id", p.id},
      {"name", p.name},
      {"sortKey", p.sortKey},
      {"createdAt", p.createdAt},
      {"rev", p.rev},
      {"updatedAt", p.updatedAt},
      {"deviceId", p.deviceId},
      {"deletedAt", optToJson(p.deletedAt)},
      {"localOnly", p.localOnly},
  };
}

Json itemToJson(const db::PlaylistItemRecord& i) {
  return Json{
      {"id", i.id},
      {"playlistId", i.playlistId},
      {"trackId", optToJson(i.trackId)},
      {"trackRef", optToJson(i.trackRef)},
      {"sortKey", i.sortKey},
      {"addedAt", i.addedAt},
      {"rev", i.rev},
      {"updatedAt", i.updatedAt},
      {"deviceId", i.deviceId},
      {"deletedAt", optToJson(i.deletedAt)},
  };
}

Json favoriteToJson(const db::FavoriteRecord& f) {
  return Json{
      {"trackId", f.trackId},
      {"trackRef", optToJson(f.trackRef)},
      {"addedAt", f.addedAt},
      {"rev", f.rev},
      {"updatedAt", f.updatedAt},
      {"deviceId", f.deviceId},
  };
}

// 歌单存在性检查。repo_playlists 对"改不存在的行"抛的是
// "repo_playlists: ..."，那个前缀不在 §4.4 的码表里（会被归成 internal），
// 所以在 handler 这层先查一次，把它变成语义正确的 not_found。
void requirePlaylist(db::Database& db, const std::string& id) {
  auto p = db::getPlaylistById(db, id);
  if (!p || p->deletedAt.has_value()) {
    throw std::runtime_error("not_found: playlist " + id);
  }
}

// 在 items（已按 sort_key 升序）里找 id 对应的下标；找不到返回 npos 语义的 -1。
int64_t indexOfItem(const std::vector<db::PlaylistItemRecord>& items, const std::string& id) {
  for (size_t i = 0; i < items.size(); ++i) {
    if (items[i].id == id) return static_cast<int64_t>(i);
  }
  return -1;
}

} // namespace

Json handlePlaylistList(CoreContext& ctx, const Json& /*args*/) {
  Json items = Json::array();
  for (const auto& p : db::listPlaylists(ctx.db())) items.push_back(playlistToJson(p));
  return Json{{"items", std::move(items)}};
}

Json handlePlaylistCreate(CoreContext& ctx, const Json& args) {
  auto name = requireString(args, "name");
  auto& db = ctx.db();

  auto txn = db.begin();
  // 新歌单排在列表末尾：取当前最后一个 sort_key 往后追加一个。
  auto existing = db::listPlaylists(db);
  std::string sortKey =
      db::keyAfter(existing.empty() ? std::string_view{} : std::string_view(existing.back().sortKey));
  auto id = db::createPlaylist(db, name, sortKey, sync::nowMs(db), ctx.deviceId(),
                               boolOr(args, "localOnly", false));
  txn.commit();
  return Json{{"id", id}, {"sortKey", sortKey}};
}

Json handlePlaylistSetLocalOnly(CoreContext& ctx, const Json& args) {
  auto id = requireString(args, "id");
  auto localOnly = requireBool(args, "localOnly");
  auto& db = ctx.db();

  auto txn = db.begin();
  requirePlaylist(db, id);
  // 关掉「仅本机」时返回的是**新 id**的歌单（§19.11），调用方要拿它替换旧 id。
  auto resultId = db::setPlaylistLocalOnly(db, id, localOnly, sync::nowMs(db), ctx.deviceId());
  txn.commit();
  return Json{{"id", resultId}};
}

Json handlePlaylistRename(CoreContext& ctx, const Json& args) {
  auto id = requireString(args, "id");
  auto name = requireString(args, "name");
  auto& db = ctx.db();

  auto txn = db.begin();
  requirePlaylist(db, id);
  db::renamePlaylist(db, id, name, sync::nowMs(db), ctx.deviceId());
  txn.commit();
  return Json{{"ok", true}};
}

Json handlePlaylistDelete(CoreContext& ctx, const Json& args) {
  auto id = requireString(args, "id");
  auto& db = ctx.db();

  auto txn = db.begin();
  requirePlaylist(db, id);
  db::deletePlaylist(db, id, sync::nowMs(db), ctx.deviceId());
  txn.commit();
  return Json{{"ok", true}};
}

Json handlePlaylistItems(CoreContext& ctx, const Json& args) {
  auto id = requireString(args, "id");
  auto& db = ctx.db();
  requirePlaylist(db, id);

  Json items = Json::array();
  for (const auto& i : db::listItems(db, id)) items.push_back(itemToJson(i));
  return Json{{"items", std::move(items)}};
}

Json handlePlaylistAddItems(CoreContext& ctx, const Json& args) {
  auto id = requireString(args, "id");
  auto trackIds = requireStringArray(args, "trackIds");
  auto after = optString(args, "after"); // 插在这个 item 之后；缺省追加到末尾
  auto& db = ctx.db();

  auto txn = db.begin();
  requirePlaylist(db, id);

  auto existing = db::listItems(db, id);
  std::string prev;
  std::string next; // 空串 = 没有右边界
  if (after) {
    auto at = indexOfItem(existing, *after);
    if (at < 0) {
      throw std::runtime_error("not_found: playlist item " + *after);
    }
    prev = existing[static_cast<size_t>(at)].sortKey;
    if (static_cast<size_t>(at) + 1 < existing.size()) {
      next = existing[static_cast<size_t>(at) + 1].sortKey;
    }
  } else if (!existing.empty()) {
    prev = existing.back().sortKey;
  }

  const int64_t now = sync::nowMs(db);
  Json itemIds = Json::array();
  for (const auto& trackId : trackIds) {
    // 批量插入时每插一条就把 prev 推进到刚生成的 key，保证这一批之间也保持
    // 入参顺序，而不是全挤在同一个区间里互相覆盖。
    std::string key = next.empty() ? db::keyAfter(prev) : db::keyBetween(prev, next);
    // track_ref 是跨设备身份（design.md §5.1），同步时接收方靠它 + hint 找回
    // 自己的曲目；这里不留空，省得同步流水里出现一条没法定位的条目。
    auto itemId = db::addItem(db, id, std::string_view(trackId), db::trackRefOf(db, trackId),
                              key, now, ctx.deviceId());
    itemIds.push_back(itemId);
    prev = key;
  }
  txn.commit();
  return Json{{"ok", true}, {"itemIds", std::move(itemIds)}};
}

Json handlePlaylistRemoveItems(CoreContext& ctx, const Json& args) {
  auto id = requireString(args, "id");
  auto itemIds = requireStringArray(args, "itemIds");
  auto& db = ctx.db();

  auto txn = db.begin();
  requirePlaylist(db, id);
  auto existing = db::listItems(db, id);

  const int64_t now = sync::nowMs(db);
  int64_t removed = 0;
  for (const auto& itemId : itemIds) {
    // 整批要么全成要么全不成：事务没 commit 前抛异常会自动 ROLLBACK，
    // 不会留下"删了一半"的歌单。
    if (indexOfItem(existing, itemId) < 0) {
      throw std::runtime_error("not_found: playlist item " + itemId);
    }
    db::removeItem(db, itemId, now, ctx.deviceId());
    ++removed;
  }
  txn.commit();
  return Json{{"ok", true}, {"removed", removed}};
}

Json handlePlaylistMoveItem(CoreContext& ctx, const Json& args) {
  auto id = requireString(args, "id");
  auto itemId = requireString(args, "itemId");
  auto before = optString(args, "beforeItemId");
  auto after = optString(args, "afterItemId");
  if (before && after) {
    throw std::runtime_error("invalid_arg: beforeItemId and afterItemId are mutually exclusive");
  }
  auto& db = ctx.db();

  auto txn = db.begin();
  requirePlaylist(db, id);
  auto existing = db::listItems(db, id);
  if (indexOfItem(existing, itemId) < 0) {
    throw std::runtime_error("not_found: playlist item " + itemId);
  }
  // 被移动的那条自己不能当锚点，先从候选里摘掉，否则 keyBetween 会拿到
  // 它当前的位置当边界，算出一个"原地不动"的 key。
  existing.erase(std::remove_if(existing.begin(), existing.end(),
                                [&](const db::PlaylistItemRecord& i) { return i.id == itemId; }),
                 existing.end());

  std::string prev;
  std::string next;
  if (after) {
    auto at = indexOfItem(existing, *after);
    if (at < 0) throw std::runtime_error("not_found: playlist item " + *after);
    prev = existing[static_cast<size_t>(at)].sortKey;
    if (static_cast<size_t>(at) + 1 < existing.size()) next = existing[static_cast<size_t>(at) + 1].sortKey;
  } else if (before) {
    auto at = indexOfItem(existing, *before);
    if (at < 0) throw std::runtime_error("not_found: playlist item " + *before);
    next = existing[static_cast<size_t>(at)].sortKey;
    if (at > 0) prev = existing[static_cast<size_t>(at) - 1].sortKey;
  } else if (!existing.empty()) {
    prev = existing.back().sortKey; // 两个锚点都没给 = 挪到末尾
  }

  std::string key = next.empty() ? db::keyAfter(prev) : db::keyBetween(prev, next);
  db::moveItem(db, itemId, key, sync::nowMs(db), ctx.deviceId());
  txn.commit();
  return Json{{"sortKey", key}};
}

Json handleFavoriteSet(CoreContext& ctx, const Json& args) {
  auto trackId = requireString(args, "trackId");
  if (!args.is_object() || !args.contains("value")) {
    throw std::runtime_error("invalid_arg: value is required");
  }
  bool value = boolOr(args, "value", true);
  auto& db = ctx.db();

  auto txn = db.begin();
  // 收藏的对象必须是库里真实存在的曲目——favorites.track_id 上有外键，
  // 不先查的话这里会以 SQLITE_CONSTRAINT 的形式报成 db_error，信息量更少。
  if (!db::getById(db, trackId)) {
    throw std::runtime_error("not_found: track " + trackId);
  }
  const int64_t now = sync::nowMs(db);
  if (value) {
    if (!db::isFavorite(db, trackId)) {
      db::addFavorite(db, trackId, db::trackRefOf(db, trackId), now, ctx.deviceId());
    }
  } else if (db::isFavorite(db, trackId)) {
    // 取消收藏是幂等的：从没收藏过就什么都不做（repo 层会抛，但对"把它设成
    // 未收藏"这个意图来说，结果已经满足了）。
    db::removeFavorite(db, trackId, now, ctx.deviceId());
  }
  txn.commit();
  return Json{{"ok", true}, {"value", value}};
}

Json handleFavoriteList(CoreContext& ctx, const Json& args) {
  int64_t offset = 0;
  int64_t limit = 0;
  parsePaging(args, offset, limit);

  // listFavorites 目前一次性返回全部，分页在内存里切。收藏量级（几千条）下
  // 完全够用；等它成为瓶颈再把 LIMIT/OFFSET 下推到 repo_favorites，届时这里
  // 的接口形状不用变。
  auto all = db::listFavorites(ctx.db());
  Json items = Json::array();
  for (size_t i = static_cast<size_t>(offset);
       i < all.size() && items.size() < static_cast<size_t>(limit); ++i) {
    items.push_back(favoriteToJson(all[i]));
  }
  return Json{{"total", static_cast<int64_t>(all.size())}, {"items", std::move(items)}};
}

} // namespace yinxia::core::ffi
