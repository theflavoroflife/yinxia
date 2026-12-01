#pragma once
#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {

// FR-6.5 备份 / 恢复（design.md §6.9，核心逻辑在 core/src/backup/）。文件由 Dart
// 侧读写（保存 / 打开对话框、路径都是平台相关），核心只收发 JSON 对象。

// {} -> 备份对象（exportBackup 的形状，Dart 原样 jsonEncode 落盘）
Json handleBackupExport(CoreContext& ctx, const Json& args);

// {backup: {...}} -> {favorites, playlists, items, history, playStates,
//                     applied, stale, duplicate, unresolved, failed,
//                     historyAdded, playStatesApplied, error?}
Json handleBackupImport(CoreContext& ctx, const Json& args);

} // namespace yinxia::core::ffi
