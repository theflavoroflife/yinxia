#include "handlers_backup.h"

#include <stdexcept>

#include "backup/backup.h"
#include "ffi/event_bus.h"
#include "handlers_common.h"

namespace yinxia::core::ffi {

// 这里刻意不加 ctx.dbMutex()：dispatch() 调到 handler 之前已经拿着它，再套一层
// 就是死锁（yinxiad 首跑踩过，handoff 的坑索引）。首版这么写过，Dart 用例
// 一调就挂——test_ffi_backup.cpp 盯着这条路。

Json handleBackupExport(CoreContext& ctx, const Json& /*args*/) {
  auto backup = backup::exportBackup(ctx.db());
  // 导出时刻 / 来源设备记在文件里：排障时知道这份是哪台机器什么时候导的。
  backup["exportedAt"] = CoreContext::nowMs();
  backup["deviceId"] = ctx.deviceId();
  return backup;
}

Json handleBackupImport(CoreContext& ctx, const Json& args) {
  if (!args.is_object() || !args.contains("backup") || !args.at("backup").is_object()) {
    throw std::runtime_error("invalid_arg: backup must be an object");
  }
  auto r = backup::importBackup(ctx.db(), args.at("backup"), ctx.deviceId(), CoreContext::nowMs());
  // 列表 / 最近播放 / 收藏页都靠这个刷新（导入改了库）。
  if (r.applied > 0 || r.historyAdded > 0 || r.playStatesApplied > 0) {
    ctx.events().emit("library.changed", "", Json{{"scope", "tracks"}});
  }
  Json out{{"favorites", r.favorites},
           {"playlists", r.playlists},
           {"items", r.items},
           {"history", r.history},
           {"playStates", r.playStates},
           {"applied", r.applied},
           {"stale", r.stale},
           {"duplicate", r.duplicate},
           {"unresolved", r.unresolved},
           {"failed", r.failed},
           {"historyAdded", r.historyAdded},
           {"playStatesApplied", r.playStatesApplied}};
  if (!r.firstError.empty()) out["error"] = r.firstError;
  return out;
}

} // namespace yinxia::core::ffi
