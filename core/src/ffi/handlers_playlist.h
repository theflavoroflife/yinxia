#pragma once
#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {

// design.md §4.2 的 playlist.* / favorite.* 方法实现。错误码约定见
// handlers_library.h 顶部。
//
// 写操作统一在 handler 里开事务（db/ 层的函数都不自己 begin/commit），并由
// handler 提供 now（CoreContext::nowMs）、deviceId（CoreContext::deviceId）、
// sort_key（db::keyAfter / keyBetween）——这正是 §14.2 "repo_* 不读时钟、不决定
// 排序位置" 约定里所说的"调用方"。

// — -> {items:[Playlist]}
Json handlePlaylistList(CoreContext& ctx, const Json& args);

// {name} -> {id}
Json handlePlaylistCreate(CoreContext& ctx, const Json& args);

// {id, name} -> {ok}
Json handlePlaylistRename(CoreContext& ctx, const Json& args);

// {id} -> {ok}
Json handlePlaylistDelete(CoreContext& ctx, const Json& args);

// {id} -> {items:[PlaylistItem]}
Json handlePlaylistItems(CoreContext& ctx, const Json& args);

// {id, trackIds:[], after?} -> {ok, itemIds:[]}
Json handlePlaylistAddItems(CoreContext& ctx, const Json& args);

// {id, itemIds:[]} -> {ok, removed}
Json handlePlaylistRemoveItems(CoreContext& ctx, const Json& args);

// {id, itemId, beforeItemId?, afterItemId?} -> {sortKey}
Json handlePlaylistMoveItem(CoreContext& ctx, const Json& args);

// {trackId, value} -> {ok, value}
Json handleFavoriteSet(CoreContext& ctx, const Json& args);

// {offset?, limit?} -> {total, items:[Favorite]}
Json handleFavoriteList(CoreContext& ctx, const Json& args);

} // namespace yinxia::core::ffi
