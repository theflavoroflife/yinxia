#pragma once
#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {

// design.md §6.7 / §17：sync.* 方法。HTTP 在 Dart 侧（客户端）和 server/
// （yinxiad，直接调 sync::applyChanges(echoToLog=true)），这里的五个方法只管
// 本机库那一半：
//
//   客户端一轮同步 = sync.changes（本机 change_log 里 push 游标之后的）→ POST
//   → sync.markPushed；GET → sync.apply（changes + 服务器给的 cursor）；
//   sync.retryPending 收尾。

// {afterSeq?, limit?, entities?, excludeDevice?} -> {changes:[Change], nextSeq, latestSeq}
// afterSeq 缺省 = 已存的 push 游标。
Json handleSyncChanges(CoreContext& ctx, const Json& args);

// {changes:[Change], cursor?, echo?} -> {applied, stale, duplicate, unresolved, failed,
//                                results:[{index, entityId, status, error?}], cursor}
// 整批一个事务，cursor（服务器的 nextSeq）和变更一起落库。单条坏变更只记 failed。
Json handleSyncApply(CoreContext& ctx, const Json& args);

// {seq} -> {ok, pushCursor}
Json handleSyncMarkPushed(CoreContext& ctx, const Json& args);

// {} -> {deviceId, latestSeq, pushCursor, pullCursor, pending,
//        hasKey, libraryId, retiredDeviceIds}   后三个给投递箱同步的设置页用
Json handleSyncStatus(CoreContext& ctx, const Json& args);

// {} -> {resolved, pending}
Json handleSyncRetryPending(CoreContext& ctx, const Json& args);

// {} -> {ok}   两个游标归零 + 清空挂起队列（换服务器 / 重新同步）
Json handleSyncReset(CoreContext& ctx, const Json& args);

} // namespace yinxia::core::ffi
