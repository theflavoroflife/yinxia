#pragma once
#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {

// design.md §19.10 / §19.12：投递箱同步在核心这一半——同步库与密钥、分段 / 快照的
// 打包与解开、发布进度、对端台账、换设备 id。读写同步位置上的文件、传输、删旧分段
// 都是 Dart 的事（features/sync/mailbox_engine.dart），这里只处理字节。
//
// FFI 边界上只有 JSON，所以二进制（.yxs 内容、密钥）一律 base64 文本。

// {passphrase} -> {libraryJson, libraryId, key}
//   libraryJson 是 library.json 的落盘文本；key 是派生密钥的 base64，Dart 存进系统
//   安全存储，之后每次启动 sync.library.unlock 重新解出来（或直接用存的密钥）。
Json handleSyncLibraryCreate(CoreContext& ctx, const Json& args);

// {libraryJson, passphrase} -> {ok, key, libraryId}
//   口令不对时 ok=false、key=null。library.json 坏了抛 invalid_arg。
Json handleSyncLibraryUnlock(CoreContext& ctx, const Json& args);

// {key, libraryId, appVersion?} -> {ok, libraryId}
//   密钥进内存，库 id 写 meta。和 meta 里已有的库 id 不同（换了库）时发布进度和
//   对端台账一起清零——它们都是按库算的。
Json handleSyncKeySet(CoreContext& ctx, const Json& args);

// {} -> {ok}   清掉内存里的密钥（关掉同步 / 锁屏时）。meta 里的库 id 留着给设置页看。
Json handleSyncKeyClear(CoreContext& ctx, const Json& args);

// {afterSeq, limit?, excludeEntities?} -> {name, data, from, to, count}
//   count 0 = afterSeq 之后没有可发布的行，name / data 为 null。
Json handleSyncMailboxBuild(CoreContext& ctx, const Json& args);

// {upTo?, excludeEntities?} -> {name, data, upTo, count}   upTo 缺省 = 当前 latestSeq。
Json handleSyncMailboxSnapshot(CoreContext& ctx, const Json& args);

// {author, name, data} -> {applied, stale, duplicate, unresolved, failed, from, to,
//                          total, skipped, results}
//   results 里的 index 是文件里的行号。解不开：坏格式 invalid_arg，认证失败 tampered。
//   failed > 0 = 整批（含游标）已回滚，下一轮从这个文件重来。
Json handleSyncMailboxIngest(CoreContext& ctx, const Json& args);

// {name, body} -> {data}         name 只能是 device.yxs / cursors.yxs
Json handleSyncMailboxSealMeta(CoreContext& ctx, const Json& args);

// {author, name, data} -> {body}
Json handleSyncMailboxOpenMeta(CoreContext& ctx, const Json& args);

// {accountId} -> {seq, latestSeq, logRows}   发布到某个同步位置的进度（§19.10.5）
Json handleSyncPubCursor(CoreContext& ctx, const Json& args);
// {accountId, seq} -> {ok, seq}
Json handleSyncPubCursorSet(CoreContext& ctx, const Json& args);
// {} -> {removed}
Json handleSyncPubCursorClear(CoreContext& ctx, const Json& args);

// {} -> {items:[{deviceId, name, platform, lastSeq, ackedSeq, lastSeenAt, hidden}]}
Json handleSyncPeersList(CoreContext& ctx, const Json& args);
// {deviceId, name?, platform?, lastSeenAt?, ackedSeq?} -> {ok}   没有就建行
Json handleSyncPeersTouch(CoreContext& ctx, const Json& args);
// {deviceId, hidden} -> {ok}
Json handleSyncPeersHide(CoreContext& ctx, const Json& args);
// {deviceId} -> {ok}   从本机对端台账里删除这一行
Json handleSyncPeersRemove(CoreContext& ctx, const Json& args);

// {} -> {deviceId, previous}   换设备 id（§19.10.5），发布进度清零
Json handleSyncRotateDeviceId(CoreContext& ctx, const Json& args);

} // namespace yinxia::core::ffi
