// design.md §19.8.3：缓存索引留在核心数据库，音频文件由 Dart 写入 cache/audio。
#include "handlers_cache.h"

#include "db/connection.h"
#include <algorithm>
#include <filesystem>
#include <string>

#include "handlers_common.h"

namespace yinxia::core::ffi {
namespace {

Json totals(CoreContext& ctx) {
  auto st = ctx.db().prepare(
      "SELECT COALESCE(SUM(size),0),COUNT(*) FROM track_cache");
  st.step();
  return Json{{"bytes", st.columnInt64(0)}, {"count", st.columnInt64(1)}};
}

std::string safeLeaf(const Json& args) {
  const auto file = requireString(args, "file");
  const std::filesystem::path p(file);
  if (p.has_parent_path() || p.filename().string() != file || file == "." || file == ".." ||
      file.find_first_of("/\\:\r\n\t") != std::string::npos || file.find('\0') != std::string::npos)
    throw std::runtime_error("invalid_arg: cache file must be a leaf name");
  return file;
}

Json cachedRow(const db::Statement& st) {
  return Json{{"trackId", st.columnText(0)}, {"file", st.columnText(1)},
              {"size", st.columnInt64(2)}, {"srcMtime", st.columnInt64(3)},
              {"cachedAt", st.columnInt64(4)}, {"lastUsedAt", st.columnInt64(5)},
              {"pinned", st.columnInt64(6) != 0}};
}

// 最近使用时间戳要严格递增：取「现在」和「表里最大的 last_used_at + 1」里较大的那个。
// 只盖 nowMs 的话，同一毫秒里的两次访问时间戳相同，淘汰时只能按 track_id 兜底排序，
// 刚放进来 / 刚摸过的那条可能被当成最久没用而立刻淘汰（CI 上偶发红过一次）。
int64_t nextUsedAt(CoreContext& ctx) {
  auto newest = ctx.db().prepare("SELECT COALESCE(MAX(last_used_at),-1) FROM track_cache");
  newest.step();
  return std::max(CoreContext::nowMs(), newest.columnInt64(0) + 1);
}

}  // namespace

Json handleCachePut(CoreContext& ctx, const Json& args) {
  const auto id = requireString(args, "trackId");
  const auto file = safeLeaf(args);
  const auto size = requireInt(args, "size");
  const auto srcMtime = requireInt(args, "srcMtime");
  const auto maxBytes = intOr(args, "maxBytes", 0);
  if (size < 0 || srcMtime < 0 || maxBytes < 0)
    throw std::runtime_error("invalid_arg: cache sizes and timestamps must be non-negative");
  const bool pinned = boolOr(args, "pinned", false);
  const auto now = CoreContext::nowMs();
  const auto usedAt = nextUsedAt(ctx);
  Json evicted = Json::array();
  auto tx = ctx.db().begin();
  auto put = ctx.db().prepare(
      "INSERT INTO track_cache(track_id,file,size,src_mtime,cached_at,last_used_at,pinned) "
      "VALUES(?,?,?,?,?,?,?) ON CONFLICT(track_id) DO UPDATE SET file=excluded.file,"
      "size=excluded.size,src_mtime=excluded.src_mtime,cached_at=excluded.cached_at,"
      "last_used_at=excluded.last_used_at,pinned=MAX(track_cache.pinned,excluded.pinned)");
  put.bindText(1, id); put.bindText(2, file); put.bindInt64(3, size);
  put.bindInt64(4, srcMtime); put.bindInt64(5, now); put.bindInt64(6, usedAt);
  put.bindInt64(7, pinned); put.step();

  int64_t total = 0;
  {
    auto sum = ctx.db().prepare("SELECT COALESCE(SUM(size),0) FROM track_cache");
    sum.step();
    total = sum.columnInt64(0);
  }
  while (total > maxBytes) {
    std::string victim, victimFile;
    int64_t victimSize = 0;
    {
      auto oldest = ctx.db().prepare(
          "SELECT track_id,file,size FROM track_cache WHERE pinned=0 "
          "ORDER BY last_used_at ASC,track_id ASC LIMIT 1");
      if (!oldest.step()) break;  // 钉住项总量可暂时超过上限。
      victim = oldest.columnText(0);
      victimFile = oldest.columnText(1);
      victimSize = oldest.columnInt64(2);
    }
    auto del = ctx.db().prepare("DELETE FROM track_cache WHERE track_id=? AND pinned=0");
    del.bindText(1, victim); del.step();
    auto changed = ctx.db().prepare("SELECT changes()");
    changed.step();
    if (changed.columnInt64(0) > 0) {
      evicted.push_back({{"trackId", victim}, {"file", victimFile}});
      total -= victimSize;
    }
  }
  bool stored = false;
  {
    auto txRow = ctx.db().prepare("SELECT 1 FROM track_cache WHERE track_id=?");
    txRow.bindText(1, id);
    stored = txRow.step();
  }
  tx.commit();
  auto stats = totals(ctx);
  return Json{{"stored", stored}, {"evicted", std::move(evicted)},
              {"bytes", stats["bytes"]}, {"count", stats["count"]}};
}

Json handleCacheTouch(CoreContext& ctx, const Json& args) {
  auto st = ctx.db().prepare("UPDATE track_cache SET last_used_at=? WHERE track_id=?");
  st.bindInt64(1, nextUsedAt(ctx)); st.bindText(2, requireString(args, "trackId"));
  st.step();
  auto changed = ctx.db().prepare("SELECT changes()");
  changed.step();
  return Json{{"touched", changed.columnInt64(0) > 0}};
}

Json handleCacheRemove(CoreContext& ctx, const Json& args) {
  const auto id = requireString(args, "trackId");
  Json file = nullptr;
  {
    auto find = ctx.db().prepare("SELECT file FROM track_cache WHERE track_id=?");
    find.bindText(1, id);
    if (find.step()) file = find.columnText(0);
  }
  auto del = ctx.db().prepare("DELETE FROM track_cache WHERE track_id=?");
  del.bindText(1, id); del.step();
  return Json{{"file", file}};
}

Json handleCacheList(CoreContext& ctx, const Json& args) {
  auto st = ctx.db().prepare(
      "SELECT track_id,file,size,src_mtime,cached_at,last_used_at,pinned "
      "FROM track_cache WHERE (? IS NULL OR track_id=?) "
      "ORDER BY last_used_at DESC,track_id");
  const auto id = optString(args, "trackId");
  if (id) { st.bindText(1, *id); st.bindText(2, *id); }
  else { st.bindNull(1); st.bindNull(2); }
  Json items = Json::array();
  while (st.step()) items.push_back(cachedRow(st));
  return Json{{"items", std::move(items)}};
}

Json handleCacheStats(CoreContext& ctx, const Json&) { return totals(ctx); }

Json handleCachePin(CoreContext& ctx, const Json& args) {
  const auto ids = requireStringArray(args, "trackIds");
  const auto pinned = boolOr(args, "pinned", true);
  auto tx = ctx.db().begin();
  auto st = ctx.db().prepare("UPDATE track_cache SET pinned=? WHERE track_id=?");
  for (const auto& id : ids) {
    st.bindInt64(1, pinned); st.bindText(2, id); st.step(); st.reset();
  }
  tx.commit();
  return Json{{"updated", ids.size()}};
}

Json handleCacheClearUnpinned(CoreContext& ctx, const Json&) {
  Json files = Json::array();
  {
    auto st = ctx.db().prepare("SELECT track_id,file FROM track_cache WHERE pinned=0");
    while (st.step()) files.push_back({{"trackId", st.columnText(0)}, {"file", st.columnText(1)}});
  }
  ctx.db().prepare("DELETE FROM track_cache WHERE pinned=0").step();
  return Json{{"files", std::move(files)}, {"stats", totals(ctx)}};
}

Json handleCacheTrim(CoreContext& ctx, const Json& args) {
  const auto maxBytes = requireInt(args, "maxBytes");
  if (maxBytes < 0)
    throw std::runtime_error("invalid_arg: maxBytes must be non-negative");
  Json files = Json::array();
  auto tx = ctx.db().begin();
  int64_t total = 0;
  {
    auto sum = ctx.db().prepare("SELECT COALESCE(SUM(size),0) FROM track_cache");
    sum.step();
    total = sum.columnInt64(0);
  }
  while (total > maxBytes) {
    std::string id, file;
    int64_t size = 0;
    {
      auto oldest = ctx.db().prepare(
          "SELECT track_id,file,size FROM track_cache WHERE pinned=0 "
          "ORDER BY last_used_at ASC,track_id ASC LIMIT 1");
      if (!oldest.step()) break;
      id = oldest.columnText(0); file = oldest.columnText(1);
      size = oldest.columnInt64(2);
    }
    auto del = ctx.db().prepare("DELETE FROM track_cache WHERE track_id=? AND pinned=0");
    del.bindText(1, id); del.step();
    auto changed = ctx.db().prepare("SELECT changes()");
    changed.step();
    if (changed.columnInt64(0) > 0) {
      files.push_back({{"trackId", id}, {"file", file}});
      total -= size;
    }
  }
  tx.commit();
  return Json{{"files", std::move(files)}, {"stats", totals(ctx)}};
}

}  // namespace yinxia::core::ffi
