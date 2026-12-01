#include "sync/pull.h"

#include <stdexcept>

namespace yinxia::sync {

using db::Database;

int64_t latestSeq(Database& db) {
  auto st = db.prepare("SELECT COALESCE(MAX(seq), 0) FROM change_log");
  st.step();
  return st.columnInt64(0);
}

PullResult pullChanges(Database& db,
                       int64_t afterSeq,
                       int64_t limit,
                       const std::vector<std::string>& entities,
                       std::string_view excludeDevice) {
  if (afterSeq < 0) throw std::invalid_argument("pullChanges: afterSeq must be >= 0");
  if (limit <= 0 || limit > 500) throw std::invalid_argument("pullChanges: limit must be in [1, 500]");

  const auto& list = entities.empty() ? syncEntities() : entities;
  std::string sql =
      "SELECT seq, entity, entity_id, op, rev, updated_at, device_id, payload "
      "FROM change_log WHERE seq > ? AND entity IN (";
  for (size_t i = 0; i < list.size(); ++i) sql += (i == 0 ? "?" : ", ?");
  sql += ")";
  if (!excludeDevice.empty()) sql += " AND device_id <> ?";
  sql += " ORDER BY seq ASC LIMIT ?";

  PullResult out;
  out.latestSeq = latestSeq(db);
  out.nextSeq = afterSeq;

  auto st = db.prepare(sql);
  int col = 1;
  st.bindInt64(col++, afterSeq);
  for (const auto& e : list) st.bindText(col++, e);
  if (!excludeDevice.empty()) st.bindText(col++, excludeDevice);
  st.bindInt64(col++, limit);

  while (st.step()) {
    Change c;
    c.seq = st.columnInt64(0);
    c.entity = st.columnText(1);
    c.entityId = st.columnText(2);
    c.op = st.columnText(3);
    c.rev = st.columnInt64(4);
    c.updatedAt = st.columnInt64(5);
    c.deviceId = st.columnText(6);
    if (!st.columnIsNull(7)) c.payload = Json::parse(st.columnText(7));
    out.changes.push_back(std::move(c));
    out.nextSeq = c.seq;
  }
  return out;
}

} // namespace yinxia::sync
