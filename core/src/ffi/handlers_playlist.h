#pragma once
#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {

// design.md §4.2 的 playlist.* / favorite.* 方法实现。错误码约定见
// handlers_library.h 顶部。
//
// 写操作统一在 handler 里开事务（db/ 层的函数都不自己 begin/commit），并由
// handler 提供 now（sync::nowMs，design.md §19.10.9 的逻辑时钟）、deviceId
// （CoreContext::deviceId）、sort_key（db::keyAfter / keyBetween）——这正是 §14.2
// "repo_* 不读时钟、不决定排序位置" 约定里所说的"调用方"。

// — -> {items:[Playlist]}
Json handlePlaylistList(CoreContext& ctx, const Json& args);

// {name, localOnly?} -> {id, sortKey}。localOnly=true 的歌单不写 change_log（§19.11）。
Json handlePlaylistCreate(CoreContext& ctx, const Json& args);

// {id, localOnly} -> {id}（design.md §19.11）。打开「仅本机」：标 local_only，写一条
// op=detach 的变更，返回原 id。关掉：按新 id 重建歌单并复制条目，**返回新 id**，
// 调用方要用它替换手里的旧 id（旧 id 的歌单已不存在）。
Json handlePlaylistSetLocalOnly(CoreContext& ctx, const Json& args);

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
