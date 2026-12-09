#pragma once
#include "util/json.h"
#include "yx/context.h"

namespace yinxia::core::ffi {

// design.md §4.2 的 library.* 方法实现。dispatch.cpp 只负责"名字 -> handler"
// 的转发，具体的参数解析、repo 调用和 JSON 序列化都落在这里。
//
// 约定（对所有 handler 生效）：
//   - 参数不合法时抛 std::runtime_error("invalid_arg: ...")；
//   - 资源不存在时抛 std::runtime_error("not_found: ...")；
//   前缀会被 ffi_api.cpp 的 extractErrorCode 解析成 §4.4 错误码表里的 code。

// {id} -> {track}
Json handleTracksGet(CoreContext& ctx, const Json& args);
Json handleTracksGetMany(CoreContext& ctx, const Json& args);
Json handleTracksAlternates(CoreContext& ctx, const Json& args);

// FR-1.9 手动编辑标签：{ids:[...], title?, artist?, album?, albumArtist?, genre?,
// trackNo?, discNo?, year?, writeFile?} -> {ok, items:[{id, fileWritten}]}。
// 只改给出的键；字符串空串 / 数字 null = 清掉。title / trackNo / discNo 只能配
// 单个 id（整专辑一起改的是专辑级字段）。writeFile（缺省 true）写回文件：
// 先拷一个同扩展名的临时副本改、再替换回去；写失败整批不落库（io_error）。
Json handleTracksUpdateTags(CoreContext& ctx, const Json& args);

// {filter?:{rootId?,search?}, sort?:{field,desc}, offset?, limit?} -> {total, items:[Track]}
Json handleTracksQuery(CoreContext& ctx, const Json& args);

// {path} -> {rootId}。已添加过的路径返回原 id（重复添加等价于什么都没发生）。
Json handleAddRoot(CoreContext& ctx, const Json& args);

// {rootId, deleteTracks?:bool} -> {ok}。deleteTracks 的语义见 db/repo_roots.h。
Json handleRemoveRoot(CoreContext& ctx, const Json& args);

// design.md §20.5：{from, to} -> {roots, downloads}。把库里的绝对路径从 from 之下搬到
// to 之下——iOS 重装后 App 容器换了目录名，App 启动时调一次。两个数是各改了多少行。
Json handleRootRebasePaths(CoreContext& ctx, const Json& args);

// — -> {items:[{id,path,enabled,addedAt,count}]}
Json handleRoots(CoreContext& ctx, const Json& args);

// {rootId?} -> {tracks,albums,artists,durationMs,sizeBytes}
Json handleStats(CoreContext& ctx, const Json& args);

// {filter?:{search?}, offset?, limit?} -> {total, items:[Album]}
Json handleAlbumsQuery(CoreContext& ctx, const Json& args);

// {filter?:{search?}, offset?, limit?} -> {total, items:[Artist]}
Json handleArtistsQuery(CoreContext& ctx, const Json& args);

// {rootId} -> {tree}
Json handleFoldersQuery(CoreContext& ctx, const Json& args);

// {rootIds?:[]} -> {scanId}。rootIds 省略表示扫描全部 enabled 的 root。
// 已有扫描在跑时抛 busy；进度通过 scan.progress / scan.done 事件推送（§4.3）。
Json handleScanStart(CoreContext& ctx, const Json& args);

// {scanId?} -> {ok}。scanId 省略表示取消当前正在跑的那个。
// 没有任务在跑、或 scanId 对不上，返回 {ok:false}——这不算错误，
// 前端的"取消"按钮和扫描自然结束之间天然有竞态。
Json handleScanCancel(CoreContext& ctx, const Json& args);

// — -> {running,total,scanned,currentFile,...}
Json handleScanStatus(CoreContext& ctx, const Json& args);

// {trackId, px?:0|160|320} -> {path}
// px 省略或为 0 表示要原图。曲目存在但没有封面不算错误，返回 {"path":null}：
// 库里大半曲目没封面是常态，让 UI 为此处理一个异常分支不合理。
// 自己没有封面时按 §6.2 的第三级借同专辑其他曲目的（第四级占位图是 UI 的事）。
// 请求缩略图而缓存里只有原图时（比如解码失败的 webp）回落到原图——调用方
// 拿到的永远是"能显示的那一张"，尺寸只是建议。
Json handleCoverGet(CoreContext& ctx, const Json& args);

// {trackId} -> {source:"sidecar"|"embedded"|null, synced:bool,
//              lines:[{timeMs|null, text, kind?, words?:[{timeMs,text}]}]}
// 同名 .lrc 优先，其次内嵌歌词（meta/lyrics.h）。没有歌词不算错误（source:null、
// lines 为空）；只有 trackId 查不到才是 not_found。按需读文件，不入库、不缓存——
// 用户改了 .lrc 重新打开播放页就能看到。
Json handleLyricsGet(CoreContext& ctx, const Json& args);

// {text, translation?, transliteration?} -> {synced:bool, lines:[LyricLine]}
// App 侧的在线歌词 provider（design.md §6.2「在线歌词」）取回的 LRC 文本交给
// 核心解析：和 lyrics.get 同一个解析器、同一个行表形状，只是文本来自调用方
// 而不是磁盘。译文 / 音译是单独的整段文本时分开给，核心按时间戳合并。
Json handleLyricsParse(CoreContext& ctx, const Json& args);

} // namespace yinxia::core::ffi
