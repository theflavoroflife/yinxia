#pragma once
#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {

// design.md §4.2 的 history.* / playstate.* 方法实现。
//
// 这两组方法落在 play_history / play_state 两张**不写 change_log** 的本机表上
// （理由见 db/repo_history.h 顶部），所以这里不需要 rev，也没有墓碑可言。

// {trackId, playedAt?, positionMs?} -> {ok, id}
Json handleHistoryRecord(CoreContext& ctx, const Json& args);

// {offset?, limit?} -> {items:[History]}
Json handleHistoryList(CoreContext& ctx, const Json& args);

// {before?} -> {ok, removed}
Json handleHistoryClear(CoreContext& ctx, const Json& args);

// {trackId} -> {positionMs, updatedAt}；没有记录时 positionMs=0、updatedAt=null
Json handlePlayStateGet(CoreContext& ctx, const Json& args);

// {trackId, positionMs} -> {ok}
Json handlePlayStateSet(CoreContext& ctx, const Json& args);

} // namespace yinxia::core::ffi
