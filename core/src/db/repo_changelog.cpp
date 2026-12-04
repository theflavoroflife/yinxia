#include "db/repo_changelog.h"

#include <stdexcept>

namespace yinxia::db {
namespace {

const char* opToString(ChangeOp op) {
  switch (op) {
    case ChangeOp::kUpsert: return "upsert";
    case ChangeOp::kDelete: return "delete";
    case ChangeOp::kDetach: return "detach";
  }
  // 不可达：ChangeOp 只有上面这几个取值。写成异常而不是默认返回空字符串/"upsert"，
  // 是为了将来万一加新枚举值却忘记在这里补分支时，能在测试里立刻炸出来，
  // 而不是悄悄把一行坏数据写进 change_log。
  throw std::invalid_argument("repo_changelog: unknown ChangeOp");
}

} // namespace

void append(Database& db,
            std::string_view entity,
            std::string_view entityId,
            ChangeOp op,
            int64_t rev,
            int64_t updatedAt,
            std::string_view deviceId,
            const std::optional<Json>& payload) {
  auto stmt = db.prepare(
      "INSERT INTO change_log (entity, entity_id, op, rev, updated_at, device_id, payload) "
      "VALUES (?, ?, ?, ?, ?, ?, ?)");
  stmt.bindText(1, entity);
  stmt.bindText(2, entityId);
  stmt.bindText(3, opToString(op));
  stmt.bindInt64(4, rev);
  stmt.bindInt64(5, updatedAt);
  stmt.bindText(6, deviceId);
  if (payload.has_value()) {
    stmt.bindText(7, payload->dump());
  } else {
    stmt.bindNull(7);
  }
  stmt.step();
}

} // namespace yinxia::db
