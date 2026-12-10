#pragma once
#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {

// design.md §21.3 的 nowplaying.* 方法：跨设备播放接力的本机状态。
//
// 每台设备一行（db/repo_now_playing.h）。本机的行每轮同步随设备卡片（device.yxs）
// 带出去，别的设备的行从它们的卡片读进来。这几个方法**不写 change_log、不发事件**
// （已经发出去的旧版本读到不认识的实体会把整份分段判成应用失败，接力不能走变更流；
// 理由见 009_now_playing.sql）。

// {trackId, positionMs, playing, ratePermille?, durationMs?, queueIds?} -> {ok, capturedAt}
// 改写本机那一行。queueIds 给了就按它重建队列（从当前曲起，本机已经没有的曲目不进
// 队列），没给沿用原来那份。曲目已经不在库里（或没有身份）时 {ok:false}，行不动。
Json handleNowPlayingSet(CoreContext& ctx, const Json& args);

// {} -> {record}：本机那一行在卡片里的样子（nowPlaying 的值）；还没有行时为 null。
Json handleNowPlayingOwn(CoreContext& ctx, const Json& args);

// {deviceId, name?, record?} -> {ok, applied}
// 把从某台设备的卡片里读到的记录落进本机库。record 缺省、或里面没有曲目 hint =
// 那台设备没有在上报，删掉它的行；比本机已有的行旧（capturedAt 小）的记录不采纳
// （applied=false）。本机自己的行只由 nowplaying.set 写，这里一律不理。
Json handleNowPlayingMerge(CoreContext& ctx, const Json& args);

// {} -> {now, items:[{deviceId, mine, hidden, name, trackId, ...卡片里的记录}]}
// now 是按同步时钟读的「现在」（和 capturedAt 同一个钟）。不含本机换下来的旧设备 id；
// trackId 是记录里的曲目在本机库的 id，对不上时为 null。
Json handleNowPlayingList(CoreContext& ctx, const Json& args);

// {deviceId} -> {trackId, queueIds}：那条记录和它的队列在本机库里对应的曲目 id。
// 队列里对不上本机曲目的项丢掉，当前曲排在第一位。
Json handleNowPlayingResolve(CoreContext& ctx, const Json& args);

} // namespace yinxia::core::ffi
