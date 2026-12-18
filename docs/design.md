# 音匣（Yinxia）设计文档

> 本地音乐库 + 开放曲源在线发现，跨桌面 / Android / iOS / Web。交互与视觉参考 QQ 音乐。

- 版本：v0.2（整体替代 v0.1 的 PySide6 方案）
- 日期：2026-11-26
- 状态：待评审
- 关联：`requirements.md`（需求与决策）、`transcode.md`（`yinxia-convert` 契约）

---

## 0. 与 v0.1 的差异

| 项 | v0.1（已废弃） | v0.2 |
|---|---|---|
| UI | PySide6 / Qt Widgets | **Flutter（Windows / Android 首发）** |
| 核心 | Python 全栈 | **C++20 核心库 + C ABI / dart:ffi** |
| 播放 | QtMultimedia（Media Foundation） | **media_kit（libmpv）** |
| 转码 | 复用 `convert_to_mp3.py` | **`yinxia-convert`（C++，契约见 `transcode.md`）** |
| 数据 | SQLite，无同步字段 | SQLite，**v1 即带 `rev` / `device_id` / 墓碑 / 分数索引** |
| 名称 | 未定（EvolPlayer 代号） | **音匣 / Yinxia** |

`convert_to_mp3.py` 与 19 个通过的单测保留为**参考实现**，`yinxia-convert` 按同一契约重写，用迁移的测试保证行为等价。

---

## 1. 背景与目标

用户要一个「自己的音乐库 + 合法的免费曲库入口」：本地文件夹扫描入库、按歌曲/专辑/艺术家浏览播放；从开放授权曲源（Jamendo 等）搜索、试听、下载，下载后就是本地文件，其他播放器也能直接用。

**目标**

1. 首次启动即可添加音乐目录，增量扫描 1 万首量级流畅。
2. 播放体验接近主流音乐 App：队列、循环/随机、进度拖动、状态记忆、移动端后台播放。
3. 格式清单见 §6.1，包含 MP1 / MP2 / MP3、APE、FLAC、WAV、DSF 等。
4. 在线发现与下载：断点续传、失败重试、许可信息展示、下载即入库。
5. PC 端提供 `yinxia-convert` 转码（FLAC / MP3 / AAC），App 内一键调用。
6. 单机离线可用；数据模型为 NAS 中心同步（P1）预留。

**非目标**

- 账号体系、社交、评论。
- 音频编辑、DAW 类功能。

---

## 2. 技术选型

### 2.1 分层与组件

| 层 | 选型 | 说明 |
|---|---|---|
| UI | Flutter stable（锁版本，提交 `pubspec.lock`） | 单代码库覆盖 Windows / Android / iOS / Web |
| 状态管理 | Riverpod 2 + `freezed` / `json_serializable` | 编译期安全、易测试、无 `BuildContext` 依赖 |
| 路由 | `go_router` | 桌面深链、移动端返回栈 |
| 播放 | `media_kit` + `media_kit_libs_*`（libmpv） | 全格式解码，Windows/Android/iOS/macOS 一致 |
| 后台播放 | `audio_service` + `audio_session` | 通知栏 / 锁屏控制、音频焦点 |
| 网络（在线曲源） | `dio` | 拦截器做限速、重试、UA |
| 核心 | **C++20**，CMake 构建 | 扫描、标签、封面、SQLite、下载、同步 |
| FFI | `dart:ffi` + `ffigen` 生成绑定 | 只暴露一个 `yx_call` + 一个事件回调 |
| 数据库 | SQLite（amalgamation，编译进核心） | WAL、外键、`user_version` 迁移 |
| 标签 | TagLib（取 MPL 许可分支，允许静态链接） | ID3v1/v2、Vorbis、MP4、APE |
| 下载 | libcurl | Range 续传、代理、限速 |
| JSON | nlohmann/json | 跨 FFI 的唯一数据格式 |
| 日志 | spdlog（轮转文件） | 核心侧；Dart 侧用 `logging` |
| 转码 | 核心进程内的 `transcode::run()`；`yinxia-convert` 是同一份实现的命令行外壳 | App 走 FFI（§6.6），命令行走 NDJSON（`transcode.md` §3） |
| 服务模式 | `yinxiad`（Linux 静态链接）+ Flutter Web 静态资源 | P1 |

### 2.2 为什么是「Flutter UI + C++ 核心」

- 跨端 UI 只写一遍；桌面与移动的列表、封面网格、播放栏高度可复用。
- 扫描 1 万首、解析标签、写 SQLite 是 CPU/IO 密集操作，放 C++ 核心并放到后台线程，Dart 主 isolate 只做渲染。
- NAS 服务模式直接复用同一份核心（Linux 静态编译），不必维护第二套业务逻辑。
- 转码 CLI 与 App 内转码共享同一实现，命令行与 GUI 行为一致。

### 2.3 播放后端说明

`media_kit` 依赖 libmpv，自带 FFmpeg 解码器，APE / WMA / ALAC / DSF 等常规格式通常可直接播放，不再需要 v0.1 里的「Media Foundation 不支持 → 转码」绕路。仍保留兜底：解码失败时提示「无法播放（格式不支持），可转换为 MP3」并自动跳下一首。

---

## 3. 总体架构

```
┌──────────────────────────────────────────────────────────────────┐
│                        Flutter App (Dart)                        │
│  features/  discover · library · player · playlists · downloads  │
│             settings · sync                                       │
│  ┌──────────────┐   ┌───────────────┐   ┌────────────────────┐  │
│  │ CoreClient   │   │ PlayerService │   │ OnlineSourceService│  │
│  │ (FFI 封装)    │   │ (media_kit)   │   │ (dio + providers)  │  │
│  └──────┬───────┘   └───────────────┘   └────────────────────┘  │
└─────────┼────────────────────────────────────────────────────────┘
          │ dart:ffi（C ABI，JSON）
┌─────────▼────────────────────────────────────────────────────────┐
│                    yinxia core（C++20, 静态库）                    │
│  ffi · db · scan · metadata · cover · download · transcode        │
│  sync · util（json / log / sha256 / uuidv7 / paths）              │
└──────┬──────────────┬───────────────────┬────────────────────────┘
       │              │                   │
   SQLite        文件系统 / TagLib      libcurl
       │
   ┌───▼───────────────────────────────────────────────┐
   │ 下载落盘 / 封面缓存 / 日志  （%APPDATA%\Yinxia\）   │
   └───────────────────────────────────────────────────┘

独立进程：
  yinxia-convert  ← 命令行转码（NDJSON 进度）。注意 **App 不起这个进程**，
                    它和核心共用 transcode/ 那份实现，App 侧直接进程内调（§6.6）
  yinxiad         ← NAS 服务模式（HTTP + 同步 + Web UI，P1）
```

**分层原则**

1. UI 只依赖 `features/` 下的 Provider 与 Service，不直接读数据库、不直接拼 SQL。
2. 所有跨 FFI 数据都是 **UTF-8 JSON 字符串**；二进制（封面图）一律落盘后返回路径，避免指针/生命周期问题。
3. 耗时操作全部异步：Dart 侧 `Future`，C++ 侧工作线程 + 事件回调；UI 不阻塞。
4. 核心不做网络请求（在线搜索在 Dart），但**下载**和**同步**在核心，便于续传、后台与服务模式复用。

---

## 4. FFI 契约

### 4.1 头文件

```c
/* core/include/yx/ffi.h */
#ifndef YX_FFI_H
#define YX_FFI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define YX_ABI_VERSION 1

typedef struct yx_ctx yx_ctx;

/* 事件回调可能在核心的任意线程被调用。
   Dart 侧必须用 NativeCallable.listener，不能直接操作 UI。

   所有权：event_json 归回调所有，用完必须 yx_string_free。 */
typedef void (*yx_event_fn)(const char* event_json, void* user_data);

int32_t yx_abi_version(void);

/* 返回 NULL 表示初始化失败，*err 为 malloc 分配的 UTF-8 错误串。 */
yx_ctx* yx_init(const char* paths_json,
                yx_event_fn on_event,
                void* user_data,
                char** err);

void yx_shutdown(yx_ctx* ctx);

/* 统一调用入口。
   返回 malloc 分配的 UTF-8 JSON：
     {"ok":true,"data":...}
     {"ok":false,"error":{"code":"...","message":"..."}}
   线程安全，可从任意线程调用；返回 NULL 仅表示内存不足。 */
char* yx_call(yx_ctx* ctx, const char* method, const char* args_json);

void yx_string_free(char* s);

#ifdef __cplusplus
}
#endif
#endif
```

- **不跨 FFI 抛异常**：C++ 内部异常在边界处全部捕获并转成 `{"ok":false}`。
- **不做结构体按值传递**：避免 ABI 对齐与版本兼容问题。
- **只增不改**：方法名与 JSON 字段只追加；删除或改语义必须提升 `YX_ABI_VERSION` 主版本，启动时握手失败直接提示升级。
- **内存所有权**：`yx_call` 的返回值、`yx_init` 的 `*err`、**以及 `yx_event_fn` 的 `event_json`** 全部归调用方，用 `yx_string_free` 释放。`event_json` 这一条是本文档 v0.2 的修正——原先按"借用，回调返回即失效"写，而 Dart 侧的 `NativeCallable.listener` 必然是异步的（调用被 post 回 Dart 事件循环，跑起来时核心的栈帧早就没了），借用语义在那里是一个只是**碰巧**大多数时候能工作的 use-after-free。回归用例见 `core/tests/test_event_bus.cpp` 的 `event json outlives the dispatch call`。
- Dart 侧的绑定 `lib/core/ffi/bindings.dart` 是**手写**的，不是 `ffigen` 生成的——理由与机器对拍的办法见 §15.1。上面一层 `CoreClient` 提供类型安全的 Dart API。

### 4.2 方法表

参数与返回值均为 JSON 对象；下表只列关键字段。

> M1–M4 共 **29 个方法**，截至 2026-11-28 全部已实现并注册在 `core/src/ffi/dispatch.cpp` 里；2026-11-29 又补上了 M6 的 `transcode.start` / `cancel` / `list` 三个和 M5 的 `download.*` 七个，2026-11-30 再补 §7.2 的 `download.removeAlbum` 和 M7 歌词的 `lyrics.get`（§6.2），**共 41 个**。P1 的 `sync.*` 还只是契约。2026-12-11 又补了 §21.3 的 `nowplaying.*` 五个（跨设备播放接力；随设备卡片走，不进 `change_log`，不发事件）。Dart 侧的方法名常量在 `app/lib/core/ffi/core_methods.dart`，`app/test/core/ffi/core_methods_test.dart` 会逐个调过去验证两边没有漂移——改了这张表就去改那个常量表，否则用例会红。
>
> `history.record` 返回的 `id` 是 **int**（`play_history` 的自增 rowid），不是别处那种 UUID 字符串；理由见 §5.1。
>
> `download.configure` 不在原契约里，是实现 §6.5 时补的，它同时承担两件事：把落盘目录等设置交给核心，以及**放行下载队列**。核心在收到它之前不会让任何任务跑起来——跑了就会落进默认的 `<dataDir>/downloads` 而不是用户设的目录（见 `DownloadManager::start`）。所以 App 启动时必须调一次，哪怕参数全省略。返回里的 `httpAvailable` 是这个构建有没有链接 libcurl（§16.6），设置页据此决定要不要把在线曲源整块灰掉。
>
> `library.tracks.query` 的 `filter`（2026-11-29 为详情页扩展）：除 `rootId` / `search`（LIKE 子串）外，还有精确键 `albumArtist` + `album`（§5.2 的专辑身份组合）和 `artist`（与 `artists.query` 的分组键一致）。三个精确键各自独立生效、可与 search 叠加；**空串是合法值**（「未知专辑/未知艺术家」那一堆），「没给键」和「给了空串」语义不同——走的是 optional 语义而不是非空校验。

| 方法 | 参数 | 返回 | 阶段 |
|---|---|---|---|
| `app.info` | — | `{name,abiVersion,dataDir,dbPath}` | M1 |
| `library.addRoot` | `{path}` | `{rootId}` | M2 |
| `library.removeRoot` | `{rootId, deleteTracks:bool}` | `{ok}` | M2 |
| `library.rebasePaths` | `{from,to}`（两个非空的绝对路径前缀） | `{roots,downloads}`（各改了几行） | iOS（§20.5） |
| `library.roots` | — | `{items:[{id,path,enabled,count}]}` | M2 |
| `library.scan.start` | `{rootIds?:[]}` | `{scanId}` | M2 |
| `library.scan.cancel` | `{scanId}` | `{ok}` | M2 |
| `library.scan.status` | — | `{running,total,scanned,currentFile}` | M2 |
| `library.stats` | — | `{tracks,albums,artists,durationMs,sizeBytes}` | M2 |
| `library.tracks.query` | `{filter?,sort?,offset,limit}` | `{total,items:[Track]}` | M2 |
| `library.tracks.get` | `{id}` | `{track}` | M2 |
| `library.tracks.getMany` | `{ids}`（1–500 个非空 ID） | `{items:[track…]}`，遗漏不存在的 ID，重复 ID 只返回一次，无顺序要求 | 曲目列表批量解析 |
| `library.tracks.updateTags` | `{ids, title?/artist?/album?/albumArtist?/genre?/trackNo?/discNo?/year?, writeFile?}` | `{ok, items:[{id, fileWritten}]}` | FR-1.9（§6.2 落地注） |
| `backup.export` | `{}` | 备份对象（§6.9） | FR-6.5 |
| `backup.import` | `{backup}` | `{…账}` | FR-6.5 |
| `library.albums.query` | `{filter?,offset,limit}` | `{total,items:[Album]}` | M2 |
| `library.artists.query` | `{filter?,offset,limit}` | `{total,items:[Artist]}` | M2 |
| `library.folders.query` | `{rootId}` | `{tree}` | M2 |
| `cover.get` | `{trackId \| coverId, px?:160\|320\|0}` | `{path}`（没封面时 `path:null`） | M2 |
| `lyrics.get` | `{trackId}` | `{source:"sidecar"\|"embedded"\|null, synced, lines:[{timeMs\|null, text, kind?, words?:[{timeMs,text}]}]}`（没歌词时 `source:null`、`lines` 为空；`kind` 是 `translation` / `transliteration`，原文行不带；`words` 只有带逐字时间的行才有） | M7 |
| `lyrics.parse` | `{text, translation?, transliteration?}` | `{synced, lines:[同上]}`。在线歌词取回的 LRC 文本交给核心解析——和 `lyrics.get` 同一个解析器；译文 / 音译是单独的整段文本时分开给，核心按时间戳合并。§4.2 表外，在线歌词落地时补的（§6.2「在线歌词」） | 2026-12-01 |
| `playlist.list` | — | `{items:[Playlist]}` | M4 |
| `playlist.create` | `{name}` | `{id}` | M4 |
| `playlist.rename` | `{id,name}` | `{ok}` | M4 |
| `playlist.delete` | `{id}` | `{ok}` | M4 |
| `playlist.items` | `{id}` | `{items:[TrackRef]}` | M4 |
| `playlist.addItems` | `{id,trackIds:[],after?}` | `{ok}` | M4 |
| `playlist.removeItems` | `{id,itemIds:[]}` | `{ok}` | M4 |
| `playlist.moveItem` | `{id,itemId,beforeItemId?,afterItemId?}` | `{sortKey}` | M4 |
| `favorite.set` | `{trackId,value}` | `{ok}` | M4 |
| `favorite.list` | `{offset,limit}` | `{items:[TrackRef]}` | M4 |
| `history.record` | `{trackId,playedAt?,positionMs}` | `{ok,id}` | M3 |
| `history.list` | `{offset,limit}` | `{items:[TrackRef]}` | M3 |
| `history.clear` | `{before?}` | `{ok,removed}` | M3 |
| `playstate.get` | `{trackId}` | `{positionMs,updatedAt}` | M3 |
| `playstate.set` | `{trackId,positionMs}` | `{ok}` | M3 |
| `download.enqueue` | `{sourceId,remoteId,url,format,title?,artist?,album?,quality?,bytesTotal?,license?,pageUrl?,coverUrl?}` | `{id}` | M5 |
| `download.pause` / `resume` / `cancel` / `remove` | `{id}` | `{ok}` | M5 |
| `download.removeAlbum` | `{artist,album}`（原始串，空串=未知组） | `{ok,removed,filesDeleted,bytesFreed}` | M7 |
| `download.list` | `{state?,offset?,limit?}` | `{items:[Download]}` | M5 |
| `download.configure` | `{dir?,concurrency?,maxBytesPerSecond?,userAgent?}` | `{dir,concurrency,maxBytesPerSecond,userAgent,httpAvailable}` | M5 |
| `transcode.start` | `{inputs:[],format?,quality?,preset?,structure?,outDir?,flacLevel?,sampleRate?,bitDepth?,jobs?,overwrite?,dryRun?,ffmpeg?}` | `{jobId}` | M6 |
| `transcode.cancel` | `{jobId?}`（省略 = 取消正在跑的那个） | `{ok}` | M6 |
| `transcode.list` | `{jobId?}`（给了就只返回这一个） | `{items:[TranscodeJob]}` | M6 |
| `sync.status` | — | `{enabled,server,cursor,lastPullAt}` | P1 |
| `sync.pull` / `sync.push` | `{cursor?,changes?}` | `{changes,cursor}` | P1 |
| `sync.pair` | `{code,server,deviceName}` | `{token,fingerprint}` | P1 |
| `nowplaying.set` | `{trackId?,positionMs?,playing,ratePermille?,durationMs?,queueIds?}`（`playing` 必给；不给 `trackId` = 只把原来那一行标成「没在播」） | `{ok,applied,capturedAt?}`（曲目已不在库里：`ok:false`、行不动） | FR-8.8（§21.3） |
| `nowplaying.own` | `{}` | `{record}`（本机那一行，没有 = `null`；封进设备卡片 `device.yxs` 的 `nowPlaying` 键） | FR-8.8（§21.3） |
| `nowplaying.merge` | `{deviceId,name?,record?}`（`record` 缺省 = 那台设备不再上报，删它的行） | `{ok,applied}` | FR-8.8（§21.3） |
| `nowplaying.list` | `{}` | `{now,items:[{deviceId,mine,hidden,name,trackId,positionMs,playing,ratePermille,durationMs,capturedAt,queue:[hint…]}]}`（`trackId` 是对到本机库的结果，`null` = 本机没有这首；`now` 是同步时钟） | FR-8.8（§21.3） |
| `nowplaying.resolve` | `{deviceId}` | `{trackId,queueIds}`（都对到本机库的曲目 id，当前曲排第一） | FR-8.8（§21.3） |

### 4.3 事件

回调参数是一条 JSON（不保证换行，Dart 侧按完整字符串解析）：

```json
{"type":"scan.progress","scanId":"...","scanned":1200,"total":5000,"file":"Artist/Album/01.flac"}
{"type":"scan.done","scanId":"...","added":12,"updated":3,"removed":1,"skipped":0,"elapsedMs":8421}
{"type":"library.changed","scope":"tracks"}
{"type":"library.changed","scope":"roots"}
{"type":"download.progress","id":"...","bytes":1048576,"total":9437184,"bps":524288}
{"type":"download.done","id":"...","state":"done","trackId":"...","path":"..."}
{"type":"download.error","id":"...","code":"network","message":"..."}
{"type":"transcode.progress","jobId":"...","done":3,"total":10,"file":"01.flac"}
{"type":"transcode.done","jobId":"...","state":"done","summary":{"done":9,"skipped":1,"failed":0,"total":10,"elapsedMs":42100},"outDir":"D:/Music/Album_flac","errors":[]}
{"type":"sync.status","state":"idle|catching-up|offline","cursor":42}
```

事件发送规则：

- 同类进度事件 **节流到 250ms 一次**，避免高频 JSON 解析拖慢 Dart 侧。
- `scan.done` / `download.done` / `transcode.done` 必发且只发一次。`transcode.done` 包括失败和取消——它的 `state` 才是结局，收到它就表示这个 `jobId` 不会再有任何事件了。
- `download.*` 的三条事件分工：成功和**取消**都发 `download.done`（用 `state` 区分，取消时 `path` 是空串），失败发 `download.error`，而**暂停什么都不发**——暂停的任务随时可能继续，发一条 done 会让 UI 把那一行收起来。`download.done` 里的 `trackId` 为空串表示文件落在了所有音乐库根之外，那不是错误（§6.5；这种情况现在只剩「下载目录改过之后补做的旧任务」一种）；非空时核心还会另发一条 `library.changed`。
- `library.changed` 的 `scope` 目前只有两个值：`tracks`（曲目增删改）和 `roots`（多了一个音乐目录——目前只在核心替下载目录自动登记库根时出现，§6.5）。**Dart 侧的 `libraryChangedProvider` 不按 scope 过滤**，任何一条都让曲库、目录清单、统计各provider 重新拉取；以后要按 scope 精确刷新的话，先确认每一处订阅方都不依赖「别的 scope 也顺带刷新」。
- 事件顺序仅在单任务内保证；跨任务不保证。
- **这条 JSON 的内存归回调所有**，用完要 `yx_string_free`（见 §4.1 的所有权一节）。Dart 侧由 `CoreClient` 的 `onEvent` 在 `finally` 里统一释放，使用方拿到的是已经解码好的 `CoreEvent`，不碰指针。

### 4.4 错误码

| code | 含义 |
|---|---|
| `invalid_arg` | 参数缺失或非法 |
| `not_found` | 资源不存在（track / playlist / root） |
| `io_error` | 文件读写失败 |
| `db_error` | SQLite 错误（含 `busy`） |
| `busy` | 同一资源已有任务在跑 |
| `cancelled` | 任务被取消 |
| `unsupported` | 格式/操作不支持 |
| `network` | 网络失败（下载、同步） |
| `no_space` | 磁盘空间不足 |
| `internal` | 未分类内部错误（附日志 id） |
| `method_not_found` | `method` 不在 §4.2 的表里。**不是业务错误**，而是 Dart 与核心版本不配套的信号——UI 不该为它写分支，直接上报日志 |

Dart 侧统一映射为 `CoreException(code, message)`；UI 只处理 `no_space` / `network` / `unsupported` 三类可见提示，其余上报日志。

`code` 在 Dart 侧是 `String` 而不是 enum：核心加一个新码的时候，老版本 UI 必须还能把它原样显示和上报，而不是在解码阶段就抛。常量集中在 `CoreErrorCodes`（`app/lib/core/core_client.dart`，2026-12-14 从 `core/ffi/core_client.dart` 挪出来的纯接口文件）。

### 4.5 线程与 isolate 模型

```
Flutter main isolate ── Riverpod ── UI
      │  ↑ SendPort（事件、结果）
      ▼  │
CoreClient isolate ── yx_call（同步 C 调用，短则 <1ms，长则排队）
      │  ↑ NativeCallable.listener（任意线程 → 事件队列）
      ▼  │
C++ 线程：
  db-writer ×1      ← 所有写事务串行
  db-reader ×2      ← 只读连接，WAL 并发
  scan-worker ×N    ← N = min(4, CPU)，解析标签/封面
  download ×6       ← 线程数固定开到并发上限，真正的并发度是 claimLocked 里的闸门（默认 3，可配置 1–6）
  transcode ×1      ← 任务队列（串行），单任务内部的 ffmpeg 并行由 `--jobs` 控制
  sync ×1           ← P1
```

规则：

- `CoreClient` 内所有调用串行化；需要并发的（如查询 + 扫描）由核心内部线程池处理，FFI 调用本身很快返回。
- 大结果集（≥500 条）由核心分页写入临时文件，返回文件路径，Dart 侧 `File.readAsString` 后解析——避免单次 JSON 过大。默认页大小 200，通常不触发。
- 关闭顺序：`scan.cancel` → 等待任务 → `download.pause all` → `yx_shutdown`。落地在 `~CoreContext` 里是 `scanner_.reset(); transcodeJobs_.reset(); downloads_.reset();`——三者的析构各自 join 自己的后台线程，而下载是最后一个，因为前两者结束时还会写库，而写库要走 `downloads_` 还活着时才有意义的那条路径。`DownloadManager` 的析构按"暂停"收尾：`.part` 留着，下次启动 `restore()` 把遗留的 `running` 翻成 `paused`，用户点继续就断点续传。
- **全局锁序是 `ctx.dbMutex()` → `DownloadManager::mutex_`**，由 `dispatch.cpp` 定死（它在调任何 handler 之前就握着 dbMutex，handler 再往下拿模块自己的锁）。下载 worker 认领任务时也只能按这个顺序拿，反过来就是必然死锁；真正传输的那一段两把锁都不持有，只在写进度时短暂地拿一下。同理 `configure()` 不能重建线程池——它是从 handler 里被调到的，那时 dbMutex 已在手，而被 join 的 worker 正等着同一把锁。

---

## 5. 数据模型

### 5.1 实体与身份

| 实体 | 主键 | 说明 |
|---|---|---|
| `tracks` | UUIDv7（TEXT） | 本地生成、永不变；路径变化只改 `path` |
| `playlists` | UUIDv7 | 用户数据 |
| `playlist_items` | UUIDv7 | 引用 `track_id` + `track_ref` |
| `favorites` | `track_id` | 收藏本身即关系 |
| `play_history` | 自增 | 追加写，不同步删除 |
| `downloads` | UUIDv7 | 在线曲目下载记录 |
| `change_log` | 自增 `seq` | 同步流水（v1 只写不读） |

**id 的类型在 FFI 上是可见的**：`play_history` 和 `change_log` 用自增整数，因为它们**只在本机追加、从不参与同步**，不需要一个能跨设备唯一的 id；其余业务表用 UUIDv7 字符串。所以 `history.record` / `history.list` 下发的 `id` 是 JSON number，别的方法的 `id` 是 JSON string，Dart 侧的 `HistoryEntry.id` 相应地是 `int`。（这一条被写进文档是因为它踩过一次：Dart 侧按 `String` 读，容错的 `asString` 悄悄兜底成空串，直到 `recordPlay` 的硬转型才炸出来。）

**跨端身份**：`tracks.id` 是本机 UUID，换设备后不同。同步用户数据（收藏 / 歌单）时按以下优先级匹配曲目：

1. `content_id`（文件 SHA-256）——最可靠，惰性计算；
2. 指纹 `album_artist + album + title + round(duration)`（时长容差 ±2s）；
3. 都不匹配 → 显示为「不可用条目」，保留位置，用户可手动重新关联。

下载的在线曲目天然带 `source_id + remote_id`，跨端匹配最稳定。

### 5.2 SQLite Schema

> 2026-12-02：多源音乐库与投递箱同步要加的表和列（迁移 005 / 006：`accounts`、`track_cache`、`sync_peers`，`roots` / `tracks` / `playlists` 的新列）见 **§19.3**（007、008 也在那里）；迁移 009 的 `now_playing`（跨设备播放接力，不进 `change_log`）见 **§21.2**；下面是 001 的初始 schema。

```sql
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
PRAGMA synchronous = NORMAL;

CREATE TABLE meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
); -- schema_version / device_id / library_uuid / abi_version

CREATE TABLE roots (
  id        TEXT PRIMARY KEY,
  path      TEXT NOT NULL UNIQUE,
  enabled   INTEGER NOT NULL DEFAULT 1,
  added_at  INTEGER NOT NULL
);

CREATE TABLE tracks (
  id            TEXT PRIMARY KEY,              -- UUIDv7
  root_id       TEXT NOT NULL REFERENCES roots(id) ON DELETE CASCADE,
  path          TEXT NOT NULL,                 -- 相对 root，统一 '/'
  content_id    TEXT,                          -- sha256，惰性
  title         TEXT NOT NULL,
  artist        TEXT NOT NULL DEFAULT '',
  album         TEXT NOT NULL DEFAULT '',
  album_artist  TEXT NOT NULL DEFAULT '',
  track_no      INTEGER,
  disc_no       INTEGER,
  year          INTEGER,
  genre         TEXT,
  duration_ms   INTEGER NOT NULL DEFAULT 0,
  bitrate       INTEGER,                       -- kbps
  sample_rate   INTEGER,
  channels      INTEGER,
  format        TEXT,                          -- flac / mp3 / ...
  size          INTEGER NOT NULL,
  mtime         INTEGER NOT NULL,              -- unix 秒
  cover_id      TEXT,                          -- sha1，封面缓存键
  source_id     TEXT,                          -- NULL = 本地导入
  remote_id     TEXT,
  added_at      INTEGER NOT NULL,
  rev           INTEGER NOT NULL DEFAULT 0,
  updated_at    INTEGER NOT NULL,
  device_id     TEXT NOT NULL,
  deleted_at    INTEGER
);
CREATE UNIQUE INDEX ux_tracks_root_path ON tracks(root_id, path);
CREATE INDEX ix_tracks_album  ON tracks(album_artist, album) WHERE deleted_at IS NULL;
CREATE INDEX ix_tracks_artist ON tracks(artist)              WHERE deleted_at IS NULL;
CREATE INDEX ix_tracks_mtime  ON tracks(root_id, mtime);
CREATE INDEX ix_tracks_cover  ON tracks(cover_id)            WHERE cover_id IS NOT NULL;
CREATE INDEX ix_tracks_content ON tracks(content_id)         WHERE content_id IS NOT NULL;

CREATE TABLE playlists (
  id         TEXT PRIMARY KEY,
  name       TEXT NOT NULL,
  sort_key   TEXT NOT NULL,                    -- 歌单列表排序（分数索引）
  created_at INTEGER NOT NULL,
  rev        INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL,
  device_id  TEXT NOT NULL,
  deleted_at INTEGER
);

CREATE TABLE playlist_items (
  id          TEXT PRIMARY KEY,
  playlist_id TEXT NOT NULL REFERENCES playlists(id) ON DELETE CASCADE,
  track_id    TEXT REFERENCES tracks(id) ON DELETE SET NULL,
  track_ref   TEXT,                            -- content_id / source:remote_id / 指纹
  sort_key    TEXT NOT NULL,                   -- 分数索引
  added_at    INTEGER NOT NULL,
  rev         INTEGER NOT NULL DEFAULT 0,
  updated_at  INTEGER NOT NULL,
  device_id   TEXT NOT NULL,
  deleted_at  INTEGER
);
CREATE INDEX ix_items_playlist ON playlist_items(playlist_id, sort_key) WHERE deleted_at IS NULL;

CREATE TABLE favorites (
  track_id   TEXT PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  track_ref  TEXT,
  added_at   INTEGER NOT NULL,
  rev        INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL,
  device_id  TEXT NOT NULL,
  deleted_at INTEGER
);

CREATE TABLE play_history (
  id         INTEGER PRIMARY KEY AUTOINCREMENT,
  track_id   TEXT REFERENCES tracks(id) ON DELETE CASCADE,
  track_ref  TEXT,
  played_at  INTEGER NOT NULL,
  position_ms INTEGER NOT NULL DEFAULT 0,
  device_id  TEXT NOT NULL
);
CREATE INDEX ix_history_played ON play_history(played_at DESC);

CREATE TABLE play_state (          -- 每首的「上次播放位置」
  track_id    TEXT PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  position_ms INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL,
  device_id   TEXT NOT NULL
);

CREATE TABLE sources (
  id        TEXT PRIMARY KEY,                 -- jamendo / archive / musopen
  kind      TEXT NOT NULL,
  enabled   INTEGER NOT NULL DEFAULT 1,
  priority  INTEGER NOT NULL DEFAULT 100,
  config    TEXT                              -- JSON
);

CREATE TABLE downloads (
  id          TEXT PRIMARY KEY,
  source_id   TEXT NOT NULL,
  remote_id   TEXT NOT NULL,
  title       TEXT NOT NULL,
  artist      TEXT NOT NULL DEFAULT '',
  album       TEXT NOT NULL DEFAULT '',
  url         TEXT NOT NULL,
  format      TEXT NOT NULL,
  quality     TEXT,
  bytes_total INTEGER,
  bytes_done  INTEGER NOT NULL DEFAULT 0,
  state       TEXT NOT NULL,                  -- queued|running|paused|done|failed|cancelled
  error_code  TEXT,
  license     TEXT,
  page_url    TEXT,
  cover_url   TEXT,
  file_path   TEXT,
  created_at  INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL,
  UNIQUE (source_id, remote_id)
);

CREATE TABLE change_log (          -- 同步流水（v1 写入，P1 读取）
  seq        INTEGER PRIMARY KEY AUTOINCREMENT,
  entity     TEXT NOT NULL,
  entity_id  TEXT NOT NULL,
  op         TEXT NOT NULL,                   -- upsert | delete
  rev        INTEGER NOT NULL,
  updated_at INTEGER NOT NULL,
  device_id  TEXT NOT NULL,
  payload    TEXT
);
CREATE INDEX ix_changelog_entity ON change_log(entity, entity_id);

CREATE TABLE sync_pending (      -- 迁移 002（2026-12-01，§6.7 落地注）：L1 同步的挂起队列
  entity     TEXT NOT NULL,      -- 一行 = 一个实体的最新一条「本机库里还没有那首歌」的变更
  entity_id  TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  device_id  TEXT NOT NULL,
  payload    TEXT NOT NULL,      -- 完整的 Change JSON
  created_at INTEGER NOT NULL,
  PRIMARY KEY (entity, entity_id)
);

-- 迁移 004（2026-12-01）：L2 文件同步复用下载队列（§6.7 L2 落地注）。
--   ALTER TABLE downloads ADD COLUMN kind TEXT NOT NULL DEFAULT 'source';  -- 'source' | 'l2'
--   ALTER TABLE downloads ADD COLUMN headers TEXT;                          -- JSON 对象，L2 的 Authorization

-- 迁移 003（2026-12-01）：给同步落地前写的 change_log 行补快照（见 §6.7 落地注「升级」）
--   UPDATE change_log SET payload = json_object(...) FROM <当前还在的行> WHERE payload IS NULL
```

**迁移**：`PRAGMA user_version` 记录 schema 版本；启动时按 `migrations/NNN_*.sql` 顺序执行，每步一个事务，失败回滚并拒绝启动，提示「数据库版本过旧/过新」。

**时间与序号**：所有时间戳为 unix 秒（UTC）；`rev` 为本机单调递增，用于同步比较；`device_id` 为首次启动生成的 UUID，随所有写操作落库。

### 5.3 分数索引

歌单排序不用连续整数，避免两端同时拖动导致整表重排冲突。

- `sort_key` 为 base62 字符串（`0-9A-Za-z`），按字典序比较。
- 追加：在末尾 key 后生成更大的 key（末位进位，长度 +1）。
- 插入到 A、B 之间：取两 key 的字典序中点（逐字符取中，必要时加后缀）。
- 首尾插入：使用 `0000…1` 之前 / `zzzz…z` 之后的空间。
- 性质测试：任意连续 1000 次随机插入/移动后，列表顺序与预期完全一致，key 长度 < 64。

---

## 6. 核心模块

### 6.1 扫描器

**流水线（四段，可取消）**

```
walk（单线程，IO）
  └─> 枚举文件：跳过隐藏/系统目录、缓存目录、<1 KB 文件、非白名单后缀
        ↓ 分批 500 个路径
stat + 过滤（单线程）
  └─> 与 DB 中 (root_id, path) 比对 size/mtime，未变则跳过（增量核心）
        ↓ 变更集
parse（N 线程，CPU）
  └─> TagLib 读标签与时长；读封面；GBK 修复
        ↓ TrackRow
commit（单写线程）
  └─> 每 200 条一个事务；更新 cover 缓存；发 scan.progress
```

**规则**

- 扩展名白名单：`.mp3 .flac .wav .m4a .aac .ogg .opus .wma .ape .aiff .aif .wv .tta .mp1 .mp2 .dsf`。
- **落地注（2026-12-04）**：`core/src/scan/walker.cpp` 新增 MPEG Layer I/II 和 DSF，Windows 随包 libmpv 用三个测试文件验证了音频解码器选择。远程扫描经 `library.scan.extensions` 读取同一清单。TagLib 可能读不出部分 MP1 的入库时长，播放由 libmpv 负责。APE 已列入清单。Windows 随包音频版 libmpv 实测不含 DFF 所用的 IFF 解析器，`.dff` 暂不入库。
- 加密容器：`.mflac .mgg .qmc* .ncm` 命中即计入 `skipped_encrypted`，扫描结束提示一次，不读取文件内容。
- 标题兜底顺序：`TITLE` → 文件名（去扩展名、去前导 `01.` / `01 -`）→ 相对路径。
- 无标签文件：入库但标 `needs_meta`（`meta` 表记 root 级计数，不阻塞 UI）。
- 删除：文件不存在 → `deleted_at` 打墓碑 + 清理封面引用；`library.removeRoot` 才物理删除行。
  - 补充（2026-11-28 实现时确认）：`tracks.root_id` 是 `NOT NULL` + `ON DELETE CASCADE`，所以删掉 `roots` 行时本机的 `tracks` 行必然跟着消失——"删根但留着曲目"在 schema 层面做不到。因此 `deleteTracks` 的实际含义是**这次删除要不要同步给其他设备**：`true` 先给曲目打墓碑（rev+1 + `change_log` delete）再删根，`change_log` 不引用 `tracks`，记录得以留下并同步出去；`false` 直接删根，别的设备保留自己的副本。
    - 落地注（2026-12-08）：设置页「音乐目录」的移除对话框按这条语义重新措辞（`app/lib/ui/settings/settings_page.dart` 的 `_RootRow._confirmRemove`，用例 `app/test/ui/settings_page_test.dart`「移除目录的对话框按实际行为措辞」）。以前两个按钮叫「保留曲目 / 删除曲目」，前者写着「已入库的歌还在」——其实点下去本机的歌同样会消失，文案和行为对不上。现在对话框先说结果：「这个目录下的 N 首歌会从这台设备的曲库里移除，硬盘上的文件不会被删除」（N 为 0 时说「这个目录下没有已入库的歌，移除后不会再扫描它」），按钮是「取消 / 仅本机移除」（`deleteTracks:false`，其他同步设备上的歌不受影响）/「所有设备移除」（`deleteTracks:true`，红色实心按钮）。**刻意没做**「只停用、歌留在库里」的第三个选项（见 §13.1）：核心仓库层有 `db::setRootEnabled`（`db/repo_roots.cpp`），但没有对应的 FFI 方法和界面开关。音乐源页移除远程文件夹只有一个选项，固定 `deleteTracks:true`，不受这次改动影响。
- 符号链接默认不跟随（防环）；设置项可开。
- 长路径：Windows 超过 260 字符时自动加 `\\?\` 前缀。
- 取消：每个文件检查一次原子标志；取消后已完成部分保留，下次继续。

**性能目标**：1 万首 / 200 GB，SSD 首次 < 90s；二次启动仅 stat，< 3s。

> **实测（2026-12-08，Windows 开发机 i7-12700KF，Release 核心 DLL，文件已在系统缓存里，数据目录在 NVMe 上）**：1000 首首次导入，按专辑建文件夹、100 张封面的库 **0.72–0.84 s**（修掉「同一张封面被几个 worker 各存一遍」之前是 2.7–3.0 s，原因、改法和完整数字见 §14.5 落地注「同一张封面只让一个 worker 写」）；每首各带一张不同封面的库 2.9–3.1 s；1000 张专辑、每张一首 2.9–4.0 s（两次运行之间本来就有 ±15% 的波动）；5000 首 / 500 张封面 2.5–3.4 s。没有变化的二次扫描每 1000 首 50–95 ms。扫描全程在后台线程上，界面线程最长被挡的一下是等一批 200 条的写库事务：首次导入期间实测 ≤ 2 ms（修之前 8–14 ms）。**没测的**：机械盘冷缓存、Android 真机、真正的 1 万首（按 5000 首外推，按专辑存的库大约 5–7 s，在目标内）。

> **落地注 · 监视文件夹（2026-12-01，§13.1 原定 v1.1）**：`features/library/folder_watcher.dart` 对每个库根 `Directory.watch(recursive: true)`（Windows 是 ReadDirectoryChangesW，不轮询），事件 2s 防抖后 `library.scan.start(rootIds: [那个根])`；扫描进行中再来事件就记脏、`scan.done` 后补一次（核心只允许一个扫描；按 mtime/size 增量，重扫很便宜）。根的增删靠对账：启动、每 30s、每次补扫后比一次 `library.roots()`，新加的订、没了的退；目录不存在（U 盘没插）的跳过下次再试。`folderWatcherProvider` 非 autoDispose，壳和设置页的开关都 watch 它；config `watchFolders` 为 null 时按平台缺省（桌面开、移动端关），设置页「音乐目录」卡「监视音乐文件夹」切完 invalidate（旧表停、新表起，不用重启）。**壳级 widget 用例要 `folderWatcherProvider.overrideWithValue(null)`**（`fakePlayerOverrides()` 已带），不然真表去 watch 真目录、留下 pending timer。用例 `test/features/library/folder_watcher_test.dart`（真核心 + 真文件系统 + 真 watch，纯 test() 跑真时间）。

### 6.2 元数据与封面

- TagLib 覆盖 ID3v1/v2、Vorbis Comment、MP4、APE、WAV INFO。
- **乱码修复**：标签字节按 UTF-8 解码失败 → 依次尝试 GB18030 / GBK；再检测「UTF-8 被当 Latin-1」的 mojibake 特征（`Ã¤` 之类连续模式）并回转。结果写库，启动时不重复猜。
- **封面优先级**：内嵌（front cover）→ 同目录 `cover.*` / `folder.*` / `album.*` → 同专辑其他曲目 → 占位图。前两级在扫描时决议并写进 `tracks.cover_id`（§14.5），第三级在 `cover.get` 读的时候兜（`db::findAlbumCoverId`）——放在读这一侧是因为"同专辑谁有封面"会随后续扫描变化，扫描时回填的话先扫到的那几首会永远停在"没有封面"。第四级（占位图）是 UI 的事。
- 封面缓存：`covers/orig/<sha1前2>/<sha1>.jpg|png` + 缩略图 `covers/160/…`、`covers/320/…`；同一封面跨曲目按 `cover_id` 去重。
- 封面读取上限：超过 4000×4000 的图解码时缩到 1600 长边再存，避免内存暴涨。
- ~~显式不做：写回标签（P2）~~、在线补全元数据（非目标）。**写回标签已落地（FR-1.9，2026-12-01，P2 提前做）**：FFI `library.tracks.updateTags {ids, title?/artist?/album?/albumArtist?/genre?/trackNo?/discNo?/year?, writeFile?}` → `{ok, items:[{id, fileWritten}]}`。只改给出的键；字符串空串 / 数字 `null` = 清掉（`meta::TagEdit` 的数字「删掉」是 0）；`title / trackNo / discNo` 只能配单个 id。`writeFile`（缺省 true）时：`scan::resolvePath` 拼绝对路径 → **先拷一个同扩展名的临时副本**（`xxx.yinxia-tmp.flac`，TagLib 按扩展名挑解析器；副本的只读属性要补回写权限）→ `meta::writeTags(overwriteExisting=true)` 改副本 → `Written` 才 `rename` 替换回去（TagLib 原地重写失败会留半个文件，用户的曲库不能赌）→ 把新 size / mtime 一并写进库（不然下次扫描白解析一遍）；`Failed` → `io_error`，**整批不落库**（事务回滚）；`Unchanged` / `Unsupported`（没 TagLib 的构建）文件不动、只改库、`fileWritten=false`。库那一侧 `db::updateTags` 只动给出的列 + rev+1 + change_log 快照（带改后的标签列），最后发 `library.changed`。
  - Dart：`LibraryRepository.updateTags(ids, fields, writeFile)`；对话框 `ui/library/tag_edit_dialog.dart`（歌曲行 ⋯「编辑标签…」单曲全字段；专辑详情页 AppBar「编辑专辑信息…」多首只有专辑级字段）。**只发和初始值不同的字段**——整专辑一起改时各首原本不同的艺术家 / 年份不会被动。手机上 `writeFile=false`（SAF 目录多半不可写，FR-1.9 的「移动端可能只写库」）。用例：`core/tests/test_ffi_tags.cpp`（5 条，含 Windows 只读文件整批回滚）、`test/features/tag_edit_repository_test.dart`（3 条）、`test/ui/tag_edit_dialog_test.dart`（4 条）。
- **歌词**（M7，§13.1：本地优先）：同目录同名 `.lrc`（`a.flac` → `a.lrc`；大小写敏感的文件系统上再试 `.LRC`）优先，其次内嵌（TagLib PropertyMap 的 `LYRICS` / `UNSYNCEDLYRICS` / `LYRICS:<描述>`，即 ID3v2 USLT、Vorbis LYRICS、MP4 ©lyr、APE）。找到了却一行都解不出（空文件、只有标签）当作没有、看下一级。**本地没有带时间轴的歌词时去网上找**——在线歌词的落地注在下面（2026-12-01）。
  - `.lrc` 编码：BOM（UTF-8 / UTF-16LE / UTF-16BE）优先；无 BOM 时合法 UTF-8 原样用，否则按 GBK 宽松解（坏字节换 U+FFFD 继续，GB18030 四字节序列整体换一个 U+FFFD）——`meta::decodeTextBytes`。不认 Big5 / Shift-JIS。内嵌歌词走标签那套 `fixMojibake`。超过 1 MiB 的 `.lrc` 不读（在线歌词交给 `lyrics.parse` 的文本也是这个上限）。
  - 解析（`meta::parseLrc`，核心做、Dart 只收行表）：行首一个或多个 `[mm:ss]` / `[mm:ss.x~xxx]` / `[mm:ss:xx]`（分钟最多 3 位），多个时间戳展开成多行；`[offset:±ms]` 整体平移（正数提前，LRC 惯例，结果不小于 0）；其余 `[字母:…]` ID 标签丢掉；时间戳之后的方括号是正文（`[00:10.00][合唱]…`）。至少一行带时间戳就是同步歌词——按时间**稳定**排序（同一时刻的原文 + 译文保持文件先后），无时间戳的行丢掉；空正文保留（间奏）。一行时间戳都没有时整段当纯文本，去掉首尾空行。
  - **逐字时间**（2026-12-01）：增强型 LRC 的 `<mm:ss.xx>` 不再丢掉，收进 `LyricLine::words`——第一个 `<` 之前的文字算第一个词、从行首时刻开始；每个词的文字连同它后面到下一个词之前的空白（只修整行的两头）；连着两个标记之间没文字时后者生效；同一句在后面的时刻再出现（一行多个时间戳）时逐字时间整体平移；只有标记没有文字的行不算逐字行。各词拼起来就是 `text`。
  - **分组**（2026-12-01）：同一时刻的几行算一组——第一行是原文，其余按文字分：原文含中日韩文字（汉字 / 假名 / 谚文）而这一行只有拉丁字母 → 音译（罗马音 / 拼音），否则 → 译文。时间戳相差不超过 `kLyricGroupToleranceMs`（80ms，两边各自标注的译文常差零点几秒）也算同一时刻，这些行的时间戳**对齐到组首**——所以 UI 只要比较相等就能把一整组一起点亮（`activeLyricRange`）。译文 / 音译行的 `words` 清空，逐字高亮只做原文。QQ 音乐、LRCLIB 都是原文、译文分两个文本给的：`parseLrc(utf8, translationUtf8, transliterationUtf8)` 只取另外两段里带时间戳的行，按时间戳（同一容差）挂到原文对应的那一组后面——译文在前、音译在后，对不上的丢掉；原文自己不是同步歌词时两段都不管。
  - 读取时机：`lyrics.get` 每次现读文件，不入库、不缓存——用户改了 `.lrc` 重开播放页就能看到；播放页这一侧由 `lyricsProvider`（autoDispose.family）按 trackId 持有，进度 tick 不重查。
- **在线歌词**（✅ 2026-12-01）：本地优先——本地没有、或只有不带时间轴的纯文本时才上网。
  - **来源**：两家，固定顺序 `qq`（QQ 音乐）→ `lrclib`（LRCLIB），接口契约见 §13.6。都是不用登录的公开接口：QQ 先搜歌拿 `songmid` 再取词，中文歌覆盖面最好，原文译文都有；LRCLIB 是开放社区库，欧美 / 独立音乐为主。**网易云试过没接**：它的搜索接口不带 cookie 时返回不相干的结果。
  - **匹配**（`features/lyrics/lyric_match.dart`，纯函数，三家通用）：搜索结果是模糊的，逐条打分——标题归一化（小写、全角转半角、去空白和标点）后整串相等 1.0、去掉括号部分（`(Live)` / `（Remastered）`）相等 0.8，否则淘汰；艺术家（`A / B`、`A feat. B` 拆成几个人）有相等的 1.0、包含 0.5，对不上淘汰；时长差 ≤2s 得 1.0、≤5s 得 0.5、≤15s 得 0、再大淘汰；候选比本地多出的版本词（live / 现场 / remix / 伴奏 / 翻自 / 钢琴 / dj / 版…，拉丁词要整词匹配，`Oliver` 不算）每个扣 0.8，伴奏 / instrumental / karaoke 直接淘汰；专辑相等 +0.2。本地没标艺术家时靠时长把关，核不了时长就不认。取分最高的，平分取搜索结果里靠前的。
  - **调度**（`features/lyrics/lyrics_service.dart` 的 `OnlineLyricsService`）：先查磁盘缓存；没有就按顺序问，谁先给出**带时间轴**的用谁（后面的不再问），某家只给得出纯文本的先攥着垫底；每家都明确说没有才记负缓存（7 天），有一家没问成（网络错误）不记、下次接着问。解析不在这儿——文本经 `lyrics.parse` 交回核心（`LibraryRepository.parseLyrics`），所以本地和在线是同一套语法。
  - **手动换一条**（✅ 2026-12-09，§7.1 落地注「手动换一条」）：自动匹配找错了（同名不同人的、翻唱的、现场版）或者什么都没认出来时，用户可以从候选里自己挑一条。每家多给两个方法：`candidates(query)` 搜歌、`fetch(candidate)` 按候选取词；`lookup` 仍是「搜 + 打分 + 取词」一步到位，只是把最后取词的那一条的 key 也记下来。`OnlineLyricsService.candidates(query)` 把启用的各家搜到的合成一张列表，用**同一个打分**排序（`rankCandidates`：分高的在前，标题对不上本地这首歌的排最后，平分按各家给的先后）；某一家没问成就跳过它，一条都没搜到、而且有哪家没问成才抛网络错误——「没问成」不当成「没有」。`choose(query, hit)` 取词、交核心解析，解出了东西才**覆盖缓存**（原来记着「没找到」或者自动匹配那一条都盖掉），并标成手选（`OnlineLyrics.manual` + `candidateKey`，缓存文件里只在非缺省时写这两个键，老缓存读回来是 false / 空）；没取到、解不出一行东西都回 null，缓存不动。**手选的这条一直用到用户点「重新搜索」为止**（`forget` 清缓存，回到自动匹配）；重开 App 还是这条。候选的 key 各家自己定，见 §13.6。
  - **缓存**（`lyrics_cache.dart`）：`<数据目录>/lyrics/<sha256(归一化标题|艺术家)>.json`，存**原始文本**而不是解析结果（解析器以后改了，旧缓存自动跟着变好）；条目带当时的时长，读的时候核对，差 5 秒以上当不是同一首（键里不带时长：同一首歌换个编码会差零点几秒）。写入「临时文件 + rename」。不放歌曲旁边：手机上音乐目录多半没有写权限（SAF / MediaStore）。
  - **接线**：`lyricsOnlineProvider`（config `lyrics.online`）/ `lyricsServiceProvider`（缓存 + 启用的各家 + 解析入口，缓存目录问核心的 `app.info`）/ `lyricsHttpProvider(<id>)`（每家一道 ≤1 req/s 的限速闸，定义在 `features/discover/providers.dart`，**由 main override 注入**——没注入时 `lyricsServiceProvider` 退成一个空壳、`lookup` 恒 null，于是用例里的在线歌词天然是断的，不会真发请求）。`playback/player_providers.dart` 的 `lyricsProvider`（先看在 App 里改过的那一份，见下面「改歌词」）：`lyrics.get` 带时间轴 → 直接用；否则在线开着就 `service.lookup(LyricsQuery.of(track))`；在线这条路上任何失败都退回本地那一份（可能是空）。
  - **UI**（§7.1 落地注）：译文 / 音译行小一号不加粗；带逐字时间的行按字扫过去；在线歌词底部标「歌词来自 X」（手选的多一个「（手动选择）」），带「换一条」（列候选让用户挑，`ui/playback/lyrics_pick_dialog.dart`）、「重新搜索」（忘掉这首歌的缓存再读一遍，也是「放弃手选」）和桌面端的「保存到歌曲旁边」（`toLrcText` 写回同名 `.lrc`，已经有先问一声；存完它就是本地歌词了）。自动匹配什么都没认出来时，空状态上除了「重新搜索」还有「选择歌词」。网上没找到、退回去显示本地的纯文本歌词时没有出处栏，也就没有这两个入口（§13.1）。
  - **设置**：设置页「歌词」卡（§8.2 `lyrics.*`）。在线歌词会把歌名 / 歌手 / 时长发给歌词接口——卡的副标题里写明，关了就不发。
  - 桌面悬浮歌词**已做**（2026-12-02，Windows，§7.8）；网易云源；在线歌词的音译（两家接口都不给，音译只认得出本地 `.lrc` 里自带的）；LRCLIB 的逐字歌词（它说 `hasWordSync`，但 `syncedLyrics` 里不带内联标记）。
  - 探针：`app/tool/lyrics_probe.dart <标题> <艺术家> [时长秒] [专辑]` 对真接口跑一遍（逐家单问 + 「换一条」的候选列表和手选 + 调度 + 缓存）。用例：`core/tests/test_lyrics.cpp` 29 条（解析 25、`lyrics.get` / `lyrics.parse` 端到端 4）；Dart `test/features/lyrics/`（匹配 15、QQ 9、LRCLIB 12、缓存 7、调度 23（其中「换一条」10）、装配 12、保存 3、改歌词的存储 22）、`test/ui/lyrics_view_test.dart` 37（其中「换一条」12、「添加歌词」3）、`test/ui/lyrics_editor_page_test.dart` 16、`test/core/models/lyrics_test.dart` 14。
- **改歌词**（✅ 2026-12-10，FR-5.9）：在 App 里对着 LRC 原文改，或者从零写一份。存储和规则在 `features/lyrics/lyrics_edits.dart`，页面在 `ui/playback/lyrics_editor_page.dart`，几个待定的取舍写在 §13.1。
  - **入口**：播放页标题栏的「编辑歌词」（`Icons.edit_outlined`；**在播的是库里的曲目时才有**——试听、没在播时没有可改的对象）；歌词区空状态上的「添加歌词」（在线开着时排在「重新搜索」「选择歌词」后面）。曲目行尾的 ⋯ 菜单和右键菜单里**没有**入口（§13.1）。
  - **存哪儿**（`lyricsEditTargetFor`）：桌面端、歌在本机的音乐目录里 → 直接写回**歌曲旁边的同名 `.lrc`**（`lyrics_sidecar.dart` 的 `writeLyricsBesideTrack`：UTF-8 不带 BOM、`\n` 换行、去掉首尾空白），存完它就是本地歌词，离线可看、跟着文件走；其余（手机 / 平板、远程音乐源上的曲目）→ 存进音匣自己的数据目录 `<数据目录>/lyrics/edits/<曲目 id>.lrc`（下面叫「覆盖层」；`LyricsEditStore`，临时文件 + `renameOver`，目录问核心的 `app.info`，和在线歌词的缓存同根；核心没起来时是一个存不了的空实现 `LyricsEditStore.disabled`）。桌面端往歌曲旁边写失败（只读盘、盘没插着、音乐目录刚被移除）时退而存进覆盖层，提示里说明「歌曲所在的目录写不进去，这份歌词改存进了音匣里」。
  - **读的顺序**（`playback/player_providers.dart` 的 `lyricsProvider`）：覆盖层（`Lyrics.source == 'edit'`）→ 本地 `.lrc` / 内嵌 → 远程曲目的 sidecar → 在线。覆盖层排在最前，所以它盖过在线歌词；覆盖层里那份解不出一行歌词时当没有（保存时验过，几乎不可能）。往歌曲旁边写成功时顺带删掉覆盖层里的那一份——不然以前写不进去时存的那份会一直盖着文件。
  - **文本框里的初始文本**（`loadLyricsEdit`，按「离用户手改的那份最近」排）：① 覆盖层里有一份 → 它的原文；② 歌曲旁边有 `.lrc`、而且是 UTF-8（不超过 1 MiB；去掉 BOM、换行统一成 `\n`）→ **文件原文**——核心解析时不留 `[ti:]` `[ar:]` `[offset:]` 这些标签，从解析结果重新拼会丢，能用原文就用原文；③ 现在显示的那份重新拼成 LRC（`toLrcText`）——内嵌歌词、在线歌词，也包括**不是 UTF-8（GBK / ANSI）或者超过 1 MiB 的 `.lrc`**：那种文件的原文不进文本框（硬按 UTF-8 读出来是乱码，再存回去就把文件弄坏了），进的是核心解码之后重新拼的那一份，`[ti:]` 之类的标签不在；④ 都没有 → 空白。
  - **保存**（`saveLyricsEdit`）：先过一遍核心的解析（`lyrics.parse`，和本地 / 在线是同一套语法）——空的、超过 1 MiB 的、一行歌词都解不出来的（只有 `[ti:]` 之类的标签）不收，原因写在文本框下面、页面不关；纯文字行也算歌词（不同步），照收。歌曲旁边已经有 `.lrc`、而文本框里的不是它的原文（覆盖层里有一份，或者那个文件不是 UTF-8 / 太大、文本框里是重新拼的）→ 先问「覆盖已有的歌词？」（不替换 = 什么都不做，回到编辑器）；选了「替换」，写回去的就是 UTF-8 的文件。存完 `ref.invalidate(lyricsProvider(id))`，歌词区立刻换成新的；SnackBar 说一声存到了哪儿。
  - **恢复**：编辑页标题栏的次要动作。覆盖层里有一份 →「恢复原歌词」（删掉覆盖层里的那一份，先问）；否则歌曲旁边有 `.lrc` →「删除歌词文件」（只删这一个文件，先问；删不掉说一声）。两样都有时先给「恢复原歌词」——盖着的是它；恢复之后再进编辑器才是「删除歌词文件」。都没有就没有这个按钮。
  - **页面**：`LyricsEditorPage` 只管界面（初始文本、「存到哪儿」的一句话、保存和次要动作的回调都由 `showLyricsEditor` 交进来，所以用例不碰文件就能测）。页首是歌名、「歌手 · 存到哪儿」和一句格式提示（每行开头写时间 `[01:23.45]`，不带时间的行不跟着滚动）；下面是一个撑满的多行文本框（等宽数字，时间戳的列对得齐），打开时光标就在里面；没改过时「保存」是灰的。改过之后按返回键 / Esc 先问「还有没保存的改动，关闭之后就没有了」（继续编辑 / 放弃）；桌面快捷键 **Ctrl+S 保存**（§7.5；不用 Ctrl+Enter，原因写在那里）。编辑页推在**播放页所在的那个 Navigator** 上——手机上是内容区那一层，和别的二级页一样只盖住内容区（§7.1 落地注「手机端重排第二批」）。
  - **`lyricsProvider` 里等数据目录的写法**（Riverpod 2.6.1，踩过）：想「数据目录还没定就先不等」而写 `ref.watch(lyricsEditStoreProvider).valueOrNull` 是错的——`.valueOrNull` 虽然不阻塞，但它照样登记了依赖：数据目录一到位，正在加载的 `lyricsProvider` 被重算一遍，在线歌词白找一次（请求发了两遍）；用例里只 `read(.future)`、没有界面盯着它的时候，被重算的那一次还会报 `Bad state: The provider … was disposed during loading state, yet no value could be emitted`。反正后面要用这个值，就 `await ref.watch(lyricsEditStoreProvider.future)`（和 `lyricsServiceProvider` 里等 `appInfoProvider.future` 是同一个写法）：`.future` 只在值**变**的时候通知，第一次解析不会触发重算。连带的一条用例规矩：读 autoDispose provider 的 `.future` 之前先挂一个监听者把它按住（`lyrics_providers_test.dart` 的 `readLyrics`）。
  - **打开编辑器时先等「现在的歌词」**（`showLyricsEditor` 的 `_currentLyrics`）：初始文本要用 `lyricsProvider(id)` 的结果，而它是 autoDispose 的。宽窗口（≥720）的播放页一直建着歌词区，有人盯着它，值是现成的；手机和不到 720 宽的窗口默认显示唱片、歌词区不在树里，没人读它——原来这里写 `ref.read(lyricsProvider(id)).valueOrNull`，读到的是「还没有」，内嵌 / 在线歌词明明有，文本框却是空白（2026-12-10 提交前对着真核心走验收步骤时发现的）。现在等它出结果：先 `container.listen(lyricsProvider(id), …)` 挂一个什么都不做的监听把 provider 按住（同上一条），再 `await container.read(lyricsProvider(id).future)`，读完把监听拆掉；读失败当作没有歌词。后果有两个：① 这首歌的歌词是点「编辑歌词」时才去找的，在线歌词要去一次网络，手机上从点击到页面出来可能要等一下（没有超时；在线那条路自己会退回本地那一份）；② `lyricsProvider` 抛出来的错在这里被吞掉——它内部已经把在线那条路的失败兜住了，剩下的只有核心读不了库之类的情况。`ProviderContainer` 用 `ProviderScope.containerOf(context, listen: false)` 拿（flutter_riverpod 2.6.1 的 `WidgetRef` 没有 `container`）。桌面端窗口再窄也不受这个问题影响：悬浮歌词的控制器（`floatingLyricsControllerProvider` → `currentLyricsProvider`）一直盯着当前这首歌的歌词，早就找好了——所以这一条的回归用例要拿 `FakeDesktopHost(supported: false)` 把悬浮歌词那条线掐掉才测得到（§15.7 陷阱 16）。
  - **刻意没做**：打轴（点一句定时间、逐句微调）和逐句的结构化编辑——用户对着 LRC 原文改，和用记事本改 `.lrc` 是一回事，只是不用离开音匣；译文 / 音译行不单独编辑（它们是原文里的行，一起改）；把在线歌词连同译文合并写进本地文件以外的批量操作；专门「把 GBK 的 `.lrc` 转成 UTF-8」的入口（那种文件在编辑器里显示的是解码后重新拼的一份，改过东西再选「替换」，写回去的自然是 UTF-8；没改过时「保存」是灰的，不会原样重写一遍文件）；覆盖层不进备份、不同步到别的设备（§13.1）。
  - **用例**：`test/features/lyrics/lyrics_edits_test.dart` 22 条（存哪儿、初始文本的四种来路、保存的校验和「写不进歌曲旁边就存进覆盖层」、恢复）；`lyrics_providers_test.dart` 里 4 条（覆盖层盖过本地和在线、解不出歌词时当没有、核心没起时不报错）；`test/ui/lyrics_view_test.dart` 的「添加歌词」3 条（从空白写、已有 `.lrc` 时原文进文本框和「删除歌词文件」、打不开时提示）；`test/ui/lyrics_editor_page_test.dart` 17 条（页面本身 13 条：保存的灰 / 亮、回传原文、不收的原因、取消、别的错、Esc / 返回先问、Ctrl+S、次要动作、窄屏；播放页的入口 2 条；**对着真核心走一遍** 2 条：播放页 → 编辑歌词 → 文本框里是 `.lrc` 的原文 → 改一句 → 保存写回文件 → 歌词区换成新的；手机上没人盯着歌词时，点「编辑歌词」才去找在线歌词、文本框里是找到的那份而不是空白）。桌面 1000 宽（深浅两套）和手机 390 宽的页面渲染成图看过；**真窗口 / 真机没验**（handoff 待人工验收第 45 条）。

### 6.3 播放（Dart 侧）

```
Idle ──play(track)──> Loading ──ready──> Playing ──pause──> Paused
  ▲                      │                 │                 │
  └────stop/结束──────────┴──error──> Error └────resume───────┘
```

- `PlayerService` 对外：`playQueue(tracks, index)`、`toggle()`、`next()`、`previous()`、`seek(ms)`、`setVolume(0..1)`、`setMode(SEQUENTIAL|REPEAT_ALL|REPEAT_ONE|SHUFFLE)`。
- 队列规则：点击列表某行 → 以当前视图顺序整体入队，从该行开始；`previous` 在播放 > 3s 时先回本曲开头。
- 随机：生成洗牌序列并保存（seed 落在配置），当前曲目保留首位，保证 `previous` 可回退；`next` 走序列而非每次随机。
- 进度持久化：每 5s 写 `play_state`；切歌、暂停、退出时立即写。
- 音量：保存 0..1 的滑块位置，跨会话保留；PC（libmpv）与网页（`<audio>`）统一按 `v^1.5` 曲线换算成线性振幅。
  - **落地注（滑块音量，2026-12-15 调优）**：原先直接沿用 libmpv 默认的三次曲线（`v^3`），滑块 50% 时振幅只剩 0.125（-18.1 dB），用户实测 PC 和网页拉到一半就几乎没有声音。现改为统一在 `playback/audio_backend.dart` 提供 `volumeControlToAmplitude`（`v^1.5`：50% → 0.354 / -9 dB，25% → 0.125 / -18 dB）、`volumeControlToMpvPercent`（`sqrt(v) * 100`，抵消 libmpv 的三次曲线使其最终输出对齐 `v^1.5`）和 `amplitudeToVolumeControl`（`a^(2/3)`，供交叉淡化等功率曲线使用）。原有配置保存的滑块位置无需迁移。
- **音乐库「每日随机」排序（2026-12-15）**：`library.tracks.query` 的 `sort.field` 新增 `random` 并接受 `sort.seed`（前端传当天本地 0 点 Unix 毫秒时间戳 `dailyRandomSeed()`）。C++ 核心（`repo_tracks.cpp`）与网页云端内存库（`cloud_library_store.dart`）共用同一份 FNV-1a-32 + Murmur3 `fmix32` 确定性哈希（`dailyShuffleKey`），保证同一天内翻页和跨端顺序稳定、跨零点自动换一套全新顺序；开关保存在 `config.library.dailyRandom`（缺省关），宽屏放在「音乐库」页头曲目数旁（`DailyRandomToggleButton`），窄屏放在搜索栏右侧快捷图标及排序菜单首项。
- 倍速（FR-5.3，P1）：`setRate(0.5..2.0)`，档位 0.5 / 0.75 / 1.0 / 1.25 / 1.5 / 2.0；变速不变调（mpv 的 `speed` + 缺省开的 scaletempo2）；是播放器级属性，换曲沿用、跨会话保留（config `playbackRate`）。入口：全屏播放页标题栏、桌面宽屏播放栏音量条右侧（`PlayerRateButton`，原速灰字、变速高亮）。MediaSession 的 `PlaybackState` 速度跟着给真实倍速（`media` 通道多带一个 `rate` 键），否则 Android 通知栏进度按 1× 外推、和声音对不上；Windows SMTC 不读这个键。
- 后台：`audio_service` 暴露 MediaSession（Android 通知栏、iOS 锁屏）。Windows 的 SMTC + 键盘媒体键已自写落地（不经 audio_service），见 §7.7。
- **无缝播放 / 均衡器（FR-5.7 / FR-5.8，P2 提前做，2026-12-01）**：都走 mpv 属性——media_kit 的 `Player.platform as NativePlayer` 有 `setProperty`（`NativePlayer` 从 `package:media_kit` 直接导出）。`AudioBackend` 加了 `setGapless(bool)` / `setEqualizer(List<double>? gains)`（默认实现给假后端：当成功）和 `equalizerSupported` 流；`PlayerService` 透传；`player_providers` 构造时按 config 打一遍。
  - 无缝：`gapless-audio=yes`（mpv 缺省 `weak` 只对同格式无缝）；关 = 回 `weak`。config `playback.gapless`，缺省开。
  - **淡入淡出（2026-12-04 更新）**：`playback/player_service.dart` 在打开曲目或继续播放之前先将后端音量置零，等播放状态和时长或位置就绪后用 600 ms 淡入。手动暂停、换曲和正常退出从当前倍率用约 180 ms 淡出至零，再发后端命令；换曲通过打开令牌取消前曲未完成的操作。系统拔耳机仍走立即暂停。自然结尾保留约 1.5 秒淡出，过短曲目跳过结尾淡出。传给后端的音量控制值是 `_volume × _ramp`，用户保存的音量不随斜坡变化。`playback.fade` 在 Windows 未配置时默认开启，明确保存的选择继续生效，可在「设置 → 播放 → 淡入淡出」切换。两首歌重叠的交叉淡化见下一条。`test/playback/player_service_test.dart` 覆盖开播与恢复前的静音、暂停及退出前的淡出，以及换歌时取消旧暂停。
  - **交叉淡化（FR-5.7，2026-12-10）**：两首歌叠着放——上一首快结束时下一首渐起、上一首渐弱，中间不留停顿。随包的 libmpv 里 FFmpeg 的滤镜只编了 `overlay` 和 `equalizer` 两个（没有 `acrossfade`，原因见下面均衡器那条），单个解码器里挂不了交叉淡化滤镜，所以用**两个解码器实例轮流当「当前出声的那个」**（`playback/player_service.dart` + 两份 `MediaKitAudioBackend`）。
    - 三个引用：`_primary`（构造时给的后端）、`_backend`（当前出声的，换位之后就不是 `_primary` 了）、`_standby`（第二个，由 `PlayerService.createStandby` 懒建：把交叉淡化调成大于 0 时建，或者第一次要预载时建；没给 `createStandby`（测试里的 `FakePlayer`）就当这个功能用不了，照常切歌）。`_other` 是「不是当前出声的那个」。每换一次位两个就互换一次，**预载和换位一律开在 `_other` 上**，不能写死 `_standby`（换过一次位以后 `_standby` 正是出声的那个；第一版就栽在这里，用例「两个后端轮流当『当前』」盯着）。
    - 状态 `_Handover`：`none` → `preloading`（下一首已经在另一个后端上静着打开）→ `blending`（已经换位：新曲在 `_backend` 上出声，旧曲在 `_other` 上走尾巴）。
    - **预载**（`_maybePreloadNext`，跟着进度事件走）：交叉淡化 > 0、没有别的交接在进行、正在播、曲子够长（时长 ≥ 2 × 交叉淡化 + 5 秒）、离结尾不到「交叉淡化 + 3 秒」（`kCrossfadePreloadMs`）时，问队列「自然播完会落到哪一首」（`PlaybackQueue.peekNext({auto: true})`，只看不动；单曲循环、顺序播放的末曲、随机播放一轮的末曲都答 null，不预载），解析路径，在 `_other` 上把音量设成 0、`open(uri, autoPlay: false)`。另一个后端报出时长（`_loadedDurationMs > 0`）才算载入好。往回拖出窗口超过 2 秒，这份预载卸掉，快完时重新预载。预载失败（路径解析不了、`open` 抛异常、打开时 errors 流上有错、第二个后端建不出来）只记一个 `_preloadFailedId`，这首旧曲播完之前不再试（进度事件一秒来好几条，不记就是反复去打开同一个坏文件 / 在线地址）；到时走原来的切歌路径：报「无法播放」并跳过。
    - **换位**（`_maybeStartCrossfade` → `_startCrossfade`）：`preloading`、正在播、载入好了、离结尾 ≤ 交叉淡化秒数时：再核对一次 `peekNext` 还是预载的那一首（这期间改了模式 / 动了队列，这份预载就作废），存旧曲的断点和会话，`_queue.next(auto: true)`，把 `_backend` 换成另一个（打开令牌、时长一起换），然后才 `play()`。新曲的倍率从 0 起，旧曲保持换位那一刻的倍率（淡入淡出可能已经把它降下去一截，记在 `_outgoingRamp`）。
    - **斜坡**（`Timer.periodic(33 ms)`，`_crossfadeTick`）：等功率曲线，两条振幅是 `sin(t·π/2)` 和 `cos(t·π/2)`——两首不相关，功率相加始终是 1，中间不塌（线性交叉的中段会轻 3 dB）。算出来是振幅，libmpv 的音量控制值是振幅的三次方（见上面「滑块音量」），所以开三次方再交给后端：`_ramp = ∛sin`、`_otherGain = _outgoingRamp × ∛cos`，两个后端各拿「音量 × 自己的倍率」。斜坡按实际时间走（2× 倍速时剩下的 0.8 秒曲子只有 0.4 秒现实时间），最短 300 ms（`kCrossfadeMinMs`，拖进度条直接跳进最后一瞬间时用）；暂停中的格子不走。
    - **旧曲提前播完**：随包的 Windows 版 libmpv 报「播完」的时刻，按它自己报的进度算比曲子的标称时长早约 270 ms（8.000 秒的 WAV，三次量到的都是进度走到 7.730 秒时发 `completed`；有没有另一个解码器在播都一样）。这时斜坡往往还剩一段。旧曲的 `completed` / `playing=false` 进 `_onOtherEnded`：**不去暂停旧曲**（它缓冲里可能还有一点尾巴，这时候发暂停会把它掐断；它自己已经停了），新曲不等剩下的斜坡，从当时的倍率在 150 ms 内（`kCrossfadeTailMs`）直线补到满音量，旧曲的倍率同时直线降到零。斜坡只剩两三格时才播完，就直接收场。旧曲这次「播完」不会触发跳下一首（只有 `_backend` 上的 `completed` 才算数）。报「播完」之后缓冲里的尾巴到底还放不放得出来，这台机器上量不了（要录系统的声音输出）；上面的做法在两种情况下都不难听。
    - **打断**：叠着的时候暂停 → 两首一起停（淡入淡出开着就两首一起淡出），继续播放只放新曲（淡入淡出关着倍率直接回满，开着就重新淡入）；手动下一首 / 换队列 / 试听 / 恢复会话 / 打开出错跳下一首 → `_resetPlayback` → `_cancelHandover()`（旧曲停、倍率复位）；把交叉淡化调成 0 → 正叠着的立刻收场（新曲回满音量、旧曲停），只预载的那份卸掉；退出时两个后端都释放——**换过位以后 `_backend` 和 `_standby` 是同一个**，要按 `_primary` + `_standby` 各释放一次，不能按 `_backend` + `_standby`。
    - 倍速 / 无缝 / 均衡器同时打到两个后端上（第二个建出来的时候照当前的值补打一遍），`equalizerSupported` 只看 `_primary`。叠着的时候「淡入淡出」开关不碰新曲的倍率（归斜坡管）；旧曲的自然结尾淡出（1.5 秒那条）在叠着的时候不再另起一层。
    - 配置 `playback.crossfade`：秒数，0–12（`kMaxCrossfadeSeconds`），**缺省 0 = 关**（§13.1）；越界 / 坏值夹回范围或回 0。设置 → 「播放」卡「交叉淡化」一行加滑块（`ui/settings/playback_settings_card.dart`，0 显示「关」）：拖动时就打到播放器（马上听得出变化），松手落盘；`player_providers.dart` 启动时按配置打一遍。
    - 用例：`test/playback/player_service_test.dart` 的「交叉淡化」一组 19 条（假后端走完整流程：预载时机、换位、等功率、两个后端互换、旧曲提前播完、单曲循环 / 末曲不预载、预载失败、暂停 / 手动下一首 / 关开关 / 拖音量 / 倍速 / 淡入淡出叠加、退出释放、缺省关、没有第二个后端）；`playback_queue_test.dart` 的 `peekNext` 2 条；`app_config_test.dart` 缺省 / 回读 / 夹范围；`settings_page_test.dart` 播放卡的滑块 1 条。这一组靠真的定时器走斜坡，「叠完了没有」要等状态（`until`），别按固定毫秒数等——整套用例并行跑时定时器会晚到。
    - **在真的解码器上验过的**（2026-12-10，Windows，随包 `libmpv-2.dll` v0.36.0-403-g652a1dd907；全程静音、不出声；探针是临时的，用完已删）：① 两个实例能同时播放（都在播放、进度各自往前走），第二个起来时第一个的音频时钟不跳；② 暂停着 `open` 之后约 15 ms 就报得出时长，`play()` 之后从头开始（不丢开头）；③ mpv 的音量控制值到振幅是三次方（和「滑块音量」那条一致）；④ 让真的 `PlayerService` 带两个这样的后端连做两次交接（a → b → c，各 8 秒的 WAV，交叉淡化 1 秒）：4.1 秒 b 静着打开在第二个后端上，7.1 秒换位、两条斜坡一升一降，7.8 秒 a 报播完（斜坡走到约 70%）→ b 在 165 ms 内补到满音量、a 没有被暂停；11.2 秒 c 预载回第一个后端，14.2 秒第二次换位，15.0 秒走完；最终当前曲目是 c、正在播放，退出时两个后端各释放一次、没有异常。
    - **没验证的**：Android / iOS 上两个解码器实例能不能同时出声、多占多少内存；交叉淡化实际的听感（两首的响度接不接得上、旧曲报「播完」前后有没有听得出来的断口）——这台机器上不能出声，要用户戴耳机听；真窗口里滑块的样子。
    - **刻意没做**：按曲子结尾的静音 / 响度自动调整淡化长度、节拍对齐、「只对同一张专辑的连续曲目叠」；试听（`playStream`）和手动点的「下一首」不叠（只有自然播完的自动切歌才叠）；预载在线曲目时不先判断「缓冲够不够」（载入超时或出错按预载失败处理）。
  - **拔耳机暂停（FR-5.6，2026-12-01，Windows）**：`windows/runner/audio_devices.cpp` 用 MMDevice 的 `IMMNotificationClient`（WRL `RuntimeClass<ClassicCom, FtmBase, IMMNotificationClient>`，纯 ASCII）盯默认输出设备，变了就 `PostMessage(WM_APP+4)`；`DesktopHost::HandleMessage` 转成通道事件 `audioDeviceChanged`（`desktop_host.dart` 的 `audioDeviceChanges` 流）；`MediaControlsController.start()` 订阅：播放中 → `player.pause()`（新加的只暂停不恢复），没在播不动。config `playback.pauseOnUnplug` 缺省开，设置页「播放」卡「拔耳机时暂停」只在 Windows 出。系统按 role（console / multimedia）各报一次，一次拔插可能来两条——pause 幂等，无所谓。用例 `test/platform/media_controls_test.dart` 2 条（`FakeDesktopHost.unplugAudio()`）。Android 那一半早就在 `MediaBridge.kt`（BECOMING_NOISY）。
  - 均衡器（FR-5.8）：`af=format=format=floatp,lavfi=[equalizer=f=<Hz>:t=q:w=1:g=<dB>,…]`（`playback/audio_backend.dart` 的 `equalizerFilterChain`），7 段（`kEqBands` = 60 / 150 / 400 / 1k / 2.4k / 6k / 16k，±12 dB），关 = `af=''`。config `playback.eqEnabled`（缺省关）/ `eqGains`。设置页「播放」卡：开关 + 8 个预设（`_eqPresets`）+ 7 个竖滑块，**松手**才打后端并落盘（副标题写明「7 段，松手后生效；关掉就是原声」）。
    - **落地注（2026-12-10，均衡器真能用了）**：2026-12-01 做完时在随包的 libmpv 上「设了不出声」，当时的结论——随包的 libmpv 没带 libavfilter、要换一份完整的 libmpv 才行——**是错的**（换成 `_video` flavor 也失败，被当成了佐证）。真正的原因和做法：
      - 随包的三个平台用的都是 media-kit 自己编的最小音频版 libmpv（Windows `media-kit/libmpv-win32-audio-build`，Android `libmpv-android-audio-build`，iOS `media-kit/libmpv-darwin-build` 的 `audio-default`），FFmpeg 都是 `--disable-filters` 之后只放行 `overlay` 和 `equalizer` 两个滤镜。**libavfilter 和 equalizer 都在，缺的是格式转换滤镜 `aresample`。**
      - FFmpeg 的 `equalizer` 只收平面格式（s16p / s32p / fltp / dblp）。解码器交上来的是交错格式时（WAV / FLAC / APE / PCM 是 s16 / s32），libavfilter 配滤镜图要自动插一个 `aresample` 做转换——没编进来，整条 lavfi 配不起来：mpv 日志 `'aresample' filter not present, cannot convert formats.` → `Disabling filter lavfi.00 because it has failed.`（error 级），然后**不加滤镜照常出声**，不向调用方报错。解码器本来就交平面浮点的（DSD 实测；MP3 / AAC / Opus 是按 FFmpeg 的实现推断的，没有逐个量）不需要转换，**这些格式上均衡器一直是好的**——拿 FLAC / WAV 去试才会以为它全坏。
      - **做法**：在 lavfi 前面挂 mpv 自带的 `format` 滤镜。`format` 是 libmpv 自己的滤镜（不经过 libavfilter），由 mpv 的 `autoconvert` 调 libswresample 把数据换成平面浮点，lavfi 里看到的恒为 floatp，用不着 `aresample`；输入已经是平面浮点时它什么都不做。**不换解码库，安装包体积不变**。关掉均衡器是 `af=''`，和以前一样不经过任何滤镜。
      - **在随包的 Windows 版上量出来的**（`libmpv-2.dll`，mpv v0.36.0-403-g652a1dd907；`ao=pcm` 把本来要送到声卡的 PCM 写成文件、再按频率量幅度，全程不出声、不开窗口）。信号是 100 Hz 和 5 kHz 两个等幅的正弦：

        | 滤镜链 | 100 Hz | 5 kHz |
        |---|---|---|
        | 不挂滤镜 | −12.04 dBFS | −12.04 dBFS |
        | 旧链 `lavfi=[equalizer=f=100:t=q:w=1:g=-20]` | −12.04（滤镜被 mpv 丢掉） | −12.04 |
        | `format=format=floatp,lavfi=[同一个 equalizer]` | **−32.04 dBFS = −20.00 dB** | −12.06 dBFS = −0.02 dB |
        | 7 段：60 / 150 Hz 升 12 dB，6 kHz 降 12 dB | +12.60 dB | −9.96 dB |
        | DSD 文件（解码出来本来就是平面浮点），不挂 `format` | −20.00 dB | −0.02 dB |

      - **播放中改**：每次都整条重设 `af`。量过播到一半把 −20 dB 加上去：输出 264600 帧、一帧不少，只有 1 个值为 0 的采样，5 kHz 的相位没有跳变——听不出来。不用 `af-command` 在线改增益：这个版本上命令直接报错、没有效果。滑块**松手才生效**：拖动过程中每一格都重建一遍滤镜链没有必要。
      - **用例**：`test/playback/equalizer_test.dart`——4 条纯逻辑（链的形状、各段的顺序和小数位、不够 / 超出 7 段、关是空串）；1 条在随包的 libmpv 上量增益（同上面 `ao=pcm` 的办法：60 / 150 Hz 和 6 kHz 三段各降 12 dB 时，100 Hz 要低 10 dB 以上、5 kHz 要低 8 dB 以上，并且日志里没有 `Disabling filter`）。**把 `format=format=floatp,` 去掉，这一条就是红的**（报的正是 `Disabling filter lavfi.00 because it has failed.`）。它和 `audio_backend_test.dart` 一样，要设 `YINXIA_MPV_TEST_LIB` 指向随包的 `libmpv-2.dll` 才跑，缺省跳过。以前的一次性探针 `app/tool/mpv_probe.dart` 已删除（它会出声，头上的结论也是错的）。
      - **没验证的**：Android / iOS 上没量过——这台机器上加载不了那两份库。按构建脚本推断是同一个毛病、同一个修法（四个 ABI 的 `libmpv.so` 里都有 `equalizer` 滤镜，iOS 用的 `audio-default` 构建脚本里的滤镜名单和 Windows 一样）；真机上开一次均衡器听一听，见 handoff「待人工验收」第 46 条。实际听感（曲线自不自然、大增益会不会削波）也没人听过。
      - **考虑过、没选的做法**：① 换社区编的完整 libmpv（Windows 多出几十 MB，交付包现在已经 77.5 MB、NFR-2 的上限是 120 MB；Android 还得另找一份；而且要靠别人的下载主机一直在线）；② fork media-kit 的构建脚本、加上 `aresample` 自己出二进制（要在用户账号下建仓库和 workflow，三个平台的包都得替换）；③ `--audio-format=float`（管的是滤镜之后到声卡那一段，帮不上）；④ 升级 media_kit（它的各个构建仓库现在的脚本里，滤镜还是只放行这两个）。
  - 用例：`test/ui/settings_page_test.dart` 播放卡一条（开关 / 预设经假后端验打到 + config 落盘）、`app_config_test` 缺省与回读。
- 错误：解码失败 → SnackBar「无法播放 <标题>（格式不支持），可右键转换为 MP3」→ 自动下一首。
- **落地注（2026-12-04）**：`playback/audio_backend.dart` 首次打开曲目前等待 libmpv 的 `sub-auto=no` 生效。同名 `.lrc` 由音匣的 `lyricsProvider` 读取，含「保存到歌曲旁边」生成的歌词。Windows 随包 libmpv 实测，默认会尝试把同名 `.lrc` 当外挂字幕，即使 MP3 已成功载入，也会报 `Can not open external file` 并经 media_kit 触发跳歌。关闭自动扫描后音频能继续载入，真正的音频失败仍走原有错误分支。Windows 原生回归可设 `YINXIA_MPV_TEST_LIB` 为随包 DLL 路径，执行 `test/playback/audio_backend_test.dart`。
- 无缝播放 / 淡入淡出 / 交叉淡化：P2，都已在 `PlayerService` 落地（见上面的落地注）。

> **落地注（2026-11-29）**：上面「队列规则 / 随机 / 3 秒规则」三条是纯逻辑，已先于 PlayerService 落地在 `app/lib/playback/playback_queue.dart`（`PlaybackQueue` + `PlayMode`）：四种模式的 next/previous（`next({auto})` 区分自然播完与手动 ⏭，单曲循环只拦前者）、洗牌序列保存且当前曲置首位（切模式不打断、previous 原路回退）、`requestPrevious(positionMs)` 裁定 3 秒规则、首曲 previous 在循环模式环绕。13 条用例（`app/test/playback/playback_queue_test.dart`）。剩下的状态机、进度/音量持久化、MediaSession 归 PlayerService（M3，media_kit 就位后）。

> **落地注（2026-11-29，M3）**：`PlayerService` 已落地（`app/lib/playback/player_service.dart`），media_kit 关在 `app/lib/playback/audio_backend.dart` 的 `AudioBackend` 抽象后面（`MediaKitAudioBackend` 是唯一真实现）。**这里刻意和 CoreClient 的「不建 fake」立场相反**（audio_backend 文件头有完整论证）：那边的分歧风险在「Dart 与 C++ 的理解是否一致」，fake 只会把分歧复制一遍；这边的风险在「状态机/队列规则是否按 §6.3 走」，不依赖真解码器——所以 `test/playback/fake_audio_backend.dart` 是合法的测试替身，状态机 16 条用例全走它（含两种 open 失败形态：抛异常 / 发 errors 流，后者是 media_kit 的真实行为，loading 期的 errors 事件先存后置、由 open 链收口）。依赖全部注入：`recordPlay`/`savePosition`/`persistSession` 三个回调把 history / play_state / config.json 的写法隔在外面，`resolvePath` 负责曲目 id → 可播 URI（不在库里 = null → 「通知 + 自动下一首」）。连环坏文件用**循环**跳到队列尽头（不递归——500 首的队列递归会炸栈）。`playStream(url)` 是 §6.4 试听的入口：清队列、不走历史/断点。配置接 `app/lib/config/app_config.dart`（§8.2 的最小落地：version/volume/playMode/lastSession，其余键透传保留；写盘 tmp+rename），`player_providers.dart` 里拼装真后端 + 启动 `restoreSession`（停在断点不自动播）。

> **播放状态机重构落地注**
>
> - `playback/player_service.dart` 在用户操作时同步更新队列和请求编号。路径可以并行
>   解析，只有当前请求能继续打开。打开、跳转、暂停、恢复经同一条后端命令队列，
>   已开始的旧命令自然结束，尚未执行的旧命令直接跳过。原生恢复 seek 等待媒体时长
>   的超时仍由 `MediaKitAudioBackend` 控制（5 秒）。等待路径或前一个命令时，
>   旧后端的进度、结束和错误事件不会进入新曲。切换到新源后继续消费 media_kit
>   的事件流，事件流没有曲目 ID。连续失败并停在错误状态后，再点播放会重新解析并打开当前曲。
> - 进度写入在提交时固定曲目 ID、毫秒数、队列及当前条目下标，先进先出地写曲库和 lastSession。启动时 `PlayerService.restoreSession` 按原入队顺序恢复完整队列，停在断点等待继续。`PlaybackQueue.currentIndex` 用入队下标区分重复曲目；旧配置没有队列时仍恢复原断点，从列表播放一次后会保存完整队列。若恢复的曲目已移出库，跳到可用曲目并保持暂停。列表循环恢复与缺失曲目行为由 `test/playback/player_service_test.dart` 验证。
>   慢写入不拖住换曲，失败写日志。恢复断点期间保留目标位置，顺序播完后保留已写入
>   的最后一个断点。退出取消订阅、等当前后端命令和已提交的保存结束，再关闭后端。
>   `shutdown()` 与 `dispose()` 共用同一次退出。
> - `playback_queue.dart` 按入队索引保持播放游标，歌单里同一首歌出现多次时，
>   切换播放模式后仍停在原来的那一项。队列读取复用入队时生成的不可变快照。
> - `test/playback/` 用可控延迟覆盖并发切歌、旧后端事件、恢复断点、退出和慢写入。

### 6.4 在线曲源（Dart 侧）

```dart
abstract class MusicSource {
  String get id;                 // jamendo
  String get displayName;
  Future<SearchPage> search(String query, {int offset = 0, int limit = 20});
  Future<List<SourceTrack>> browse({String? tag});
  Future<Uri> resolveStream(SourceTrack track);   // 试听
  Future<DownloadSpec> resolveDownload(SourceTrack track, QualityTier tier);
}
```

- v1 只实现 `JamendoSource`：`/tracks`（关键词、tag、limit/offset）、`/albums`、`/artists`。
- 强制：每次请求带 `client_id` 与自定义 UA；客户端限速 **≤1 req/s**、并发 ≤2；错误重试 1 次，指数退避。
- 搜索结果内存缓存 2 分钟；同一关键词 24h 内不重复请求。
- 展示包含：标题、艺术家、时长、封面、**许可协议**、源站链接。
- 试听：直接流式给 media_kit（不落盘）；可选 30s 预览。
- 失败降级：网络错误显示「曲源暂不可用」并保留本地库功能；配额/429 显示「今日额度用尽」。

> 落地（2026-11-29，`app/lib/features/discover/data/`）。v1 的 `JamendoSource` 及其周边四个文件：`music_source.dart`（§6.4 的接口与模型 + `ccLicenseShortName`）、`source_http.dart`（只有一个 GET 的注入式 HTTP 抽象，`IoSourceHttpClient` 走 dart:io）、`throttled_http.dart`（合规层：间距 ≤1 req/s、并发 ≤2、网络错误/5xx 重试 1 次指数退避、4xx 含 429 不重试）、`jamendo_source.dart`（参数拼装 + §13.2 字段映射 + 缓存 + 错误翻译）。实现时定下的几条规则：
>
> - **模型住在 feature 里而不是 `core/models`**：那边是"跨 FFI 边界的 DTO"（§15.5），`SourceTrack`/`SearchPage` 从没进过核心——只有最终下载那一步把 `SourceTrack` 变成 `DownloadRequest`（downloads 那边已有）才跨边界。`§9.1` 树里原先画的 `app/lib/online\` 也因此作废，实际在 `features/discover/data/`。
> - **合规层是传输层的包装而不是曲源里的代码**（`ThrottledSourceHttpClient` 包住任意 `SourceHttpClient`）：P1 接 Internet Archive / Musopen 时换的是 `MusicSource` 实现，闸门照旧罩着。时间与睡眠注入（假时钟），限速在用例里是断言出来的，不是真睡。
> - **§6.4 的两个缓存数（2 分钟 / 24h）有冲突**：既然同关键词 24h 内不许重复请求，2 分钟的条目就永远等不到被刷新。落地的取舍：**搜索页缓存 24h**（直接满足"不重复请求"）、**浏览缓存 2 分钟**；两个 TTL 都是构造参数，嫌长改参数就行。关键词大小写不敏感（`Rock`/`rock` 同一个缓存键）；offset 不同是不同的键；**失败的响应不进缓存**。
> - **错误码闭集合**（`SourceException.code`）：`network`（连不上/超时/非 200——对用户都是「曲源暂不可用」）、`quota`（429→「今日额度用尽」）、`badResponse`（坏 JSON / `headers.status != success` / 无 results 数组——多半是 Jamendo 改了 API）、`notDownloadable`（§13.2 的置灰场景）、`unconfigured`（clientId 没配，发现页整块不展示而不是等搜索报错）。
> - **`headers.status` 按 200-with-error-body 处理**：Jamendo 把失败状态放在 body 的 `headers` 里（比如 clientId 无效），HTTP 状态码仍是 200——归 `badResponse` 而不是 `network`，结构还是对的，是"这次请求的内容"不对。
> - **许可简称是从 `license_ccurl` 的 URL 推的**（`ccLicenseShortName`：`…/licenses/by-nc-nd/3.0/` → `CC BY-NC-ND 3.0`，`…/publicdomain/zero/1.0/` → `CC0 1.0`），认不出来**原样返回整条 URL**：FR-2.2 要求必须展示，宁可长也不空白。放在 `music_source.dart` 是因为 CC URL 形态是所有曲源共用的。
> - **`QualityTier` 对 Jamendo 只是标签**：它的 `audiodownload` 只有 mp3 一档（`audioformat` 只影响试听流码率），`resolveDownload` 永远回 mp3；真有无损可选的源才需要按 tier 换 URL。`SearchPage.hasMore` 空页一律 false（totalCount 是请求前算的，可能过期），总数未知时乐观 true。
> - **用例零真实流量**：`http` 注入假实现（`test/features/discover/`），45 条纯逻辑用例，`scripts/dart_check.sh` 全绿（§15.7）。真网络的验收留给 M5 的联调。

> 多曲源（P1，2026-11-30，FR-2.4 / FR-2.7）：接上 **Internet Archive**（`archive_source.dart`，接口契约见 §13.5），发现页的曲源换成 `AggregateSource`（`aggregate_source.dart`）——它自己也是一个 `MusicSource`，页面和下载入口不分源。核心一行没改：下载入队只认 sourceId/remoteId/url/format。定下的规则：
>
> - **接口加了一条 `tracksOf(SourceTrack)`**：IA 的搜索结果是 item（一张专辑/一场演出，几首到几十首），一次搜索不可能把每个 item 的文件清单都拉下来。所以搜索行可以是**专辑行**（`SourceTrack.isCollection=true`，没有 streamUrl/downloadUrl），点开才走 `tracksOf` 拉逐首清单；单曲源（Jamendo）的 `tracksOf` 原样回自己。
> - **多版本下载**：`SourceTrack.downloadOptions` 是按「好到差」排好的一组 `DownloadSpec`（IA：FLAC 原件 + VBR/128k/64k MP3 + Ogg 衍生）。`pickDownloadOption(options, tier)`：`losslessFirst` 取第一个 FLAC 或有损（**WAV/AIFF 跳过**——体积 3 倍于 FLAC、标签支持差，不值得）；`compact` 取第一个有损；没得挑回第一个。`auto` 在 `enqueueSourceDownloads` 里按网络折算：计费网络 → `compact`，否则 `losslessFirst`。试听流永远用最好的**有损**档，不拿无损吃流量。
> - **合并 = 按优先级轮流取**（a0 b0 a1 b1 …，取完的源退出）。搜索翻页用「每个关键词一个会话」：会话里记每个源自己的 offset 和已拉未用的缓冲，`offset=0` 重开会话；页数够不着就各源按自己的分页再拉一页——合并出来的序列跨页不重不漏（用例断言）。总数只在每个源都给了总数时才求和，否则走「满页就还有」的老规则。
> - **失败隔离**：单个源挂了（网络/429/坏响应），其余源照常出结果，`SearchPage.failedSources`（browse 是 `lastBrowseFailures`）带上挂掉的显示名，发现页顶上一行「X 暂不可用，只显示其他曲源的结果」；**全挂**才抛，抛优先级最高那个源的错（错误文案沿用单源那套）。
> - **每个源各自一道合规闸门**：两个 `ThrottledSourceHttpClient` 共享底下同一个 `IoSourceHttpClient`——限速是「对每家站点 ≤1 req/s」，不是全局，不然加一个源就把另一个源拖慢一半。
> - **开关与优先级在设置页**（`sources.order` / `sources.<id>.enabled`，§8.2）：每个源一行开关，右边「提高优先级」箭头；改了就 `invalidate(musicSourceProvider)`，发现页立即换。Jamendo 开着但没填 clientId 时**静默跳过**；一个可用源都没有才显示「在线曲库还没配置」。结果行只在 ≥2 个源时标出处（「· Internet Archive」）。
> - **专辑页「全部下载」**：逐首 `resolveDownload` 按档位挑版本入队；一条失败不挡后面的，结尾一条 snackbar 汇总「已加入 N 首，M 首没成：…」。仅 Wi-Fi 拦截（§18.9）对整批只问一次。

> **落地注（2026-12-08，「查看来源」在 Android 上点得动）**：结果行行尾和专辑页右上角的
> 「查看来源」打开的是 `SourceTrack.pageUrl`（Jamendo 取接口给的 `shareurl`，Internet
> Archive 是自己拼的 `https://archive.org/details/<identifier>`）。以前按平台名起子进程
> （Windows `cmd /c start`、Linux `xdg-open`、macOS `open`），Android 一个分支都对不上——
> 按钮在，点了没有任何反应。现在 `ui/discover/discover_page.dart` 的 `openSourcePage`：
> - **有原生端的平台走 `DesktopHost.openUrl`**（`mediaSupported`：Windows、Android），和
>   授权页是同一条原生通道：Windows 的 runner 用 `ShellExecuteW`，Android 的
>   `MediaBridge.kt` 用 `ACTION_VIEW` 交给系统。白名单两端各一份、内容必须一致（Google
>   授权页、百度设备页、`https://www.jamendo.com/`、`https://archive.org/`），清单在
>   §19.5.3 落地注「打开已知页面」。**新增曲源时要把它的页面地址前缀加进两份白名单**，
>   否则点下去只会看到「请手动打开」的提示。
> - **打不开时说一声**：原生回 false（地址不在白名单、Android 上没有能接的浏览器）→
>   SnackBar「没能打开浏览器，请手动打开：<地址>」。以前失败了是静默的。
> - **没有原生端的**（Linux / macOS）退回 `xdg-open` / `open`，退出码照旧不检查。
> - **Windows 顺带变了**：从 `cmd /c start` 换成 `ShellExecuteW`，少起一个 `cmd`，地址里的
>   `&` 不用再自己包引号。
> - **用例**：`test/ui/discover_page_test.dart`「「查看来源」交给原生 openUrl 打开；打不开
>   时提示手动打开」（记账的假 `DesktopHost`，`test/fake_desktop_host.dart`）；
>   `test/platform/desktop_host_test.dart`「Android 形态」那条里钉了 `openUrl {url}` 的线上
>   格式。
> - **没验证的**：真窗口 / 真机上点一下（开发机不能模拟点击，§15.7）；Jamendo 真实接口
>   返回的 `shareurl` 是否都在 `https://www.jamendo.com/` 之下——按它的文档是，不在的话落到
>   「请手动打开」那条提示，不会没反应。

### 6.5 下载器（核心，libcurl）

- 队列持久化在 `downloads` 表；启动时恢复 `running` → `paused`。
- 每任务写 `<目标目录>/.yinxia-tmp/<id>.part`，完成校验后原子 `rename` 到最终路径。
- 续传：`Range: bytes=<done>-`，服务端不支持 206 时从头下并提示。
- 并发默认 3（设置可调 1–6）；移动端默认「仅 Wi-Fi」。
- 校验：`Content-Length` / 最终文件大小一致；可选 SHA-256（源提供时）。失败标 `failed` 并保留原因。
- 落盘路径：`Music/Yinxia/<Artist>/<Album>/<NN> - <Title>.<ext>`；非法字符替换，重名加 ` (2)`。
- 完成后：TagLib 写入完整标签 + 内嵌封面；写可选 sidecar `<文件名>.license.json`（许可、作者、源链接）；入库并 `added_at`。
- 存储配额：可设上限，超限按「最近最少播放」提示清理，不自动删（个人自用，避免误删）。

> 落地（2026-11-29，`core/src/download/`）。`http_client` 封装 libcurl 的一次 GET（可注入，测试用 `core/tests/fake_http.h` 顶替，所以整组用例**一个字节的真实网络流量都不产生**）；`download_task` 是"一个任务怎么下"（续传、限速、校验、原子 rename）；`download_manager` 是"一堆任务怎么被调度"。和上面这张表的差异，以及实现时才暴露出来的几条规则：
>
> - **落盘文件名没有 `<NN> - ` 前缀**：`downloads` 表里没有 `track_no` 列，曲源 API 给的元数据里本来也常常没有音轨号。实际是 `<根>/<Artist>/<Album>/<Title>.<ext>`，标题为空时退回 `remoteId`，艺术家/专辑为空时退回「未知艺术家」/「未知专辑」。等 schema 补上 `track_no` 再加前缀。
> - **队列有一道 `start()` 栅栏**：`openDatabase()` 只调 `restore()`（把遗留的 `running` 翻成 `paused`），**不放行队列**。放行是 `download.configure` 的事——落盘目录是 App 算好传进来的，在那之前跑起来的任务会落进 `<dataDir>/downloads`。栅栏之前 `enqueue` / `resume` 照常受理，任务就在列表里排着。
> - **sidecar 是在完整文件名后面追加**（`a.mp3.license.json`），不是换扩展名——同目录下共存的 `a.mp3` 和 `a.flac` 换扩展名会共用一个 sidecar。没有 `license` 也没有 `pageUrl` 时不写空壳。
> - **暂停会多收一块数据**：停止标志是在下一次 `onData` 里才被看到的，那一块已经收下来了，写盘比丢掉它合算（丢了还得重下）。所以"下到 2000 字节时按暂停"实际停在 2500。
> - **暂停保留数据，取消丢弃数据**：暂停保留 `.part` 或已落盘的成品，继续时使用原有文件。取消后重新排队从头下。`remove` 落在正在跑的任务上时只置标志，删库交给 worker 收尾。
> - **「下载即入库」：下载目录不在任何音乐目录之下时，核心自己把它登记成库根**（2026-12-08 改）。这一条原来写的是「尽力而为：落点不在任何已登记的库根之下时 `trackId` 是空串、文件照样留着，用户随时可以把下载目录加成根」。改的原因：Android 的下载目录是应用私有目录，系统的目录选择器够不着，「随时可以加」根本做不到，在线曲源下载的歌在手机上永远进不了曲库（§18.8 里「下载目录本来就是库根之一」那句是错的）；Windows 上音乐目录不包含下载目录时是同一种失败，只是能在设置里改下载目录绕过去。现在的规则（`DownloadManager::ensureLibraryRoot`，调用方持有 `dbMutex`，新登记的那一行和调用方事务里的其余写入同进同退）：
>   - 下载目录**在盘上**、且不在任何一个**本地**库根之下 → `db::addRoot` 登记它（存规范化之后的写法），这一首就挂在新根下面，相对路径是 `<艺术家>/<专辑>/<文件名>`，和扫描器走出来的口径一致（之后重新扫描不会把它当成另一首）。事务提交之后发一条 `library.changed {scope:"roots"}`（设置页的目录清单、监视文件夹的清单靠它刷新），入库那条 `{scope:"tracks"}` 照旧。入库会带上 `sourceId` / `remoteId`，UI 才能显示「来自 Jamendo」并跳回原页面。
>   - 下载目录已经在某个库根之下（Windows 的缺省布局 `Music` ⊃ `Music\Yinxia`）：什么都不登记，歌记在原来那个根下面，和以前一样。
>   - 目录**还不存在时不登记**：`download.configure` 在启动时调它一次，而且赶在 App 的启动扫描之前——以前下过、却一直没入过库的歌，升级后的下一次启动（「启动时扫描」开着的话；关了的要手动扫一次）就被补进曲库。新装机那时目录还没建出来，登记一个不存在的目录只会让之后每次扫描都以失败收场；等第一首歌下完、目录真的有了，入库那一步再登记。
>   - 「在不在某个库根之下」按规范化后的路径比（`weakly_canonical`），Windows 上不分大小写，只认「前缀之后紧跟一个分隔符」（`relativeUnder`，`download_manager.cpp` 匿名命名空间）。以前 `importToLibrary` 用 `lexically_relative`，库根和落点的写法只差一个盘符大小写就会判成「不在其下」。远程根（WebDAV / Drive / 百度）的 `path` 是服务器上的路径，不参与比较。库根的 `path` 在库里是 UTF-8，比较前先经 `util::pathFromUtf8` 转成本机路径（`resolvedRootPath`）——中文目录名下下载的歌才挂得对库根，用例是 `a download under a library root with a non-ASCII path joins that root`。
>   - 仍然不入库的只剩一种情况：文件落在既不是当前下载目录、也不在任何库根之下的地方——下载目录改过之后补做的旧任务（`file_path` 还是旧位置）。那不是错误，文件照样留着。
>   - 设置页「音乐目录」里这一行标成「下载目录 · N 首」，**不给「移除目录」**：移掉了，下次下载 / 下次启动又会被登记回来；要换位置去改「普通下载的存放位置」，下载目录改走之后原来那个目录就变回一个普通的音乐目录（`ui/settings/settings_page.dart` 的 `_RootRow`，比的也是规范化后的目录，和缓存目录冲突检查共用 `_directoryKey`）。
>   - 副作用要知道：下载目录一旦自动登记，它和别的音乐目录一样会被扫描（Windows 上开着「监视文件夹」时还被盯着），里面的歌会跟着同步（如果配对了设备）。所以把下载目录设成一个很大的目录（比如整个盘符）之前想清楚这一点。
> - **按专辑删除（2026-11-30，`download.removeAlbum`）**：§7.2 下载页那条遗留项。入参是 `downloads` 表里的原始 `(artist, album)` 串（**空串合法**——那就是「未知艺术家/未知专辑」分组；`requireString` 把空串当缺失，这里用 `optString` 自己判），删的是三样东西：成品 + `.license.json` sidecar + 半截 `.part`，外加 `downloads` 行本身。**入库过的曲目打墓碑**：`repo_tracks::softDeleteBySource` 按 `(source_id, remote_id)` 精确删活行（用户自己扫进来的文件 `source_id` 是 NULL，不在打击范围），写法同 `softDeleteMissing`（`deleted_at` + `rev+1` + change_log），删完发一条 `library.changed`，库页面自己收。四个边界：①**正在跑的任务**置 `removeAfter + removeFilesAfter` 两个标志交给 worker——`removeFilesAfter` 是新增的（`remove()` 不置它，那是「清记录文件保留」的语义）：收尾时删已落盘文件或 `.part`，已入过库的记录打墓碑；②**目录清理只删空目录**（`fs::remove` 对非空目录报错正好是护栏，用户自己放进 `<根>/<艺术家>/<专辑>/` 的文件动不着）；③删不动（被占用）的文件不计数，返回值里的 `filesDeleted` / `bytesFreed` 都是**实际发生**的数；④删完重下同一首：行是新的、路径还是那个路径，入库 upsert 走 `(root_id, path)` 把墓碑复活——和扫描的复活规则同一条。
> - **标签写回（2026-11-29 补上）**：落盘之后、入库之前调 `meta::writeTags`（§14.4），把曲源给的标题/艺术家/专辑写进文件，并在需要时去取 `coverUrl` 内嵌成封面。顺序不能反——`importToLibrary` 读的就是文件里的标签。四条规则：①**只补文件里缺的那几项**（`overwriteExisting=false`）：服务器上那个 mp3 的标签是上传者本人写的，通常比 API 的摘要字段更细（作曲、录音年份、音轨号），只有在它什么都没有时才轮到曲源元数据补位；②文件里**已经有内嵌封面就根本不去发那次请求**——API 给的多半只是列表缩略图，而文件里那张通常是完整尺寸的；③下回来的封面按**魔数**判格式，认不出来就当没有（失效的 CDN 返回一页 HTML 很常见，塞进 APIC 只会让播放器显示一个破图标），并且有 2MB 的上限——那是要**额外**走一次网络的，比 `cover::kMaxCoverBytes`（32MB，本地文件的上限）严得多；④写标签失败**不把任务标成失败**：文件本身是完整的，音乐照样能听，把只读/被占用升级成一次下载失败，用户只会重下一遍再失败一次。副作用是**落盘文件不再和服务器发来的字节逐字节相同**（多了一段 ID3v2），`test_download_manager.cpp` 里那两条验内容的用例因此改成"正文原样落在盘上"。SHA-256 校验在 `download_task` 里实现了，但 `downloads` 表没有存摘要的列，队列这条路从不填它——曲源真开始给摘要时补一列即可。配额整块没做（`quota.h` 那一条从 §14.6 的文件表里去掉了）。
> - 没 vendor libcurl 的构建（§16.6）里队列照常受理入队和增删改查，但每个任务一开跑就以 `unsupported` 失败并发 `download.error`——比让 `download.enqueue` 直接报错好：下载列表里仍然看得见这首歌和失败原因，而不是一个没有上下文的弹窗。`download.configure` 的 `httpAvailable` 把这件事提前告诉设置页。

> **Windows「QQ 音乐下载器」落地注（2026-12-07）**：下载页的 `ui/downloads/qq_music_downloader_dialog.dart` 从程序旁的 `qqmusic-downloader/` 启动内置终端下载器。Windows x64 便携版和安装包用 `tools/prepare-qqmusic-downloader.ps1` 准备并自检固定版本的源码、便携 Python、Node.js 和 Python 依赖，再由 Windows CMake 安装这些文件和许可。原生桌面通道打开独立控制台，传入音匣当前的下载目录 `QQMUSIC_DOWNLOAD_DIR`。下载器自行处理登录。软件包内无 Cookie 提取脚本。点「扫描入库」时复用曲库根目录与定向扫描，下载文件作为本地曲目。
> 随包入口 `app/windows/qqmusic_downloader/run_downloader.py` 使用可滚动容器和按内容计算高度的分区。原终端窗口较矮时，固定纵向布局会压缩登录、路径与搜索区域，输入框被裁掉。打包自检用 80×24 终端验证输入、滚轮与翻页。
> 认证栏的「Cookie 获取说明」可打开操作步骤及 QQ 音乐网页版。关闭说明后焦点回到认证输入框。自检模拟打开网页的调用，全程无需真实登录凭证。
> **粘贴（2026-12-07 修，用户反馈「不能 Ctrl+V」）**：打开后焦点直接落在认证输入框上——外层的滚动容器可以获焦、又排在焦点链最前，不处理的话启动时焦点在容器上，按什么都没处落。「粘贴」按钮已去掉（用户要求）。`Ctrl+V` 是应用级的优先绑定，自己读 Windows Unicode 剪贴板：焦点在别的输入框上就贴进那个框；否则整框替换认证输入框的内容，折行并成一行，整行复制带上的 `Cookie:` 前缀去掉；「Cookie 获取说明」盖在上面时不响应；剪贴板里没有文本时给提示。按回车或点保存后才执行认证。自检用占位数据覆盖这几条路径。
> **窗口开在哪（2026-12-10 改）：装了 Windows Terminal 就在里面开一个新窗口，没装才退回传统控制台。** 启动它的代码在 `app/windows/runner/downloader_console.{h,cpp}`（`OpenQqMusicDownloader`，不依赖 Flutter；`desktop_host.cpp` 里通道的 `openQqMusicDownloader` 只是转调它，Dart 那头的 `openQqMusicDownloader` 没有改协议）。找 `wt.exe` 先用 `SearchPathW`，找不到再看 `%LOCALAPPDATA%\Microsoft\WindowsApps\wt.exe`（商店装的 Windows Terminal 就在这个目录，不一定在 `PATH` 里）。找到就执行 `<wt.exe> -w new -d <下载器自己的目录> --title "QQ 音乐下载器" <下载器自带的 python.exe> -I -B <随包的 run_downloader.py>`（下载器自己的目录就是音匣旁边的 `qqmusic-downloader`）：`-w new` 是自己开一个新窗口，不往用户已经开着的标签页里挤；每个路径都加引号、结尾不能是反斜杠（引号会被吃掉），所以脚本写完整路径、工作目录给下载器自己的目录。窗口标题由 `--title` 给（runner 的源码要保持纯 ASCII，中文标题在 `downloader_console.cpp` 里写成码点数组），和音匣里那个对话框同名。下载目录只通过环境变量 `QQMUSIC_DOWNLOAD_DIR` 交给下载器，不走命令行（路径里什么字符都可能有）：环境块照着音匣自己的重新拼一份，继承来的同名项和 `QQMUSIC_COOKIE` 都去掉，再放进 `QQMUSIC_DOWNLOAD_DIR=<下载目录>`。没找到 `wt.exe` 时照旧用 `CREATE_NEW_CONSOLE`，标题放在 `STARTUPINFOW` 的 `lpTitle` 里，也是同一个名字。
> 在 Windows Terminal 里和传统控制台不一样的地方（对着随包的 Textual 6.2.1 的源码查的，**界面本身没在真的 Windows Terminal 窗口里试过**）：①`Ctrl+V` 由 Windows Terminal 自己处理，粘贴的文本经 bracketed paste 一次性进来，Textual 把它整理成一个 `Paste` 事件——上游的输入框只把第一行原样放进去，带 `Cookie:` 前缀的多行 Cookie 会贴错。所以入口 `run_downloader.py` 里 `YinxiaDownloader.on_event` 把没被输入框处理的 `Paste` 接过来交给 `_paste_text`，结果和传统控制台里按 `Ctrl+V` 一样（并成一行、去掉 `Cookie:` 前缀、焦点在别的输入框上就贴进那个框）。自检里用 `XTermParser` 解析一段带 bracketed paste 的输入，断言出来的就是这个 `Paste` 事件，再把它发给界面验结果。②Textual 的 Windows 驱动启动时就发了鼠标跟踪序列（`windows_driver.py` 的 `_enable_mouse_support`），Windows Terminal 会把鼠标事件交给程序，所以按钮应该能点——**没验证**。③窗口缩放不经过 `conhost.exe`，下面「放大窗口时控制台窗口程序崩溃」在这条路上不适用。④`Ctrl+A` / `Ctrl+D` / `F9` 假定 Windows Terminal 自己没有占用——**没验证**。⑤旧版本的 Windows Terminal 可能不把环境变量传给新窗口里的程序：那样下载器一启动就退出并提示 `Launch this downloader from Yinxia.`（入口拿不到 `QQMUSIC_DOWNLOAD_DIR` 时就这样做）；也可能把粘贴的内容当成一串按键发过来，那样入口没法整理。从哪个版本起会传环境变量没有查，本机的 1.25 是传的（当时用户的 Windows Terminal 已经开着）。这两条都**没验证**。
> **怎么验的**：`app/tool/downloader_console_check.cpp` 用 MinGW 把 `downloader_console.cpp` 单独编成一个小程序（在仓库根目录：`g++ -std=c++17 -municode -Wall -Wextra -Werror -I app app/tool/downloader_console_check.cpp app/windows/runner/downloader_console.cpp -o <输出>`，用法 `<python.exe> <下载目录> [classic]`），走的是和音匣里同一段启动代码。本机两条路各走过一次：下载目录都传到了、标题都是「QQ 音乐下载器」、关掉窗口后下载器进程跟着结束。它会**真的弹出窗口**，验的时候只开个位数次，验完把窗口关掉。**没验证的**：音匣里「打开下载器」按钮这一整条——交付目录里的 `yinxia.exe` 没有重新生成（做这项的时候用户正开着音匣），新代码只在开发目录的构建里编过。
> **没找到 `wt.exe`、退回传统控制台时**，改这个入口前要知道三件事：①终端不会把系统剪贴板交给程序（没有 bracketed paste），Ctrl+V 到达程序时只是一个按键，所以粘贴要像上面那样自己读剪贴板；②鼠标仍归控制台的 QuickEdit，点击到不了下载器——按钮靠 `Tab` 移焦点、回车触发，用鼠标拖选文字时界面会停住，按 `Esc` 恢复；③在这台 Windows 10 22H2 上试过把输入模式改成带 `ENABLE_MOUSE_INPUT`（关掉 QuickEdit）并打开 Textual 的鼠标跟踪序列，往这个控制台里写鼠标记录、给它的窗口投鼠标消息，读到的输入都是空，所以没有动驱动。装了 Windows Terminal 就没有这几条限制。
> **刻意没做的**：不查 Windows Terminal 的版本，也不为「它可能不传环境变量」另加一条回退；上游源码、Textual 和它的驱动都不改。
> 自检里点开说明后先等新屏幕排好版再点它上面的按钮：刚推上去的屏幕有一帧没有尺寸，紧接着点会落在屏幕外（偶发，原来的自检就会偶尔这样红）。
> 点完之后也要等（2026-12-10 修，CI 偶发）：自检里的 `click()` 点完会调 `settle()`——给应用和当前屏幕上每个控件的处理队列末尾各放一个回调，等它们全部执行，重复 12 轮；启动后断言焦点之前也先调它。原因：`pilot.pause()` 只保证「调用那一刻已经排队的消息」处理完，之后只是等 20 毫秒、看进程在这段时间里用没用 CPU；一次点击要经过屏幕、按钮、外层容器、应用各自独立的处理循环，其中一环被卡住二十毫秒以上时（CI 的虚拟机上会这样）`pause` 照样返回，断言就跑到了界面的前面。`fb4f270` 的 Windows 检查就是这样红的：说明页的「返回填写」已经点了，焦点还没回到认证输入框。**没验证的**：本机没能复现（把自检进程反复挂起 30–60 毫秒，旧的自检 5 次都过），这个修法挡没挡住 CI 上那一种，要看之后的 CI。
> **缺省音质是 FLAC**（用户 2026-12-07 定的）：上游缺省 128k，还会在 App 的 `on_mount` 里重置一次。音质下拉框（`Select`）自己挂载时会把值设回构造时的缺省值，所以在 App 的 `on_mount` 里改会被盖回去；入口改在 `on_ready` 里（`Ready` 只发一次，在所有控件挂载完之后），自检断言启动后选中的是 FLAC。某首歌拿不到 FLAC 时怎么办，见下面「批量下载」那一段（缺省自动降一档，可以关）。
> **随包的上游源码带两处补丁（2026-12-07 修，用户反馈「保存 Cookie 就出问题」）**：`prepare-qqmusic-downloader.ps1` 解包上游后按「锚点在文件里恰好出现一次」做字符串替换，锚点对不上就让构建失败（上游换版本时不会悄悄退回旧行为）。①`infrastructure/crypto/bridge.py` 启动 Node 的 `subprocess.Popen` 加 `encoding="utf-8"`。上游只写了 `text=True`，管道按系统代码页编解码，中文 Windows 上就是 GBK，而 Node 那头固定 UTF-8：发过去的中文搜索词变成乱码；Node 解密接口响应后把带中文的文本（保存 Cookie 时的验证结果、搜索结果的歌名）写回来，Python 按 GBK 读直接 `UnicodeDecodeError`，表现为「Cookie 验证失败」「搜索失败」。加密的回复只有 Base64 和十六进制，所以这一步不报错，错都出在解密那一步。②`infrastructure/qq_music_api.py` 音质 2（界面写的是 MP3 320kbps）请求的文件名前缀从 `M500` 改成 `M800`——`M500` 实际是 128k（2026-12-05 对真实接口实测）。独立启动的那份克隆里是同样的两处改动。自检用随包的 Node 各验一个方向：请求方向看管道的编码是 UTF-8；回复方向发一个不存在的动作，断言拿到的错误信息原样是中文。上游其余读写文件的地方不是二进制就是显式 UTF-8，没有同类问题。另外上游把 Node 脚本复制到 `%TEMP%` 里运行、退出时不清（每开一次下载器漏约半 MB）：入口 `release_node()` 在自检结束和正常退出时关掉 Node 进程并删掉这个目录；直接点控制台窗口的 × 关闭时进程被直接结束，走不到这一步。在 Git Bash 里直接跑 `prepare-qqmusic-downloader.ps1` 时要把 `C:\Windows\System32` 放到 PATH 最前面，否则脚本里的 `tar.exe` 解析到 Git 自带的那份，对 `G:\…` 路径报 `Cannot connect to G: resolve failed`；从 PowerShell 跑没有这个问题。
> **下载目录可以用键盘浏览选择（2026-12-07 加，用户要求下载器窗口里能选目录）**：「下载目录」一行的「应用路径」右边多了「选择目录」按钮（入口在 `on_ready` 里挂进上游的 `#path-line`，上游的 `PathPanel` 不改）。按下去是一个模态窗口 `DirectoryPickerScreen`：中间是 `FolderList`（`OptionList` 的子类），列出当前目录的子文件夹，第一项是 `..`；↑↓ 移动，回车进入高亮的文件夹，`Backspace` 回上一级，空格选中上方显示的当前目录，`Esc` 取消；底下还有「选择此目录 / 上一级 / 取消」三个按钮（这个窗口里按钮靠 `Tab` + 回车）。一路往上到头是各个盘符（`os.listdrives()`，Python 3.12 起才有），这一层不能选，进了某个盘符才能选。选中后把目录填进输入框，再发上游的 `PathPanel.ApplyRequested`——和手敲路径后回车是同一条路：上游建 `Music` / `Lyrics` 子目录、更新状态行、记住这是用户自己选的目录（之后登录成功也不改回去）。两点要知道：①在下载器窗口里改目录只对这一次运行有效，不回写音匣的下载目录设置；②音匣对话框里的「扫描入库」扫的是打开下载器时传过去的那个目录，下载到别处之后要入库，用「加入音乐库」把那个文件夹加进来。列表和标题都不解释 Textual 标记（`markup=False`），名字里带方括号的文件夹原样显示；以点开头的文件夹不列；读不了的目录只留 `..`，并在标题后面注明。选择窗口盖在上面时 `Ctrl+V` 不响应。自检覆盖了打开、回车进入、上下移动、`Backspace`、空格选中后输入框和实际目录都变、`Esc` 不改、盘符那一层不能选。**没验证的**：真实控制台窗口里的观感（排版只在无窗口的测试会话里看过）。
> **已知问题：放大窗口时控制台窗口程序崩溃（2026-12-07，没查到原因）**：用户两次在放大下载器窗口时遇到「闪退」，系统事件日志里对应两条 `conhost.exe` 的崩溃记录（应用程序日志 → Application Error，异常码 `0xc0000409`，没有转储）。崩的是 Windows 的控制台窗口程序，下载器的 Python 进程还活着，只是没了窗口（会留下看不见的进程）。同一份日志里近 60 天没有别的 `conhost.exe` 崩溃。在自己的实例上用窗口消息试过最大化、拉大、拖拽、逐列改宽度、带搜索结果 / Cookie / 说明页的画面、改字体大小，约 40 次都没复现；真实的鼠标键盘手势（例如 `Ctrl` + 滚轮缩放）没有试。绕开办法**2026-12-10 已做**：有 Windows Terminal 时在里面打开下载器（独立启动器就是这么做，日志里从没出过这种崩溃），没装再退回 `CREATE_NEW_CONSOLE`——做法见上面「窗口开在哪」。退回传统控制台的那条路上这个崩溃照旧可能发生。
> **批量下载：说清失败原因、一首失败不停整批、没有所选音质时降级（2026-12-07 修，用户反馈「下 20 个，一些会下载失败，一直不知道为什么」）**。原因查到了：**QQ 音乐的服务器上并不是每首歌都有 FLAC**。拿 The Cranberries 实测（公开的搜索接口，不带登录凭证，2026-12-07）：前 20 条结果里有 4 首的 FLAC 文件大小是 0，也就是服务器上没有这个文件（《Dreams》连 320k 都没有，只有 128k；《Zombie (YahikoNy remix)》《You And Me》《Never Grow Old (unplugged version)》没有 FLAC）。下载器缺省选 FLAC，这些歌就拿不到下载地址。上游有两个问题把原因藏起来了：①`ui/app.py` 的 `_start_download` 遇到第一首失败就 `break`，同一批里排在后面的歌全都不下了；②拿不到地址的原因（「musics.fcg 返回空 purl」「下载请求失败: HTTP 403」「下载请求缺少 content-length」……）只写进 `logging`，界面上只有一句「❌ 下载失败: 歌名 - 歌手」，而日志打到 stderr，在 Textual 画的窗口里根本看不到。现在的做法（全在入口 `run_downloader.py` 里，上游文件不改）：
> - **整批跑完再汇总**。`YinxiaDownloader` 覆盖了 `_start_download` / `_download_song`。每首歌得到一个 `SongOutcome`（`ok` 新下载 / `exists` 以前下过、跳过 / `downgraded` 降级后下载 / `failed`，带一句给用户看的 `reason` 和上游原始报错 `detail`）。状态行先是「下载中 (i/总数): 歌名」，结束时是「⚠ 共 20 首：成功 15，降级 4，失败 1（按 F9 看详情）」；全部顺利时和上游一样是「✅ 已完成 N 首歌曲下载」。有没下成的或降级的，结束时自动弹出「本次下载结果」窗口（`ResultScreen`，每首一行，失败的后面缩进列出上游的原始报错，回车 / `Esc` 关闭）；之后按 `F9` 随时可以再看最近一批的结果。
> - **原因从上游的日志里收**。上游交给界面的只有一个 `False`，所以下载一首歌的这段时间里，往 `qqmusicdownloader` 这个记录器挂一个 `ReasonCatcher`（`logging.Handler`，收到 INFO 及以上），下载完摘掉；下载是顺序进行的，不会串到别的歌。`explain_failure` 把这些日志翻成原因，并分成两类：`missing`（搜索结果里这种音质的文件大小是 0 →「QQ音乐上没有这首歌的 FLAC 文件」）和 `denied`（文件大小不是 0 却拿不到地址 →「账号拿不到这首歌的 FLAC（需要会员，或这首歌不允许下载）」）表示「这个音质拿不到」，可以接着试低一档；网络（`musics.fcg 请求失败`）、服务器（HTTP 非 200、缺 `content-length`、解不开响应）、磁盘（写文件出错）换音质也没用，这一首直接算失败。判断「文件在不在」用的是搜索结果自带的各音质文件大小（上游已经把它整理进 `song["size"]`，键 `flac` / `320` / `128`；没有这项信息时当作有），所以**服务器上没有的音质根本不发请求**。唯一的例外：每种音质的大小都是 0 时，仍然按所选音质实际请求一次（文件大小这项信息偶尔不准）。
> - **自动降级**。操作那一行多了一个复选框「没有时自动降级」（`#auto-downgrade`，缺省勾上，见 §13.1）：所选音质拿不到（`missing` / `denied`）时按 FLAC → 320k MP3 → 128k M4A 的顺序往下试，只降不升；网络、服务器、磁盘的失败不降级。降级的歌在结果里写明「QQ音乐上没有这首歌的 FLAC 文件，已改下 320k MP3」，下载中的状态行也带这一句。关掉复选框就只试所选音质。
> - **「以前下过」也算清楚**。上游在文件已经存在时直接返回成功，只在日志里记一句「文件已存在」；现在靠收到的这条 INFO 把它记成 `exists`，在结果里显示「（之前已下载，跳过）」。
> - 下载期间照样可以搜索，而搜索会换掉 `current_songs`，所以开始下载时先把这一批的歌固定成一份列表，不再按下标回去取。
>
> 自检（`--self-test`，无窗口）用一个假的接口把这几条路径各走了一遍：顺利、没有 FLAC 降级到 320k、每种音质都没有、账号拿不到（三档都试了）、接口请求失败（不降级）、文件已存在；断言整批没有在失败处停下、发出去的请求和音质、每首的原因文字、状态行的汇总、结果窗口的内容、`F9` 重开、关掉自动降级后的行为。**没验证的**：用真实账号对真实接口下载（我没有用户的登录凭证）——特别是「账号是会员、但这首歌没有这个文件」时服务器到底回什么，目前只能靠文件大小来判断；真实控制台窗口里的观感。修完要**关掉旧的下载器窗口再从音匣里重新打开**（旧进程跑的还是旧代码）。
> **搜索结果可以一键全选（2026-12-07 加，用户要求「不想一个个勾选」）**：上游每次搜索最多列出 20 首（`songs[:20]`），原来只能在列表里一首一首按空格。现在搜索结果面板换成入口里的 `SelectAllResultsPanel`（上游 `ResultsPanel` 的子类，只重写了 `compose`：标题、列表、「已选 N 首」的摆法照上游 2cfd582），标题行右边多了两个无边框按钮「全选 Ctrl+A」「全不选 Ctrl+D」（`Button(compact=True)`，一行高）。应用级绑定 `Ctrl+A` / `Ctrl+D`（`priority=True`：搜索完焦点还在搜索框里时也要管用。输入框自己把 `Ctrl+A` 当「到行首」、`Ctrl+D` 当「向右删一个字符」，这两个用法让给了全选，`Home` / `Delete` 照常）。全选 / 全不选调的是 Textual `SelectionList` 自带的 `select_all()` / `deselect_all()`，它们只发一条 `SelectedChanged`，上游面板据此更新「已选 N 首」；状态行同时显示「已全选 20 首」/「已取消全部选择」。没有搜索结果时只在状态行提示「还没有搜索结果，先搜索再全选」。说明页、选目录、下载结果窗口盖在上面时这两个键不响应（`check_action` 返回 `False`）。两个按钮排在列表**前面**：`Tab` 的顺序是「搜索框 →「搜索」→ 全选 → 全不选 → 列表 → 音质 → 开始下载」，在列表里勾完歌再去按「开始下载」，步数和没有这两个按钮时一样。自检断言：焦点在搜索框时按 `Ctrl+A` / `Ctrl+D` 的结果、「已选 N 首」和状态行的文字、两个按钮和「搜索结果」在同一行（80 列的窗口里要先滚到那一行）、按钮点下去的效果、说明页盖着时不响应、没有结果时的提示、`Tab` 的顺序。**没验证的**：真实控制台窗口里 `Ctrl+A` 这个按键。传统控制台窗口开着「启用 Ctrl 快捷键」时，对普通的行输入程序 `Ctrl+A` 是「全选窗口里的文字」；这个窗口是原始输入模式，`Ctrl+V` 在用户的窗口里能原样到达程序，`Ctrl+A` 按理一样，但没有用真的按键试过。万一 `Ctrl+A` 没反应，用 `Tab` 把焦点移到「全选」按钮上按回车，效果相同。
> 顺带修了构建时的一个泄漏：`prepare-qqmusic-downloader.ps1` 每次入口脚本有改动就新建一个约 200 MB 的 `stage-*` 目录，以前成功的旧目录从不清理（2026-12-07 一天就攒了 6 个）。现在新的暂存目录自检通过后，会删掉别的暂存目录和它们对应的 `bundle-*.ready` 标记（删不掉的只给警告）。
> **CI 上解包上游源码不能用 `tar.exe`（2026-12-07，`v0.3.0` 发版前 CI 第一次跑就红在这里）**：上游仓库里有两个中文名的文件（`.claude/plan/` 下的「ui拆分.md」「重构src目录.md」）。bsdtar（`tar/read.c` 的 `unpack`）对压缩包里的**每一个**条目都先调 `archive_entry_pathname()`，名字转不成当前系统代码页的字符就报 `Archive entry has empty or unreadable filename ... skipping`，并把返回值置成 1——哪怕命令行只要 `src/qqmusicdownloader` 和 `LICENSE`。开发机是 zh-CN（代码页 936），中文名转得过去，所以本机一直能过；GitHub 的 runner 是 en-US（1252），转不过去，`tar.exe` 返回 1，脚本在「无法解包 QQ 音乐下载器」处抛错。现在上游源码这一步改用 `Expand-Archive`（走 .NET，不看代码页；这个包不到 0.5 MB，整个解开再拷需要的两样）。Node 那个包仍然用 `tar.exe` 只抽 `node.exe` 和 `LICENSE`：文件名全是 ASCII，在 runner 上已经过了。**教训（AGENTS.md「CI runner 是 en-US」的又一个实例）**：输入里可能出现非 ASCII 文件名时，解包用 .NET / `Expand-Archive`，不要用 `tar.exe`。本机用 `chcp 437` 复现不了——改的是控制台代码页，bsdtar 看的是系统代码页。

> **下载收尾重构落地注**
>
> - `download_manager.cpp` 的 `finishAttempt` 统一收尾，持 `dbMutex` 检查暂停、取消、
>   整组删除与替换请求。入库事务提交前取消有效。普通「清记录」仍保留已下载的成品。
>   最后一块数据到达时请求整组删除，worker 清掉成品与许可文件，并跳过这次入库。
> - 完整文件改名后以 `downloads.file_path` 登记真实路径。标签写入和读取在库锁外；
>   入库和 `done` 标记在同一次事务提交。暂停或写库失败后继续时，若原文件仍在，
>   直接继续收尾。登记失败会尽量将文件搬回 `.part`。文件改名与 SQLite 写入之间
>   仍有极短的进程崩溃窗口。同步挂起项在提交后另行尝试，失败记日志。
> - `repo_downloads.cpp` 领取任务时按全局最早入队顺序查询。每次最多取
>   当前活跃数 + 1 条候选。面向 UI 的列表仍按最近入队倒序。
> - `test_download_manager.cpp` 覆盖最后一块的取消、暂停、替换和整组删除，
>   并用 SQLite 触发器模拟提交失败，验证继续时复用文件且只入库一次。

### 6.6 转码集成

- **核心进程内直接调 `transcode::run()`，不起 `yinxia-convert` 子进程。**这一条和本文档早先的设计（监管子进程 + 解析它的 NDJSON）相反，改的理由是：转码实现本来就在核心里（§14.7 的 `transcode/` 就是被 cli 和核心共用的那一份），再去起一个子进程等于把结构化事件序列化成文本、过一遍管道、再解析回来，中间还多出一类「找不到 `yinxia-convert`」的部署故障。ffmpeg 无论哪条路都是子进程，所以崩溃隔离并没有变差。`yinxia-convert` 作为独立命令行工具继续存在，只是 App 这条路不经过它。
- 任务队列 `transcode::JobManager`（挂在 `CoreContext` 上，见 `core/src/transcode/job_manager.h`）：**任务之间串行**，单个任务内部靠 `--jobs` 并行。同时转两个任务只会互相抢 CPU，总时间不会变短，反而让每个任务的进度都停滞。
- `transcode.start` 的 JSON 入参会被**拼回一行命令行再交给 `parseArgs`**（`handlers_transcode.cpp`），而不是另写一份字段赋值——取值范围校验、`--overwrite` 与 `--skip-existing` 互斥、预设展开后显式选项仍然压过预设……这些规则十几条，抄第二遍就等于埋下「终端里能转、App 里报错」。
- 事件：`transcode.progress` 节流 250ms（§4.3），`transcode.done` 每个任务必发且只发一次——**成功、失败、取消都走这一条**，Dart 侧只要监听它就能把 UI 从「转换中」切回去，用 `state` 区分结局。
- `transcode.cancel` 的语义是「不再派发新文件」，不是「杀掉正在写的那个」：半路杀死 ffmpeg 只会多留一个 `.part` 要清理，而等它结束最多几秒。没轮到的文件既不算 `done` 也不算 `skipped`，否则「跳过」会同时表示「已存在」和「没轮到」。
- **Windows「导入 MFLAC」落地注（2026-12-05）**：「设置 → 转码 → 导入 MFLAC…」打开 `ui/transcode/mflac_import_dialog.dart`。Windows x64 构建由 `app/windows/mflac_tools.cmake` 获取并校验固定版本的 `um.exe` 和 `qmpc-mmkv-cli.exe`，写入运行目录的 `mflac-tools`，同时安装许可证和署名。对话框自动使用这两个工具；缺少随包工具时可配置本机路径，保存在 `transcode.um` / `transcode.qmpcHelper`。可多选文件或递归选择来源文件夹，另选输出目录。`features/transcode/data/mflac_converter.dart` 逐首离线调用工具，确认产物有 FLAC 文件头后再发布；输出平铺，同名目标跳过，源文件保留。单首读不到匹配密钥时报告失败并继续，停止会等当前歌曲结束。点「加入曲库」才登记输出目录并启动该目录的扫描。入口支持 `.mflac → FLAC`，`.mgg` 和 Android 导入待验证。普通格式转换与 CLI 规则见 [转码规范](transcode.md#5-行为细节)。
- **Windows 密钥读取修正（2026-12-05）**：随包工具的默认文本导入会对一批 `musicex v1` 歌曲报 Base64 解析失败、密钥校验失败或找不到条目。`mflac_converter.dart` 每批首次需要转换时由配套工具导出一次原始 MMKV 到当前用户的临时目录，逐首通过 `--qmc-mmkv` 读取，批次结束或停止后清理。生成快照失败或原始库中的密钥不可用时仍可回退到文本导入。界面区分密钥缺失、校验失败和其他转换失败。
- UI：歌曲/专辑/文件夹右键「转换格式…」→ 选格式（FLAC/MP3/AAC）、质量、输出目录 → 队列 → 进度 → 完成后「打开输出目录」。
- **「导出到 Walkman」**（FR-3.13，P1，2026-11-30）：同一个对话框里的开关，开了就是 `preset: walkman`——格式锁 FLAC（只剩压缩级别可调），16bit / `artist-album` 目录 / 默认覆盖由核心的预设展开（`options.cpp` 的 `applyPreset`），对话框不再传 `overwrite`。输出目录**必选**（没有「自动推导」：导到源目录旁边毫无意义），上次选的设备目录记在 `transcode.walkmanDir`（§8.2），目录还在就直接带上；Walkman 是一次性用途，**不改** `transcode.format`/`quality` 的记忆。封面：Walkman 只认 JPEG，walkman 预设下 ffprobe 探到的封面编码（`SourceInfo.coverCodec`）不是 `mjpeg`（含探不到）就 `-c:v mjpeg` 重编，其余预设照旧 `copy`。单文件 <4 GB 校验在 `job_runner` 里对所有预设都做。
- 与 `transcode.md` 的契约一一对应；退出码 1（部分失败）不算任务失败（`state` 仍是 `done`），逐文件的原因放在 `errors[]` 里汇总展示；退出码 3/4（输入路径不存在、找不到 ffmpeg）才是 `state=failed`。
- ffmpeg 的查找顺序由 `transcode.md` §6 定义（`--ffmpeg` → 同目录 → `PATH`）；App 侧可以通过 `transcode.start` 的 `ffmpeg` 入参指定。
- 中文/空格/长路径由 `transcode/` 负责，App 侧只传原始路径。

`transcode.list` 返回的 `TranscodeJob`（字段全部必有，没值时是空串/0，省得前端逐字段判存在）：

```json
{
  "jobId": "0193...",
  "state": "queued | running | done | cancelled | failed",
  "format": "flac", "quality": "320k", "preset": "", "outDir": "D:/Music/Album_flac",
  "total": 12, "done": 9, "skipped": 1, "failed": 1,
  "currentFile": "10.flac",
  "createdAt": 1764300000000, "startedAt": 1764300000120, "finishedAt": 0,
  "error": "",
  "errors": [{"file": "07.mflac", "code": "drm_protected", "message": "..."}]
}
```

- `total` 要等扫完输入目录才知道，所以 `queued` 状态下是 0；`outDir` 同理，没显式给的时候要等 `job` 事件回填（§2.1 从输入推导）。
- `error` 是**整个任务**失败的原因（`input_error:` / `ffmpeg_missing:` / `internal:` 前缀），`errors[]` 是逐文件的，最多留 100 条——一次转 2000 首全失败的时候，把 2000 条原因塞进一个 JSON 返回值对谁都没好处。
- 结束的任务最多留 50 个，再多就从旧到新丢弃。



### 6.7 同步 L1（P1，第一版已实现）

> **2026-12-02 方向调整**：用户不想长期维护 NAS，多端同步改为**无服务器的加密投递箱**（跑在已配置的 WebDAV / Google Drive / 百度网盘上），见 **§19.10**。本节的核心合并逻辑（`sync::applyChanges`、LWW、挂起队列、三级身份、`change_log`、`requireComplete` 整页事务）全部复用；星型 HTTP 传输、`yinxiad` 与本节补遗里的 L2 降为可选的高级模式（`sync.mode=yinxiad`，§19.15）。

已实现局域网配对与增量同步，以及歌单音频的 L2「随身携带」。双设备和 NAS 实机验收
见 `docs/handoff.md`；NAS 网页前端仍待实现。

- 拓扑：星型，`yinxiad` 为权威副本；客户端各自持有 SQLite 副本。
- 拉取：`GET /api/v1/sync/pull?cursor=<n>&limit=500` → `{changes:[...], nextCursor}`。
- 推送：`POST /api/v1/sync/push`，批量 ≤200 条；服务端逐条 LWW 合并后返回新 `rev`。
- 冲突：字段级 LWW（`updated_at` 比较，相同则 `device_id` 字典序大者胜）。
- 墓碑：`deleted_at` 保留 90 天，之后清理。
- 本地写：事务内写业务表 + `change_log` + 递增 `rev`，保证可回溯。
- 幂等：同一 `(entity, entity_id, rev, device_id)` 重复推送直接忽略。

**HTTP 契约（v1 定稿，P1 实现）**

| 方法 | 路径 | 说明 |
|---|---|---|
| `GET` | `/api/v1/health` | 版本、库统计 |
| `POST` | `/api/v1/pair` | `{code,deviceName}` → `{token,fingerprint}` |
| `GET` | `/api/v1/sync/pull` | 增量拉取 |
| `POST` | `/api/v1/sync/push` | 增量推送 |
| `GET` | `/api/v1/files/<contentId>` | L2 文件，支持 Range |
| `GET` | `/api/v1/library/...` | 服务模式下的浏览/搜索 |

安全：局域网 + TLS（自签证书，配对时固定指纹）；Bearer token；DS712+ 禁止公网暴露；不做内置穿透。

> **落地注（2026-12-01，P1 第一块：核心合并逻辑 + Dart 客户端；`yinxiad` 见 §17）**
>
> - **范围**：L1 只同步 `favorites` / `playlists` / `playlist_items`。`change_log` 里 `tracks` 的行不出拉取结果（那是本机文件系统镜像，另一台设备上 root / path 对不上）；`play_history` / `play_state` 本来就不写 change_log（`db/repo_history.h` 头注），暂不同步。
> - **线格式 `Change`**（`core/src/sync/change.h`）：`{seq, entity, entityId, op, rev, updatedAt(ms), deviceId, payload}`。upsert 的 payload 是整行业务快照，delete 也带（收藏 / 歌单项的 delete 靠它定位本机的行）。为此 `repo_favorites` / `repo_playlists` 的每次 `append()` 都带快照（以前只有 tracks 带）。
> - **跨设备身份**（`db/track_identity.h`，§5.1 三级）：`track_ref` 列格式 `cid:<hex>` / `src:<source>:<remote>` / `fp:<album_artist>|<album>|<title>|<round(sec)>`；快照里另带拆开字段的 `track` hint，接收方 `resolveTrack` 按 content_id → source+remote → 指纹（时长 ±2s）在本机库里找回自己的 track id。收藏 / 加歌单时 handler 现在会把 `trackRefOf()` 落进 `track_ref` 列（以前一直是 NULL）。（阶段 4 起远程根的曲目多一个排在最前面的 `root:<rootId>:<path>`，§19.10.7。）
> - **合并 `sync::applyChanges`**（`sync/apply.h`）：整批一个事务，逐条 LWW（`updated_at` 大者胜，相同比 `device_id` 字典序，都相同 = duplicate），单条失败（歌单不存在、坏 payload）只记 `failed` 不拖累其余。状态五种：applied / stale / duplicate / unresolved / failed。
>   - `playlists` / `playlist_items` 按 id（UUIDv7 随变更走）合并；delete 时本机没有行就落墓碑（歌单）或跳过（歌单项：id 每次新建，旧 upsert 复活不了）。
>   - `favorites` 的 entity_id 是来源设备的 track id，本机对不上——每条都先按 hint 解析到本机 track 再合并；解析出来的收藏 delete 也落墓碑，挡住第三台设备离线期间更早的 upsert。
>   - **挂起队列 `sync_pending`**（迁移 002）：解析不出曲目的变更不丢也不挡道，按 `(entity, entity_id)` 只留最新一条（队列内也 LWW）。歌单项同时以 `track_id = NULL` 的占位行落库（保留位置 = 「不可用条目」）。`sync.retryPending` 在每次同步后重试；`removeRoot(deleteTracks=true)` 时先给该根下的收藏打墓碑 + 写 change_log（§12.1 那条「刻意没改」），歌单项不动（SET NULL 保住条目）。
>   - **`echoToLog`**：客户端模式只改业务表、**不写**本机 change_log（否则下次推送原样推回去打转）；服务器（或临时充当 hub 的桌面端，§8.1）赢了 / 新增的变更原样追加进自己的 change_log（保留来源的 rev / updated_at / device_id / payload），同一 `(entity, entity_id, device_id, rev)` 重复推送判 duplicate。
> - **游标**（meta 表 `sync_pull_cursor` / `sync_push_cursor`，v1 单服务器不分键）：pull 游标和变更同一事务落地；push 游标在服务器确认一页后推进，断网不丢、重推幂等。
> - **FFI `sync.*`**（`ffi/handlers_sync.cpp`）：`changes{afterSeq?,limit?,entities?,excludeDevice?}` / `apply{changes,cursor?,echo?}` / `markPushed{seq}` / `status` / `retryPending` / `reset`。
> - **Dart**（`features/sync/`）：`SyncRepository`（FFI）、`HttpSyncServer`（§17.2 四条路由，`dart:io`）、`SyncEngine.syncOnce`（health → 按页拉 → 按页推 → retryPending → 记 `sync.lastSyncAt`）；设置页「同步」卡：服务器地址 + 配对码 + 本机名称 → 配对 → 立即同步 / 解除配对。config `sync.{server,token,deviceName,lastSyncAt}`（§8.2 的 `enabled` = token 非空，`cursor` 不用——游标在核心）。
> - ~~**刻意没做**：播放历史与进度同步~~ **已补（2026-12-01 晚）**：`play_history` / `play_state` 两张表本身仍不写 change_log（repo_history.h 的立场不变），改由 **handler 写表时顺手追加一条「同步用」的日志行**（`sync/change.h` 的 `kEntityHistory` / `kEntityPlayState`）：`history.record` → entity `history`、entity_id `h-<行 id>`、rev / updated_at = played_at、payload 带 track hint（重推幂等）；`playstate.set` → entity `playstate`、entity_id = 曲目的 trackRef、updated_at = 写入时刻，**落日志节流 30s**（同一设备；不然每 5s 的进度 tick 都成一条要推的变更，接收方最多落后 30s——§8.3 本来就说差值 < 10s 忽略）。`sync::apply` 多两条：history 按 `(device_id, played_at, 曲目身份)` 去重后追加（解析不出曲目也落得下：`track_ref` 存引用串，「最近播放」当不可用条目；连引用都没有报 failed）；playstate 解析曲目后按 updated_at LWW，解析不出来进挂起队列（`play_state.track_id` 非空）。**FFI `sync.apply {echo:true}` 现在 = 服务器语义**（`serverMode` 跟着 `echoToLog`，之前只有 yinxiad 的 HTTP 路径设了——Dart 的 FakeHub 用 FFI，漏了这个导致 hub 不转发进度）。
> - **刻意没做**：change_log 裁剪与墓碑 90 天清理（v1 不裁——客户端的 pull 游标可能落后很多）；`content_id` 的实际计算（`cid:` 目前只是预留）。（TLS + 指纹固定、启动 / 定时同步、mDNS 当天都补上了，见本节「补遗」和 §17.5。）

> **同步收尾重构落地注**
>
> - `app/lib/features/sync/sync_engine.dart` 合并重叠的手动和定时请求。拉取时校验
>   页内序号和游标，推送时检查整页确认计数。若服务器已接收一部分但未确认整页，
>   保留原推送游标，下一轮重发这一页，由服务器按原有规则去重。
> - 同步拉取通过 `sync.apply {requireComplete:true}` 使用整页事务。任何失败会回滚
>   这一页和游标，前面已提交的页保留。stale、duplicate 与有挂起记录的 unresolved
>   都是正常结果。服务端接收推送和备份等调用沿用原先的逐条处理规则。持续失败的
>   变更会卡在出错页并报错，供修复后继续。挂起重试失败时保留该挂起项。
> - 解除配对先让旧同步轮失效，再重置本机游标，晚到的回包无法继续写库。替换连接时
>   Riverpod 释放旧 HTTP 客户端和 L2 规划器。已提交的 L2 下载任务继续由下载队列
>   管理，旧连接的后续规划不再入队。同步 HTTP 层验证响应字段并为读取响应体设空闲超时。

### 6.8 服务模式 `yinxiad`（P1）

> 2026-12-02 起为**可选**（requirements D10）：同步不再依赖它，NAS 只需开 WebDAV 当音乐源 / 同步位置（§19.5.1）。

- 单二进制：HTTP + 静态 Web 资源 + 核心逻辑；`--music <dir> --data <dir> --port 8720`。
- mDNS 广播 `_yinxia._tcp`，TXT 记录版本与库名。
- 资源：DS712+（Atom D2700）转码默认关闭；同步与浏览默认 `-j 1`。
- 兼容：基于较老 glibc 的构建容器（Debian 10）编译，或 musl 全静态；启动时自检 `GLIBC_*` 缺失并给出明确错误。
- 数据卷：`/music` 只读、`/data` 可写；升级换镜像 tag，数据不动。
- **网页端（2026-12-14：范围已定，做法已定）**：requirements D15——网页端只做「浏览 + 播放」，下载、转码不在网页上做。最早讨论技术栈时（2026-11-24）考虑过 WASM：界面是 Flutter Web（编出来就是 WASM），核心要么也编进浏览器，要么放在一台开着的机器上由浏览器通过网络调用；本节的服务模式是后一种放在 NAS 上的形态。**2026-12-14 定下的路线不走这一节的服务模式，也不扩展 `yinxiad`**：先做「电脑上开着的音匣当服务器」（网页服务用 App 的 Dart 代码写），再把同一个服务做成无界面的 Linux 程序；核心不编进浏览器——编是编得起来（§22 的试验，CI 的 `wasm.yml` 盯着），但浏览器里的核心读不到电脑上的曲库。理由见 §22.5，默认值见 §13.1；网页服务和界面改法的正式设计在 §23。

### 6.9 备份 / 恢复（FR-6.5，✅ 2026-12-01）

- **备的是用户资料，不是库**：收藏、歌单（含条目）、播放历史、播放进度。曲目本身（tracks 表）不备——那是文件的镜像，换台机器扫一遍就有。资料里的曲目用跨设备身份引用（`trackRef` + `track` hint，§5.1 三级），导入时在本机库里找回自己的行；找不到的进同步的挂起队列（§6.7），扫到后自动补上。所以**备份和同步共用一套身份与合并规则**。
- **格式**（`core/src/backup/backup.cpp`，`exportBackup` / `importBackup`）：`{format: "yinxia-backup", version: 1, exportedAt, deviceId, favorites[], playlists[], playlistItems[], playHistory[], playState[]}`。每个条目带 `updatedAt / deviceId`（历史 / 进度条目带 `playedAt / positionMs`），曲目引用是 `{trackRef, track: hint}`。只收活的行（打了墓碑的不备）。
- **合并**：收藏 / 歌单 / 条目变成一批 `sync::Change`（`rev = updatedAt`，幂等去重的键 (entity, id, device, rev) 才随新版备份变）走 `sync::applyChanges` 的 LWW，**回声进本机 change_log**（`echoToLog=true`，但 `serverMode=false`——解析不出要如实报 unresolved，不是「转发成功」）→ 导入的东西会继续同步到别的设备；历史按 `(trackRef, playedAt, deviceId)` 去重后追加；进度按 `updated_at` LWW、只在本机有那首时落得下（`play_state.track_id` 非空）。**不删任何现有数据**；重导幂等。
- **FFI**：`backup.export {}` → 备份对象；`backup.import {backup}` → 账 `{favorites, playlists, items, history, playStates, applied, stale, duplicate, unresolved, failed, historyAdded, playStatesApplied, error?}`，改了库就发 `library.changed`。handler **不加 dbMutex**（dispatch 已经拿着；首版加了，Dart 一调就死锁——`test_ffi_backup.cpp` 盯着）。
- **Dart**（`features/backup/`）：`BackupRepository.exportToFile / importFromFile`（文件路径走 `file_selector` 的保存 / 打开对话框，`BackupFiles` 接口给用例换临时文件；写盘 tmp + rename；坏 JSON 报 `BackupFormatException`）。设置页「备份与恢复」卡：「导出备份…」、「从备份恢复…」（先确认「合并、不删」再挑文件），SnackBar 报账。
- **顺带修的**：`resolveTrack` 的指纹匹配原来要求专辑非空，没打标签的文件（专辑 / 专辑艺术家都空）永远对不上；现在只要标题非空、空的项按空串精确比（标题 + 时长 + 两项都空，撞上的概率很小）。
- 用例：`core/tests/test_backup.cpp`（5 条：往返、幂等、LWW、缺歌进挂起、坏文件）、`test_ffi_backup.cpp`（1 条）、`test/features/backup/backup_repository_test.dart`（2 条，两个真核心之间走文件）、`test/ui/settings_page_test.dart` 备份卡 1 条。

---

## 7. UI / UX

### 7.1 布局

桌面（≥900px）：

```
┌────────────┬──────────────────────────────────────────────┐
│  侧边栏     │  搜索框                         窗口按钮      │
│  发现       ├──────────────────────────────────────────────┤
│  音乐库     │                                              │
│   ▸ 歌曲    │              内容区（路由页）                  │
│   ▸ 专辑    │   歌曲列表 / 专辑网格 / 艺术家 / 播放列表       │
│   ▸ 艺术家  │                                              │
│  我喜欢的   │                                              │
│  播放列表   │                                              │
│  下载       │                                              │
│  设置       │                                              │
├────────────┴──────────────────────────────────────────────┤
│ 封面 歌名/歌手   ⏮ ▶ ⏭  🔁 🔀  ──进度──  🔊  队列         │
└───────────────────────────────────────────────────────────┘
```

移动端（<900px）：

- 底部 3 个 Tab：发现 / 音乐库 / 我的（2026-12-10 起；原来的「播放列表」Tab 和「我的」
  里的歌单列表重复，并进了「我的」——见下面的落地注「手机端重排」）。
- 播放页独立全屏（封面 + 歌词 + 控制），底部常驻 MiniPlayer。
- 列表用 `ListView.builder` + `itemExtent`，保证 60fps。

> **落地注（2026-11-30，M5 收尾）**：移动端导航已按上面落地
> （`app_shell.dart` 窄屏分支）：「音乐库」Tab 里用 ChoiceChip 切
> 歌曲/专辑/艺术家（文件夹是桌面浏览方式，§7.2，窄屏不进；2026-12-10 起 chips
> 换成了和桌面同一种页内标签，见 §7.1 落地注「手机端重排第二批」）；「我的」是
> 落地列表，四项（我喜欢的/最近播放/下载/设置）`Navigator.push` 进带
> AppBar 的二级页——内容页本身是壳的内嵌分区（无 Scaffold），路由这层补。
> 宽窄各持各的分区状态，拖窗跨 900px 来回切不串台。默认 Tab 是音乐库
> （本地曲库是主场景，和桌面落在歌曲页一致）。播放页
> （`ui/playback/player_page.dart`）：封面 320 档（`albumDetailCoverProvider`，
> 方形、min(屏宽−48, 360)）、歌名/歌手、进度、模式/⏮▶⏭/队列、歌词
> （原为「歌词（后续版本）」占位，M7 落地见下）；从播放栏点封面或标题进去，返回键/返回手势
> 回栏——播放栏就是常驻 MiniPlayer，桌面点封面同样能进。
>
> **落地注（2026-11-30，M7 歌词）**：数据来源与解析见 §6.2「歌词」。播放页布局按
> 宽度分两档（720，和歌曲页/专辑详情同一条线）：宽屏左栏封面 + 控制、右栏歌词；窄屏
> 封面和歌词共用那块方形区域，点封面或控制行末的歌词按钮切换（`player_page.dart`）。
> 歌词区 `ui/playback/lyrics_view.dart`：同步歌词当前句（`activeLyricRange`：最后一个
> `timeMs ≤ 进度` 的行，同一时刻的几行一起亮）加粗变主色并滚到视口正中
> （`RenderAbstractViewport.getOffsetToReveal(box, 0.5)`，首次跳、之后 300ms 动画；
> 行用 Column + GlobalKey 而非懒构建列表——离得远的行没有 RenderObject 就滚不过去，
> 一首歌几十上百行全建无负担）；用户拖动后 3 秒内不自动跟随（只比时间戳，不起
> Timer——每次进度 tick 都会重建，暂停期一过自然滚回）；点某一句 seek 到它。前奏
> 阶段不亮、停在第一行。纯文本歌词静态居中展示并注明「不随播放滚动」；没有歌词
> 提示放同名 `.lrc`；在线试听单独一句「在线试听没有歌词」。
>
> **落地注（2026-12-01，译文 / 音译行、逐字上色、在线歌词）**：一组的行一起点亮
> （§6.2「分组」）——原文加粗变主色，译文只换色不加粗（`bodyMedium`），音译再淡
> 一点（主色 72%，`bodySmall`）；译文 / 音译贴着它的原文行（上下留白小），原文行
> 之间留开。带逐字时间的行（`LyricLine.words`）轮到时换成 `_KaraokeLine`，按字
> 上色：已唱的主色、没唱的主色 38% 透明度、正在唱的那个字在两者之间过渡；词内
> 的字在「这个词开始 → 下一个词开始」之间均分，最后一个词唱到下一行原文开始
> 为止（没有下一行就每字 250ms）。父级给的 `positionMs` 一两百毫秒才更新一次，
> 所以播放中自己起 `Ticker`，以最近一次位置为锚点按墙钟（`Stopwatch`）乘倍速往
> 前推；暂停时不起 Ticker，只按 `positionMs` 画（`PlayerPage` 多传 `playing` /
> `rate`）。同一行的已唱 / 待唱**同样加粗**——只靠颜色分，免得唱一个字宽一下。
> 加载中超过 400ms 才出「正在找歌词…」（读本地几毫秒就回来，只有真去网上找才
> 看得见）。在线歌词底部有出处栏（`_OnlineFooter`，底下垫一层渐变）：「歌词来自
> X」+「重新搜索」+（桌面端）「保存到歌曲旁边」（`features/lyrics/lyrics_sidecar.
> dart`；已经有一份 `.lrc` 时先弹「覆盖已有的歌词？」）。没找到且在线开着时空状态
> 多一行「网上也没找到」和「重新搜索」按钮。
> **用例里碰真文件的坑**：`_save` 是在 `tester.runAsync` 里点起来的，它的续体排在
> **真事件循环**上，普通的 `tap` + `pumpAndSettle` 冲不走——对话框上的按钮也得在
> `runAsync` 里点，否则按钮看着恢复了、其实还灰着，下一次点下去没反应（§15.7 陷阱
> 4 的续篇）。
>
> **落地注（2026-12-09，手动换一条）**：自动匹配找错了歌词（同名不同人的、翻唱
> 的、现场版），或者什么都没认出来时，用户可以从各家搜到的候选里自己挑一条
> （§6.2「手动换一条」）。两个入口：在线歌词底部出处栏多一个「换一条」
> （`_OnlineFooter` 的第三个图标按钮，`Icons.swap_horiz`）；自动匹配没认哪一条时的
> 空状态上，「重新搜索」旁边多一个「选择歌词」。两个入口都走 `LyricsView._pick`：
> 弹 `showLyricsCandidateDialog`（新文件 `ui/playback/lyrics_pick_dialog.dart`）→
> 挑中一条后 `service.choose` → 成功了 `ref.invalidate(lyricsProvider(id))` 重读。
> 对话框是一张 `AlertDialog`：先转圈，搜到了列候选（一行一首：标题、「艺术家 ·
> 专辑 · 时长」、来源名；现在显示着的那一条标「当前」；最高 432，多了在框里滚），
> 一条都没搜到写「没有搜到歌词」，没问成写「没搜到歌词，稍后再试」；顶上一行小字
> 「按匹配程度排列。选中的会一直用到你点「重新搜索」为止。」。挑中的那条没取到
> 或者解不出东西：底部提示「这条歌词没取到，换一条试试」，缓存不动；搜索本身失败
> 提示「没能搜索歌词，稍后再试」；取消什么都不动。手选之后出处栏写「歌词来自
> X（手动选择）」；「重新搜索」清掉缓存，回到自动匹配，这个标记跟着消失。
> **对话框自己起搜索**：`showLyricsCandidateDialog` 收的是一个函数（`() =>
> service.candidates(query)`）而不是已经起好的 Future，对话框是 StatefulWidget，在
> `initState` 里起搜索、紧接着的 build 就交给 `FutureBuilder`。原因是搜索要联网、
> 可能失败：调用方先 `await` 再弹对话框的话，出错的那一刻 `FutureBuilder` 还没建
> 出来，这个错误没人接，漏成未处理异常（离线的 widget 用例就是这么红的，产品里
> 也真会漏）。
> **数据怎么流**：`OnlineLyricsProvider` 多了 `candidates` / `fetch`（`lookup` 的行为
> 不变）；`OnlineLyricsService.candidates` 合并启用的各家并排序，`choose` 解析成功
> 才写缓存。`OnlineLyrics` 多了 `manual` / `candidateKey`，`Lyrics` 上对应
> `manual` / `candidateKey` / `refKey`（`<来源 id>:<key>`；对话框靠它认出「当前」
> 那一行）。解析的闭包（`features/lyrics/providers.dart` 的 `lyricsServiceProvider`）
> 要把这两个值带到 `withProvider` 里去——以后加字段，这条闭包和用例里的
> `simpleParse` 都要跟着补。
> **刻意没做**：① 网上没找到、退回去显示本地的纯文本歌词时，不给「换一条」和
> 「选择歌词」——那时没有出处栏可放，要加得先想清楚入口放哪儿（§13.1）；② 不做
> 逐首歌的「钉住」开关，手选只记在缓存里，靠「重新搜索」放弃；③ 不在 App 里改
> 词（那是编辑 `.lrc`，另一件事——**2026-12-10 已经做了**，见下面「编辑歌词」那条）；
> ④ 候选列表只有搜索接口给的那些，LRCLIB
> `/api/get` 一字不差命中的那一条不在里面。真接口用 `tool/lyrics_probe.dart` 对
> 真的 QQ 音乐 / LRCLIB 跑过一次（晴天 / 周杰伦：QQ 给 10 条、LRCLIB 给 20 条，
> 手选 LRCLIB 的一条取到 44 行，重读走缓存）。对话框在 1280 宽和 360 宽的临时截图
> 里看过；**真窗口 / 真机上没验**（handoff 待人工验收第 36 条）。用例见 §6.2 末行。
>
> **落地注（2026-12-10，编辑歌词）**：§6.2「改歌词」在界面上的两个入口。
> ① `_PlayerPageState` 的 AppBar 右侧那一排按钮里，「桌面歌词」按钮前面多一个
> `IconButton(tooltip: '编辑歌词')`——`nowPlayingProvider` 有值（在播的是库里的
> 曲目）才建，点了走 `showLyricsEditor(context, ref, track.id)`
> （`ui/playback/lyrics_editor_page.dart`）。它和旁边的按钮一样包在
> `controlsInCaption` 里（播放页的 AppBar 就在顶栏那一条上，那是拖窗口的区域）。
> 编辑页自己盖住整页，它顶栏上的「保存」由 `CaptionStripGuard` 让出来，不用再管。
> ② `LyricsView` 的空状态：`action` 从「在线开着才有」改成一律有一排
> `TextButton`，最后一颗是「添加歌词」；提示语在手机上从「把同名的 .lrc 文件
> 放在歌曲旁边即可显示」换成「也可以自己写一份」（手机上往歌曲目录里放文件
> 不现实）。原来写死在 `lyrics_view.dart` 里的 `_canSaveBeside` 挪成
> `lyrics_sidecar.dart` 的公开常量 `canSaveLyricsBeside`，编辑页的「保存」提示和
> 存哪儿共用它。
> `showLyricsEditor` 把要用的东西先从 `ref` 里读出来（repo、当前歌词、覆盖层的
> 目录、曲目、音乐目录），再去 push——push 完回来时 widget 可能已经不在了，
> 那之后只用局部变量；真正写盘在编辑页的 `onSave` 回调里（用户点「保存」才做）。
> 「当前歌词」是**等** `lyricsProvider` 出结果拿的：手机和不到 720 宽的窗口里播放页
> 不建歌词区，这份歌词是点「编辑歌词」时才去找的，所以从点击到页面出来可能要等
> 一下（在线歌词要去一次网络）。写法和原因见 §6.2「打开编辑器时先等「现在的
> 歌词」」。
> 任何一步没成（曲目刚被移出库、数据目录读不到）都只在播放页底部提示「没能打开
> 歌词编辑，稍后再试」，播放页不该因为歌词编辑报错。用例和没验的东西见 §6.2
> 「改歌词」。
> **落地注（2026-12-02，桌面壳按网易云的路数重排）**：宽屏（≥900）不再用
> `NavigationRail`，改成 `ui/shell/sidebar.dart` 的 `YxSidebar`（200 宽、通到窗口底，
> 右边一条分隔线）：顶部标志行（和顶栏等高）→「发现音乐」「本地音乐」→「我的音乐」
> 组（我喜欢的 / 最近播放 / 下载）→「歌单」组（标题行带「+」；「播放列表」是总览，
> 下面把每个歌单直接列出来，点了在右侧内容区显示详情）→ 扫描进度 → 钉底的
> 「设置」。条目 36 高、圆角 8：平时次级色，悬停浮一层 `fill`，选中文字和图标变
> 主色、底是主色 6%。右边自上而下：`ui/shell/top_bar.dart` 的 `YxTopBar`（56 高：
> 左边常驻的搜索框——药丸、36 高、搜本地曲库；右边主题三选一 + 设置）、内容、
> 播放栏。「专辑 / 艺术家 / 文件夹」从侧栏拿掉，收进「本地音乐」的页内标签（和
> 网易云一样：标题 + 曲目数在左，`歌曲 | 专辑 | 艺术家 | 文件夹` 四个标签在右，
> 选中主色加粗 + 3px 圆角短线），标签状态和窄屏「音乐库」Tab 的页内标签共用
> `_librarySub`（窄屏 2026-12-10 之前是 chips，之后是同一种标签，见下面落地注
> 「手机端重排第二批」）。「我喜欢的」「最近播放」页面自带头部（`TrackListHeader`，上面有
> 「播放全部」），壳不再给它们加标题。分区枚举和名字挪到了
> `ui/shell/section.dart`（`YxSection`、`kSectionTitles`，`app_shell.dart` re-export）；
> 名字改了两个：发现 →「发现音乐」、歌曲 →「本地音乐」。窄屏（<900）的底部当时
> 是四 Tab，2026-12-10 并成了三 Tab（「我的」页和迷你播放栏也同一天按网易云手机端
> 重排了，见下面落地注「手机端重排」）。
> **扫描进度在窄屏上的位置（2026-12-08 补）**：以前 `ScanProgressStrip` 只挂在侧边栏底部，
> 窄屏没有侧边栏，扫描时（第一次「添加音乐文件夹」就在手机上）界面上没有任何进度。
> 现在窄屏的 `Scaffold.body` 是 `SafeArea(Column[ScanProgressStrip, Expanded(内容区)])`
> （`app_shell.dart`；内容区 2026-12-10 起是内容区自己的 Navigator，根上画 `_mobileBody`，
> 见落地注「手机端重排第二批」）：同一条进度挂在内容区最上面，三个 Tab 都看得见，和宽屏一样不挑
> 分区；没在扫时它是 `SizedBox.shrink()`，不占地方。放在内容区顶上而不是「歌曲」页里面，
> 是因为扫描不只在歌曲页发生（监视文件夹、下载入库都会带起扫描）。用例：
> `app_shell_mobile_test.dart`「扫描时内容区顶部有进度条（窄屏没有侧边栏），换个 Tab
> 还在，扫完收起」（扫描状态用 `scanStatusProvider` 的替身；进度条里有一直在转的圈，
> 这几步不能 `pumpAndSettle`）。
> 搜索框：**宽屏在顶栏**（controller 在壳里，文字变了先切到本地音乐 > 歌曲、再防抖
> 300ms 写 `trackQueryProvider.search`）；歌曲页在宽屏不再画自己的搜索框（600–900
> 的中间档和窄屏还在页面里）。Ctrl+F（§7.5）宽屏一律聚焦顶栏的搜索框（自己的
> `topBarSearchFocusProvider`——一个 FocusNode 只能挂一个 TextField，不能和发现页
> 共用 `searchFocusProvider`），窄屏逻辑不变。
> 播放栏（`ui/playback/player_bar.dart`）：宽屏 `_WidePlayerBar` 三段式（尺寸见
> §7.3）；600–1100 的中间档是一行式（歌名主色、时间在进度条两侧）；<600 的
> MiniPlayer 不变（2026-12-10 起左边换成转动的唱片，见落地注「手机端重排」）。三档共用
> `_BarSurface`（卡片色 + 顶部分隔线）。宽屏左段多一个
> 红心（`FavoriteButton`），中段末尾的「词」开关桌面悬浮歌词（§7.8；没有原生端的平台上进全屏播放页）；音量图标可点（静音 /
> 取消回到 50%）。进度那一行钉在 28 高——Slider 自己想占 48，两行加起来会把 80 的
> 栏撑出去（没有主题的用例里 IconButton 也是 48）。
> 三段式从窗口宽 1100 起用（`widePlayerBarWidth`），不是 900：分档看的是窗口宽度，而
> 播放栏本身在桌面上比窗口窄 201（左侧导航 200 + 分隔线 1）；三段式的中段固定 400、
> 左右两段平分剩下的宽度，右段的倍速 / 音量 / 队列约 250 宽，窗口 1100 时每段刚好
> 250，再窄右段就向右溢出（2026-12-02 晚上查出来：窗口 1000 宽时溢出 4 像素，
> 900 宽时队列按钮被挤出边缘；原来从 900 起用是重排界面时留下的）。
> 用例跟着改的两处：`playlist_pages_test` 里「夜跑」现在两处（侧栏 + 列表页）、点
> `.last`；最近播放的行是 `TrackRow` 不是 `ListTile`。
>
> **落地注（2026-12-10，手机端重排）**：手机那套布局（窄屏 <900）照网易云手机端的
> 结构重排了两处，用户 2026-12-10 定的方向——**不改操作习惯**：入口还是那四个、点的
> 地方和推出来的二级页都没变。曲目行、各二级页当时都没动（底部 Tab 是同一天稍后
> 并成三个的，见下面「底部 Tab」；曲目行、列表头和二级页是同一天稍后按下面「手机端
> 重排第二批」改的）。
>
> - **「我的」页**（`ui/playlist/mine_page.dart` 的 `MinePage`）：原来是「标题 + 四个
>   落地列表行」；现在顶上是一张卡片，一行四个圆底图标入口（我喜欢的 / 最近播放 /
>   下载 / 设置：52 的圆 + 底下的名字，整列都能点），下面直接列歌单——「创建的歌单 (N)」
>   标题行（右边的「+」新建，对话框和桌面侧栏「歌单」组的那颗「+」共用
>   `createPlaylistFromUi`）+ 每个歌单一行。整页是一个 `CustomScrollView`，入口和歌单
>   一起滚；一个歌单都没有时标题行下面是一句「还没有歌单」（点它也是新建）。四个
>   入口点的二级页还是壳推路由（`AppShell._pushSection`，带 AppBar 和返回键），内容页
>   没改。壳里「我的」Tab 的内容换成 `Column[标题, Expanded(MinePage)]`
>   （`app_shell.dart` 的 `_minePage`）。
> - **歌单行**：`PlaylistsPage` 里原来的私有 `_PlaylistTile` 改成公开的 `PlaylistTile`
>   （还在 `ui/playlist/playlists_page.dart`），「播放列表」页和「我的」页共用。行首从
>   一个图标换成 46 的圆角封面（`PlaylistCover`，和详情页头部同一套拼图；一张封面都
>   没有时是渐变块 + 图标，仅本机的歌单图标换成小锁；有封面时小锁画在右下角，圆片
>   按封面大小缩、最小 18——`PlaylistLockBadge`），多了一行「N 首」；行高 60
>   （`PlaylistTile.tileExtent`，原来 56）。封面和首数查的是 `playlistItemsProvider(id)`，
>   就是详情页查的那一份（autoDispose），没另加核心方法：每行一次查询，歌单多到几十
>   上百个时值得换成一次批量查询，现在不做。行尾的 ⋯ 菜单（重命名 / 仅本机 / 删除）
>   不变。
> - **迷你播放栏**（`ui/playback/player_bar.dart` 的 `_CompactPlayerBar`，窗口宽 <600）：
>   左边那块方的封面换成一张 48 的唱片，封面嵌在唱片中间（直径的一半），跟着转。
>   唱片本体从播放页的 `VinylDeck` 里拆了出来（`ui/playback/vinyl_deck.dart` 的
>   `VinylDisc`；`VinylDeck` 现在是「`VinylDisc` + 唱针」，对外的用法没变），所以转动的
>   规矩和播放页是同一段代码：**有曲目资料、而且正在播放才转**；暂停停在当时的角度；
>   系统「减少动态效果」时不转；在线试听没有曲目资料，中间是音符、不转。唱片自己
>   带一层 `RepaintBoundary`（原来在 `VinylDeck` 里，挪进了 `VinylDisc`），转的时候
>   每帧重画的只是唱片这一层，播放栏 / 播放页的其余部分不跟着重画。顶上的细
>   进度条、歌名 / 歌手两行、▶ / 下一首 / 队列三个按钮、点栏进播放页都没变。
> - **底部 Tab**：`navigationBarTheme` 去掉了 Material 那颗「药丸」指示器（选中项只是
>   图标和字变主色），高度 60 → 56——网易云手机端的底栏就是这个样子。**Tab 从四个
>   并成三个**（发现 / 音乐库 / 我的，缺省落音乐库）：「我的」页现在直接列歌单，原来的
>   「播放列表」Tab 列的是同一批；先按四个做完了（少一个一按就到的地方会改变每天的
>   用法，没有擅自改），同一天用户同意并掉（§13.1）。并掉之后手机上的歌单只从「我的」
>   进：列表就是这一页，新建是标题行的「+」，重命名 / 仅本机 / 删除在歌单行的 ⋯ 里
>   （`PlaylistTile`，和桌面「播放列表」页是同一个）。「播放列表」总览页（带「新建歌单」
>   按钮的那个，`PlaylistsPage`）没有删，只剩桌面侧栏在用。壳里窄屏的 Tab 从 0/1/2/3
>   的整数换成了私有枚举 `_MobileTab`（`app_shell.dart`）：`_mobileBody` / `_hasSearch`
>   按枚举分支，少一个分支编译器就报，不用记序号；`_focusSearch` 落音乐库的那一处
>   跟着改。宽屏侧栏的「播放列表」入口没动。
> - **色值**：入口的圆底色是这里自定的三个（`theme.dart` 的 `YxEntryTints`：最近播放
>   橙、下载绿、设置蓝；「我喜欢的」用主色），深浅两套通用。只取网易云的结构和尺寸，
>   没有搬它的图标 / 插画 / 字体。
> - **用例**：`test/ui/app_shell_mobile_test.dart`（「我的」的四个入口进二级页、返回
>   回到「我的」；直接列歌单：名字 / 首数 / 封面、点进详情、标题行的「+」新建、行尾的
>   ⋯ 菜单出得来；320 宽四个入口和歌单行不溢出、底栏的主题令牌；底部只有三个 Tab、
>   哪个 Tab 都没有「播放列表」总览页）、`test/ui/shortcuts_test.dart` 里 Ctrl+F 的那条
>   （没有搜索框的 Tab 现在从「我的」起步）、`test/ui/player_bar_test.dart` 手机那一组
>   （左边是唱片；播放时转、暂停停在当时的角度、继续播放接着转；减少动态效果时不转）。
>   **唱片转着的时候 `pumpAndSettle` 等不到静止**（每帧都在排新帧）：这类用例只用
>   固定步长的 `pump`；已有的用例里没有「有曲目资料、正在播放、窗口窄于 600」这个组合，
>   所以不受影响。
> - **看过的**：360 宽、深浅两套各渲染成图看过（「我的」页、带唱片的迷你播放栏、
>   歌单详情；并成三格之后的底栏在音乐库 / 「我的」两页上又各看了一次）。
>   **没验的**：真机上的观感（入口圆底的颜色、46 的封面和
>   48 的唱片在大屏手机上偏不偏小）、系统大字体下入口的名字会不会被省略、唱片转动
>   在真机上顺不顺（和播放页的唱盘同一套画法）——handoff 待人工验收第 37 条。
> - **刻意没做**：网易云手机端顶上那条全局搜索、「收藏的歌单」这类音匣没有的内容、
>   自选歌单封面（§13.1 已有默认值）。
>
> **落地注（2026-12-10，手机端重排第二批：曲目行、列表头、音乐库、二级页）**：接着
> 上一条，把手机上剩下的几块也按网易云手机端的结构重排了（用户 2026-12-10 定的
> 方向「手机布局按网易云手机端重排，前提是不改操作习惯」）。两个提交：`1961251`
> （曲目行和列表头，§7.3 的落地注「窄屏的曲目行 / 窄屏的列表头」）和 `146c8f9`
> （壳：音乐库页和二级页，这一条）。操作习惯没变：手指点一下还是直接播放，入口
> 还是那四个，返回键还在左上角。色值一个都没取（网易云手机端的色值没有可核对的
> 来源），只取了结构和尺寸。
>
> - **「音乐库」Tab**（`app_shell.dart`）：原来是「标题 + 一排 chips」，现在是标题行
>   （「音乐库」+ 灰色的「N 首」，和桌面「本地音乐」那一行是同一份信息，数目来自
>   `libraryStatsProvider`）+ 一排页内标签（歌曲 / 专辑 / 艺术家，用的是桌面那颗
>   `_LocalTab`，只是矮一点：`_mobileTabHeight` 44，桌面是顶栏的 56）。文件夹是桌面
>   的浏览方式，不进（和 chips 的时候一样）。标签状态还是 `_librarySub`，宽窄共用。
> - **二级页只盖住内容区**：窄屏壳的内容区现在是自己的一层 `Navigator`
>   （`_mobileNavKey`），根那一页画 `_mobileBody()`（三个 Tab 的内容）；从内容页
>   `Navigator.of(context).push` 进去的二级页（歌单 / 专辑 / 艺术家详情、发现页里的
>   各页）和壳自己推的「我的」四个入口（`_pushSection`，走 `_mobileNavKey`——壳的
>   context 在这层 Navigator 外面）都只盖住内容区。**迷你播放栏留在底下**（点它进
>   播放页照旧，播放页开在整窗那层），**底部 Tab 让位**：二级页开着时不画底栏，多出
>   的 56 给列表——和没有嵌套 Navigator 之前（二级页盖满整窗）看到的一样，不算改
>   习惯；要留底栏的话改 `bottomNavigationBar` 里那个 `ValueListenableBuilder` 的
>   一个条件就行（§13.1）。
> - **系统返回**：`NavigatorPopHandler` 包着这层 Navigator，内容区上压着二级页时
>   系统返回先退它。Android 上壳还有一条「在根上按返回 = 退到后台」的 `PopScope`
>   （§18.7），两条挂在同一个根路由上、系统返回时都会被调到、先后不定：那条现在
>   按「内容区压着几页」判断（`_mobileNav.stacked == 0` 才退到后台）。
>   `NavigatorPopHandler` 调的 `maybePop` 是异步的（先 `await` 一下才真的 pop），两条
>   回调都跑完之后二级页才退、层数才减，所以同一次返回里不会「退了二级页又退到
>   后台」。
> - **数层数**（`_MobileNavObserver`，文件末尾）：推一页 +1（根那一页不算）、退 / 移除
>   −1、换页（`pushReplacement`，歌单「仅本机」切换时用）不变；同时把同样的数加进
>   全局的 `routeDepthProvider`（`ui/shell/window_frame.dart`）——Windows 上把窗口拖到
>   900 以下时，自绘标题栏那一条靠这个数让出来给二级页的返回键点（`CaptionStripGuard`），
>   整窗那层的 `RouteDepthObserver` 和这个各管各的层数、加在同一个数上。窗口从窄拖到宽
>   时这层 Navigator 被整个拆掉，框架不会逐页通知观察者：壳在 `dispose` 里退掉剩下
>   的层数，拖宽的那一帧在 `build` 里记下、下一帧退（build 里不能改 provider）。
> - **两个坑**（都写成了用例）：① 给这层 Navigator 里的页面去掉底部留白 / 键盘高度时，
>   `MediaQuery.removePadding` / `removeViewInsets` 的 `context` 必须取 `SafeArea`
>   **里面**的（套一层 `Builder`）——拿壳自己的 context 取到的是让出状态栏之前的那份，
>   二级页的 AppBar 会把状态栏留白再让一遍，标题底下多出一条空白（用例里要给
>   `tester.view.padding = FakeViewPadding(top: 24)` 才看得出来）；② `showMenu` 把菜单开在
>   离 context **最近**的 Navigator 上（它的 `useRootNavigator` 缺省是 false），位置要按
>   那一层 overlay 的 RenderBox 的全局位置算——以前按「整窗、从 (0,0) 开始」算，
>   二级页里的右键菜单会往下偏一截（`track_cells.dart` 的 `showTrackContextMenu`）。
>   盖住整窗的那几样不受影响：对话框（`showDialog` 缺省就开在根 Navigator 上）、
>   播放页和播放队列面板（都是从播放栏的 context 打开的，播放栏在这层 Navigator
>   外面）。以后在二级页里新加 `showModalBottomSheet` / `showMenu` 要记得：它们
>   **缺省开在最近的那层**，只盖住内容区，迷你播放栏还会露在遮罩外面——要盖住
>   整窗得显式要根 Navigator。
> - **用例**（`test/ui/app_shell_mobile_test.dart`）：音乐库的标题行和页内标签；二级页
>   开着时迷你播放栏还在、底栏不画、二级页不压到播放栏、`routeDepthProvider` 是 1，
>   返回后都回来；系统返回（`tester.binding.handlePopRoute()`）先退二级页、到根再按
>   不做事；窗口 360 → 1280 → 360 时层数退回 0、内容区只剩根那一页；带状态栏留白时
>   二级页的 AppBar 高 56、右键菜单开在鼠标处。
> - **看过的**：360 / 320 宽、深浅两套渲染成图看过（歌曲、专辑网格、专辑 / 艺术家详情、
>   歌单详情、我喜欢的、最近播放、「我的」），二级页是「返回箭头 + 页头 + 紧凑行 +
>   迷你播放栏」、没有底栏。**没验的**：真机上的观感和 Android 的系统返回键
>   （`Platform.isAndroid` 在开发机和 CI 上都是 false，那条「压着二级页时不退到后台」
>   只对着框架源码推过、没有用例能跑到），iOS 的边缘右滑返回——handoff「待人工验收」。
> - **刻意没做**：平板 / 折叠屏横屏（900 以上走桌面那套）、二级页的进入动画换成
>   网易云那种（用的是 Material 缺省的）、在二级页上滑动切换底部 Tab。
>
> **落地注（2026-12-04，桌面歌单详情内嵌）**：`AppShell` 用歌单 ID 记录当前选中项，`YxSidebar` 和 `PlaylistsPage` 的总览行共用打开回调。详情填满顶栏与底部播放栏之间的内容区，打开歌单时隐藏总览的「播放列表」标题和「新建歌单」按钮。选中的歌单在侧栏高亮，点详情返回按钮或侧栏「播放列表」回总览，恢复总览标题与按钮。`PlaylistDetailPage` 沿用曲目表、拖拽排序、移除和随身携带，窄屏继续通过原有二级路由打开。`playlist_pages_test.dart` 覆盖两个桌面入口、详情的上下边界、移除曲目和返回总览。
> `YxSidebar` 用列表图标和 `bodyLarge` 区分「播放列表」总览，自建歌单使用带音符的列表图标和 `bodyMedium`，选中时沿用侧栏高亮。两个入口的图标和字号差异由 `playlist_pages_test.dart` 验证。
>
> **自绘标题栏（2026-12-02，Windows，缺省开）**
>
> **最小化恢复加固（2026-12-03）**：`window_frame.cpp` 将自绘按钮的最小化投递为标准 `WM_SYSCOMMAND/SC_MINIMIZE`，等平台通道返回后再处理窗口转换。`win32_window.cpp` 收到最小化或空客户区时保留 Flutter 子窗口的最后有效尺寸，恢复时继续按客户区布局。窗口验收脚本新增恢复后的消息响应超时检查。
>
> 用户实机确认关掉再打开「自绘标题栏」后界面恢复正常。自绘窗口收到从最小化恢复的 `WM_SIZE` 时，投递一次 `WM_APP + 5`，在系统恢复消息结束后执行和切换标题栏设置相同的 `SWP_FRAMECHANGED`。恢复检查使用 `SC_RESTORE`，并检查外层及 Flutter 子窗响应、客户区是否覆盖整个自绘窗口。
> 自绘及系统标题栏的窗口脚本均通过。用户已用新版实机复测，确认最小化再恢复可以正常操作。

> **唱盘播放页（2026-12-03）**：点底部播放栏的封面或歌名展开，点左上角向下按钮或 Esc 收起。宽屏的唱盘与歌词并排，进度和控制固定在底部；窄屏点唱片可切换歌词。 `ui/playback/vinyl_deck.dart` 原生绘制唱片纹理和唱针，使用 320 档曲目封面（含同专辑回退）。播放时唱片转动并落针，暂停保持角度且收针；系统减少动态效果时停止旋转。歌词继续使用现有同步、高亮和拖动逻辑。
> 唱盘页为独立的自绘标题栏登记区。用鼠标拖标题或旁边空白可移动整个窗口；收起、倍速、桌面歌词及窗口按钮登记为可点击区域。切到菜单或对话框时，顶栏恢复为全可点，关掉后恢复唱盘页拖动。相关规则在 `window_frame.dart`，覆盖了导航和弹出菜单的切换测试。
> `ui/playback/player_bar.dart` 的 `openPlayerPage` 统一为唱盘页做竖向过渡。点底栏入口时用 280 ms 从窗口底部滑入，收起按钮和 Esc 共用 220 ms 的向下退场。开启系统的减少动态效果时直接切换页面。沿用唱盘页路由名以保留自绘顶栏拖动和菜单切换，页面过渡由点击触发，未加入手势拉动。
> 唱盘页底部把喜欢、下载和播放队列放在同一组，窄屏宽度不足时整组换到播放键下方。红心复用 `FavoriteButton`，与「我喜欢的」同步。远程曲目可点下载，`features/downloads/library_track_download.dart` 用已有离线缓存或经存储源授权流式读取，保存原文件到启动时生效的下载目录。同名时加编号，文件完整后才落到最终文件名。Android 的仅 Wi-Fi 设置限制远程传输。本机曲目显示「已在本机」。下载期间按钮显示进度状态，结果通过提示显示。曲库文件保存直接写入目录，未接入在线曲源的下载队列或断点续传。**存下来的文件记在 Dart 侧的账本里**（`features/downloads/saved_downloads.dart`，2026-12-04）：下载页有「已保存的曲目」一节，可整节或逐首导出、连文件删除；Android 上下载成功的提示带「导出」动作，直接进系统音乐目录。细节和「为什么不进核心 `downloads` 表」见 §7.2 下载页落地注。
>
> 开关 `desktop.customTitleBar`（§8.2，缺省 true）：设置页「桌面」卡的「自绘标题栏」
> 可以关，关掉回到系统标题栏。只在 Windows 上有原生端；别的平台上
> `setWindowFrame` 回 false，界面照常。
>
> - **原生一半** `windows/runner/window_frame.{h,cpp}`（`WindowFrame`，纯 ASCII）。
>   窗口样式不动，还是 `WS_OVERLAPPEDWINDOW`——阴影、贴边分屏、`Alt+Space`、任务栏
>   缩略图都还是 Windows 自己的；只接管两条消息：
>   · `WM_NCCALCSIZE`：返回 0，客户区铺满整个窗口。最大化时把客户区钉到显示器的
>     工作区（最大化窗口本来比工作区大一圈边框）；贴边 / 部分出屏时把出屏的边裁掉。
>   · `WM_NCHITTEST`：四条边和四个角返回缩放码（左右下 6px、上 4px，逻辑像素；
>     最大化时不给）；顶栏那一条（Dart 报上来的高度）返回 `HTCAPTION`——拖动、
>     双击最大化、右键系统菜单都由 Windows 做，不用自己写；Dart 登记过「留给自己点」
>     的地方（搜索框、主题 / 设置、窗口按钮）返回 `HTCLIENT`，点击照常进 Flutter。
>   `CS_DBLCLKS` 是为双击最大化加进窗口类风格的（`win32_window.cpp`）。
>   `FlutterWindow::OnCreate` 里建 `WindowFrame`（先于 Flutter 视图），
>   `MessageHandler` 的最前面把消息交给它；`WM_SIZE` 跟踪最大化状态，变了就经
>   `DesktopHost::NotifyWindowMaximized` 发 `windowMaximized(bool)` 给 Dart，中间那个
>   按钮据此在「最大化 / 还原」之间换图标。
> - **Flutter 视图要让路**（2026-12-02 用户实测「顶栏拖不动」之后补的）：视图是一个
>   盖满客户区的子窗口，鼠标点下去时 Windows 先问的是它。它默认答「这是我的客户区」，
>   点击就直接进了 Flutter，最外层窗口的 `WM_NCHITTEST` 根本没被问到——所以光有上面
>   两条消息时，拖动、四边缩放、双击最大化、右键系统菜单全都失灵。`WindowFrame::AttachView`
>   用 `SetWindowSubclass` 挂到视图上：在视图的 `WM_NCHITTEST` 里，凡是最外层窗口会答
>   「非客户区」的位置（顶栏空白处、四条边、四个角）一律改答 `HTTRANSPARENT`，Windows
>   就转去问最外层窗口（和无通知样式的静态控件把点击让给父窗口是同一个机制）；
>   搜索框、按钮这些登记过的位置照常答 `HTCLIENT`，点击照常进 Flutter。视图按父窗口
>   客户区定位，摆位不用管。
> - **上面盖着别的页面时，整条顶栏让出来**（2026-12-02 用户实测「播放页的返回按钮点不动」
>   之后补的）：播放页、专辑 / 歌单详情是整页盖在壳上面的路由，它们自己的顶栏
>   （返回按钮、标题、右上角的按钮）正好落在「拖动窗口」的那一条里；壳的顶栏
>   登记过自己的可点区域，这些页面却不知道有这回事，点它们的按钮会被当成拖窗口。
>   现在 `ui/app.dart` 的 `MaterialApp`（2026-12-14 之前在 `main.dart`）挂了 `RouteDepthObserver`（数根导航器上压了
>   几层路由，写进 `routeDepthProvider`），`builder` 里的 `CaptionStripGuard` 在
>   多于一层的期间把整条顶栏登记成可点区域（两个类都在 `ui/shell/window_frame.dart`；
>   区域登记处挪成了全 App 共用的 `captionRegionsProvider`）。代价：在盖着的页面上
>   拖不动窗口，退回首页就恢复。**以后再往顶栏那一条里放东西，记得走这套**：
>   壳自己的控件包 `ExcludeFromCaption`，整页路由自动由这一条兜住。
> - **原生默认是关的**：窗口带着系统标题栏出生，Dart 启动时按设置调
>   `setWindowFrame(true)` 才切过去（内部 `SetWindowPos(SWP_FRAMECHANGED)` 让 Windows
>   重发一次 `WM_NCCALCSIZE`）。这样 Dart 起不来的时候窗口仍有正常的标题栏。
> - **Dart 一半** `lib/ui/shell/window_frame.dart`：`windowFrameProvider`（此刻是否
>   生效；初值直接取设置，所以开着的时候三个窗口按钮从第一帧就在，启动后顶栏
>   不会跳）、`windowMaximizedProvider`、`CaptionRegions` / `ExcludeFromCaption`
>   （帧后量自己的位置报给原生，合计没变不重发）、`WindowButtons`（每个 46 宽，
>   自画的细线图标；「关闭」悬停是 Windows 标题栏的红 `#E81123`）、
>   `syncWindowFrame`（壳启动和设置页的开关共用）。`shell/top_bar.dart` 把搜索框、
>   右侧图标组、窗口按钮各包一层 `ExcludeFromCaption`；`app_shell.dart` 负责建
>   `CaptionRegions`、订阅 `windowMaximized`。
> - **通道 `yinxia/desktop` 新增**（§7.6 落地注那张表的后继）：
>   `setWindowFrame {enabled} → bool`（原生支不支持）、
>   `setCaptionRegions {height, exclusions: [[l, t, r, b], …]}`（逻辑像素，相对 Flutter
>   视图左上角；原生按窗口当前 DPI 现算，换 DPI 的显示器不用重报）、
>   `minimizeWindow`、`toggleMaximizeWindow`、`closeWindow`（发 `WM_CLOSE`，和系统
>   的 × 同一条路——「关窗缩到托盘」照样生效）；反向 `windowMaximized bool`。
> - **用例**：`test/ui/window_frame_test.dart`（按钮各调各的原生方法、最大化后换
>   「还原」、区域登记的去重 / 撤回、通道格式、配置键）。
> - **真窗口验收**：`app/tool/window_frame_check.ps1`——起一个用独立配置目录的自己
>   的实例，只用窗口消息和 `SetWindowPos` / `ShowWindow` 跟这个窗口打交道，不模拟
>   鼠标键盘；查去边框、拖动区 / 可点区、缩放边、鼠标路由（Flutter 视图在顶栏空白处和
>   缩放边上答 HTTRANSPARENT、在搜索框上答 HTCLIENT）、改尺寸 / 最大化 / 最小化 / 关闭、
>   以及引擎的无障碍树有没有建坏（§15.8）。`-TitleBar on|off` 两种都跑，2026-12-02
>   都是 `failures=0`。它会在桌面上弹一个十几秒的窗口，跑之前确认没有别的
>   `yinxia.exe`（有的话新实例会让它出来然后自己退出，脚本报 no-window）。
> - **已知限制**：上面盖着别的页面时（见「上面盖着别的页面时，整条顶栏让出来」），那一页的顶栏
>   拖不动窗口。
> - **刻意没做**：窗口位置 / 大小的记忆（系统标题栏方案下也没有）；高 DPI 只做了
>   「按窗口当前 DPI 现算」，没在真的高 DPI 屏幕上看过；用鼠标把窗口拖出一部分
>   到屏幕外时客户区不跟着平移（和普通窗口一样，出去的就是看不见；只有最大化 /
>   贴边时才裁到工作区）。
> - **待用户验收的交互**（不能替用户点）：拖动顶栏空白处、双击最大化 / 还原、右键
>   系统菜单、贴边分屏、`Alt+Space`、三个窗口按钮的悬停效果、高 DPI 屏幕。
> - 做这个功能时顺带查出一个**和它无关、v0.1.0 就有的闪退**（有读屏 / 自动化类
>   程序查询窗口的机器上，启动后改窗口大小就崩），根因和修法见 §15.8。

### 7.2 页面清单

| 页面 | 内容 |
|---|---|
| 发现 | 曲源搜索、风格标签、结果列表（许可标识）、试听/下载按钮 |
| 歌曲 | 表格式：序号/标题/艺术家/专辑/时长/格式/收藏；排序、多选、右键 |
| 专辑 | 封面网格（160–220px 自适应），悬停浮起 + 播放按钮 |
| 专辑详情 | 大头图 + 曲目表 + 下载/转码/加入歌单 |
| 艺术家 | 艺术家列表 → 详情（全部专辑与歌曲） |
| 文件夹 | 按 root 的目录树浏览（桌面端） |
| 我喜欢的 | 收藏列表 |
| 最近播放 | `play_history` 倒序 |
| 播放列表 | 自建列表、拖拽排序、批量移除 |
| 下载 | 队列、进度、速度、失败原因、存储占用、按专辑删除 |
| 设置 | 音乐目录、曲源、音质档位、转码参数、主题、同步、日志导出、关于 |

> **落地注（2026-11-30，M5 收尾 + M7 首块）**：设置页已落的是——音乐目录
> （M2）、在线曲源（Jamendo clientId）、音质档位（§8.2
> `download.qualityTier`）、转码（ffmpeg 位置，§8.2 `transcode.ffmpeg`）、
> 启动扫描（`scanOnStart`）、日志导出（M7：`features/settings/diagnostics.dart`
> 把 logs\ 轮转日志 + crash\ 崩溃记录拷到用户选的目录）、曲库统计、关于；
> 主题（亮色 P1）/同步（M8）未做。
> 下载页最后两项（存储占用、按专辑删除）也已落（2026-11-30，M7 收尾）：
> `features/downloads/album_groups.dart` 按原始 `(artist, album)` 分组，
> 组头显示「专辑 · 艺术家 · N 首 · 占用」——占用是 **stat 出来的盘上真数**
> （标签写回让成品比 `bytesDone` 大一截，加总下载字节数会虚低；文件不在
> 了算 0；`.part` 不计，路径只有核心拼得出且是瞬态）；组头尾上的「删除
> 整个专辑（连文件）」走 `download.removeAlbum`（§6.5 落地注），确认框把
> 记录数/文件数/腾出的空间说全，SnackBar 按核心返回的实账报数。
> 组头另有「导出」按钮（FR-3.8，2026-11-30；组里有已完成的才显示），
> 逻辑在 `features/downloads/album_export.dart`：**复制不是移动**，只拷
> `done` 的任务，逐首拷、一首失败不影响其他，SnackBar 报「导出 N / 已在
> M / 失败 K（首条原因）」。桌面弹目录选择器，拷到
> `<所选目录>/<艺术家>/<专辑>/`（名字经 `safePathSegment` 去掉 `<>:"/\|?*`
> 和尾部点/空格，空名兜底「未知艺术家 / 未知专辑」），许可 sidecar
> `<文件名>.license.json` 跟着走；目标已有同名同大小的算已存在跳过，否则
> 先拷到 `.part` 再改名（拷一半的坏文件大小对不上，下次会被覆盖）。
> Android 经 MediaStore 进公共 `Music/Yinxia/<艺术家>/<专辑>/`，见 §18.12。
>
> **落地注（2026-12-04，唱盘页下载的文件进下载页）**：唱盘页「下载」（§7.1）
> 落到下载目录的文件以前只有一条「已下载」提示——没有任务记录，下载页看不见，
> Android 上下载目录又是私有的（§18.8），用户在文件管理器里也找不到。现在：
> - **账本**：`features/downloads/saved_downloads.dart` 的 `SavedDownloadStore`
>   维护 `<数据目录>/saved-downloads.json`（`{"items":[{trackId, rootId, title,
>   artist, album, path, bytes, savedAt}]}`，同一曲目只留一笔）。`LibraryTrackDownload`
>   在 `_publish` 之后记一笔；账上已有且文件还在就直接返回那个文件（不重复传输、
>   不落 `(2)` 副本）。账本放数据目录而不是下载目录：下载目录可能是 NAS 同步的
>   曲库根，换下载目录时账本不能跟着丢。文件不存在或写坏按空账本起步，下一次
>   写入把它修好。IO 是同步的（`AppConfig.save` 同款：写 `.tmp` 再改名），理由同
>   §15.7 陷阱 4——`testWidgets` 的 FakeAsync 里真异步文件 IO 永远等不到。
> - **下载页**：`savedDownloadsProvider`（autoDispose）读账本，列表顶部多一节
>   「已保存的曲目」（副标题「唱盘页下载 · N 首 · 占用」）。节头「导出」是整节，
>   每行有「导出」和「删除文件和记录」（确认框区分「文件已不在，只移除这条记录」
>   和「将删除已下载的文件（约 N）」）。文件不在了的行标「文件不在了」，仍可销账。
>   没有任务但有已保存曲目时不显示空状态。写账 / 销账后调用方自己
>   `ref.invalidate(savedDownloadsProvider)`（和核心那几个不发事件的 FFI 一样）。
> - **导出**：`exportSavedDownloads` 和 `exportAlbum` 共用 `_exportFiles`——同样的
>   `艺术家/专辑/` 分目录、同名同大小跳过、失败不影响其他；Android 走的也是 §18.12
>   的 MediaStore 通道，没有另起一套。三处「导出」（专辑组、这一节、唱盘页）的提示
>   统一在 `ui/common/export_snackbar.dart` 的 `exportWithSnackBars`：拿目标 →
>   「正在导出…」→ 按账报结果。它用 `clearSnackBars()` 而不是 `hideCurrentSnackBar()`
>   清场——SnackBar 是排队的，上一条报账还挂着时 hide 掉的是它，新提示得等它超时。
> - **唱盘页**：Android 上下载成功的提示带「导出」动作（桌面保持显示完整路径）。
> - **刻意没做**：不往核心 `downloads` 表里补「完成」记录。那张表的任务带 URL /
>   断点续传 / 标签写回的状态机，核心没下载过的记录会被 `resume`、`removeAlbum`
>   当成自己的任务处理；Dart 侧账本 + 同一条导出链路已经够用。也不在下载时自动
>   导出到公共 Music（那是用户的显式动作，重复导出会堆副本）。
> - **待真机验收**（开发机不能模拟点击，§15.7）：唱盘页下载远程曲目后提示里的
>   「导出」能把文件放进 `Music/Yinxia/` 且系统「文件」里看得到；重复导出不出
>   `(1)` 副本；仅 Wi-Fi 开着时用移动网络下载被拦；失败后重试成功只留一个文件；
>   下载页删除后文件和记录都没了。
>
> **落地注（2026-12-02，曲目列表统一 + 卡片重排）**：凡是「一列歌」都走
> `ui/common/track_table.dart`：`TrackTableHeader`（40 高；歌曲页的可排序、带
> 「格式」列，最近播放带「上次播放」列，行尾按钮区占位）+ `TrackRow`（56 高：
> 序号 / 小封面 + 标题（可带一行小字）/ 艺术家 / 专辑 / 时长 / 末尾一格 / 行尾按钮
> 各 40）。歌曲页多「格式」列和红心 + ⋯；我喜欢的同款（红心即取消收藏）；最近
> 播放末尾是上次播放时间、没有行尾按钮；歌单详情是拖拽手柄 + ✕
> （`ReorderableListView.builder` 的 `itemExtent` = `trackRowExtent`）；专辑 / 艺术家
> 详情没有行尾按钮（操作在 AppBar 上，特征曲的艺术家放标题下的小字）。窄屏
> 原先歌曲页自己还有一套两行式 `ListTile`，2026-12-04 起也统一成紧凑行（下一条
> 落地注）。`FavoriteButton` / `TrackRowMenu` /
> `PlayingBars` 在 `ui/common/track_cells.dart`，小封面是
> `ui/common/track_cover.dart` 的 `TrackCover`。`TrackListHeader`（160px 的渐变块 +
> 图标当封面、标题、一行小字、一排操作）+ `PlayAllButton`（渐变红药丸）给了
> 「我喜欢的」「最近播放」和歌单详情一个和网易云歌单头一样的大头部（2026-12-09 起
> 歌单和「我喜欢的」的封面换成头几首封面的拼图，见下面落地注「歌单封面」）。专辑网格不套
> 卡片底了：封面圆角 10 带阴影，下面专辑名（14 / 500）和「艺术家 · N 首」，鼠标移
> 上去右下角浮出主色的播放按钮。发现页的风格标签是描边药丸（选中主色）。手机那套
> 布局当时没改结构，只跟着换了色（2026-12-10 起「我的」页、迷你播放栏、曲目行、
> 各列表页的页头按网易云手机端重排了，见 §7.1 落地注「手机端重排」「手机端重排
> 第二批」和下面落地注「窄屏的曲目行」「窄屏的列表头」）。

> **落地注（2026-12-04，手机宽度下的紧凑行）**：`TrackRow` 原来只有多列布局，在
> 360 逻辑宽的安卓上每列只剩几十像素、行尾按钮溢出 1.7px。现在共用曲目行自己在
> 手机宽度下换紧凑布局，规则都在 `ui/common/track_table.dart`（**紧凑行长什么样
> 2026-12-10 又改过一次**，见下面落地注「窄屏的曲目行」；分档、表头、歌单详情
> 那几条不变）：
>
> - 分档按**窗口宽度**算（`MediaQuery.size.width < trackTableMinWidth`，720；和壳的
>   `<900` 手机分档、歌曲页的排序菜单同一把尺），不看行自己的宽度——用到这一行的
>   六个页面都是整页宽，各处分档一致比局部自适应重要。
> - 紧凑行（仍是 56 高）：44px 小封面 + 标题 / 一行小字 + 行尾按钮各 40 宽。小字把
>   多列布局里分开的信息并成一句 `来源 · [subtitle] · 艺术家 · 时长 · [tailText]`
>   （空项跳过）；专辑名不进来（多数时候比艺术家还长）。序号、艺术家 / 专辑两列、
>   时长格都不单独占位。`TrackRow` 的 `tail`（Widget）换成了 `tailText`（String）
>   + `tailWidth`：多列布局里是末尾一格，紧凑行里并进小字——歌曲页给「格式」、最近
>   播放给「上次播放」。歌曲页自己的 `_TrackTile` 删了。
> - `TrackTableHeader` 窄窗口直接 `SizedBox.shrink()`（widget 还在，大小为零），各页
>   不用自己判断；歌曲页原来自己判的 `if (!narrow)` 还留着，它要同时切排序菜单。
> - `TrackListHeader` 的一排操作窄窗口用 `Wrap`：「播放全部」+「清空最近播放」在 320
>   宽挤不进一行，之前溢出 11px。
> - 歌单详情：显式拖拽手柄的监听器撑满行尾那一格（40×50），原来只有 18px 的图标本身
>   可点，手机上点不中；`ReorderableListView.buildDefaultDragHandles` 关掉、整行的
>   `ReorderableDelayedDragStartListener` 自己包——框架在桌面分支会往每行行尾叠一个
>   24px 的拖拽图标，正好盖住 ✕ 的右半（点那里变成拖拽而不是移除）。
> - 刻意没做：系统大字体（`textScaleFactor` 大时标题 + 小字两行会超过 50px 的行内
>   高度，老的两行式一样，要先在真机上看症状再定是按比例放大行高还是小字省略）、
>   深浅主题下的真机观感、系统导航手势区——都在 handoff 的待真机验收里。
> - 用例：`test/ui/track_table_test.dart`（360 / 320 / 1280 三档的行和表头，不碰核心）；
>   `test/ui/app_shell_mobile_test.dart` 后半组（360 宽走真实导航：歌单详情的移除 +
>   按住手柄拖拽排序、我喜欢的 / 最近播放、专辑详情；320 宽最近播放头部换行）；
>   `test/ui/playlist_pages_test.dart` 里切到 Windows 平台的那条看 ✕ 没被盖。

> **落地注（2026-12-10，窄屏的曲目行）**：紧凑行换成网易云手机端曲目行的结构
> （`1961251`，`ui/common/track_table.dart` 的 `TrackRow`，窗口宽 <720 时生效）。原来是
> 「44px 小封面 + 标题 / 一行小字」，现在是：
>
> - 左边 40 的序号格（`_compactIndexWidth`）：序号，正在播的那行换成小音柱；**不缩略
>   封面**。
> - 右边两行：第一行标题（14，在播时主色），远程音乐源上的曲子**标题后面挂来源标签**
>   （`_SourceTag`：细边框的小字，「Google Drive」「百度网盘」，缓存过的再加一个
>   「已缓存」）；第二行「艺术家 - 专辑」（13，次级色），时长和 `tailText`（歌曲页的
>   「格式」、最近播放的「播放时间」）用「·」连起来靠右贴在这一行行尾。本机的曲目
>   不挂标签——手机上的库多数全是本机的，每行一个「本机」是噪音（宽布局标题下的
>   小字照旧写「本机」）。
> - 同一页里有一半是多余的时候可以关：专辑详情的行不写专辑名（`compactAlbum: false`）、
>   艺术家详情不写艺术家（`compactArtist: false`）；给了 `subtitle` 就整行换成它。
>   没有艺术家也没有专辑的曲子第二行是空的（行高不变）。
> - 行尾按钮照旧各 40 宽；行高还是 56，`itemExtent` 不用改。鼠标的点法（单击选中 /
>   双击播放 / 右键菜单）在紧凑行上一样。
> - 来源、在不在远程音乐源上、有没有缓存这三个值抽成了 `trackSource`
>   （`ui/common/track_cells.dart`；`trackSourceCaption` / `trackLocation` 都建在它上面），
>   宽布局的小字和窄屏的标签共用一份算法。
> - 刻意没做：每行右侧网易云手机端那种「视频 / SQ」小角标（音匣没有对应的音质
>   分级）、行内滑动出操作、多选勾选框。
> - 用例：`test/ui/track_table_test.dart` 头两条（360 / 320 宽的结构和不溢出）、
>   `test/ui/app_shell_mobile_test.dart` 里 360 宽走真实导航的几个页面。

> **落地注（2026-12-10，窄屏的列表头）**：`TrackListHeader`（歌单详情、「我喜欢的」、
> 「最近播放」，以及这一批开始使用它的专辑 / 艺术家详情）在窗口宽 <720 时改成横排，
> 之前是「160 的封面居中、名字和操作竖着排在下面」，头部要占掉半屏：
>
> - 封面缩到 108（`TrackListHeader.narrowCoverSize`）贴在左边（封面按 160 画，整张用
>   `FittedBox` 等比缩），右边是名字（最多两行）和那行小字；操作（「播放全部」等）
>   排在下面另起的一行（`Wrap`）。宽屏的布局没变。
> - 新增 `coverRadius`：封面圆角，宽窄共用，缺省 `YxRadii.cover`；艺术家详情给圆形
>   （头像）。
> - **专辑 / 艺术家详情**（`ui/library/album_detail_page.dart`、`artist_detail_page.dart`）
>   现在也用这个页头：封面（艺术家是 `_Avatar` 圆头像）+ 名字 + 「艺术家 · N 首 · 共多久」
>   + **「播放全部」**（宽窄都有；以前这两个页面没有这个按钮，要播整张得点第一行）。
>   点了是把这一页的曲目按页面顺序入队、从第一首开始（和歌单详情同一个做法）。
> - **AppBar 不重复写名字**：窄屏下这些二级页自己有页头，AppBar 只留返回键和右上的
>   操作（`title: null`）；歌单详情、「我喜欢的」「最近播放」同理（「我的」的四个入口
>   由壳推路由，`_pushSection` 按分区决定写不写标题）。宽屏下专辑 / 艺术家详情还是
>   内嵌页，顶栏照旧写名字。没有曲目的歌单（页头不画名字）AppBar 仍写歌单名。
> - 用例：`test/ui/app_shell_mobile_test.dart`（360 宽的歌单 / 我喜欢的 / 最近播放 /
>   专辑 / 艺术家页，1280 宽两个详情页的「播放全部」和 AppBar 标题）、
>   `test/ui/track_table_test.dart`（紧凑行的表头不画）。看过的 / 没验的同 §7.1 落地注
>   「手机端重排第二批」。

> **落地注（2026-12-09，歌单封面）**：`TrackListHeader` 原来一律画「渐变块 + 图标」
> 当封面。网易云的歌单头是真实封面（新歌单的封面取自头几首歌的专辑封面，拼成
> 一张）；现在歌单详情和「我喜欢的」也是这样，「最近播放」不变。都在
> `ui/common/playlist_cover.dart`：
>
> - **取哪几张**：按歌单顺序看开头 16 首（`kCollageScanLimit`），去掉没有封面的
>   （`cover.get` 给 null 的），同一张封面只取一次，最多 4 张（`pickCollageCovers`）。
>   「同一张」按 160 档缩略图的文件路径判断（封面按内容算 id，同一张专辑借到的
>   是同一个文件）。去重是为了整张歌单都来自同一张专辑时不画出四格一样的图。
>   「我喜欢的」的顺序是最近收藏的在前，所以拼的是最近收藏的几首。
> - **怎么排**（`collageLayout`）：1 张铺满；2 张左右各半；3 张左边一张高的 +
>   右边上下两张；4 张四宫格；格子之间不留缝。一张都没有（空歌单、里面的歌都
>   没有封面）时还是渐变块 + 图标。
> - **怎么画**（`CoverCollage`）：每一格是一张 `Image.file`，直接读封面缓存里
>   160 档的缩略图文件（和列表里的小封面同一批文件），**不生成合成图、不往数据
>   目录里写东西**。歌单一改、封面缓存一变，界面下一帧就跟着变，没有「缓存的
>   合成图什么时候失效」的问题。头几首的封面路径还没查完之前先画占位，免得拼图
>   先出两格、再跳成四格。
> - **取封面路径**：`PlaylistCover` 逐首 `ref.watch(trackCoverPathProvider(id))`
>   （和 `TrackCover` 同一个 provider，列表里的行查过的直接复用），一次最多 16 次
>   库查询。没有做成「按歌单取一组路径」的 provider：family 的参数要能按值比较，
>   传一个 List 进去、每次重建都是新实例，会反复重查。
> - **仅本机的歌单**（§19.14）：原来画在渐变块上的小锁改画在封面右下角（28px
>   的半透明深色圆片 + 白色图标），标题下的小字和侧栏的小锁不变。
> - **`TrackListHeader` 的 `cover` 参数**从 `String?`（路径，一直没人用）换成
>   `Widget?`：给什么就在 160px 的圆角格子里画什么；不给就是渐变块 + `icon`
>   （最近播放）。渐变块抽成了 `CoverPlaceholder`，`PlaylistCover` 退回占位时画的
>   是同一个。
> - 刻意没做：**自选歌单封面**（网易云可以在编辑歌单时换封面；要做得先定封面图
>   存哪、随不随同步走，默认值在 §13.1）；「播放列表」总览页和手机端的歌单列表
>   行不显示封面；最近播放不拼。
> - 用例：`test/ui/playlist_cover_test.dart`（挑图和排版的纯函数；拼图 widget 不碰
>   核心，封面路径用 provider 覆盖——四宫格各格的位置、跳过没封面的、同一张只画
>   一格、只看开头 16 首、一张都没有、没查完先占位、小锁的位置、`TrackListHeader`
>   给不给封面）；`test/ui/playlist_pages_test.dart` 最后一条对着**真核心和真的
>   封面文件**（两首带专辑标签的 WAV 各带一张 sidecar 封面，缩略图真的解码出来），
>   歌单详情和「我喜欢的」各看一遍。
> - 没验证的：只在临时截图里看过样子（深色主题、1280 宽）；真窗口里的观感、手机上
>   一个 80px 的格里看不清封面的情形、浅色主题下的样子都没看过。

> **落地注（2026-12-10，单击选中 / 双击播放 / 右键菜单）**：网易云桌面端的曲目行
> 是「单击选中、双击播放、右键出菜单」；我们原来是单击就播、操作都在行尾的 ⋯ 里。
> 现在鼠标下和网易云一致，**手指 / 触控笔点一下照旧直接播放**（手机上没有悬停和
> 双击的位置感，不改操作习惯，§13.1）。都在 `ui/common/track_table.dart` 的
> `TrackRow` 和 `ui/common/track_cells.dart`：
>
> - **选中**：鼠标左键 / 右键按在这一行上，就把它记进 `selectedTrackIdProvider`
>   （当时是 `StateProvider<String?>`，存曲目 id；**2026-12-10 做多选之后选中状态搬进了
>   `ui/common/track_selection.dart` 的 `trackSelectionProvider`，`selectedTrackIdProvider`
>   改成它的影子**，见下面的落地注「键盘和多选」），行底色常亮——用的就是悬停色 `hover`，
>   没有另取「选中色」。只有选中和取消选中的两行重建
>   （`ref.watch(...select(...))`），不是整张表。换页清掉：
>   `app_shell.dart` 的 `_select` / `_selectPlaylist` 里把它清掉——选中只属于
>   刚才那一页。
> - **播放**：鼠标下 `InkWell.onTap` 不再播放——`_handleTap` 认 `onTapUp` 报上来的
>   指针种类，是鼠标就直接返回；双击由一个只认鼠标的
>   `GestureDetector(onDoubleTap)` 接住，去调这一行的 `onTap`。它只包「内容」那一段
>   （序号到末尾一格），不包行尾按钮：在红心 / ⋯ / 拖拽手柄上连点两下是点按钮，
>   不会开始播放。两种布局（多列、紧凑行）都是内容包在 `Expanded` 里、行尾按钮照旧
>   排在外面，布局没变。
> - **为什么要让鼠标的单击变成空操作**：外面有了双击识别器，单击要等过双击的判定
>   时间（`kDoubleTapTimeout`，300 ms）、确定不是双击的第一下才算数。照旧播放的话
>   就是「点一下、过小半秒才响」，而且双击会响两次。手指和键盘触发（没有
>   `onTapUp`）照旧一点就播。
> - **右键菜单**：`InkWell.onSecondaryTapUp` → `showTrackContextMenu`，菜单的左上角
>   开在按下鼠标的地方（`showMenu` 的 `position`；贴边时框架自己往回收）。项是
>   「播放」+「收藏 / 取消收藏」+ 行尾 ⋯ 的那一份（`trackMenuItems`，两个菜单共用：
>   加入歌单…、缓存到本机 / 移除离线缓存、编辑标签…、转换格式…）+ 这一行特有的项
>   （`TrackRow.extraMenuItems` / `onExtraMenuSelected`；歌单详情给「从歌单移除」，
>   和行尾的 ✕ 做同一件事）。行尾 ⋯ 的菜单没变（没有「播放」「收藏」）。
> - 刻意没做：多选（Ctrl / Shift 点选、拖框）、键盘 ↑↓ / Enter 播放选中的行、点空白处
>   取消选中、网易云右键里我们没有对应功能的项（下载到本机、查看所有来源、复制歌名
>   之类）。中键不响应。播放栏的「播放队列」面板用的是 `ListTile`，仍是单击播放。
>   双击的间隔用的是 Flutter 的 300 ms，不跟系统「双击速度」的设置。§19 的界面清单
>   里写的「右键『下载到本机 / 移除缓存 / 查看所有来源』」，现在只有「移除离线缓存」
>   这一项（缓存那两项里的后一个），另外两项没做。
> - 用例：`test/ui/track_table_test.dart` 的「鼠标」一组（不碰核心：单击只选中、
>   选中挪行、双击播放一次、行尾按钮上连点两下不播放、右键选中 + 菜单开在鼠标处 +
>   「播放」和行特有的项各归各的），加一条「手指点一下照旧播放」和一条比菜单项的
>   纯函数用例；`test/ui/playlist_pages_test.dart` 有一条走真核心 + 壳的（1280 宽：
>   单击只选中、侧栏换页清掉、双击才去播）。写鼠标用例的两个坑见 §15.7 第 8 条。
> - 没验证的：只在临时截图里看过（深浅两套、1280 宽：选中的行、右键菜单）；真窗口
>   里真的鼠标 / 触控板、窄于 720 的桌面窗口、贴着屏幕边缘右键、读屏和键盘都没验
>   （handoff「待人工验收」第 41 条）。交付目录的 `yinxia.exe` 没有重新生成。

> **落地注（2026-12-10，键盘和多选）**：上一条里「刻意没做」的多选和键盘现在做了，前提
> 不变——只在鼠标下，手指 / 触控笔点一下照旧直接播放。新文件
> `ui/common/track_selection.dart` 管选中状态和包住一张表的 `SelectableTrackList`；
> `TrackRow`（`ui/common/track_table.dart`）、右键菜单（`ui/common/track_cells.dart`）和
> 各页面只是接了线。
>
> - **选中状态**：全局只有一份，`trackSelectionProvider`
>   （`StateNotifierProvider<TrackSelectionNotifier, TrackSelection>`），记锚点行
>   `anchor`（按住 Shift 框范围时不动的那一头）、光标行 `cursor`（Enter 播放它、↑ / ↓
>   从它出发）、所有选中的曲目 id `ids`，和做出这份选中的那张表 `owner`。
>   `selectedTrackIdProvider` 还在，现在是它的影子（等于 `cursor`）。
> - **多选**（`TrackRow` 里的 `Listener.onPointerDown`，左键、右键都算）：普通单击只选这
>   一行；Ctrl（或 ⌘）+ 单击切换这一行；Shift + 单击选中「锚点到这一行」的一段，锚点
>   不动。右键点在选中的行上，选中不动；点在没选中的行上，改成只选它。范围按这张表里
>   曲目的显示顺序算（`TrackListScope.orderedIds`）。
> - **`SelectableTrackList`**：包住一张表（`tracks`、`onPlay(index)`、`child`）。歌曲页、
>   我喜欢的、最近播放、专辑详情、艺术家详情、歌单详情都包了，列表外面整个滚动区都在
>   里面（点到页头的空白处也算点空白）。它给行三样东西：曲目的顺序、键盘焦点、「这张
>   表是谁」。`owner` 就是它的 State：选中的行**只在做出选中的那张表里亮**——壳里同时
>   活着的两张表可能列着同一首歌（宽屏的详情页路由压在歌曲页上、手机上内容区的二级页
>   压在 Tab 内容上），一张表里选中了，另一张表里的同一首不跟着亮（`TrackSelection.has`）。
> - **键盘**：只在「焦点在这张表里（鼠标按过它的行）并且有选中的行」时归表管——
>   ↑ / ↓ 挪光标（只选新的一行）、Shift + ↑ / ↓ 从锚点框到新光标、Enter / 小键盘 Enter
>   播放光标那一行（调 `onPlay(index)`）、Esc 取消选中；到了头 / 尾，键被收下但光标不动。
>   没有选中的行时这几个键不上报（`_SelectionAwareAction.isEnabled` 回 false，和壳层的
>   `_TypingAwareAction` 是同一个办法），继续冒给壳，↑ / ↓ 照旧是音量。所以**选着行的
>   时候 ↑ / ↓ 是挪光标，调音量用新加的 Ctrl + ↑ / ↓**（§7.5）。
> - **光标行滚进视口**：`SelectableTrackList` 用 `ref.listen` 听光标，挪到视口外面就把那
>   一行滚进来（在上面贴顶边、在下面贴底边；已经整个看得见就不动）。列表只建视口附近
>   的行；光标那一行没建出来时（点完一行、用滚轮滚远、再按 ↑ / ↓），拿离它最近的建出来
>   的行估一个位置先跳过去，等它建出来再贴边，最多试四次（艺术家详情的行之间夹着专辑
>   小标题，一次估不准）。行在 build 里向 `TrackRowRegistry` 登记（曲目 id → 行的
>   context），拆的时候注销。**鼠标正悬停的那一行是例外**：InkWell 带着悬停高亮时要列表
>   把它留着（`AutomaticKeepAlive`），滚远了它还挂在列表上却没有位置（算出来是 NaN），
>   所以「建出来了」还要看它量没量出位置（`_laidOut`），没有的当它没建。
> - **换页、表的内容变了**：壳的 `_select` / `_selectPlaylist` / `_selectLibrarySub`（宽屏
>   的页内标签和窄屏 Tab 里的标签共用）把选中清掉；`SelectableTrackList` 自己被拆掉时
>   （从详情页退回来）也清掉它做出的那份（排在微任务里：拆的这一下不能动 provider，
>   整棵树一起拆的时候 provider 可能已经没了）；表里的曲目变了（搜索、删掉了几首），
>   不在表里的选中就去掉（`retain`，也排在微任务里）。点列表的空白处取消选中：包在
>   最外面的 `GestureDetector(onTap)`，行里的识别器排在擂台前面，点在行上不会被它调到。
> - **右键菜单对整份选中生效**（`TrackListScope.menuTracks` → `showTrackContextMenu`）：
>   右键点在选中的行上，菜单对选中的所有行生效，按表里的顺序；「播放」还是从右键点的
>   那一行放起。共用项在 `ui/common/track_cells.dart`：`batchTrackMenuItems` 决定哪一项
>   出现——这些歌里**有一首适用**就列出来；`runTrackMenuAction` 点下去只对适用的那些
>   生效：「缓存到本机 / 移除离线缓存」只动远程音乐源上的，「编辑标签…」（多首时是专辑
>   级的那几个字段，FR-1.9）和「转换格式…」只动本机上的；「加入歌单…」把全部加进去；
>   「收藏」的字看是不是全都收藏了（全是就写「取消收藏」），`FavoriteButton.setMany`
>   一起改。行特有的项（歌单详情的「从歌单移除」）拿到整份选中
>   （`TrackExtraMenuHandler` 的第二个参数），一次移除这几条。
> - 刻意没做：Ctrl + A 全选、行首的勾选框、拖框、多选拖拽排序、PageUp / PageDown /
>   Home / End。选中的行还是用悬停色，光标行和框进来的行一样亮（§13.1）。
> - **已知限制**：选中按**曲目 id** 记，不是按「第几行」。歌单里同一首歌加了两回时两行
>   会一起亮，「从歌单移除」把两条都移除，↑ / ↓ 走到重复的那一首时可能从一行跳到另一
>   行。要分清楚得给歌单条目单独做一套（按条目 id 记选中），现在没做。没包
>   `SelectableTrackList` 的地方（`track_table_test` 那样的裸表）里的行只能单选、没有键盘。
> - 用例：`test/ui/common/track_selection_test.dart`（不碰核心）——选中状态的纯逻辑 9 条
>   （单击、Ctrl、Shift、别的表做的选中、`has`、↑ / ↓、没有选中时不动、`retain`、
>   `clear`），包了 `SelectableTrackList` 的表 10 条（Ctrl 单击、Shift 单击、右键点在选中
>   的行上、右键点在没选中的行上、点空白处、↑ / ↓ + Shift + ↓ + Enter + Esc、没有选中时
>   键冒给外面、光标挪出视口 + 滚远了再按 ↑、壳里同时有两张表、表拆掉 / 曲目少了）；
>   `test/ui/shortcuts_test.dart` 加了「选着行时 ↑ / ↓ 挪光标不动音量、Ctrl + ↑ / ↓ 是
>   音量、取消选中后 ↑ / ↓ 又是音量」；`test/ui/playlist_pages_test.dart` 加了「Ctrl 多选
>   几行，右键『从歌单移除』一起移除」（真核心 + 壳）。
> - 没验证的：和上一条一样，真窗口里真的鼠标 / 键盘没验（handoff「待人工验收」第 44
>   条）；触控板上按着 Ctrl / Shift 点、长列表里按住 ↑ 不放、歌单里有重复曲目时的样子
>   都没看过。交付目录的 `yinxia.exe` 没有重新生成。

### 7.3 视觉规范

> 2026-12-02 整套按网易云音乐 2.10 桌面端的设计语言重定（用户要求「界面风格向网易云靠拢」，落地注在表后面）。下表是现行值；旧的绿 + 近黑那一套已经不用了。

| Token（`YxPalette` 的字段） | 浅色 | 深色 |
|---|---|---|
| 窗口底色 `background` | `#F7F9FC` | `#13131A` |
| 卡片 / 弹层 / 播放栏 `card` | `#FFFFFF` | `#1B1B24` |
| 底纹 `fill`、`overlay`（悬停行、输入框、占位块） | `#283248` 6% | `#FFFFFF` 8% |
| 列表行悬停 `hover` | `#FFFFFF`（内容区是 `#F7F9FC`，行悬停浮成白的） | `#FFFFFF` 8% |
| 主色 `primary`（渐变另一头 `primaryGradientEnd`） | `#FF3A3A`（`#FC3B5B`） | 同浅色 |
| 文字主 / 次 / 三级 `textPrimary` / `textSecondary` / `textTertiary` | `#283248` 100% / 60% / 40% | `#FFFFFF` 100% / 60% / 40% |
| 分隔线、描边 `divider` | `#283248` 10% | `#FFFFFF` 15% |
| 可点的次要文字 `link` | `#5975B2` | `#789EF0` |
| 危险色 `danger` | `#FC3D49` | `#FF5A5A` |
| 提示条 `toast` / `onToast` | `#2D2D38` 底白字 | `#34343E` 底白字 |
| 圆角 | 卡片 / 封面 10，控件 8，小封面 6，主按钮药丸（`YxRadii`） | |
| 行高 | 普通列表桌面 40 / 移动 56；曲目表 56、表头 40（`YxRowHeight`、`trackRowExtent`） | |
| 字号 | 正文 14 / 13 / 12，标题 22 / 16 / 14，按钮 14 / 12——比 Material 默认紧凑一档 | |
| 字体 | 系统中文字体（Windows：拉丁字形 Segoe UI，中文回落 Microsoft YaHei UI；Android：Noto Sans CJK） | |
| 壳 | 侧栏 200，顶栏 56，播放栏 80（`YxShell`） | |
| 动效 | 视图切换 150ms 淡入；封面悬停 120ms；不做长动画，列表里不挂常驻 Ticker（§15.7：pumpAndSettle 会停不下来） | |

- token 做成 `ThemeExtension<YxPalette>`（`ui/theme/theme.dart`），页面里一律 `YxColors.of(context).xxx` 取（没有扩展退回深色那套，裸 MaterialApp 的用例不炸），不许写死色值；`buildYxTheme(palette)` 一份构造两套。模式走 §8.2 `theme`（`dark` / `light` / `system`，没存过用浅色——见下面落地注「缺省主题改成浅色」），`themeModeProvider`（StateProvider）让 `MaterialApp` 立刻重建；设置页「外观」三个分段按钮，宽屏顶栏右侧也有一个（`_ThemeMenu`）。**注意**：把 `YxColors.xxx` 写回静态常量会让另一套全错，`test/ui/theme_test.dart` 盯着两套各自的调色板。
- 图标用 Material 内置的（`Icons.*`），不依赖网络字体。
- 无障碍：主色在白底上只有 3.3:1，**只用于强调**（选中态、正在播的标题、按钮底、进度条），正文一律走文字色梯度（100% / 60%）——网易云也是这么用的。所有图标按钮带 `tooltip`；列表行里几十个红心的 tooltip 留着不动（`playlist_pages_test` 靠它点）。

> **落地注（2026-12-02，向网易云靠拢）**：色值不是凭感觉调的——从这台机器上装的
> 网易云 2.10（`D:\Program Files\NetEase\CloudMusic`）的界面包里读出来的：
> `package/orpheus.ntpk` 是个 zip，`pub/hybrid/vendors~app-*.js` 里有它的主题
> 令牌表（`tokens:[{name, value, scenes:[{value, name:"color_white"|"dark"|…}]}]`），
> `pub/styles/*.css` 里有布局尺寸（播放栏 80 高三段式、歌曲表表头 40 行 64、
> 封面圆角 10、字号梯度、按钮的渐变红）。**只取了色值和尺寸，没有搬它的任何
> 图标、图片、字体**。几条对照：
>   · 它的「官方白」：窗口底 `#F7F9FC`、卡片 `#FFFFFF`、文字基色 `#283248` 按
>     100 / 90 / 80 / 70 / 60 / 50 / 40 / 30 / 25 / 10 / 6 / 3% 分 12 档，主色
>     `#FF3A3A`（主按钮是 `#FC3D49 → #FC3B5B` 的渐变）；深色：底 `#13131A`、
>     文字白、悬停白 6%。我们取了其中用得上的几档（100 / 60 / 40 / 10 / 6）。
>   · 播放栏：80 高、顶上一条分隔线、三段（左封面贴边 + 歌名；中 400 宽居中
>     「模式 ⏮ ▶ ⏭ 歌词」+ 进度；右倍速 / 音量 / 队列），左右两段等分，中段才
>     真正居中。播放键是描边圆圈。封面 160 档缩略图走 `trackCoverPathProvider`。
>   · 曲目表：表头 40 高 13px 次级色；行 56 高、标题前 40px 小封面；悬停浮起
>     8 圆角底色；正在播的行序号换成小音柱（**静态**的，见上）、标题变主色。
>     歌曲页、我喜欢的、最近播放、歌单详情、专辑 / 艺术家详情共用这一套
>     （`ui/common/track_table.dart`）。
>   · 字号梯度比 Material 默认小一档，按钮一律药丸、主按钮渐变红；输入框是
>     6% 底纹无边框（搜索框另收成 36 高的药丸）；标签是描边小圆角块，选中
>     变主色；滚动条 6 宽、没碰时几乎透明；SnackBar 浮动、深灰底白字。
>   · `overlay` 这个老字段语义没变（比卡片深 / 亮一层的底纹），值并到了 `fill`；
>     新增 `textTertiary` / `divider` / `fill` / `hover` / `link` / `toast` /
>     `onToast` / `primaryGradientEnd`。`ColorScheme` 里把 `surfaceTint` 设成透明
>     （M3 给抬升表面叠主色薄雾，这套是扁平的），悬停 / 按压一律是 `fill`
>     而不是默认的主色薄雾。
>   · **缺省主题改成浅色**（2026-12-10；在那之前缺省是 dark）：`AppConfig.theme` 的
>     回退值和 `themeModeProvider` 自己的缺省都改成 `light`（网易云缺省也是白色那套）。
>     **存过的照存过的来**：`theme` 这个键只在用户点顶栏的主题菜单 / 设置页「外观」
>     时才写，所以老配置里的 `dark` 是选过的，升级后不替人改；配置里没有这个键的
>     （从没点过）升级后变成浅色。两处的回退值要保持一致，`test/config/app_config_test.dart`
>     和 `test/widget_test.dart` 各盯一处。
>   · **手机上的状态栏跟着主题走**（随上一条一起做的，`ui/app.dart` 的
>     `_statusBarStyle`——2026-12-14 从 `main.dart` 挪过去的）：壳的顶部没有 AppBar，没人告诉系统状态栏图标该是深还是浅；
>     缺省变成浅色之后，系统缺省的白色时钟 / 电量就看不见了。做法是在
>     `MaterialApp.builder` 里、`CaptionStripGuard` 里面给整个 App 包一层
>     `AnnotatedRegion<SystemUiOverlayStyle>`：底色取主题的窗口底色，图标明暗跟主题
>     （Android 看 `statusBarIconBrightness`，iOS 看 `statusBarBrightness`，两边意思
>     正好相反）。**只动状态栏**，导航栏那几个字段留 null（保持系统的样子）；带
>     AppBar 的页面自己那一层盖在它上面，优先。Android 15 起状态栏底色不再生效
>     （透明，由 App 画到它底下），图标明暗仍然管用；桌面端没有状态栏，这一层不起作用。
>     **没验**：Android / iOS 真机上状态栏的实际样子（开发机编不了手机包，用例只
>     断言了交给系统的那份样式）。
>   · **没动的**：各平台的原生启动画面（Windows 窗口类没有底色画刷、首帧才显示窗口；
>     Android 的 `LaunchTheme` 是 values 里白、values-night 里黑，跟系统不跟 App；
>     iOS 的 LaunchScreen 是白的）。它们跟的是系统深浅而不是 App 的 `theme`，只出现
>     启动那一瞬，先不改；嫌「系统深色 + App 浅色」时启动闪一下黑的话再单独处理。
>   · 自绘标题栏**已做**（2026-12-02，Windows，缺省开；见 §7.1 落地注末尾）：
>     搜索框、主题 / 设置和最小化 / 最大化 / 关闭在同一条上，窗口没有系统标题栏。
>   · 桌面浮动歌词窗**已做**（2026-12-02，Windows，§7.8）。

### 7.4 状态与异常

- 首次启动：空状态插画 + 「添加音乐文件夹」，点击直接选目录（Android 走 SAF）。
- 扫描中：侧边栏底部进度条 + 可取消；不阻塞浏览已入库内容。
- 无网络：发现页显示离线态，本地库不受影响。
- 文件被移动/删除：行置灰 + 图标提示，提供「从库中移除」。
- 加密文件：扫描结束一次性提示数量，不逐条弹窗。
- 崩溃：全局 `FlutterError.onError` + 核心 `catch_unwind`，写日志并提示「导出日志」。

> **落地注（2026-11-30，M7）**：「崩溃」的 Dart 一半已落地——main 在核心
> 初始化之前装 `CrashLog`（`features/settings/diagnostics.dart`）：
> `FlutterError.onError`（链上原处理器，别吞了测试框架的失败计数）+
> `PlatformDispatcher.onError`（返回 true，别让 isolate 死掉）把未捕获错误
> 同步写进 `<dataDir>\crash\flutter-*.txt`（最多 10 份，超了删最旧）。「提示
> 导出日志」也已落地：壳 initState 里 `listenManual(appInfoProvider)` 拿
> dataDir（autoDispose 没 `fireImmediately` 的读法会被拆掉，读 `.future` 等
> 不到结果），`previousCrashes` 找出 crash\ 里没在 `.seen` 记过账的记录 →
> 首帧后弹「上次似乎异常退出了」；「知道了」和「导出日志…」都先记账再干活
> （选目录时取消也算看过——不然每次启动都弹），文件本体留在 crash\ 里，
> 设置页想导随时能导；导出走 `exportDiagnostics`（`ui/common/actions.dart`，
> 和设置页日志卡共用一条「选目录 → exportLogs → SnackBar」）。**核心的
> `catch_unwind` 一半也已落地**（2026-11-30）：`yx_call` 的 `catch(...)`
> 兜住非 `std::exception` 的未知异常（穿过 C ABI 是 UB、进程裸死），写
> `core-*.txt` 进同一个 crash\（`ffi/crash_record.h`，格式对齐 flutter-\*，
> 10 份封顶只停不删、建目录/枚举走 `util/paths` 的安全封装）+ 回
> `internal` 信封；Dart 的 `previousCrashes` 认两种前缀，核心崩的下次启动
> 同样有人引导。边界要诚实：兜的是会 unwind 的异常，硬崩（访问违规/栈
> 溢出那类 SEH）不走 unwind，仍然带走进程——那属于系统级 minidump/WER
> 的领域，本项目的应对是 Dart 侧 CrashLog 把善后交给下次启动。

### 7.5 快捷键（桌面）

| 键 | 行为 |
|---|---|
| `Space` | 播放 / 暂停 |
| `← / →` | 后退 / 前进 5 秒 |
| `Ctrl + ← / →` | 上一首 / 下一首 |
| `↑ / ↓` | 音量 ±5%（曲目表里选着行的时候这两个键归列表：挪选中的行，见 §7.2 落地注「键盘和多选」） |
| `Ctrl + ↑ / ↓` | 音量 ±5%（选着行的时候用这个调音量） |
| `Ctrl + F` | 聚焦搜索 |
| `Ctrl + O` | 添加音乐文件夹 |
| `Ctrl + T` | 打开转码对话框 |
| `Ctrl + S` | 编辑歌词的页面里保存（§6.2「改歌词」）；别处没有作用 |
| `Ctrl + Q` | 退出 |
| `Esc` | 关闭弹层 / 清空搜索 / 取消曲目行的选中；在编辑歌词的页面里是关闭它（改过先问） |

> **落地注（2026-11-30）**：除 `Ctrl + T` 外全部落地，挂在 `AppShell._withShortcuts`
> （CallbackShortcuts，宽窄两个分支共用）：
>
> - `Space`/`Ctrl+←`/`Ctrl+→` 直接走 PlayerService 的 toggle/previous/next；
>   `←`/`→` 是 `_seekBy(±5s)`（没在播、duration 未知时空操作，位置钳在 0..duration）；
>   `↑`/`↓` 是 `_nudgeVolume(±5%)`（线性音量钳 0..1，顺手写进 config——和播放栏
>   拖音量同一待遇，§8.2 volume）。
> - `Ctrl+F` 经 `searchFocusProvider`（`ui/common/search_focus.dart`）：歌曲/发现页
>   的搜索框 TextField 挂这个共享 FocusNode，壳里 requestFocus 即聚焦。当前分区没有
>   搜索框时切到歌曲页再聚焦（宽屏 `_section`；窄屏 `_mobileTab=1` + `_librarySub`）。
>   这里「搜索框在不在场」按分区判断而不是按 `node.context`——`FocusAttachment.detach`
>   不清 `_context`（focus_manager.dart 只在 attach 里赋值），切走页面后拿到的是僵尸
>   context，判断永远说「在」。
> - `Ctrl+O` 和三个 UI 入口（空状态按钮、设置页按钮）共用 `addMusicFolder`
>   （`ui/common/actions.dart`）：目录选择 → addRoot → startScan → 失败 SnackBar，
>   一处实现三处复用。
> - `Ctrl+Q` 走 `PlayerService.shutdown()`：断点/lastSession 落盘 + 后端 dispose 都
>   await 完才 `exit(0)`——`dispose()` 里那套是 unawaited 的，fire-and-forget 赌不过
>   exit。
> - **快捷键包裹范围是整个 Scaffold（body + bottomNavigationBar/rail）**：键盘事件从
>   焦点节点往上冒，用户点过底部 Tab/侧边栏后焦点落在那上面，只包 body 的话冒不到
>   CallbackShortcuts——点一下「专辑」再按空格就没反应了，这种半残比没有更糟。
>   `Ctrl+O`/`Ctrl+Q` 因此无法在 testWidgets 里真按（一个开系统选择器、一个 exit 进程），
>   由行为本身（addMusicFolder/shutdown）在别处覆盖。
> - **`Ctrl+T` 不做壳层全局键**：转码的三个入口（行菜单/专辑/文件夹）都带文件上下文，
>   全局按键没有可转换的对象，弹出来也是空对话框。转码对话框记忆上次选择（§8.2），
>   入口点两下不亏。
> - **Esc 不在壳层**：AlertDialog/BottomSheet 自带 Esc 关闭（Flutter 内建）；搜索清空
>   绑在各页搜索框自己的 CallbackShortcuts 上（焦点在框里时才清，`songs_page`/
>   `discover_page`）；全屏播放页（PlayerPage）单独绑 Esc 返回——pushed 路由不是壳的
>   CallbackShortcuts 的子孙，键事件本来就到不了壳层，各页自理。页面 body 里还得垫一个
>   `Focus(autofocus: true)`：刚 push 完时焦点在路由自己的 FocusScope 上（在 body
>   之上），没有它 Esc 事件从 scope 往上冒，到不了 body 里的绑定——「点封面进全屏
>   播放页」用例的收尾就是这条的回归（按 Esc 出页面，全程不在页里点任何东西）。
> - **↑ / ↓ 和曲目表的选中（2026-12-10，§7.2 落地注「键盘和多选」）**：键盘事件从焦点
>   节点往上冒，曲目表的 `Shortcuts` 包在列表外面、排在壳的里面。鼠标按过某一行之后
>   焦点在表里，**有选中的行时** ↑ / ↓、Shift + ↑ / ↓、Enter、Esc 被表收下（挪光标、播放、
>   取消选中）；表管不着的时候（没有选中的行）它的 Action 回 ignored，键继续冒到壳里，
>   ↑ / ↓ 还是音量。壳里另外加了 `Ctrl + ↑ / ↓`（同样 `_nudgeVolume(±5%)`）：选着行的
>   时候想调音量不用先取消选中。`SingleActivator` 的修饰键要完全对上，所以带 Ctrl 的
>   ↑ / ↓ 表那边不匹配、自然落到壳里，不用在表里写排除。
> - **编辑歌词页里的 Ctrl+S / Esc（2026-12-10，§6.2「改歌词」）**：绑定写在页面自己的
>   `CallbackShortcuts` 上（`ui/playback/lyrics_editor_page.dart`），文本框一打开就有焦点
>   （`autofocus`），按键从它往上冒，先到页面、后到壳——所以 Esc 在这里是「关掉编辑页」
>   （改过先问），不会被壳拿去清搜索 / 取消选中；壳的快捷键表里没有 Ctrl+S，不冲突。
>   **保存用 Ctrl+S 而不是 Ctrl+Enter**：回车是字符键，桌面端的文字输入通道可能顺手往
>   文本框里再敲进一个换行（这台开发机上不能注入按键，验不了）；Ctrl+S 不产生字符，
>   没有这个悬案。`_save` 自己也看「改没改」：没改过的时候按 Ctrl+S 什么都不做，和
>   按钮灰着一致。用例里 Ctrl+S 是在文本框有焦点时按的
>   （`lyrics_editor_page_test.dart`「Ctrl+S 保存」）——`CallbackShortcuts` 收得到、
>   文本框里不会多出字符；真键盘没验（handoff 待人工验收第 45 条）。

### 7.6 系统托盘（Windows 桌面）

托盘图标常驻（16×16 取 `app_icon.ico`），右键菜单：

| 项 | 行为 |
|---|---|
| 显示音匣 | 显示并前置主窗口（和二次启动同一个动作） |
| 播放 / 暂停 | 文案跟着当前状态变；队列为空时置灰 |
| 上一首 / 下一首 | 同上，队列为空置灰 |
| 退出 | 和 `Ctrl+Q` 同一条关停路径（断点落盘完才 `exit(0)`） |

- 提示文字：「标题 - 艺术家\n音匣」，没在播只有「音匣」。上限是
  `NOTIFYICONDATAW.szTip` 的 128 个 UTF-16 码元（含结尾 0），截到 127 并补
  `…`；切点落在一对代理对中间时退回一位（emoji 不劈成半个）。
- **关窗即最小化到托盘**（`desktop.closeToTray`，默认开）：窗口隐藏、播放继续；
  第一次发生时弹一次气泡「音匣仍在后台运行，从托盘图标回到窗口」（记账
  `desktop.trayHintShown`）。设置页「桌面」卡可关掉——关掉后关窗 = 退出。
  托盘图标没挂上（Explorer 没起来）时也照常退出，不把用户关在无窗口的进程里。
- 真正退出只有两条：托盘「退出」和 `Ctrl+Q`。
- 单实例：第二次启动的进程找到已有窗口，发 `Yinxia.Activate` 注册消息后自己
  退出 0；已有实例把窗口显示出来并前置。

> **落地注（2026-11-30，M7 托盘）**：
>
> - 原生一半是 `windows/runner/desktop_host.{h,cpp}`，**没有引
>   tray_manager / window_manager**：插件在引擎跑起来之后才注册通道，而这里
>   要拿的窗口句柄（关窗拦截、单实例恢复）在 `OnCreate` 就现成；自写还能把
>   「二次启动把窗口叫出来」和托盘放同一处。通道 `yinxia/desktop`，方法
>   `showTray/removeTray/setTooltip/setMenu/notify/hideWindow/showWindow`
>   （§7.7 又加了 `media`），反向事件 `menuSelected(id)`（§7.7 加了
>   `mediaButton(name)` / `mediaSeek(ms)`）。参数键名由
>   `app/test/platform/desktop_host_test.dart` 用 mock messenger 钉住。
> - Dart 一半：`lib/platform/desktop_host.dart`（通道封装，`supported` 默认按
>   `Platform.isWindows`；`MissingPluginException` 静默返回）+
>   `lib/platform/tray_controller.dart`（菜单状态、tooltip 去重、关窗记账）。
>   菜单 id 就是 `TrayAction` 的下标，原生只认「下标 + 1000」，0 是「点了空白
>   处取消」；播放器每个 tick 都会发状态事件，菜单只在「在播 / 有队列」变化时
>   重推，否则每秒一次 `setMenu` 纯属白烧。
> - 关窗拦截走 `AppLifecycleListener.onExitRequested`（桌面关窗钩子）：返回
>   `AppExitResponse.cancel` 拦住默认退出——先 `hideWindow` 再 cancel；关掉
>   closeToTray 或托盘没挂上时返回 `exit`，走原来的 `_shutdown()`。
> - 原生的坑集中在 `desktop_host.cpp`：回调消息用 `WM_APP+1`（LOWORD 才是鼠标
>   消息）；弹菜单前 `SetForegroundWindow`，`TrackPopupMenu` 带
>   `TPM_RETURNCMD|TPM_RIGHTBUTTON|TPM_NONOTIFY`，之后再
>   `PostMessage(WM_NULL)`——少了这一对，点菜单外面不消失（KB135788）；气泡用
>   `NIF_INFO` + `NIIF_NOSOUND`，别响；Explorer 重启会发 `TaskbarCreated`
>   注册消息，收到就重新 Add。
> - 2026-12-02 自绘标题栏（§7.1 落地注）往同一个通道加了
>   `setWindowFrame / setCaptionRegions / minimizeWindow / toggleMaximizeWindow /
>   closeWindow` 和反向的 `windowMaximized`；`DesktopHost` 的构造多了一个
>   `WindowFrame*`，由 `FlutterWindow` 持有、先于它销毁。
> - 同一天桌面悬浮歌词（§7.8）又加了 `floatingLyricsShow / Hide / Line /
>   Progress / Options` 和反向的 `floatingLyricsClosed / floatingLyricsOptions /
>   floatingLyricsMoved`；原生是 `DesktopHost` 持有的 `FloatingLyrics`
>   （`runner/floating_lyrics.{h,cpp}`），一个独立的顶层窗口。
> - Runner 的 C++ 源码保持纯 ASCII（dev 机 zh-CN 936 代码页 + `/WX`，非 ASCII
>   注释直接 C4819），中文一律 `\uXXXX` 字面量或留在 Flutter 侧。
> - 测试：`test/platform/tray_controller_test.dart`（tooltip 截断/代理对、菜单
>   启用态、点击分发、关窗首次气泡、dispose、无托盘平台空操作）、
>   `test/platform/desktop_host_test.dart`（线上格式）、
>   `test/fake_desktop_host.dart`（记账假件）。`FakeDesktopHost` 继承真类，
>   构造时要挂 `MethodCallHandler`，所以用例开头得
>   `TestWidgetsFlutterBinding.ensureInitialized()`。

### 7.7 系统媒体控制（Windows 桌面）

键盘上的 ⏯ / ⏭ / ⏮ 键和音量浮窗（Win10 音量条下面、Win11 快速设置里）的媒体卡片
都由系统的 SystemMediaTransportControls（SMTC）路由——应用只要登记一个 SMTC 会话，
两样一起有，不需要全局热键（`RegisterHotKey` 会抢走别的播放器的媒体键）。

| 场景 | 卡片显示 | 媒体键 / 卡片按钮 |
|---|---|---|
| 在播 / 载入中 | 标题、艺术家、专辑、封面（320 档）、进度条；按钮「暂停」 | ⏯ = 暂停；⏭⏮ = 下一首/上一首 |
| 暂停 / 出错停住 | 同上；按钮「播放」 | ⏯ = 继续 |
| sequential 播完停在队尾 | 状态 Stopped，卡片留着 | ⏯ = 从队首重来（和播放栏 ▶ 一致） |
| 什么都没有（刚启动没恢复会话、试听停了） | 不登记（Closed + `IsEnabled=false`） | 媒体键归还给别的应用 |
| 试听（`playStream`，库外 URL） | 标题「音匣」，无封面；⏭⏮ 置灰 | ⏯ 可用 |

- 卡片上的「停止」不提供（`IsStopEnabled=false`）；万一收到 stop 按暂停处理，不清队列。
- play / pause 按「要的状态和现在不同才 toggle」——系统按卡片当前状态把 ⏯ 翻成
  play 或 pause，连按、两边状态短暂不一致都不会抖。
- 卡片拖进度条（Win11）= `seek`，钳在 0..时长；时长未知（直播流）时忽略。
- 退出（Ctrl+Q / 托盘退出 / 关窗退出）前撤下会话：不撤的话进程没了卡片还会挂一会儿。

> **落地注（2026-11-30，M7 系统媒体控制）**：
>
> - 原生一半 `windows/runner/media_session.{h,cpp}`，由 `DesktopHost` 持有，走同一条
>   `yinxia/desktop` 通道：Dart→原生 `media {status, title, artist, album,
>   coverPath, canPrevious, canNext, positionMs, durationMs, rate}`（status ∈
>   `playing/paused/stopped/closed`）；原生→Dart `mediaButton name`
>   （`play/pause/stop/next/previous`，不认识的名字 Dart 侧丢掉）与
>   `mediaSeek positionMs`。键名同样由 `desktop_host_test.dart` 钉住。
> - **为什么是 WRL/ABI 而不是 C++/WinRT**：runner 是 `_HAS_EXCEPTIONS=0`、
>   `/W4 /WX`、C++17，C++/WinRT 要异常和 C++17 协程设施，引进来得动整套编译开关；
>   WRL 只要 `runtimeobject.lib`（激活）+ `shcore.lib`（`CreateRandomAccessStreamOverStream`）
>   + `shlwapi.lib`（`SHCreateMemStream`），不碰 runner 的其他设置。也没用
>   `audio_service`/`smtc_windows` 插件：前者 Windows 端不支持，后者是 Rust
>   桥（又一套工具链进 CI）。
> - 入口：`RoGetActivationFactory(SystemMediaTransportControls)` →
>   `ISystemMediaTransportControlsInterop::GetForWindow(hwnd)`（非打包桌面应用只能这样拿，
>   `GetForCurrentView` 要 CoreWindow）。第一次推非 closed 状态时才建（懒）；建失败
>   （Server Core 之类没有 SMTC 的系统）记一笔不再重试。
> - **线程**：ButtonPressed / PlaybackPositionChangeRequested 在线程池上回调，
>   handler 必须是 agile 的（`Implements<RuntimeClassFlags<ClassicCom>, Handler,
>   FtmBase>`），里面只做 `PostMessageW(hwnd, WM_APP+2/+3)`，回到 UI 线程由
>   `DesktopHost::HandleMessage` 转成通道事件。handler 捕获的是 HWND 不是 `this`：
>   窗口没了，post 自然丢掉。WM_APP+1 是托盘，+2/+3 归媒体。
> - **封面**：读整个文件进内存 → `SHCreateMemStream` → `CreateRandomAccessStreamOverStream`
>   → `RandomAccessStreamReference.CreateFromStream`。不给文件流：封面缓存可能在卡片挂着时
>   重写/淘汰文件；`CreateFromUri` 是给 http/ms-appx 的，不认非打包应用的本地路径。
>   上限 16 MB（320 档 JPEG 只有几十 KB）。`put_Thumbnail(nullptr)` 清掉上一首的封面。
> - **进度条**：`SystemMediaTransportControlsTimelineProperties`（`RoActivateInstance`）
>   填 start/end/minSeek/maxSeek/position（100ns 单位）。系统不替我们外推，所以 Dart 侧
>   节流推送（`lib/platform/media_controls.dart`）：除进度外任何字段变了立刻推；相邻两个
>   tick 倒退或前进 ≥ `seekJumpMs`(3000) 当 seek 立刻推；播放中离上次推送 ≥
>   `timelineRefreshMs`(5000) 校一次；暂停中不按时间推。原生侧再按字段 diff，只调变了的
>   setter。
> - **Closed**：`PlaybackStatus=Closed` + `DisplayUpdater.ClearAll()` + `IsEnabled=false`
>   ——最后一步才是把媒体键还给别的应用的那个开关；再推非 closed 时重新 enable 并全量刷新。
> - Dart 一半：`lib/platform/media_controls.dart` 的 `MediaControlsController`
>   （和 `TrayController` 同一层次：只经 `DesktopHost`，不碰 channel）。曲目来自
>   `nowPlayingProvider`（和托盘提示同源），封面查 `LibraryRepository.coverPath(id, px: 320)`；
>   换曲令牌防「A 的封面查得慢、挂到 B 上」，查封面抛错不影响标题。`app_shell.dart` 在
>   托盘之后 `start()`，`_quit()` 里 `await dispose()`（推 closed）再 `exit(0)`。
> - **验证方法**（不模拟按键、不点桌面）：PowerShell 里用
>   `Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager` 找
>   `SourceAppUserModelId == 'yinxia.exe'` 的会话，读 `GetPlaybackInfo()` /
>   `GetTimelineProperties()` / `TryGetMediaPropertiesAsync()`，再用 `TryPlayAsync` /
>   `TryPauseAsync` / `TryChangePlaybackPositionAsync` 走和真按钮同一条路径
>   （ButtonPressed / PositionChangeRequested）。配隔离的 `APPDATA` + 音量 0 跑 Release 包。
>   2026-11-30 实测：标题/封面/时长上卡片，play/pause/seek(60s) 全部回到播放器，
>   启动恢复的断点（45s）显示在进度条上、▶ 后从 45s 接着播。
> - 测试：`test/platform/media_controls_test.dart`（16 条：状态映射、线上格式、tick
>   节流、恢复断点、暂停不校、play/pause 幂等、stop=暂停、切歌、seek 钳制、封面竞态/抛错、
>   试听标题、dispose、不支持的平台）+ `desktop_host_test.dart` 的媒体线上格式 3 条。

### 7.8 桌面悬浮歌词（Windows）

照着网易云的「桌面歌词」做的：桌面上一个始终置顶、背景透明的小窗，只显示正在唱
的那一句，唱到的字逐个变色。只在 Windows 上有；缺省关。

| 方面 | 行为 |
|---|---|
| 内容 | 主行 = 正在唱的原文；「双行显示」开着时多一行小字 = 这一句的译文，没有译文就是下一句原文 |
| 逐字上色 | 带逐字时间的句子：唱过的字是主色（`#FF3A3A`），没唱的是白色，都有深色描边；没有逐字时间的句子整句白色 |
| 间奏 / 没有歌词 / 没在播 | 窗口全透明，鼠标点不到它 |
| 没锁定 | 整个窗口都能拖着走；双击锁定；右键出菜单 |
| 锁定 | 鼠标穿透，直接点到后面的窗口。解锁：播放页标题栏的锁按钮，或设置页「歌词」卡的「锁定桌面歌词」开关 |
| 右键菜单 | 锁定歌词 / 双行显示 / 字号：小·中·大 / 关闭桌面歌词 |
| 窗口性质 | 不占任务栏、不进 `Alt+Tab`、点它不抢键盘焦点；不隶属主窗口，播放器缩到托盘后它还在 |
| 位置 | 没拖过：水平居中、上沿在屏幕工作区 72% 高的地方。拖过：记住左上角（物理像素） |
| 记住的设置 | 开关、锁定、双行、字号、位置（§8.2 `lyrics.floating*`） |

入口：播放栏中间的「词」按钮（和网易云一样，开了之后图标变成主色）；设置页
「歌词」卡的「桌面悬浮歌词」开关；播放页标题栏右上的「桌面歌词」按钮（图标实心 =
开着），开着时旁边多一个锁按钮（锁定 / 解锁）；设置页上也有「锁定桌面歌词」开关。
打开时如果当前没有在播的歌，会弹一句提示说明要有带歌词的歌才会显示。

> **落地注（2026-12-02）**
>
> - **原生** `windows/runner/floating_lyrics.{h,cpp}`（`FloatingLyrics`，纯 ASCII）。
>   没有引多窗口插件，也没有第二个 Flutter 引擎：窗口是 `WS_POPUP`，
>   扩展样式 `WS_EX_LAYERED | WS_EX_TOOLWINDOW | WS_EX_TOPMOST | WS_EX_NOACTIVATE`
>   （依次对应：逐像素透明 / 不进任务栏 / 置顶 / 不抢焦点）。文字用 DirectWrite
>   排版、Direct2D 画到一张 32 位预乘位图上，再 `UpdateLayeredWindow` 贴到屏幕。
>   透明背景上没有 ClearType，所以文字用灰度抗锯齿。
>   · 描边：把字形本身向八个方向各错开 2px 先用描边色画一遍，再画正文。
>   · 逐字上色：整句先画未唱的颜色，再裁剪到「唱到的 x 坐标」以内画一遍已唱的
>     颜色。x 由 `IDWriteTextLayout::HitTestTextPosition` 量：Dart 给的是「唱到第几个
>     UTF-16 码元」的小数，原生按字簇（代理对、组合字符）换算成像素。
>   · 一行比屏幕还宽时整体等比缩小（最多缩到 15%）。窗口大小跟着文字变：拖过的话
>     左上角不动，没拖过的话保持居中。挪到 DPI 不同的显示器上会重新排版。
>   · 交互全靠非客户区消息：`WM_NCHITTEST` 一律回 `HTCAPTION`，于是移动、双击、
>     右键都是 Windows 自己的消息循环（和自绘标题栏同一个办法）；双击
>     （`WM_NCLBUTTONDBLCLK`）切锁定，右键（`WM_NCRBUTTONUP`）出菜单，拖完
>     （`WM_EXITSIZEMOVE`）把位置报给 Dart。穿透 = 给窗口加 `WS_EX_TRANSPARENT`。
>   · 拖动修正：Windows 会让透明度为零的像素直接穿透。歌词可交互时，字间空白与
>     四周留白用 1/255 的背景透明度，让整块区域都能接住鼠标。锁定和空窗仍然穿透。
>     逐字上色调用 `UpdateLayeredWindow` 时只传位图，不传目标位置；从
>     `WM_ENTERSIZEMOVE` 到 `WM_EXITSIZEMOVE` 之间，换行或 DPI 变化引起的
>     重新排版也不传目标位置，避免把窗口拉回原处。松手后按实际窗口坐标保存。
>   · 菜单文字由 Dart 随 `floatingLyricsShow` 发过来（runner 里不留用户可见的
>     字符串，和托盘菜单同一个规矩）。弹菜单前按 KB135788 把这个窗口设成前台、
>     弹完再把前台还给用户原来在用的窗口。
> - **Dart** `lib/playback/floating_lyrics.dart`：
>   · `FloatingLyricsController`：输入是 `PlayerService` 和当前歌词，算出现在哪一句、
>     第二行放什么、上色到哪，调 `DesktopHost` 推给原生。位置每两百毫秒左右才更新
>     一次，所以「带逐字时间的句子 + 正在播」时起一个 40ms 的定时器，以最近一次
>     位置为锚点按墙钟往前推（和播放页 `_KaraokeLine` 同一个办法）；别的时候不起。
>     内容没变不重发；上色位置变化不到 0.02 个码元不重发。原生那边的三个回调
>     （关闭 / 改选项 / 拖动）经回调交给壳写进 config。
>   · `currentLyricsProvider`：当前这首歌的歌词（复用播放页的 `lyricsProvider`，
>     缓存和在线查找是同一套）。`floatingLyricsControllerProvider`：非 autoDispose，
>     壳读一次活到退出；**播放器只 `ref.read` 不 `ref.watch`**——它每秒通知好几
>     次，watch 会让这个 provider 反复重建（等于反复把窗口关了再开）。
>     `setFloatingLyrics(ref, value)`：设置页和播放页共用的开关。
>   · 逐字算法抽成了 `lib/playback/lyrics_timing.dart`（`lyricCharStarts` /
>     `lyricCharProgress` / `lyricProgressInCodeUnits`），播放页的 `_KaraokeLine`
>     和悬浮窗共用一份，两边的字在同一时刻变色。
> - **通道 `yinxia/desktop`**（接 §7.6 的表）：
>   `floatingLyricsShow {x, y, locked, dualLine, fontSize, 六个菜单文字}` → bool
>   （原生端支持不支持）、`floatingLyricsHide`、`floatingLyricsLine {text, sub}`、
>   `floatingLyricsProgress {played}`（负数 = 整句一个颜色）、
>   `floatingLyricsOptions {locked, dualLine, fontSize}`；反向
>   `floatingLyricsClosed`、`floatingLyricsOptions {…}`、`floatingLyricsMoved {x, y}`。
> - **用例**：`test/playback/floating_lyrics_test.dart`（12 条：开 / 关、第二行的
>   取舍、逐字推进与换行、暂停、没有歌词、原生回调、不支持、通道格式、配置、
>   Provider 装配）；`test/ui/lyrics_view_test.dart` 和 `settings_page_test.dart`
>   各一条按钮 / 开关的 widget 用例。
> - **真窗口验收**：`app/tool/window_frame_check.ps1` 的末尾三项（窗口建得出来、
>   扩展样式对、不隶属主窗口）。画面本身是靠一段临时的演示代码看过的（样例文字 +
>   上色进度，把画出来的位图存成图片）：主行加粗、已唱红色 / 未唱白色、描边在
>   浅色和深色背景上都看得清、第二行小一号；看完演示代码已经删掉。
> - **待用户验收**：拖动的手感、右键菜单能不能正常弹出和收起、锁定后在别的程序
>     上面点得穿过去、全屏视频 / 游戏上面是否要显示、高分屏上清不清楚。
> - **刻意没做**：颜色 / 透明度 / 字体的自定义；单行时文字居中；指定显示在哪个
>   显示器；「全屏应用之上不显示」的开关。
> - 写的时候撞到的一个 SDK 细节：当前 Windows SDK 里 `HitTestTextPosition` 的
>   第二个参数是按值传的 `BOOL`（老 SDK 是 `BOOL*`），换 SDK 编不过的话先看这里。

---

## 8. 文件与配置

### 8.1 目录布局

```
%APPDATA%\Yinxia\            (Windows；macOS: ~/Library/Application Support/Yinxia)
├─ config.json
├─ library.db               (+ -wal, -shm)
├─ library.db.bak           # 迁移前备份
├─ covers\
│  ├─ orig\<xx>\<sha1>.jpg
│  ├─ 160\<xx>\<sha1>.jpg
│  └─ 320\<xx>\<sha1>.jpg
├─ logs\
│  └─ yinxia.log             # 轮转：yinxia.1.log … yinxia.5.log，每个 2 MB
└─ crash\                    # flutter-*.txt（Dart 的 CrashLog 写）+
                             #   core-*.txt（核心 catch(...) 兜底写），
                             #   各留 10 份；导出/启动检测认两种前缀（§7.4）

Android:
  /data/data/com.yinxia.app/files/  (库、配置、缓存)
  可选导出：/storage/emulated/0/Music/Yinxia/
```

> 日志文件名是 `yinxia.log` + 按大小轮转出来的 `yinxia.N.log`，不是原计划的
> `yinxia-YYYYMMDD.log`：按日期切分没法保证"总共只占 10MB"，而扫一万首歌的
> 那一天能写出几百兆。时间戳每一行里都有，文件名里那个日期并不值得用磁盘上限去换。
> 理由与接口见 §14.8。
>
> **核心默认不写日志**：`yx_init` 的 `paths_json` 里给了 `logDir` 才装。App 启动时
> 按上面的布局传 `<dataDir>/logs`；`ctest` 不传，于是测试进程里一个日志文件都不产生。

### 8.2 配置

```json
{
  "version": 1,
  "theme": "light",
  "volume": 0.65,
  "playMode": "repeatAll",
  "playbackRate": 1.0,
  "scanOnStart": true,
  "roots": ["D:\\Music"],
  "download": {
    "qualityTier": "losslessFirst",
    "concurrency": 3,
    "wifiOnly": true,
    "dir": "%USERPROFILE%\\Music\\Yinxia",
    "quotaBytes": null
  },
  "cache": { "dir": "" },
  "transcode": {
    "ffmpeg": "",
    "format": "mp3",
    "quality": "320k",
    "jobs": 4
  },
  "sources": { "jamendo": { "enabled": true, "clientId": "" } },
  "lyrics": { "online": true, "qq": { "enabled": true }, "lrclib": { "enabled": true }, "floating": false },
  "sync": { "enabled": false, "server": "", "cursor": 0 },
  "desktop": { "closeToTray": true, "trayHintShown": false, "customTitleBar": true },
  "web": { "enabled": false, "port": 8730 },
  "lastSession": { "trackId": "", "positionMs": 0, "queueIds": [], "queueIndex": -1 }
}
```

- 写入用「临时文件 + rename」，避免断电损坏。
- 未知字段保留（前向兼容）；缺失字段用默认值补齐后回写。
- `transcode.ffmpeg` 原来叫 `transcode.path`，指的是 `yinxia-convert` 的位置；§6.6 改成进程内调用之后不再需要它，这一项现在指 **ffmpeg 可执行文件**，空 = 按 `transcode.md` §6 自动查找。配置里的这几项只是「转换格式…」对话框的默认值，真正生效的是 `transcode.start` 的入参。
- 敏感项（同步 token）不写 JSON，放系统钥匙串（Windows Credential Manager / Android Keystore / iOS Keychain）。

> **落地注（2026-11-30，M5 收尾）**：typed 存取集中在
> `app/lib/config/app_config.dart`。已接字段及其消费方：
> `volume`/`playMode`/`lastSession`（M3，PlayerService 启动恢复）；
> `playbackRate`（P1 倍速，0.5–2.0，越界/坏值回 1.0；倍速按钮写，provider 构造时接上）；
> `scanOnStart`（main：有根目录就开扫，缺省开）；
> `watchFolders`（§8.2 表外的键，null = 按平台缺省：桌面开、移动端关；`folderWatcherProvider` 读，§6.1 落地注「监视」）；`playback.gapless`（缺省开）/ `playback.fade`（Windows 缺省开，其余平台缺省关）/ `playback.pauseOnUnplug`（缺省开）/ `playback.crossfade`（交叉淡化秒数，0–12，缺省 0 = 关，越界夹回范围；§6.3 落地注「交叉淡化」）由 `player_providers.dart` / `MediaControlsController` 构造时接上，设置页「播放」卡写。自动同步的键是 `sync.autoSync`（§6.7 补遗）；
> `download.dir`/`download.concurrency`（main：交给 `download.configure`，
> 没配就分别走平台默认 / 核心默认——手编 config.json 下次启动生效）；
> `download.qualityTier`（设置页「音质档位」写，发现页下载按钮读）；
> `transcode.ffmpeg`（设置页「转码」写，`transcodeFfmpegPathProvider` 读）；
> `transcode.format`/`transcode.quality`（「转换格式…」对话框开在上次的
> 选择上，「开始转换」时写回；缺省 `flac`——和对话框 v1 的内置默认一致，
> §8.2 示例里的 `mp3` 是示例不是默认）；`transcode.jobs`（对话框 start 时
> 随请求发给核心，不摆 UI）；`transcode.walkmanDir`（「导出到 Walkman」上次
> 选的设备目录，§6.6）；`sources.jamendo.clientId`（设置页「在线曲源」
> 写；`jamendoClientIdProvider` 的优先级是 `--dart-define` 盖板 > config）；
> `sources.order`（曲源优先级，字符串数组；读时丢未知 id、去重、漏掉的按
> 缺省顺序 `jamendo, archive` 补在后面）/`sources.<id>.enabled`（缺省开，
> 非 bool 回开）——都由设置页「在线曲源」卡写（P1 多曲源，§6.4）；
> `desktop.closeToTray`/`desktop.trayHintShown`（M7 托盘，§7.6：设置页「桌面」
> 卡写前者，`TrayController` 读前者、第一次藏窗口时写后者）；
> `desktop.customTitleBar`（自绘标题栏，缺省开，非 bool 回开；设置页「桌面」卡
> 写，壳启动时读，§7.1 落地注）；
> `web.enabled` / `web.port`（网页访问，§23.5：开关缺省**关**、非 bool 回关；端口
> 缺省 **8730**，存着的不是整数或不在 1024–65535 里读回缺省，写入时夹进范围。
> 设置页「网页访问」卡写两者，壳启动时读前者，`WebAccessController` 读后者）；
> `theme`（`dark` / `light` / `system`，**没存过 = `light`**（2026-12-10 起，之前回退
> `dark`），不认识的值也回 `light`；只有用户在顶栏主题菜单 / 设置页「外观」里选过
> 才会写进配置，`main` 启动时拿它 override `themeModeProvider`——§7.3 落地注
> 「缺省主题改成浅色」）。
> `lyrics.floating` / `lyrics.floatingLocked` / `lyrics.floatingDualLine` /
> `lyrics.floatingFontSize` / `lyrics.floatingX` / `lyrics.floatingY`（桌面悬浮
> 歌词，§7.8：开关缺省关、锁定缺省关、双行缺省开、字号缺省 44、位置缺省 -1 =
> 默认位置；设置页「歌词」卡和播放页写开关与锁定，其余由悬浮歌词窗口自己的
> 菜单 / 拖动改、控制器写回）。
> **没接的**：`roots`（库根
> 目录的唯一真源是 library.db，再写一份进 config 会两头真源打架）、
> `download.wifiOnly`/`quotaBytes`（移动端计费/限额，P2，透传）、
> `sync.*`（M8）。
> 另一条实现细节：`save()` 的文件 IO 用**同步**接口（`load` 同款）——真异步
> IO 在 testWidgets 的 FakeAsync 里永远悬着（§15.7 陷阱 4），widget 用例
> 就断言不了「点了保存 → 盘上真的有」；文件就几 KB，同步写不构成卡顿。
>
> **落地注（2026-12-10，改名被占用时重试）**：「临时文件 + rename」的最后一步在
> Windows 上偶尔失败——刚写出来的文件正被别的程序开着（杀毒软件的实时扫描、搜索
> 索引），改名报「拒绝访问」（errno 5）或「另一个程序正在使用此文件」（errno 32）。
> 全量跑用例时撞到过一次（`saved_downloads_test` 的二十笔连写），单跑就过。现在
> 这一步统一走 `core/atomic_file.dart` 的 `renameOverSync` / `renameOver`：这两种
> 错误等一下再试，间隔 20 / 30 / 50 / 80 / 120 / 200 ms（一共半秒），还不行才把最后
> 一次的错误抛出去；别的错误码（路径不存在、这个目录本来就写不了）不重试。接了
> 四处：`AppConfig.save`、已保存曲目的账本（`SavedDownloadStore._persist`）、在线
> 歌词缓存（`LyricsCache.storeEntry`）、备份导出（`BackupRepository.exportToFile`）。
> **没接的**：离线缓存、专辑导出、MFLAC 转换这几处「大文件的 `.part` 改名」——那里
> 失败会报成一次下载 / 导出 / 转换失败，用户可以重试，真有人撞上再说。占用本身在
> 用例里造不出来（Dart 打开文件时不拦别人改名），重试的逻辑是用会抛错的闭包验的
> （`test/core/atomic_file_test.dart`，含两条真的改名）。
>
> **落地注（2026-12-01，在线歌词）**：§8.2 表外的 `lyrics` 组——`lyrics.online`
> （缺省开；设置页「歌词」卡写，`lyricsOnlineProvider` 读）/ `lyrics.<id>.enabled`
> （`qq` / `lrclib`，缺省开，同一张卡写；非 bool 回开）。顺序**不做配置**，固定为
> `AppConfig.knownLyricsProviders`（`qq, lrclib`）——两家而已，前面那家中文歌覆盖
> 面好，后面那家兜底。AppConfig 是可变对象，设置页改完要 `ref.invalidate
> (lyricsOnlineProvider)` / `(lyricsServiceProvider)`。缓存不进 config，在
> `<数据目录>/lyrics/`（§6.2「在线歌词」）。

---

## 9. 构建与分发

### 9.1 仓库结构

```
G:\EvolMusic\
├─ app\                      # Flutter
│  ├─ lib\
│  │  ├─ main.dart
│  │  ├─ core\ffi\           # 手写绑定 + CoreClient（§15）
│  │  ├─ core\models\        # FFI 边界的 DTO（§15.5）
│  │  ├─ features\           # 实际已建：library / playback / playlist / transcode /
│  │  │                      #   downloads / discover / settings（settings =
│  │  │                      #   app.info 的 provider + diagnostics 的崩溃
│  │  │                      #   落盘/日志导出/启动提示，M7；player/sync 未建）
│  │  ├─ playback\           # playback_queue（队列规则，§6.3 落地注）+
│  │  │                      #   audio_backend（media_kit 封装）+
│  │  │                      #   player_service + player_providers（M3，§6.3）
│  │  ├─ config\             # app_config.dart（§8.2 typed 存取，M5 收尾全量
│  │  │                      #   接线见 §8.2 落地注）+ providers（appConfigProvider，
│  │  │                      #   main 启动期注入）
│  │  └─ ui\                 # §7 的正式 UI：app_shell（宽屏 rail + 窄屏 3 Tab，
│  │                         #   §7.1 落地注；快捷键 §7.5 落地注）/ theme /
│  │                         #   common\{views,actions,search_focus}（actions
│  │                         #   是共用的用户动作：加目录（三入口）+
│  │                         #   导出日志（设置页卡/启动崩溃提示），
│  │                         #   search_focus 是 Ctrl+F 的共享 FocusNode，M7）/
│  │                         #   library\{songs,albums,artists,folders}_page +
│  │                         #   {album,artist}_detail_page / settings_page
│  │                         #   （M5 收尾加了在线曲源/音质档位/转码/启动扫描，
│  │                         #   M7 加了日志卡）/
│  │                         #   playlist\{playlists,favorites,playlist_detail,
│  │                         #   add_to_playlist_dialog,recent}_page（M4，见 §11）/
│  │                         #   transcode\transcode_dialog（M6，见 §11）/
│  │                         #   discover\discover_page + downloads\downloads_page
│  │                         #   （M5，见 §11；M7 收尾加了按专辑分组 +
│  │                         #   存储占用 + 整组删除）/ playback\{player_bar,player_page}
│  │                         #   （M3 / M5 收尾，§7.1 落地注；桌面悬浮歌词的 Dart 一半是 playback/floating_lyrics.dart + lyrics_timing.dart，§7.8）
│  ├─ test\
│  ├─ tool\window_frame_check.ps1  # 自绘标题栏的真窗口验收（§7.1 落地注）
│  ├─ ffigen.yaml            # 只用于和手写绑定对拍，不参与构建（§15.1）
│  └─ pubspec.yaml
├─ core\                     # C++20
│  ├─ include\yx\ffi.h
│  ├─ src\{ffi,db,scan,meta,cover,download,transcode,util}\
│  ├─ src\sync\              # P1
│  ├─ third_party\{sqlite,taglib,curl,json,spdlog}\
│  ├─ tests\                 # Catch2
│  └─ CMakeLists.txt
├─ cli\                      # yinxia-convert
├─ server\                   # yinxiad + Web 静态资源（P1）
├─ docs\
├─ legacy\convert_to_mp3.py  # 参考实现（从仓库根移入）
├─ scripts\                  # dart_check.sh 已删（§15.7 功成身退注），目录留空
├─ .tooling\                 # 本机工具链与临时校验包，已 gitignore，脚本自会重建
└─ tools\                    # 构建脚本、图标、打包
```

### 9.2 构建

**核心（本地开发，Windows）**

```bash
cmake -S core -B build/core -G "Visual Studio 17 2022" -A x64 -DCMAKE_BUILD_TYPE=Release
cmake --build build/core --config Release -j
```

产物：`yinxia_core.dll`、`yinxia_core.lib`（静态）、`yinxia-convert.exe`。

> **落地注（2026-11-30，本机实际走的是 MinGW 而不是 MSVC）**：开发机上核心一直用 MinGW-w64 + Ninja 构建（`build/` 是 Debug + 单测，`build-notaglib/`、`build-nocurl/` 是降级分支）。打 Windows 包另开一个 Release 目录：
>
> ```bash
> PATH="/c/mingw64/bin:$PATH" cmake -S . -B build-release -G Ninja -DCMAKE_BUILD_TYPE=Release \
>   -DYINXIA_BUILD_TESTS=OFF -DYINXIA_BUILD_CLI=OFF
> PATH="/c/mingw64/bin:$PATH" cmake --build build-release -j 8
> pwsh -File tools/build-windows.ps1
> ```
>
> - `core/CMakeLists.txt` 给共享库 `yinxia_core` 在 MinGW 下加了 `-static`（Release/MinSizeRel 再加 `-s` 去符号）：libgcc / libstdc++ / winpthread 静态进 dll，导入表只剩系统 dll 和 UCRT（`api-ms-win-crt-*`，Win10 自带），**不用再随包带 `libgcc_s_seh-1.dll` 那三个**。只动共享库——tests/cli 链静态库，FFI 边界只有 C ABI，dll 自带一份 C++ 运行时不跟谁冲突。体积：Release 去符号 7.2 MB；`build/` 的 Debug 版 129 MB（带调试信息，别拿去发）。
> - `app/windows/CMakeLists.txt` 的 install 段把核心 dll 拷进 bundle（和 `yinxia.exe` 同目录，§15.5 loader 的「裸库名」候选直接命中）。默认取 `build-release/core/libyinxia_core.dll`，没有就退到 `build/core/`；都没有只打 WARNING 不失败（`flutter run` 从 `app/` 起，loader 还会回退 `../build/core`）。要换别的产物用 `-DYINXIA_CORE_DLL=<路径>`（缓存变量）。
> - 本机 Windows 构建用 `tools/build-windows.ps1`。脚本通过独立的 Flutter 配置将构建目录设在 `G:\YinXia\PC\.flutter-build`，构建成功后关闭该交付目录中的运行实例、复制并校验完整的运行目录。入口是 `G:\YinXia\PC\yinxia.exe`；原生启动程序、`data/app.so` 及依赖 DLL 共同组成便携版。CI 继续使用 Flutter 的默认输出路径。
> - MSVC 那条路（上面的代码块）没删：Inno Setup 正式打包（M9）时再定用哪个工具链出 dll；loader 两个文件名都认（§15.5）。
>
> **CI（2026-11-30 落地，`.github/workflows/windows.yml`）**：GitHub Actions 把上面这套原样搬上 `windows-2022` runner。
>
> - 触发：push 到 `main`、PR、手动（workflow_dispatch）；推 `v*` 标签（`git tag v0.1.0 && git push origin v0.1.0`）额外把包打成 `yinxia-windows-x64-<tag>.zip` 挂到 GitHub Release。同一 ref 连推只跑最后一次（concurrency）。
> - 步骤：MSYS2 UCRT64（GCC + CMake + Ninja，和开发机同一套 UCRT 工具链）→ `build/` Debug 跑 ctest → `build-release/` 出打包 dll → Flutter 3.50.1 `analyze` + `test` → `flutter build windows --release` → 上传 Release 目录为 Artifact `yinxia-windows-x64`（压缩后约 24 MB，Actions 运行页底部下载）。全程约 16 分钟。
> - `v0.2.0` 是 Windows 专版，版本号为 `0.2.0+2`。标签触发 Windows 测试、安装包冒烟和 GitHub Release，发布安装包与便携 ZIP。`.github/workflows/android.yml` 对此标签加了排除规则，Android 的 `main` 和 PR 构建照常执行。
> - `v0.3.0`（2026-12-07，版本号 `0.3.0+3`）起同一个标签两个平台一起发：Windows 的安装包和便携 ZIP 第一次带上 QQ 音乐下载器（§6.5，CI 里先跑 `tools/prepare-qqmusic-downloader.ps1` 再打包，安装包冒烟顺带跑下载器自检），Android 把三个 ABI 的 APK 挂到同一个 Release（`android.yml` 的排除规则只排除 `v0.2.0`）。两个 workflow 各自调一次 `softprops/action-gh-release`，按标签找 Release：没有就建，有了就往上追加文件（先跑完的建，后跑完的补）。
> - **发布页的说明就是标签附注（2026-12-07，`v0.3.0` 发出来才发现发布页的说明是空的）**：`softprops/action-gh-release` 不会自己拿标签附注，`v0.3.0` 的说明是发完以后用 `PATCH /repos/<owner>/<repo>/releases/<id>` 补上去的。现在两个 workflow 在发布步骤之前都多一步「写出发布说明」：把附注写进 `release-notes.md`，发布步骤用 `body_path` 带上。坑：`actions/checkout` 对标签取的是 `+<提交>:refs/tags/<标签>`，仓库里的标签引用直接指向提交、不带附注，这时 `git tag -l --format='%(contents)'` 给出的是**那条提交的说明**（篇幅差不多，看着像那么回事，其实是错的）；要先 `git fetch --depth=1 origin +refs/tags/<标签>:refs/tags/<标签>` 再读。Windows 那一步用 `shell: bash`，让 UTF-8 的附注按字节落盘、不经过控制台编码；轻量标签没有附注，写成空文件。**所以打标签一律用 `git tag -a`，附注正文按 Markdown 写**（要点每条一行、以 `- ` 开头；连着几行不加空行会被排成一段），它会原样出现在发布页上。这几步只在推标签时才走到，`v0.3.0` 之后的第一次发版才会头一回在 CI 里真跑；在那之前改了它们，要照 `v0.3.0` 的办法手工补发布页的说明。
> - `flutter test` 用 `YINXIA_CORE_LIB` 显式指向 `build/core/libyinxia_core.dll`：显式路径不回退（§15.5），dll 缺了直接报错，而不是让端到端组按 `coreLibraryAvailable` 静默整组跳过。PATH 垫 `ucrt64/bin` 是给假 ffmpeg 的（它动态链 libstdc++）。
> - 首跑暴露的两处「只在开发机上碰巧成立」，都已修：① vendored curl 的 `USE_NGHTTP2` 默认 ON 且找到就用，MSYS2 装 cmake 时顺带装了 nghttp2 → 动态导入链接失败，现已显式关（`core/CMakeLists.txt`，可选依赖全部显式关，构建结果不随机器变）；② 假 ffmpeg 用 `main(char**)` + `ofstream(string)`，按 ANSI 代码页解释参数和路径，zh-CN(936) 上中文碰巧能过、runner 的 en-US(1252) 上变 `?`，改成 `GetCommandLineW` + 宽路径（`core/tests/fake/fake_ffmpeg.cpp` 文件头）。**教训：核心里任何接触命令行/文件路径的代码都要走宽字符 API，别依赖系统代码页**——CI 的 1252 环境正好是这条规则的守门员。
>
> **iOS**（2026-12-08）：开发机编不了，核心的交叉编译、链进 App、出未签名 IPA 和模拟器冒烟都在 `.github/workflows/ios.yml` 的 macOS 机器上做，见 §20.3。

**Flutter**

```powershell
pwsh -File tools/build-windows.ps1
```

绑定是手写的，**没有代码生成这一步**（§15.1）。本机 Flutter 已升到 3.50.1，直接 `flutter analyze` + `flutter test`；`dart_check.sh` 已删（§15.7）。

**依赖策略**

- SQLite：amalgamation 源码入库，随核心编译。
- TagLib：源码入库，选择 MPL 许可分支以允许静态链接；保留 LICENSE。
- libcurl / nlohmann-json / spdlog：源码或固定版本的子模块，锁版本。
- libmpv：由 `media_kit_libs_*` 随 Flutter 插件分发，核心不链接。
- ffmpeg：仅 `yinxia-convert` 需要，随安装包附带 `ffmpeg.exe`（约 80 MB，计入桌面体积）。

**Android**

- `core` 用 CMake 编成 `libyinxia_core.so`，放入 `android/app/src/main/jniLibs/arm64-v8a/`（v1 只出 arm64，减小包体）。
- `yinxia-convert` 不随 Android 分发（FR-3.11）。

**安装包**

- Windows：Inno Setup，安装到 `%LOCALAPPDATA%\Programs\Yinxia`；附开始菜单、可选开机自启（默认关）。
- Android：签名 APK 侧载；`applicationId = com.yinxia.app`。
- iOS：P1，XCFramework + 自签；免费证书需 7 天重签，见需求 §9.1。
- Web/NAS：`yinxiad` 单文件 + 静态资源。

> **落地注（2026-11-30，M9 安装包 + 图标）**
>
> - 脚本：`app/installer/yinxia.iss`（UTF-8 **带 BOM**，Inno 6 才认；文中
>   中文全是界面文案，别存成 GBK）。`PrivilegesRequired=lowest` + 
>   `ArchitecturesAllowed=x64compatible`（Inno 6.3 起的写法）：纯用户安装、
>   不弹 UAC，卸载条目也在 HKCU。开始菜单项用 `{group}`（`DisableProgramGroupPage=yes`
>   时它就是 `{autoprograms}\音匣`）；桌面图标和开机自启各是一个可选任务，
>   都**默认不勾**；自启写 `HKCU\...\Run`，任务没选就不写、卸载时
>   `uninsdeletevalue` 删掉。
> - 升级 / 卸载前先 `taskkill /F /IM yinxia.exe`（`[Code]` 的
>   `PrepareToInstall` / `CurUninstallStepChanged`）：这是常驻托盘的库里唯一
>   一个自己占着 exe 的进程，不结束它 Inno 只能弹「文件正在使用」。`[Setup]`
>   里 `CloseApplications=no`——Restart Manager 不认识它，交给它只会多一次
>   「请关闭程序」。
> - **不碰用户数据**：`%APPDATA%\Yinxia`（library.db、config.json、logs\、
>   crash\、下载目录）在升级 / 重装 / 卸载后原样保留，`[UninstallDelete]`
>   一项都没写。彻底清理让用户自己删这个目录，安装包不替用户做这个决定。
> - 版本号不写死在脚本里：`#define AppVersion` 缺省 `0.1.0`，CI 从
>   `app/pubspec.yaml` 取 `version:` 的 `+` 前半段，用 `/DAppVersion=` 传进去；
>   推 `v*` 标签时 CI 先核对「标签 == `v<pubspec 版本>`」，不一致直接红（首发
>   `v0.1.0`，2026-11-30 起 pubspec 是 `0.1.0+1`）。设置页「关于」读
>   `lib/app_version.dart` 的常量，`test/app_version_test.dart` 钉住它和 pubspec 一致。
>   **发新版的顺序**：改 pubspec `version` + `app_version.dart` → 提交推 main →
>   `git tag vX.Y.Z && git push origin vX.Y.Z`；
>   产物 `app/build/installer/yinxia-<版本>-setup.exe`。`BundleDir` 同理
>   （缺省 `..\build\windows\x64\runner\Release`，相对 `.iss` 所在目录）。
> - 本机没装 Inno Setup（安装它要管理员），所以**编译验证放在 CI**：
>   `windows.yml` 每次 push 都 `choco install innosetup -y` 然后跑一遍 ISCC
>   （报语法错就在这次 push 上红，而不是等到打 tag），安装包始终作为
>   Artifact `yinxia-windows-installer` 上传，只有 `v*` 标签才挂进 Release。
> - CI 里还有一遍**静默安装冒烟**：`/VERYSILENT` 装到 runner 的
>   `%LOCALAPPDATA%`，断言 exe 落位、启动后进程活着、`%APPDATA%\Yinxia\logs\yinxia.log`
>   写出（§8.1 轮转日志的真实位置；**不是** `%APPDATA%\Yinxia\yinxia.log`，
>   2026-11-30 第二次跑 CI 就栽在这少掉的一层 `logs\` 上），再静默卸载断言
>   exe 没了。没用界面点击，runner 上也没别的实例干扰。
> - 冒烟顺带逼出一条**打包期真问题**（2026-11-30 第三次跑 CI）：进程活着、
>   窗口都在，核心却报「找不到核心库」，而 `libyinxia_core.dll` 明明和
>   `yinxia.exe` 并排。原因是 `library_loader` 当时只给**裸库名**，能不能
>   找到全看 Windows 的 DLL 搜索顺序（cwd / 应用目录 / PATH）——从资源管理器
>   双击时 cwd 恰好是 exe 目录所以本机没事，换个拉起方式就翻车。现在
>   Windows 上第一候选是 `resolvedExecutable` 旁边的绝对路径，裸名退到后面
>   只留给 Android 的 nativeLibraryDir；`CoreLibraryNotFound` 也改成逐条列出
>   每个候选各自的失败原因（只看最后一条会把人带到开发目录上去）。
> - 改完绝对路径仍是 126——逐条错误一出来就看清了：dll 就在那，是**它的
>   依赖**缺了。CI 编出的 `libyinxia_core.dll` 比本机多导入一个 `libz-1.dll`：
>   vendored curl 的 `CURL_ZLIB/BROTLI/ZSTD` 是 `set(... CACHE STRING "AUTO")`
>   而不是 `option()`，curl 声明 `cmake_minimum_required(3.18)` 使 CMP0126 为
>   OLD，cache 项一创建就把我们设的同名普通变量 `OFF` 删了，回落 AUTO，捡到了
>   MSYS2 里的 zlib/brotli/zstd（开发机没装，所以从没暴露）。修法三层：
>   `core/CMakeLists.txt` 在 curl 子树前设 `CMAKE_POLICY_DEFAULT_CMP0126 NEW`；
>   `add_subdirectory` 之后读 curl 目录里的 `HAVE_LIBZ/HAVE_BROTLI/HAVE_ZSTD/
>   USE_NGHTTP2/HAVE_LIBIDN2/USE_LIBSSH2/USE_LIBPSL`，任何一个为真就配置期
>   `FATAL_ERROR`；CI 的「核心 Release dll」步骤再用 `objdump -p` 核导入表，
>   只许系统 dll（`kernel32/advapi32/bcrypt/crypt32/iphlpapi/secur32/ws2_32/
>   user32/shell32/ole32/api-ms-win-*`）。
> - 中文语言文件入库（`app/installer/languages/ChineseSimplified.isl`，取自
>   jrsoftware/issrc，见同目录 README）：Inno 的静默安装只装编译器本体、
>   **不带** `Languages\*.isl`，引用 `compiler:Languages\...` 在这类机器上直接
>   编译失败——2026-11-30 第一次跑 CI 安装包就栽在这（`couldn't open include
>   file`）。顺带把各 action 升到 Node 24 运行时的版本，消掉 runner 的 Node 20
>   弃用提示（那只是提示，不是失败原因）：`checkout@v5`、`upload-artifact@v6`
>   （v5 仍是 node20）、`action-gh-release@v3`；`setup-msys2@v2` 已是 node24，
>   `flutter-action@v2` 是 composite 不涉及。Release 的 `files:` 用
>   `app/build/installer/*-setup.exe` 通配——产物名是 `Yinxia-…`（大写 Y，
>   来自 `AppNameLatin`），gh-release 的 glob 区分大小写，写死小写会悄悄漏传。
> - 应用图标：`app/tool/gen_icon.dart`（纯 Dart，`dart run tool/gen_icon.dart`）
>   绘制圆角渐变底与白色均衡器条，8×8 超采样、预乘 alpha，一次生成
>   `windows/runner/resources/app_icon.ico`（16/20/24/32/40/48/64/256，≤64 走
>   32-bpp DIB、256 走 PNG 条目）和 Android 五档 mipmap；小尺寸换 3 根粗条、
>   去内边距，不然 16px 下糊成一片。Windows 用亮红到深红的渐变，任务栏、
>   资源管理器、窗口、托盘和安装器共用该 ICO。Android mipmap 继续使用绿色。
>   改配色在 `gen_icon.dart` 顶部调常量后重新生成图标。
> - ffmpeg **暂不随包**（`ffmpeg` 那条约 80 MB 的依赖还没定版本与再分发授权）：
>   转码目前要求用户自备，设置页可填路径（§6.6）；补进来的位置是 `[Files]`
>   加一行。


### 9.3 开发约定

- C++20；`clang-format`；核心内用返回码/`Result<T>`，异常只在最外层捕获。
- Dart：`flutter_lints` + `analysis_options.yaml`；禁止在 `build()` 里做 IO。FFI 边界的模型**手写**，不用 `freezed`（理由见 §15.5）；UI 状态类将来要不要用 freezed 是另一个问题，到时候再定。
- 提交前：`cmake --build` 零警告（`-Wall -Wextra`）、`ctest` 全绿、`flutter analyze` 零 issue（Flutter 没升上去就跑 `bash scripts/dart_check.sh`）、相关测试通过。改过 `meta/` 或 `cover/` 的话顺手跑一次降级构建（§16.6）。
- 仓库当前不是 git 仓库，开工前先 `git init`，加入 `.gitignore`（`build/`、`.dart_tool/`、`*.db`、`covers/`、`logs/`、`legacy/__pycache__/`）。（已完成，见 §13.3。）
- 日志中禁止出现完整文件路径以外的个人数据；不上传任何统计数据。

---

## 10. 测试策略

### 10.1 C++（Catch2）

- **扫描**：临时目录构造 flac/mp3/wav + 乱码标签 + 无标签 + 加密后缀；验证增量跳过、删除清理、封面去重、标题兜底、取消。
- **DB**：迁移 0→N、外键级联、墓碑、分页查询、`change_log` 写入。
- **分数索引**：随机 1000 次插入/移动的性质测试；边界（首、尾、相邻）。
- **同步合并**：LWW 冲突表逐条用例；重复推送幂等；断网重连游标。
- **下载**：本地 HTTP 测试桩，验证 Range 续传、206 缺失回退、大小校验、取消。

### 10.2 Dart

- **队列/播放模式**：四种模式的 next/previous、随机可回退、首曲 previous 环绕、3 秒规则。**已落地**（2026-11-29，`app/test/playback/playback_queue_test.dart`，13 条，纯逻辑不碰 DLL）：`PlaybackQueue` 在 `lib/playback/playback_queue.dart`，§6.3 的队列规则全在这一层——`next({auto})` 区分自然播完与手动 ⏭（单曲循环只拦前者）、shuffle 保存序列所以 previous 原路回退、`requestPrevious(positionMs)` 裁定 3 秒规则。PlayerService（M3）拿它驱动 media_kit，不再各自实现一遍规则。
- **Provider**：`PlayerService`、`JamendoSource`（用录制的 JSON 固定样本）。
- **Widget**：空状态、列表行、播放栏、下载队列；`golden` 仅用于关键页面，避免维护成本。**已落地的第一批**（2026-11-29，`app/test/ui/songs_page_test.dart` + `app/test/widget_test.dart`）：空状态、扫描后的列表行、表头排序往返，对着真 DLL + 临时目录跑（同下面「契约」一节的立场）；外加 main.dart 启动错误分支两条。**M4 的第二批**（2026-11-29，`app/test/ui/playlist_pages_test.dart`）：点红心 → 「我喜欢的」出现该曲、⋯ 菜单新建歌单 → 详情 → 移除条目、播放历史（同一首两遍）→ 折叠成一行且最近在前 → 清空回空状态，同样对真 DLL；拖拽排序不在 widget 层测（手势模拟脆，moveItem 的邻居语义在 `repositories_test` 的数据层用例里验）。**M6 的一条**（2026-11-29，`app/test/ui/transcode_dialog_test.dart`）：转换对话框表单 → MP3 → 开始 → 完成总结 → 关闭，对真 DLL + 构建树里的假 ffmpeg（`transcodeFfmpegPathProvider` 注入）；等 `transcode.done` 事件用 §15.7 陷阱 3 的 `runAsync` 模式——FakeAsync 不泵原生端口消息，纯 `pump` 等不到事件。**M5 的第三批**（2026-11-29，`app/test/ui/discover_page_test.dart` + `app/test/ui/downloads_page_test.dart`，共 8 条）：发现页——推荐流渲染（标题/许可简称/试听灰占位/不可下载置灰）、搜索换结果 + 清空回推荐流（缓存命中不再发请求）、风格标签切换、clientId 没配整块不展示，前四条挂假 HTTP 不加载 DLL（曲源层本来不过 FFI，§6.4）；点下载那条对真 DLL：resolveDownload → enqueue → snackbar，队列里查回 sourceId/remoteId/许可。下载队列页——空队列指引、排队 → 取消 → 删记录（不 configure，start 栅栏关着，全程不碰网络；pause/resume/cancel/remove 不发事件，页面操作后自己 invalidate）、configure 放行 + 死端口 → 失败原因上屏 + 「重试」按钮（等 `download.error` 事件用 §15.7 陷阱 3 的 runAsync 模式）。播放栏的 widget 用例等 M3 的 UI。**M3 的第四批**（2026-11-29，`app/test/playback/player_service_test.dart` 16 条 + `app/test/ui/player_bar_test.dart` 5 条 + 发现页试听 1 条，共 22 条）：PlayerService 状态机全走假后端（`test/playback/fake_audio_backend.dart`，立场见 §6.3 落地注——和 CoreClient 不建 fake 相反，这里的分歧风险是状态机不是跨语言契约）——点行入队 loading→playing/记历史、startIndex、toggle 暂停写断点、3 秒规则两分支、手动 next 穿透单曲循环、sequential 播完即停、进度 5s 节流（4999 不写 5000 写）、resolvePath 为 null（曲目移出库）→ 通知 + 自动下一首、open 两种失败形态（抛 / errors 流——后者是 media_kit 真行为）、连环失败跳到队列尽头停 error、播放中途解码错误、切歌即写断点 + lastSession、restoreSession 停在断点不自动播、音量 音量控制值直传 + 越界钳制、试听清队列不记历史。播放栏 widget 5 条：空态（四个控制全禁用）、播放中图标切换 + toggle + 下一首、模式按钮四态循环、进度/时长 mm:ss、队列面板点行跳曲——FakePlayer（`test/fake_player.dart`）把假后端 service 做成 overrides 共享件，AppShell 级的旧用例（songs/playlist/transcode）也拼上它（壳挂了播放栏，不 override 会去构造真 media_kit Player）。发现页的试听 1 条：点试听 → `playStream` 把流地址交给后端（§6.4：不走队列/历史）。**M5 收尾的第五批**（2026-11-30，共 17 条）：`app/test/ui/app_shell_mobile_test.dart` 4 条对真 DLL——窄屏四 Tab（发现/音乐库/播放列表/我的，播放栏压在导航栏上）、音乐库 ChoiceChip 切 歌曲/专辑/艺术家、发现/播放列表两个 Tab 的页面、我的四入口 push 详情页 → BackButton 回来落地页还在；`app/test/ui/player_bar_test.dart` 加 1 条——点播放栏封面进全屏播放页（覆盖路由下栏还在树里，同文案两份是预期），pageBack + 泵完出栈动画后回一首；`app/test/config/app_config_test.dart` 7 条纯逻辑不碰 DLL——全字段默认值、坏 JSON 给默认且首次 save 修复、全字段往返落盘、未知键与兄弟键原样保留、错类型回默认、并发钳 1–6、forTesting 空操作；`app/test/ui/settings_page_test.dart` 4 条不加载 DLL（SettingsPage watch 的 FutureProvider 没有 override 时进错误视图，页面照常 build，不断言那两块）——clientId / 音质档位 / ffmpeg 路径 / 启动扫描，每条都断言「改了 → 重新 load 盘上真有」（`AppConfig.save()` 同步 IO 的红利，§15.7 陷阱 4），视口 800×2400 竖长让整页 ListView 全量建行（ListView 折叠线以下的行不 build，finder 摸不到）；`app/test/ui/transcode_dialog_test.dart` 加 1 条对真 DLL——对话框默认值取 config.json 上次的选择（mp3 种进去开在 MP3 上），开始后写回 flac（FLAC 不动 quality 字段）——`FakePlayer.overridesWith(config)` 注入真文件 AppConfig。**M7 的第六批**（2026-11-30，`app/test/features/settings/diagnostics_test.dart` 6 条纯逻辑 + 设置页 2 条 widget）：exportLogs 拷 `yinxia*.log` 与 crash 记录（杂文件不搬）、两边目录缺/空返回空表且**不建目标目录**、CrashLog 落盘 + 留 10 份删最旧 + 坏目录不抛（崩溃处理器不能再炸）、install 后 `FlutterError.reportError` 落盘（原钩子保存恢复）；widget 两条测日志卡的可用/禁用形态——点「导出日志…」会开系统目录选择器（平台通道，出不了 testWidgets），搬运逻辑全在纯 IO 用例里测。**M7 的第七批**（2026-11-30，`app/test/ui/shortcuts_test.dart` 5 条，对真 DLL）：←/→ ±5 秒（没在播不动、位置钳 0..duration）、↑/↓ 音量 ±5% 钳 0..1（连按顶到 1 不越界）、Ctrl+F 聚焦当前分区搜索框、Ctrl+F 在没有搜索框的分区（播放列表 Tab）切回歌曲页再聚焦、Esc 焦点在搜索框里时清空。Ctrl+O/Ctrl+Q 不在列——一个开系统目录选择器、一个 `exit(0)`，都不能在 testWidgets 里真按（§7.5 落地注），行为本身（addMusicFolder 三入口共用、PlayerService.shutdown）由 M5/第四批与代码注释覆盖。PlayerPage 的 Esc 返回改在第四批「点封面进全屏播放页」用例的收尾按 Esc（原 pageBack 改掉，收尾断言不变）——push 完不点页内任何东西直接按，正好回归 §7.5 落地注里 body 垫 autofocus Focus 那条。**M7 的第八批**（2026-11-30，共 5 条）：`app/test/features/settings/diagnostics_test.dart` 加 3 条纯逻辑——previousCrashes 只报没记过账的 flutter-\*.txt（别的文件/空目录不报）、记账后不再报且新文件只报新的、记账对坏路径/空名单不抛（启动路径不能炸）；`app/test/ui/crash_prompt_test.dart` 2 条对真 DLL（appInfo 盖成临时 dataDir、crash\ 里种记录）——弹引导 + 「知道了」记账收摊（断言 `.seen` 落盘、文件本体还在）、「都记过账 → 不弹」。「导出日志…」按钮会开系统选择器，widget 层不真按（同日志卡的立场），exportDiagnostics 的搬运在纯 IO 用例里测。键事件直接给焦点树（`sendKeyEvent`，不走 tap 的 hit-test）；焦点必须真落在壳里——这也是 §7.5 落地注里「包整个 Scaffold」的那条 bug 的用例化：点过底部 Tab 后焦点在导航栏上，只包 body 的快捷键接不到事件。**M7 的第九批**（2026-11-30，共 10 条，下载页「存储占用 + 按专辑删除」）：`app/test/features/downloads/album_groups_test.dart` 5 条纯逻辑不碰 DLL（dart:io 真文件真 stat）——分组键是 (artist, album) 原始串对（两个空串自己成「未知」组，展示名才兜底）、组序 = 首次出现位置且组内保序、tasks 不可变；占用语义——只 stat done 且 filePath 非空的行、文件被删了 doneCount 照算占用算 0 不抛（标签写回让成品比 bytesDone 大，§6.5，所以用字节数不等的假文件钉住「stat 而非 bytesDone」）；`app/test/core/models/download_models_test.dart` 加 2 条纯逻辑——`AlbumRemovalResult.fromJson` 读三计数、降级载荷全 0；`app/test/features/download_repository_test.dart` 加 2 条对真 DLL——removeAlbum 整组清掉别组不动（入队即排队没文件可删，filesDeleted=0）、空串键组照样可删、没匹配返回全 0 不抛；`app/test/ui/downloads_page_test.dart` 加 1 条对真 DLL——组头（专辑名 / 艺术家 · N 首 / 没文件不显占用）、组头的扫帚按钮先弹确认（取消什么都不发生）、真删后整组连同组头收掉而别组毫发无损、没删到文件按记录数报账（「已移除 2 条任务记录」）；这条同样不 configure（start 栅栏关着）离线测，「连文件删」那条路由核心侧假 HTTP 钉（test_download_manager.cpp），removeAlbum 不发事件、页面操作后自己 invalidate（同 _actions 的立场）。
- **契约**：`CoreClient` 的 JSON 编解码与错误映射。

关于最后一条：v0.1 写的是「FFI 层用 fake core 实现」，实现时**没有建 fake**，分成了两类用例：

- **纯逻辑**（`core_envelope_test.dart`、`models_test.dart`、`download_models_test.dart`，共 43 条）不碰 `dart:ffi`，信封拆解和模型映射本来就是纯函数，在任何机器上都能跑。`features/discover/` 的在线曲源层再加 45 条同类（§6.4 落地说明：那一层不过 FFI）；`features/downloads/album_groups.dart` 的分组与占用 stat 又加 5 条同类（dart:io 真文件，§7.2 落地注）。
- **端到端**（`core_client_test.dart`、`core_methods_test.dart`、`repositories_test.dart`、`download_repository_test.dart`、`transcode_repository_test.dart`，共 58 条）直接加载**真的** `libyinxia_core.dll`，在临时目录上建真库、写真 WAV、扫真目录。

不做 fake 的理由：这一层的全部风险都在「Dart 的理解和 C++ 的实现是否一致」上——指针所有权、错误码字符串、字段类型、事件时序。fake 是按 Dart 的理解写的，它只会把这些分歧一起复制一遍，然后全绿。`history.record` 的 id 类型（§5.1）就是一个 fake 必然测不出来的例子。代价是没构建过核心的机器上这些用例会整组跳过（跳过理由里写了怎么让它们跑起来）。

验证入口：`PATH="/c/mingw64/bin:$PATH" flutter test`（垫 MinGW 运行时加载 DLL，§15.7）。

### 10.3 跨层

- `yinxia-convert`：迁移 `legacy/convert_to_mp3.py` 的 19 个测试（当前全部通过），保证行为等价；再补 NDJSON 逐行解析测试与退出码测试。
- 集成：Windows 上 `flutter test integration_test`，启动真实 App，注入临时库，点播一首 → 断言状态与 UI。
- 手工验收：1 万首扫描耗时/内存、连续播放 4 小时、下载 50 首断网续传、转码整目录、移动端后台/锁屏。

---

## 11. 里程碑

| 阶段 | 内容 | 验收标准 | 依赖 |
|---|---|---|---|
| M0 文档 | requirements v0.3、design v0.2、transcode 定稿；`git init` | 三份文档无互相矛盾 | — |
| M1 骨架 | 仓库结构、CMake、核心 `yx_init/yx_call`、Flutter 壳、FFI 打通、日志/配置 | App 启动显示空状态；`app.info` 返回正确 | M0 |
| M2 音乐库 | 扫描、标签、封面、SQLite、歌曲/专辑/艺术家视图、搜索、增量 | 1 万首正确入库，二次启动 <3s | M1 |
| M3 播放 | media_kit、队列、四种模式、状态恢复、快捷键、播放历史 | 连续 100 首无中断，进度/音量正确 | M2 |
| M4 组织 | 收藏、播放列表、拖拽排序、最近播放 | 重启后数据保持；同步字段齐全 | M2 |
| M5 在线 | Jamendo 搜索/试听、下载队列、续传、入库、许可展示 | 下载 50 首，断网后可续；文件带标签封面 | M3 |
| M6 转码 | `yinxia-convert`、App 内转换对话框、进度、错误汇总 | 200 首整目录转换成功；与参考实现行为一致 | M2 |
| M7 打磨 | 空状态、异常、性能、托盘/媒体键（可选）、日志导出 | 冷启动 <2s，滚动 60fps | M3–M6 |
| M8 Android | SAF 导入、后台播放、通知栏、仅 Wi-Fi、布局适配 | 真机全流程可用 | M7 |
| M9 打包 | Inno Setup、APK 签名、图标、版本号 | 干净机器双击可用 | M8 |
| P1 | iOS、多曲源、同步（yinxiad）、NAS 服务模式、Walkman 预设 | 按需求第 7/8 章验收 | M9 |

> 顺序原则：先把「库 + 播放」打磨到位，再加在线与下载；同步只预留 schema，不提前实现。

**进度（2026-11-30）**：M0 ✅；M1 的核心侧 ✅（CMake、`yx_init/yx_call`、FFI 打通、Dart 接入层、按需日志——`util/log` 的轮转文件日志已落地，`yx_init` 传 `logDir` 即启用，配置那一半仍留在 Dart 侧 §8.2，见 §14/§15），`app.info` 已经能从 Dart 调通；Flutter 已升到 3.50.1，`flutter analyze` 零 issue、`flutter test` 267 条全绿，**M1 已盖章**（2026-11-30 开了开发者模式，`flutter build windows --release` 出的 bundle 拷到仓库外直接启动：核心加载、建库写日志、空状态页正常——§9.2 落地注、§13.3）；M2 的核心侧 ✅（扫描、标签、封面、SQLite、三种视图、搜索、增量全部实现并有用例），**UI 第一版也已落地**——§7.1 壳（桌面导航栏 + 移动端底部 Tab）、§7.3 深色主题 token、歌曲/专辑/艺术家/文件夹/设置五页、providers 联动（`library.changed` → 自动刷新）、§7.4 空状态 + 侧边栏扫描进度，**专辑网格也已接真封面**（2026-11-29 给 `cover.get` 补了 coverId 分支，`Album.coverId` 直取 160px 缩略图，`albumCoverProvider` 按 id family 化，取不到落 §6.2 第四级占位图）；M2 UI 还欠的：无——**M2 的 UI 收尾完成**（2026-11-29：`library.tracks.query` 的 filter 补了专辑/艺术家精确键，专辑详情页大头图 + 曲目表、艺术家详情页按专辑分组的曲目列表都已落地）；M3 的核心侧只做了播放历史与断点（播放器本身在 Dart 侧）；**M3 已整块落地**（2026-11-29：`lib/playback/audio_backend.dart` 把 media_kit 关在 `AudioBackend` 抽象后面，`MediaKitAudioBackend` 是唯一真实现、测试用假后端（立场注见 §6.3）；`lib/playback/player_service.dart` 的状态机（Idle/Loading/Playing/Paused/Error）拿 `PlaybackQueue` 驱动，进度 5s 节流 + 切歌/暂停/退出即写，音量线性存储 + 播放器侧 音量控制值直传，open 失败（抛 / errors 流两种形态——后者是 media_kit 真行为）→ 通知 + 自动下一首、连环失败循环跳到底，`playStream` 是 §6.4 试听入口；`lib/config/app_config.dart` 落了 §8.2 的最小字段（version/volume/playMode/lastSession，未知键透传保留、写盘 tmp+rename、坏文件给默认值），`main.dart` 启动期 `MediaKit.ensureInitialized` + `AppConfig.load` + override + `restoreSession`（停在断点不自动播）；`lib/playback/player_providers.dart` 拼装真后端 + 三个持久化回调（recordPlay 后 invalidate 最近播放——history 不发事件）+ `playTrackList` 共用入口；`ui/playback/player_bar.dart` §7.1 播放栏（封面 160 档/标题/⏮▶⏭/四态模式循环按钮/可拖进度/桌面音量拖完才写 config/队列面板点行跳曲），桌面挂在内容列末端、窄屏压在底部 Tab 上，notices 提示流在壳里接 SnackBar；桌面快捷键（空格 toggle、Ctrl+←/→ 切歌，CallbackShortcuts + autofocus，输入框有焦点时按键先被输入框吃掉）；点行播放接了六个列表——歌曲页（表格式行 + 窄屏两行式）、专辑详情、艺术家详情、我喜欢的、最近播放、歌单详情（在线占位条目不可点，本地条目按视图序入队）；发现页试听按钮接通 `playStream`；16 条状态机 + 5 条播放栏 + 1 条试听用例见 §10.2）；**M4 的核心侧 ✅（收藏、歌单、分数索引排序），UI 也已落地**（2026-11-29：我喜欢的页、歌单列表页、歌单详情页（`ReorderableListView` 拖拽 → `playlist.moveItem` 的 before/after 邻居语义）、歌曲页红心列 + ⋯ 菜单「加入歌单」对话框，壳的 rail/导航已接；`favorite.*`/`playlist.*` 不发事件，UI 改完显式 invalidate（`features/playlist/providers.dart` 文件头有落地注）；widget 级端到端 2 条：红心 → 我喜欢的、⋯ → 新建歌单 → 详情 → 移除）；**M4 的「最近播放」页也已落地**（2026-11-29：`features/playback/providers.dart` 的 `recentPlaysProvider` 读 `history.list`（倒序）+ 逐条 `tracks.get`，同曲折叠是展示层决策（核心只追加不去重，`repo_history` 注释里明确留给 UI），已移出库的条目跳过；`ui/playlist/recent_page.dart` 列出曲目 + 最近播放时间（当年省年份），「清空」走 `history.clear` + 显式 invalidate（`history.*` 同样不发事件）；widget 端到端 1 条：同一首记两遍 + 另一首一遍 → 折成两行且最近的在前 → 清空回空状态）；**M6 的 UI 也已落地**（2026-11-29：`ui/transcode/transcode_dialog.dart` 转换对话框——格式（FLAC/MP3/AAC 分段选择）/质量（有损按格式换默认档）/FLAC 级别/输出目录（file_selector）/覆盖开关，开始后进度（LinearProgressIndicator + 当前文件）、完成总结（成功/跳过/失败/用时 + 逐文件失败前几条）、「打开输出目录」（explorer/xdg-open/open）；`_RunTracker` 保证订阅先于 start（broadcast 流 + fake ffmpeg 毫秒级完成的竞态，缓冲回放）；三个入口都接了：歌曲行 ⋯ 菜单（单文件）、专辑详情 AppBar（整专辑文件列表）、文件夹树行（目录递归，rootPath + 相对 path 拼绝对）；`Track.path` 是相对 root 的，新增 `absoluteTrackPath` helper 统一拼回绝对；`transcodeFfmpegPathProvider` 是 ffmpeg 路径的注入口（§6.6 允许 App 指定，生产留给设置页，测试注假 ffmpeg）；widget 端到端 1 条：表单 → MP3 → 开始 → 完成总结 → 关闭，对真 DLL + 假 ffmpeg，等 done 事件用 §15.7 陷阱 3 的 runAsync 模式）；**M6 的非 UI 部分 ✅**——`yinxia-convert` 按 `docs/transcode.md` 全量实现（§14.7），`transcode.start` / `cancel` / `list` 三个 FFI 方法也已经接上（§6.6 改成了进程内调用，不再监管子进程），Dart 侧有 `TranscodeRepository`（§15.6）；**M5 的下载器部分 ✅**——队列持久化、并发闸门、断点续传、暂停/取消/删除、落盘后写标签与入库、许可 sidecar 全部实现（§14.6 / §6.5 的落地说明），七个 `download.*` FFI 方法与 `DownloadRepository` 都已接上；M5 验收里的「文件带标签封面」这一条由 `meta/tag_writer`（§14.4）兑现：落盘后把曲源元数据补进文件缺的字段，没有内嵌封面时顺带把 `coverUrl` 那张下回来嵌进去。曲源的数据层已落地——`JamendoSource` + 限速/缓存/许可展示的整层（§6.4 落地说明），libcurl 已 vendor（§16.5），下载链路在完整构建里走真 curl，无网络的降级构建才会 `unsupported`（§16.6）；**M5 的 UI 也已落地**（2026-11-29：发现页 `ui/discover/discover_page.dart`——搜索框（300ms 防抖）+ 风格标签条（`kDiscoverTags` 八个）+ 结果行（封面缩略图 / 艺术家·专辑·时长·许可简称副标题 / 「查看来源」开系统浏览器 / 试听按钮灰占位等 M3 / 下载按钮按 `canDownload` 置灰并提示仅可试听）；搜索/浏览状态机在 `features/discover/providers.dart` 的 `DiscoverSearchController`（竞态令牌 + browse 无 offset 不翻页），clientId 注入点是 `jamendoClientIdProvider`（M5 收尾后按 §8.2 落地注取 `--dart-define` 盖板 > config.json）；下载队列页 `ui/downloads/downloads_page.dart`——订阅 download.progress/done/error 三个事件流 → invalidate `downloadsProvider` 重查（§15.7 陷阱 3 的 runAsync 模式），行内状态文案 + 进度条（总大小未知上不确定的那种）+ 速度（事件里的 bps）+ 失败原因（列表只有机器码，人话从 error 事件攒）+ 暂停/继续/取消/重试/删记录（这四个不发事件，操作后自己 invalidate，`downloads_page` 的 _actions 注释）；`main.dart` 启动期 `download.configure`（§6.5 的 start 栅栏，落盘目录 Windows `%USERPROFILE%\Music\Yinxia`），实际生效的设置经 `downloadSettingsProvider` 注入给设置页；壳的 rail 接了「发现」「下载」（§7.1 顺序）。**M5 收尾也已落地**（2026-11-30：移动端导航重构——§7.1 落地注，窄屏四 Tab + 音乐库 ChoiceChip 子分区 + 我的落地页，宽屏 rail 与移动端状态互不干扰；全屏播放页 `ui/playback/player_page.dart`，点播放栏封面/标题进入；config.json §8.2 其余字段全量接线——§8.2 落地注，设置页加在线曲源/音质档位/转码/启动扫描四张卡，main 启动期接 download.configure 与 scanOnStart 开扫；AppConfig typed 存取 + 未知键透传，`save()` 同步 IO 的理由见 §15.7 陷阱 4）——试听已随 M3 接通（发现页按钮 → `playStream`）。**M7 已开工（2026-11-30）**：日志导出 + 崩溃落盘落地（`features/settings/diagnostics.dart`：CrashLog 双钩子写 crash\、exportLogs 搬 logs\+crash\，设置页「日志」卡是出口——§7.2/§7.4 落地注）；启动崩溃提示也已落地（壳 listenManual appInfo → previousCrashes → 「上次似乎异常退出了」引导导出/忽略，`.seen` 记账——§7.4 落地注）；核心的 `catch_unwind` 一半也落了（`ffi/crash_record.h` + `yx_call` 的 `catch(...)` 兜底，`core-*.txt` 与 Dart 的 `flutter-*.txt` 同管道——§7.4/§14.1 落地注）；§7.5 快捷键补全也已落地（←/→ 快进快退、↑/↓ 音量、Ctrl+F 聚焦/切页、Ctrl+O 共用加目录动作、Ctrl+Q 干净退出——落地注在 §7.5；Ctrl+T 按注记不做壳层全局键）；下载页最后两项遗留（存储占用 + 按专辑删除）也已收（`download.removeAlbum` + `album_groups.dart`——§6.5/§7.2 落地注），**§7.2 页面清单自此全部落地**；本地歌词也已落地（§13.1 决议：同名 `.lrc` 优先、内嵌次之，核心解码 + 解析，`lyrics.get` → 播放页滚动高亮、点句跳转——§6.2「歌词」/§7.1 落地注）；空状态/异常在 M2–M6 各页已随做随落；真机验收：冷启动已测（2026-11-30，Release bundle、空库、3 次：进程起来到窗口出现 575–616 ms，到核心写出「已启动」日志 226–261 ms，远低于 2s），连续 100 首无中断和滚动 60fps 要人坐在真机前听/看，待用户验收。

> 也就是说 **M1–M6 全部完成且端到端可用（核心 + 数据 + UI；M3 含 media_kit 封装、播放栏、快捷键、状态恢复、六个列表的点行播放与发现页试听，267 条 Dart 用例里含 UI 端到端）**，M5 收尾（移动端导航、全屏播放页、config.json §8.2 接线 + 设置页）也已完成。M7 进行中：日志导出/崩溃落盘、启动崩溃提示、§7.5 快捷键补全与下载页收尾（存储占用 + 按专辑删除，§7.2 页面清单自此全部落地）、本地歌词（`.lrc` + 内嵌，滚动高亮）已落，冷启动 <2s 已实测通过（~0.6s 出窗口），剩连续 100 首无中断、滚动 60fps 两条要人在真机上验收；可选的托盘（§7.6）与媒体键/SMTC（§7.7）也已落地。

---

## 12. 风险与未决

| 风险 | 影响 | 应对 |
|---|---|---|
| Flutter 桌面 + libmpv + ffmpeg 体积超预期 | 安装包 ~150 MB | 按需裁剪 ffmpeg（只留 mp3/aac/flac 编码器）、libmpv 用官方精简构建；NFR-2 已上调 |
| FFI JSON 序列化开销 | 大列表卡顿 | 分页 200、节流事件、慢查询走核心分页 |
| 中文标签乱码（GBK ID3） | 显示错误 | GB18030/GBK + mojibake 检测，修复结果落库 |
| APE / 冷门编码播放失败 | 个别文件不可播 | libmpv 优先；失败提示转码；不做自研解码 |
| Jamendo 限速/配额 | 发现页不可用 | ≤1 req/s、缓存、降级提示；多源聚合列 P1 |
| DS712+ 老 glibc / DSM 6.2 | 服务模式装不上 | 老 glibc 构建容器或 musl 静态；启动自检给出明确错误 |
| 同步身份匹配不准（同曲不同副本） | 收藏/歌单错位 | `content_id` + 指纹三级匹配；不匹配显示占位可手动关联 |
| iOS 签名 7 天过期 | 无法长期使用 | 保留 Web 版兜底；P1 再决策付费证书 |
| 移动端 SAF 与私有目录权限差异 | 导入/导出失败 | 统一走 SAF URI 抽象；导出用 MediaStore |
| SQLite 并发写 | `database is locked` | 单写线程 + WAL + busy_timeout 5s |

**未决**

1. Jamendo 是否唯一首发曲源（需求 §11.6）。
2. NAS 端是否独立承担下载（需求 §11.8）。
3. ~~桌面托盘 / 全局媒体键 / SMTC 是否 v1（建议托盘 v1，SMTC P2）。~~ **已落地（2026-11-30，M7）**：托盘 §7.6；Windows 键盘媒体键 + SMTC 媒体浮窗 §7.7（自写 WRL，没有等 v1.1）。
4. ~~歌词：本地 `.lrc` 解析 + 滚动高亮，建议 M7。~~ **已落地（2026-11-30，M7）**：§6.2「歌词」+ §7.1 落地注。**在线歌词也已落地（2026-12-01）**：本地没有带时间轴的歌词时问 QQ 音乐 / LRCLIB，译文 / 音译行 + 逐字上色一并做了——§6.2「在线歌词」、§13.6。还剩桌面浮动歌词窗没做（要 runner 多窗口）。
5. 监视文件夹自动更新（`ReadDirectoryChangesW` / inotify / 定时增量），建议 v1.1。
6. ~~浅色主题（P2）。~~ **已落地（2026-12-01）**：`YxPalette` 一份构造深浅两套（§7.3）。**2026-12-10 起缺省是浅色**，存过的选择不动（§7.3 落地注「缺省主题改成浅色」）。

### 12.1 代码评审记录（2026-11-30）

M1–M7 的代码是换模型前写的，这一轮整体过了一遍。下面只列**确认属实并已修**的，以及刻意**没修**的（附理由），给后来人对账用——每条修复都带回归用例，用例名在括号里能直接 grep 到。

**下载（§6.5）**
- 取消/暂停对卡住的连接无效：curl 只在收到数据时回调，服务器不发字节时 stop 标志永远查不到。改为 `CURLOPT_XFERINFOFUNCTION` 轮询 `HttpSink::shouldAbort`（"shouldAbort stops a stalled transfer…"）。
- 重定向可跳到 `file://` 等协议：限定 `PROTOCOLS_STR`/`REDIR_PROTOCOLS_STR` 为 http,https（"only http and https are fetched…"）。
- `format` 直接拼进文件名：`../../x` 可写出下载目录。FFI 层校验 1–10 位字母数字，manager 层不合法就不加扩展名（"a format that is not a plain extension…"）。
- `removeAlbum` 按命名规则重算路径删文件，会删错重名文件/用户文件 → 改按行里的 `file_path`，只删 done 行（两条 "removeAlbum …" 用例）。
- 换了 url 重新入队时沿用旧 `.part` 续传，拼出前后两个文件的混合体 → url 变了就丢弃旧 `.part`（"re-enqueueing with a new url discards the stale part file"）。
- 任务在跑时 remove 再 enqueue，行被删、任务却还在跑 → `Active::requeue`，worker 收尾时改回 queued 再跑一遍（"enqueueing again after removing a running task…"）；pause/cancel/remove 都清掉 requeue。
- 同名落盘的 `uniquePath + rename` 不是原子的，两个任务可同时拿到同一个名字 → 全局 `finalizeMutex`。
- worker 线程里任何未捕获异常都会 `std::terminate` → `workerLoop` 兜底标记失败。removeAlbum/cleanup 改为单事务；删目录做空目录剪枝；长路径一律 `win32Extended`。

**FFI / util**
- `Json::dump()` 遇到非 UTF-8（中文 Windows 上 `ec.message()` 是 GBK）抛 316，在 `yx_call` 的 catch 里再抛一次就出了 C ABI → 所有对外 dump 改走 `dumpJson`（替换非法字节）（"dumpJson survives strings that are not UTF-8"）。
- `yx_call` 空指针、坏 JSON 参数报 `internal` 甚至崩 → 统一 `invalid_arg`（"bad call input comes back as invalid_arg…"）。`yx_init` 失败路径漏卸日志引用计数。
- `EventBus::emitThrottled` 的 `lastSent_` 按 key 只增不减 → 超过 256 项时清理过期项。
- SQLite 错误不带错误码前缀，一律成了 `internal` → `db_error:` / `no_space:`（SQLITE_FULL）/ `busy:`。
- `listDirectory` 把所有重解析点当链接跳过，OneDrive 占位文件、去重文件整片消失 → 只认名字代理类（符号链接、联接）。

**扫描 / 数据库 / 元数据**
- 有子目录读不动（网络盘掉线、权限）时 seenPaths 残缺，`softDeleteMissing` 会把整棵子树打成墓碑 → `WalkResult::incomplete`，这一轮不清缺失曲目。
- 重扫把下载曲目的 `source_id/remote_id` 冲成 NULL → `COALESCE`（"a rescan keeps the source a download recorded"）。
- 下载入库的 mtime 没换算成 unix 秒，和扫描器口径不一致，下次扫描必定重解析 → 共用 `scan::toUnixSeconds`。
- `queryPage` 排序键相同时翻页可能重复/漏行 → 末尾补 `id ASC`（"pages over equal sort keys…"）。
- 音轨号是一长串数字时 `stoll` 抛 `out_of_range`，解析线程崩溃 → 超过 6 位当没有。
- GBK 乱码修复误伤葡萄牙语/德语（"Canções e Situações"）→ 新增"夹在两个字母中间的孤字"否决条件（western european 用例补了两条）。

**转码（transcode.md）**
- `lastLine` 截断落在 UTF-8 半个字符上，事件 JSON 非法 → 退到字符边界。
- 输出可能覆盖同批的另一个输入（`-o` 指回源目录，`a.flac → a.mp3` 而 `a.mp3` 也是输入）→ `NameRegistry::reserveInput`，判 `same_file`（"writing onto another input of the same batch…"）。
- 改名前先删目标，改名失败时用户原有输出也没了 → 依赖 rename 自身的替换语义。
- 找 ffmpeg 不看 exe 同目录（安装包随带的那份找不到）；ffprobe 缺失没有任何提示 → 见 transcode.md §2.1。
- 输入目录里的联接/符号链接会被跟进去（可能成环）→ 跳过。
- `-j N` 时子进程继承了兄弟线程的管道写端，drain 要等别人的 ffmpeg 退出才见 EOF → `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` 只交出三个标准句柄。

**Dart（播放 / UI / 曲源）**
- repeatAll/shuffle 下整队文件都坏会无限跳 → 连败次数够一整队就停在 error，一串连败只提示一条；libmpv 一次失败连发多条 error、以及失败时附带的 end-file 都不再各跳一首。
- 打开失败也记进播放历史 → 要 playing 且拿到时长才记。`previous` / `playQueue` 先存断点再动队列（原来会把这首的进度记到上一首头上）。sequential 播完停下后按 ▶ 从队首重来。
- 拖进度条每一格都写库 + 写 config → 拖动只 seek，`onChangeEnd` 才落盘；5 秒一次的断点同时写 lastSession（强杀后不再退回曲首）。
- 启动恢复断点其实一直没生效（假后端测不出来）：`open(play:false)` 返回时 mpv 还没载入文件，紧跟的 seek 被静默丢掉，▶ 从 0 开始；打开时还把 lastSession 写成 0，没播就退出连断点都丢。→ `MediaKitAudioBackend.seek` 先等时长出来（= 载入完，5s 超时）再 seek；打开时 lastSession 落带过来的断点；`PlayerService` 打开时 seek 也先把 `positionMs` 记上（和用户 seek 一致，暂停态 mpv 不回报位置）。§7.7 的 SMTC 进度条现场验出来的。
- mpv 音量是 0..100，原来直接传 0..1 → ×100。
- 关窗（×、Alt+F4）不走收尾 → `AppLifecycleListener` 和 Ctrl+Q 共用一份 `_shutdown()`。焦点在输入框时空格/方向键让给输入框。
- 下载页组头和曲目分离显示、每次 build 重算占用 → 按组排列 + 缓存。转码对话框可连点开始 → 防重入。
- Jamendo 用 `results_count`（本页条数）当总数，第一页就判"没有更多" → `fullcount=true` + `results_fullcount`；总数未知时按"这页是否装满"判 hasMore。
- 曲源 `HttpClient` 泄漏、改 clientId 会重置限速闸门；`source_http` 只接住部分 IO 异常；扫描状态流 dispose 后还写；专辑/艺术家列表只取前 500 条；启动时 config 读失败/configure 失败拖垮整个启动。均已修。
- 推迟：`CoreClient` 挪到辅助 isolate（架构级）。

> **曲目查询和设置页重构落地注**
>
> - `db/repo_tracks.cpp` 用一条绑定参数的 `IN` 查询取一批曲目，与单查共用行映射。
>   `ffi/handlers_library.cpp` 限制每批 500 个 ID，复用单查的 JSON 形状并保留已软删记录。
>   Dart `LibraryRepository.getTracksById` 负责去重、分批，按曲目 ID 建索引。
> - 收藏和最近播放按原顺序从索引组装结果，最近播放仍保留同曲的最新一条。
>   歌单的 `playlistTrackRowsProvider` 将条目和曲目配成一份快照，保留未解析条目的位置。
>   播放队列、时长和条目在队列中的位置在构建列表时一起计算。批量查询失败由页面显示并允许重试。
> - 设置页保留分区和排序，同步、播放、歌词三块分别由 `ui/settings/` 下的
>   `sync_settings_card.dart`、`playback_settings_card.dart`、`lyrics_settings_card.dart` 管理。
>   配置键沿用 §8.2。

**刻意没改的**
- ~~`removeRoot` 物理删 roots 行时，`favorites` / `playlist_items` 跟着 cascade 走而不写 change_log。~~ **随 L1 同步补上（2026-12-01）**：`deleteTracks=true` 时先给该根下的收藏打墓碑 + 写 change_log（必须赶在曲目打墓碑之前，快照里的 track hint 只对存活曲目生成）；歌单项不写——`SET NULL` 保住条目，那是用户资料，不该因为这台机器移除了目录就在别的设备上消失。`deleteTracks=false` 仍什么都不写（§14.2 `repo_roots.h` 头注的语义）。
- 分数索引（sort_key）反复插在同一位置会无限变长：要几千次同位插入才有感，留到歌单拖拽体验验收时再看。
- 转码重名去重的整体设计（flat 模式下跨目录同名）和 POSIX 下 fork 后分配内存：前者是行为变更需要另议，后者桌面版只在 Windows 上跑。
- 封面解码内存上限、扫描 needs_meta 计数口径：未确认是实际问题，先不动。

---

## 13. 实现者速查（跨会话/换模型接手必读）

本节面向**第一次看到这个仓库、没有看过此前讨论的人或模型**：上面各章节仍是权威来源，这里只是把容易被遗漏的硬约束、默认决策和具体契约集中一遍，减少跨会话实现时的歧义。遇到与前文冲突时以前文为准，并回来改这一节。

> 换模型接手先看仓库根的 `AGENTS.md`（构建/测试命令、硬约束、提交习惯）和 `docs/handoff.md`（进度快照、待验收、剩余工作的建议顺序），再回到这里。

> **§19 多源音乐库 + 无服务器同步**（requirements D9–D12）。阶段 1 已接入 WebDAV，验收进度见 §19.16；§19.2 是缺省值表，§19.18 是适配器动手前要核实的事项。

> **§20 iOS 端**（2026-12-08 开工；2026-12-09 阶段 0–2 的代码全部完成，下一步是阶段 3「真机验收」——清单在 handoff.md「待人工验收」）。开发机是 Windows，iOS 的编译和验证全在 CI（`.github/workflows/ios.yml`）。§20.2 是已定的做法（没有 Mac、免费 Apple ID 每 7 天重签、iPhone 只留竖屏、不做 `MPMediaLibrary`），§20.3 是核心怎么交叉编、怎么链进 App、在模拟器里怎么跑单测，§20.7 是进度。动 `app/ios/`、`tools/build-ios-core.sh` 或核心里和平台有关的代码之前先读 §20.3。

> **§21 跨设备播放接力**（2026-12-11 代码做完，FR-8.8；真机上没验）。只在网盘投递箱模式下有：每台设备「此刻在播什么」随设备卡片 `device.yxs` 走，不进变更流。§21.2 是 `now_playing` 表（迁移 009）和它为什么不走 `change_log`，§21.3 是卡片里的记录格式与 `nowplaying.*` 五个方法，§21.4 是 Dart 和界面，§21.5 是刻意没做的，§21.6 是真机上没验的。动 `features/relay/`、这张表或设备卡片之前先读 §21.2。

> **§22 核心编进浏览器的 WASM 编译试验**（2026-12-14）。结论：核心不改源码就能用 Emscripten 编成 WASM、在 node 里跑通（CI 的 `wasm.yml` 盯着），但必须 `-pthread` + `-fexceptions`，而且界面线程不能阻塞等它。网页端**不走**「核心进浏览器」这条路：浏览器里的核心读不到电脑上的曲库；路线是「电脑上开着的音匣当服务器 → 同一个网页服务做成 Linux 程序」（§13.1）。动 `core/CMakeLists.txt`、加第三方依赖，或者要碰 WASM 时先读 §22.3。

> **§23 网页端**（2026-12-14 定设计，动手中）：界面编成 WASM（`flutter build web --wasm`，入口 `lib/web_main.dart`），网页服务用 Dart 写、跑在 App 的进程里（配对、`/api/call` 转给核心、事件、音频、封面、歌词），核心不进浏览器。§23.2 是接口和白名单，§23.3 是配对与安全，§23.4 是「界面怎么改成网页上编得过」——`dart.library.*` 的真假表、按平台各写一份的写法、要开的口子，§23.8 是动手的顺序，§23.9 是进度。`app/test/web_compat_test.dart` 盯着「挡路的文件只许变少」：**新写的代码不要往它的基线里加**。动 `app/lib` 之前至少读 §23.4 的四条守则（第 5 步做完之后从网页入口出发已经 0 个挡路，§23.9）。

> 2026-12-02 新增、换模型后容易漏掉的三处，接手前过一遍：**§7.1 落地注末尾**（自绘
> 标题栏——尤其是「Flutter 视图要让路」「上面盖着别的页面时，整条顶栏让出来」两条，
> 改顶栏或加整页路由前必读）、**§7.8**（桌面悬浮歌词）、**§15.8**（Windows 上改窗口
> 大小闪退的根因：`Slider` 外面要套 `IsolatedSemantics`）。真窗口上的自动检查在
> `app/tool/window_frame_check.ps1`。

### 13.1 待确认项的默认实现（无新指示时按此做，不必等用户回复）

| 来源 | 问题 | 默认做法 |
|---|---|---|
| requirements.md §11.6 | 曲源优先级 | v1 只接 Jamendo；**P1 已接 Internet Archive**（2026-11-30，缺省顺序 Jamendo > IA，设置页可调、可关，§6.4）；Musopen / Pixabay 仍待定（Musopen 无公开 API，Pixabay 音乐无官方 API——接之前先找到可用接口） |
| requirements.md §11.8 / design.md §7.3 | NAS 是否独立下载 | v1 不做；下载只发生在客户端，NAS 只共享已下载的库 |
| requirements.md §11.9 | 扩展标签范围 | v1 只索引标题/艺术家/专辑/专辑艺术家/音轨号/碟号/年份/风格；其余标签原样读出随 `track` 对象透传，不建索引、不可搜索 |
| design.md §12 未决 3 | 托盘/媒体键/SMTC | 托盘进 v1（M7）；Windows 媒体键与 SMTC 也已在 M7 落地（§7.7）；Android 通知栏/锁屏随 M8 走 audio_service |
| design.md §12 未决 4 | 歌词 | 本地 `.lrc` + 内嵌（M7）；**在线歌词已做（2026-12-01）**：本地没有带时间轴的歌词时按固定顺序问 QQ 音乐 → LRCLIB（§6.2「在线歌词」、§13.6），译文 / 音译行、逐字上色一并落地；磁盘缓存 + 「重新搜索」。没做：桌面浮动歌词窗、网易云源 |
| design.md §12 未决 5 | 监视文件夹自动更新 | ~~不做 v1~~ **已做（2026-12-01）**：`features/library/folder_watcher.dart`，见 §6.1 落地注「监视」段 |
| design.md §12 未决 6 | 浅色主题 | **已做**（2026-12-01）：`YxPalette` + `buildYxTheme` 一份构造深浅两套（§7.3）。**缺省是浅色**（2026-12-10 起，之前缺省深色；网易云缺省也是白色那套）；配置里存过的 `theme` 不动——这个键只在用户选过主题时才写，存了 `dark` 就按深色来（§7.3 落地注「缺省主题改成浅色」） |
| design.md §6.6 | Windows MFLAC 导入的工具与输出默认行为 | 优先使用 x64 发布包自带的工具和本机原始 MMKV 缓存。输出平铺、同名跳过，用户明确操作后才加入曲库 |
| requirements D9–D12 / design.md §19 | 多源音乐库与无服务器同步的各项缺省（协议、缓存上限、同步频率、快照规则、仅本机语义……） | 全部见 **§19.2** 的表，那里就是这一块的「默认实现」；与本表冲突时以 §19.2 为准 |
| requirements §7.3 / §11.8 | NAS 常驻下载 | 随 D10 失去意义：不维护 NAS 服务器；NAS 只当 WebDAV 存储 |
| requirements FR-7.6 / FR-3.8 | 唱盘页「下载」存下的文件怎么管理 | **不进核心 `downloads` 表、不自动导出到公共 Music**：Dart 侧账本 `saved-downloads.json` + 下载页「已保存的曲目」一节（导出 / 删除），Android 的下载成功提示带「导出」动作（2026-12-04，§7.2 下载页落地注） |
| design.md §6.5 落地注「批量下载」 | 内置 QQ 音乐下载器：所选音质在服务器上没有文件（或账号拿不到）时，是直接失败还是降一档 | **缺省降级**（FLAC → 320k MP3 → 128k M4A，只降不升），并在状态行和「本次下载结果」里逐首写明「已改下 …」；窗口里有「没有时自动降级」复选框可以关掉，关掉后只试所选音质、失败时说明原因。网络 / 服务器 / 磁盘的失败一律不降级（2026-12-07） |
| design.md §14.5 落地注「同一张封面只让一个 worker 写」 | 导入一个「每首各带一张不同封面」的大库时（约 3 秒 / 1000 首）快滚列表不如空闲时顺——8 个扫描线程和界面线程抢 CPU。扫描线程要不要降到「低于正常」优先级 | **不降**（2026-12-08）：导入尽快跑完；导入期间界面线程最长被挡的一下 ≤ 2 ms，只是快滚时掉帧。用户觉得不顺再改，代价是导入变慢；改动点在 `ParsePool` 构造函数起线程的地方 |
| design.md §14.5 落地注「同一张封面只让一个 worker 写」 | 往空库里第一次导入时主内容区显示「没有匹配的曲目」，进度只在侧边栏底部那一条里。要不要在主内容区显示整页的导入进度 | **不加**（2026-12-08）：常见的库（按专辑存）首次导入已经缩到 1 秒以内，整页进度一闪而过反而晃眼。列表照旧，扫描进度看侧边栏底部那一条（`ScanProgressStrip`，带取消；窄屏没有侧边栏，同一条挂在内容区最上面，2026-12-08 补） |
| design.md §6.1 落地注「移除对话框的措辞」 | 设置页「音乐目录」里移除一个目录时，要不要另给一个「只停用、不移除」的选项（歌留在本机曲库里、不再扫描） | **不加**（2026-12-08）：现在只有「移除」，两个选项的区别只是要不要同步给其他设备（§6.1 的补充说明）。想停用某个目录又把歌留住的需求还没人提过；真要加，核心仓库层已有 `db::setRootEnabled`，只差一个 FFI 方法和设置页一个开关。别把「保留曲目」的文案加回去——它和实际行为对不上 |
| requirements D14 / design.md §20 | iOS 的各项缺省（在哪编译、怎么签名和安装、屏幕方向、本地音乐怎么进来、下载和缓存放哪、iPad 要不要单独做） | 全部见 **§20.2** 的表（2026-12-08）；与本表冲突时以 §20.2 为准 |
| requirements FR-1.10 | iOS 上要不要读 `MPMediaLibrary`（系统音乐库） | **不做**（2026-12-08）：只做「文件」App 导入——选一个文件夹，把里面的音频文件复制进 App 沙盒再登记成音乐目录。`MPMediaLibrary` 要多弹一次授权，而且只看得到用电脑同步进手机的歌。用户要的话再补（Swift 侧在 `app/ios/Runner/`） |
| design.md §20.4 落地注「从『文件』导入」 | iOS 导入时的三个取舍：源文件夹和 App 里已有的同名文件夹合成一个还是另起一个；复制还是移动；移除音乐目录时删不删「文件」App 里用户那一份 | **同名合成一个**（再导一次不产生副本；只有和下载目录 `Yinxia` 重名时加后缀「（导入）」）；**只复制不移动**；**移除目录只删 App 里复制进来的这一份**，「文件」里原来那份不动（2026-12-09） |
| design.md §20.4 落地注「系统播放控制」 | iOS 上拔耳机 / 断蓝牙要不要暂停；来电这类打断结束后接不接着播 | 拔耳机**跟着设置页「拔耳机时暂停」**（和 Windows 一致，和 Android 的「固定暂停」略有不同）；打断**之前正在播、系统也说可以接着播才接着播**（和 Android 同一条规矩）（2026-12-09） |
| design.md §20.5 落地注「容器搬家」 | iOS 重装后容器换了目录名，启动时自动搬绝对路径的这一步失败了怎么办 | **不挡启动**：只记一行日志，配置里留着旧值，下次启动整件事再来一遍（核心那一步可以重复调用）。第一次启动只记下容器、不搬（2026-12-09） |
| design.md §20.5 落地注「导出和日志」 | iOS 上「导出日志」放到哪 | `Documents/Logs`（「文件」App → 我的 iPhone → 音匣 → Logs），覆盖同名文件、不清目录；阶段 2 起拷完接着弹系统分享面板（见下面一行）（2026-12-09） |
| design.md §20.4 落地注「系统分享面板」、§20.5 阶段 2 的落地注 | iOS 上导出日志：系统分享面板关掉之前 Dart 的调用回不回话；面板打不开算不算失败 | **面板关掉之后才回话**（Dart 的提示不会被面板盖住）；**面板打不开不算失败**，文件已经拷进 `Documents/Logs`，提示里带位置。`Documents/Logs` 里那一份始终留着，「文件」App 里随时能取（2026-12-09） |
| design.md §20.4 落地注「计费网络」 | iOS 上「仅 Wi-Fi 下载」怎么算计费网络 | 移动数据和个人热点（`isExpensive`）算，**开了低数据模式的 Wi-Fi 也算**（`isConstrained`）：用户开了低数据模式，就是不想让 App 悄悄下大文件。比 Android 的判法多这一种。还没收到过网络状态时当不计费（2026-12-09） |
| design.md §19.10.3 落地注「同步密钥的 id」 | 投递箱同步的密钥在系统凭证存储里用哪个 id | `00000000-0000-4000-8000-000000000001`（UUID 的形状；三端的原生端只认这个形状）。不在 iOS 上放宽校验：账号 id 本来就是 UUID，固定这个形状三端一致，也不用重编原生端（2026-12-09） |
| design.md §19.10.3「重新创建」、§19.14「清理旧同步数据」 | 「清理旧同步数据」到底删哪些：重新创建同步库之后旧库的目录；位置上的 `library.json` 还指着旧库时怎么办；本机退出同步后留下的目录；别的设备的目录；删完要不要动发布进度 | **只删两类**：① 以前的同步库 `v1/lib-<旧id>/` 整个目录，**且只在那个位置的 `library.json` 已经不指向它时**——还指着它，说明那里仍是那个库的地盘、别的设备可能还在用，这时只删本机自己的目录；② 本机自己的设备目录（现在的 id 和轮换以前的 id）。别的设备的目录、`library.json`、`v1/` 和不认识的目录永远不碰；没授权 / 只读 / 连不上的位置跳过并在清单里说明，不挡别的位置；每次都先列清单、确认后才删。删的里面有本机在「最后加入的那个库」里的目录时**顺手把发布进度清零**（不然重新加入同一个库时，核心以为自己发过的那一段还在，其实文件已经删了）。不做「定时自动清理」：删东西必须由用户点了确认（2026-12-09） |
| design.md §19.14「设备只在别的同步位置上时的提示」 | 某台设备只往本机读不到的同步位置上发布时，设置页要不要提示、怎么提示 | **只提示本机确知的两种情况**（2026-12-09）：① 台账里记着的它所在的同步位置**全都**读不到——在设备列表里它那一行下面写原因（没授权 / 没用作同步位置 / 这一轮连不上 / 账号已移除）；② 两台 30 天内出现过的设备记着的位置没有交集——在设备列表前面说一句。只对 30 天内出现过、没隐藏的设备提示；读得到其中任何一个位置就不提示。「这台设备还用了本机读得到的位置」时什么都不说——它本来就能收到更新。依据只有本机看得到的位置，所以措辞留余地，记着的位置里有已经移除的账号（叫不出名字）时不下结论。不做「把缺的位置自动补上」之类的动作：该勾哪个位置由用户决定（§19.14 落地注有完整规则） |
| design.md §20.4 阶段 2 落地注「Google 登录」 | iOS 上 Google Drive 登录用哪个 OAuth 客户端、怎么弹授权页 | **复用桌面那套流程和「桌面应用」那份 OAuth JSON**（回环地址 + PKCE + refresh token），授权页由系统的授权窗口（`ASWebAuthenticationSession`）弹出；**不另外在 Google Cloud 注册 iOS 客户端**，`Info.plist` 不加 URL scheme，也不加构建期变量。真机上这一条走不通的话再换成「iOS 客户端 + 反写 Bundle ID 的回调 scheme」（§20.6 #16）（2026-12-09） |
| design.md §19.16 阶段 6 | 已配对 yinxiad 的老配置升级时，`sync.mode` 要不要迁移（写回文件）；把 yinxiad 从卡顶的选择里拿掉之后，已配对但选了别的模式的用户怎么切回去 | **不做写回式迁移**：配置里没有 `sync.mode` 时按「有没有配对过」推（`AppConfig.syncMode` 的 getter），配对过就算 yinxiad、行为和升级前一样，用户第一次在「关闭 / 网盘同步」里做了选择才落盘。切回去的入口是「高级」里的「改用这台服务器同步」按钮，**不在卡顶恢复第三档**（2026-12-09） |
| design.md §7.2 落地注「歌单封面」 | 歌单封面取哪几首的、要不要生成并缓存一张合成图；哪些页面用；要不要支持自选封面 | 按歌单顺序看开头 16 首，取最多 4 张**不同**的封面，**界面上直接拼、不生成合成文件**；歌单详情和「我喜欢的」用（最近收藏的在前），最近播放保持渐变块。自选封面暂不做，要做时先把「封面图存哪、随不随歌单同步」提给用户定（2026-12-09） |
| design.md §6.2「手动换一条」 / §7.1 落地注「手动换一条」 | 在线歌词自动匹配错了怎么换；换完管多久；本地有纯文本歌词时给不给入口 | **列候选让用户挑**（出处栏的「换一条」，空状态的「选择歌词」），候选按自动匹配的同一套打分排序；选中的**一直用到点「重新搜索」为止**（只记在这首歌的缓存里，重开 App 还是这条），不做逐首歌的「钉住」开关；网上没找到、退回去显示本地纯文本歌词时**不给入口**（没有出处栏可放），有人提再加；在 App 里改词——当时定的默认是「不做」，**用户 2026-12-10 定了要做**，缺省做法见下面「改歌词」那一行（2026-12-09 / 2026-12-10） |
| design.md §7.1 落地注「手机端重排」 | 手机端照网易云手机端重排之后：「播放列表」Tab 和「我的」页里的歌单列表重复了，底部要不要并成三个 Tab；迷你播放栏的唱片什么时候转 | **底部是三个 Tab**（发现 / 音乐库 / 我的，缺省落音乐库）：**用户 2026-12-10 定的**。当天先按四个做完（少一个一按就到的地方会改变每天的用法，没有擅自改，当时的默认值是「仍是四个」），汇报时把这一条提给用户，用户同意并掉——`_mobileNavBar` 去掉「播放列表」那一格，窄屏的 Tab 换成枚举 `_MobileTab`（`app_shell.dart`），歌单列表只从「我的」进；「播放列表」总览页只剩桌面侧栏在用。唱片**有曲目资料、而且正在播放才转**，暂停停在当时的角度，系统「减少动态效果」时不转（和播放页的唱盘是同一段代码）；入口的圆底色用这里自定的三个，不搬网易云的插画（2026-12-10） |
| design.md §6.3 落地注「交叉淡化」 | 交叉淡化缺省开还是关、时长范围多宽；哪些场合不叠 | **缺省关**（`playback.crossfade = 0`），滑块 0–12 秒、整秒一档，打开的人自己挑（建议 3 秒左右）。理由：叠着放会改动「专辑里前后两首本来是接上的」那种衔接（现场录音、古典乐），而且手机上两个解码器同时出声还没验过——不动已有的听歌习惯，等用户主动打开。**不叠**的场合：单曲循环、顺序播放的末曲、随机播放一轮的末曲（没有下一首）；试听；手动点的「下一首」和换队列（用户要的是立刻换歌）。想改成缺省开，只改 `AppConfig.playbackCrossfade` 的缺省值和 §8.2，别的都不用动（2026-12-10） |
| design.md §7.2 落地注「单击选中 / 双击播放 / 右键菜单」 | 桌面上曲目行照网易云改成「单击选中、双击播放、右键出菜单」之后：手机上要不要跟着改；选中的行用什么颜色；换页之后选不留；行尾 ⋯ 的菜单要不要也加「播放」「收藏」 | **手机不改**：手指 / 触控笔点一下照旧直接播放（没有悬停和双击的位置感，不改操作习惯；只有鼠标才分单击 / 双击）。选中的行**用悬停色**——没有另取「选中色」（网易云的选中色没量过，用户觉得选中和悬停分不清再取）。**换页就清掉；点列表的空白处也清掉**（2026-12-10 做多选时改的，和网易云一致，见下一行）。行尾 ⋯ 的菜单**不加**「播放」「收藏」（那一列单点就生效，放「播放」容易误触；要这两项用右键）。双击的间隔用 Flutter 的 300 ms，不跟系统「双击速度」的设置（2026-12-10） |
| design.md §7.2 落地注「键盘和多选」 | 桌面曲目表做多选和键盘时的几个取舍：选着行的时候 ↑ / ↓ 是音量还是挪光标；Ctrl + A、行首勾选框、拖框、多选拖拽排序做不做；光标行和框进来的行要不要分深浅；歌单里重复的歌怎么算；什么时候键盘算「在表里」 | **选着行时 ↑ / ↓ 归列表挪光标**，音量用 `Ctrl + ↑ / ↓`；没有选中的行时 ↑ / ↓ 还是音量。**不做** Ctrl + A / 行首勾选框 / 拖框 / PageUp / PageDown / Home / End / 多选拖拽排序（要的时候再加，不改现在的结构）。光标行和框进来的行**一样亮**（都是悬停色；网易云里选中和光标有没有深浅之分没量过）。选中按曲目 id 记：歌单里同一首歌加了两回，两行一起亮、「从歌单移除」把两条都移除（要分开得给歌单条目单独做一套 id）。键盘只在**鼠标按过这张表的某一行之后**、并且**还有选中的行**时才归表管；触屏上没有键盘和多选（2026-12-10） |
| design.md §8.2 落地注「改名被占用时重试」 | 「临时文件改名盖掉原文件」被别的程序占着（Windows 上的杀毒 / 索引）时，是等一下再试还是直接报错；哪些地方接 | **重试**：间隔逐次加长、一共半秒，还不行才报错；只重试「拒绝访问」「被占用」这两种错误。只接小状态文件的四处（配置、已保存曲目的账本、在线歌词缓存、备份导出）——这些写盘失败没有重试入口，失败就是设置没存上。离线缓存 / 专辑导出 / 转换的大文件不接，那里失败是一次可以重试的任务（2026-12-10） |
| design.md §19.2 #23、§19.5.5 落地注 | 应用内代理（FR-7.7）落地时的几个取舍：只支持什么代理；哪些连接经过代理；手机上「跟随系统」怎么办；改了设置以后什么时候生效；要不要「测试连接」按钮；带用户名密码的地址怎么写 | **只支持 HTTP 代理**（Dart 的 `HttpClient` 没有 SOCKS；https 的请求也是经 HTTP 代理的 CONNECT 隧道），`socks://` 开头的地址在「手动填写」里不给保存。**带用户名密码的地址按 URL 的规矩写**（`http://用户名:密码@主机:端口`）：密码里的 `@` 写成 `%40`、`%` 写成 `%25`，中文可以直接写；用户名里不能有 `:` 和 `@`，用户名和密码里不能有空格，密码里不能有分号——填了直接说明原因（§19.5.5 落地注「用户名密码里的特殊字符」）。**只管出 App 的存储类连接**：Google 登录、Google Drive，以及开了「走代理」的 WebDAV / 百度网盘账号；在线歌词、发现页的曲源、yinxiad 同步、核心用 libcurl 的下载、libmpv 的直连播放都不经过代理。**本机回环地址一律直连**。**手机上读不到系统代理**（Android / iOS 没有对应的实现）：「跟随系统」在手机上等于直连（和以前一样还会去看 `http_proxy` 环境变量，手机上没有这个变量）——手机上要用代理就选「手动填写」。设置**对新建的连接生效**，开关账号的「走代理」会丢掉这个账号缓存的连接池（正在进行的请求会断一次）。**不加「测试连接」按钮**：代理通不通只有连真正的 Google 才算数，状态行已经写明「将经过代理 x」还是「直连（原因）」（2026-12-10） |
| design.md §7.1 落地注「手机端重排第二批」 | 手机上进了二级页（歌单 / 专辑 / 艺术家详情，「我的」里的各页）之后：迷你播放栏和底部 Tab 留不留；手机最窄支持到多宽 | **迷你播放栏留着、底部 Tab 让位**（2026-12-10；这是照「不改操作习惯」定的默认值，用户没单独说过）：二级页只盖住内容区，暂停 / 切歌随处可用；底部 Tab 不留，是因为内容区只有一条返回栈——留着的话，点另一个 Tab 得先把二级页退光，或者每个 Tab 各存一栈，「返回」回到哪里就说不清了。想改成「二级页里也留着 Tab」，只改 `app_shell.dart` 里 `bottomNavigationBar` 外面那层 `ValueListenableBuilder` 的判断，其余不用动。**最窄按 320 逻辑像素宽做**（用例里 320 宽的曲目行不溢出），再窄不保证（2026-12-10） |
| design.md §6.2「改歌词」 / §7.1 落地注「编辑歌词」 | 在 App 里改歌词落地时的几个取舍：改过的存哪儿；手机上、远程音乐源上的歌怎么办；往歌曲旁边写不进去时怎么办；哪些地方给入口；怎么改（原文还是逐句）；改过的那份要不要同步 / 备份；原文不是 UTF-8 的 `.lrc` 怎么办 | **桌面上、歌在本机音乐目录里的，直接写回歌曲旁边的同名 `.lrc`**（和「保存到歌曲旁边」是同一个文件，存完就是本地歌词）；**手机 / 平板和远程音乐源上的曲目存进音匣的数据目录** `<数据目录>/lyrics/edits/<曲目 id>.lrc`，读的时候盖在最前——手机上的音乐目录多半没有写权限，远程的不该被一台设备擅自改掉。桌面端往歌曲旁边写失败时**退而存进音匣的数据目录**，提示里说明。**入口只给两处**：播放页标题栏的「编辑歌词」和歌词区空状态的「添加歌词」；曲目行尾的 ⋯ 菜单和右键菜单里不加（那里是「对这首歌做什么」，改歌词是从播放页顺手做的事，有人提再加）。**对着 LRC 原文改**，不做打轴和逐句编辑；保存时整份替换，歌曲旁边已有 `.lrc`、而文本框里的不是从它来的时先问「覆盖已有的歌词？」。覆盖层**不进备份、不同步**（和在线歌词的缓存一个待遇；要跨设备时先得想清楚「两台设备各改了一份听谁的」）。**不是 UTF-8（GBK / ANSI）或者超过 1 MiB 的 `.lrc` 不把文件原文装进文本框**——装的是音匣解码之后重新拼的那一份（`[ti:]` 之类的标签不在）；这种文件算「歌曲旁边已有 `.lrc`、而文本框里的不是它的原文」，所以保存时先问「覆盖已有的歌词？」，选了「替换」写回去的就是 UTF-8 的文件（没改过时「保存」是灰的，不会原样重写文件）；专门转码的入口不做。保存的快捷键用 **Ctrl+S**，不用 Ctrl+Enter（§7.5）（2026-12-10） |
| design.md §6.6 / `app/windows/mflac_tools.cmake` | Windows 的包在**构建时**要从 `git.um-react.app` 下载两个固定的工具包（`um` 和 `qmpc-mmkv-cli`，CMake 的 `FetchContent`，按 SHA256 校验）。那台主机不通的时候怎么办（2026-12-10 晚它返回 522 / 523，`b775d62` 的 Windows 检查因此红了，用例都过） | **CI：等它恢复，重跑 Windows 那一个作业**（`POST …/actions/jobs/<id>/rerun`），不改 workflow。**不把这两个 zip 放进仓库、也不改从别处下载**——那是别人发布的二进制，换一个地方分发要用户拍板。本机要出包而主机不通时，设环境变量 `YINXIA_MFLAC_ARCHIVE_DIR`，指向一个同时放着 `um-windows-amd64-v0.2.20.zip` 和 `qmpc-mmkv-cli-v1.0.4-amd64.zip` 的目录（上一次成功构建留下的两份在 `G:\YinXia\PC\.flutter-build\windows\x64\_deps\yinxia_um-subbuild\yinxia_um-populate-prefix\src\` 和 `…\yinxia_qmpc-subbuild\yinxia_qmpc-populate-prefix\src\`，不在同一个目录，要先拷到一处）；CMake 照旧按 SHA256 校验。以后要是这台主机经常不稳，再考虑给 CI 加一层缓存（按这两个哈希做 key），现在没做 |
| design.md §6.3 落地注「均衡器」 | 均衡器在随包的解码库上「设了不出声」：换一份完整的 libmpv，还是在 App 这边想办法；拖动滑块时要不要实时生效 | **不换解码库**：在 lavfi 前面挂 mpv 自带的 `format=format=floatp`（App 这边一处改动，安装包体积不变，2026-12-10 已做）。随包的 libmpv 并不缺均衡器滤镜，缺的只是格式转换；以后真要换库，那是安装包大几十 MB 的事，要用户拍板。滑块**松手才生效**，不做拖动中的实时更新（每动一格都要重建一遍滤镜链）；真机上听了觉得「松手才变」别扭，再改成节流后实时打（2026-12-10） |
| requirements.md §8.2「实时状态」 / design.md §21 | 跨设备播放接力（FR-8.8）怎么做：走哪条路；要不要单独的开关；是不是实时的；接力时要不要让对方停下、要不要自动接力 | **只在网盘投递箱模式下有**：播放状态随每轮同步的设备卡片 `device.yxs` 走，不另开通道（自建服务器 `yinxiad` 那条路上没有放它的地方，不做）。**不单独设开关**——本机的播放状态跟着「播放记录不上传」：那个开关开着时这一行根本不写、卡片里也不带（正在听什么比历史记录更私密）；别的设备的记录照收，照样能接力过来。**不是实时的**：随每轮同步走，对方换曲 / 播放暂停之后要等一轮（改动后约 10 秒那一轮）才看得到，播放中的进度按上报时刻外推。**接力不会让对方停下**（没有「把播放挪过来」，两台可以同时放；面板上写明「对面不会停」），也**不自动接力**——别的设备开始播了只在本机没在播时提一句，由用户点（2026-12-11） |
| design.md §21.4 | 别的设备「正在播放」算多久；多老的记录还能接力；对方那一首已经放完了从哪里播；对方的倍速带不带过来 | 上报时在播、而且记录不超过**「同步间隔 + 10 分钟」**（夹在 10–70 分钟；缺省 5 分钟同步一次 → 15 分钟）才算「此刻在播」，否则显示「N 分钟前播放到 mm:ss」——设备被系统杀掉、来不及报「停了」时靠这个时间窗自己降级。**7 天内**上报过、而且本机库里有那一首的设备才列出来（正在播放的排前面）。接力从对方此刻的位置接着放（按倍速外推）；**离结尾不到 2 秒就从队列里的下一首开头播**，没有下一首就这一首从头。**倍速不带过来**（只用来外推进度）（2026-12-11） |
| design.md §21.4 | 什么时候提示「别的设备正在播放」；退出时要不要为接力多推一轮同步 | **只在本机没在播的时候提**（本机自己在听就不去打扰），同一段播放只提一次（对方停下来之后再播算新的一段）；提示上带「接力」按钮，本机库里没有那一首的设备不提。**退出时**（只有桌面有关窗收尾，手机 / 平板上 App 被系统结束前没有这一步）：退出前本机在播、或者还有写下来但没随同步发出去的播放状态，才多推一轮，**最多等 5 秒**，等不到也照常退出；顺序是「先把『本机没在播了』写进本机那一行 → 关播放器 → 推一轮」，反过来的话网速慢时退出要多听好几秒歌（2026-12-11） |
| design.md §21.5 | 「播放记录不上传」从开切回关、而本机正暂停着的时候，要不要立刻补写一次本机的播放状态 | **不补**（2026-12-11）：等播放器的下一次通知再写（正在播放的话下一个进度通知就会写）。补写会把这一行的时刻刷成「现在」，于是每次切完开关后的退出都要多推一轮同步。代价：暂停着切回来之后，发出去的是开关打开之前留下的那一行，别的设备可能把这一台显示成「正在播放」，最长一个时间窗（缺省 15 分钟）。用户碰到再说（2026-12-11） |
| design.md §22.5 / requirements D15 | 网页端用三种做法里的哪一种，先做哪一步 | **电脑上开着的音匣当服务器**（Windows 版内置一个网页服务：配对、把界面要的数据交给浏览器、按需传送音频和封面；同一套 Flutter 界面编成 WASM 在浏览器里跑），**再把同一个网页服务做成无界面的 Linux 程序**，放到用户的 Linux 服务器上；**核心不编进浏览器**（编是编得起来，但浏览器里的核心读不到电脑上的曲库，NAS / 网盘也是靠电脑那边的挂载和凭据读的，§22.5）；**网页服务不扩展 `yinxiad`**，用 App 已有的 Dart 代码写。用户 2026-12-14 同意按这个顺序往下做、并要求不影响现有功能，没有逐条确认过。Linux 那一档还没动手，默认做法：服务用 `dart compile exe` 编成可执行文件，核心在 Linux 上另编 `libyinxia_core.so`、同样经 `dart:ffi` 加载；那台服务器能不能读到 NAS 上的音乐取决于它和 NAS 的位置关系，动手之前先问用户（2026-12-14） |
| design.md §22.3 | 以后真要把核心编进浏览器时怎么编、放在哪 | 只走 **`-pthread` + `-fexceptions`**（编译和链接都要带）；核心跑在 **Web Worker** 上，界面线程对它的调用一律异步（主线程阻塞等它就会死锁）；页面带 COOP / COEP 响应头；要留住的数据接 IDBFS / OPFS；curl 不编。这些只在 node 里验过；动手之前先核实这个 Emscripten 版本把异常降成哪一种、浏览器支持到哪一步（2026-12-14） |
| design.md §23.3 | 网页访问缺省开不开、用哪个端口、怎么配对、配过的浏览器怎么作废 | **缺省不开**（config `web.enabled`），端口缺省 **8730**（`yinxiad` 是 8720，互不相干）。配对码**只从电脑上设置页的「网页访问」卡里出**：6 位数字、5 分钟内有效、同一时间只有一个、猜错 10 次作废。配过的浏览器记在 `<数据目录>/web-clients.json`，设置卡上逐个「解除」。会话靠 `HttpOnly; SameSite=Strict` 的 cookie，改东西的请求还要同源（带了 `Origin` 头才查，`/api/pair` 也查；curl 这类不带 `Origin` 的不拦——2026-12-14 写服务时定的默认值，§23.3）。`/api/call`、`/api/pair` 的请求体上限 1 MB（413）。**没有 HTTPS**——只在家庭局域网里用，不要把端口映射到公网（设置卡上写这一句）。浏览器和电脑可以同时出声，不做「只让一处播」（2026-12-14） |
| design.md §23.2 | 在网页上操作时，能碰到电脑上的哪些数据 | **只放行「浏览 + 播放」要用的**：曲目、专辑、艺术家、歌单、收藏、播放历史、播放进度、歌词、封面、扫描状态——读和写都给（在网页上收藏、建歌单，改的就是电脑上那一份；播放记录和进度也记在电脑上）。**其余一律不给**：曲源账号和凭据、音乐目录的增删、扫描、改标签、离线缓存、下载、转码、同步（含同步密钥）、备份、接力记录。新加的核心方法没人归类时用例会红，缺省不给（2026-12-14） |
| design.md §23.4 / §23.7 | 网页端第一版做到哪一步：有哪些界面；浏览器放不了的格式怎么办；主题这类个人设置存在哪 | **只有浏览 + 播放**：壳去掉发现、下载、文件夹这几项，设置页只留主题、解除配对、关于三块，有播放页和歌词；窄屏底部是「音乐库」「我的」两个 Tab。不做：编辑标签、转换格式、编辑歌词、缓存到本机、随身携带、接力、备份、无缝 / 均衡器 / 交叉淡化（网页的播放后端不支持，设置项也不显示）。浏览器没有解码器的格式（APE、WavPack、DSD、WMA）**明确提示「浏览器放不了，在电脑上能放」，不做实时转码**。主题、音量、播放模式存在浏览器里；渲染器从音匣自己这台电脑取，不连 CDN（2026-12-14） |
| design.md §23.4「渲染器」/ §23.5「网页文件」 | Flutter 网页产物缺省带的两样东西要不要留：service worker（把产物整个缓存进浏览器，约 42 MB）；`wasmAllowList`（缺省只有 Chrome / Edge 走 WASM，Firefox / Safari 走 JS 那一份） | **service worker 去掉**：网页文件只从自己这台电脑上发、每次重新校验（`WebStatic` 给 `Cache-Control: no-cache` + `ETag`），留着它只会多出「换了新版本要刷两次」的麻烦——做法是自己写一份 `app/web/flutter_bootstrap.js`（照构建出来的那份，去掉 `serviceWorkerSettings`）；第 7 步做了（`4bf8502`，§23.9「Windows 版接上网页服务」）。**`wasmAllowList` 不改**：Firefox / Safari 走 JS 那一份一样能用，只是慢一点；有人嫌慢再配（2026-12-14） |
| design.md §23.4「渲染器」/ §23.5 | 网页的 `index.html` 要不要开 `viewport-fit=cover`（开了界面铺到刘海、屏幕圆角底下，靠 `SafeArea` 让位） | **不开**：没有真机验过之前让浏览器把内容让出刘海和圆角（`index.html` 里那一行注释着，引擎启动时自己补一条不带 `viewport-fit` 的 viewport）。哪天在带刘海的手机上加到桌面、顶上多出一条白边或者内容被遮住了，再把它打开并在那台真机上看一眼（2026-12-14） |
| design.md §23.4「网页入口怎么起来」/ §23.9 | 网页上配好了、解除了配对、电脑那边把会话作废之后怎么回到该去的那一页；连不上电脑等多久；配对时没填设备名叫什么 | **整页重新进来**（`window.location.reload()`），不在原地换一份 `ProviderScope`——缓存着的 provider 全得清掉重来，整页重来最省事、不留半截状态。启动时问「配对过没有」最多等 **10 秒**（浏览器的 `fetch` 自己不超时，电脑关着时页面会白很久），超时算连不上。设备名留空按「浏览器」记。浏览器里的配置（localStorage）读不出来或写不进去时退回内存里的一份，不报错（2026-12-14） |
| design.md §23.4「渲染器」 | 网页上的中文字体：产物里不带中文字体，引擎启动后按需去 `fonts.gstatic.com` 取 Noto Sans SC 的分片。浏览器所在的设备没有外网（纯局域网）时中文是方框。第一版要不要把字体随包带上 | **不带**（2026-12-14）：没有外网时界面照常能用（配对、播放都验过），只是中文显示成方框；手机连着家里的 Wi-Fi 时多半有外网，取得到。要带的话二选一——把 Noto Sans SC 打进产物（每个浏览器都要先下，产物大十来 MB），或者自己放一份分片、由网页服务按需发（要改启动脚本的加载配置，没试过）。等用户在真手机上看过实际效果再定；嫌方框不能接受就做后一种（§23.4「渲染器」、§23.9「在真的浏览器里走一遍」） |

这些默认值可以被用户在任何时候否决；一旦否决，先改 `requirements.md` 对应条目，再回来改这里。

### 13.2 Jamendo API 具体契约（`JamendoSource` 实现参照）

公开 REST API，无需 OAuth，用 `client_id` 做鉴权；实现前以 Jamendo 官方文档为准核对字段名与限额，下表是搭建 `JamendoSource` 时的起点，不是最终真源：

```
GET https://api.jamendo.com/v3.0/tracks/
  ?client_id=<YOUR_CLIENT_ID>
  &format=json
  &limit=20
  &offset=0
  &search=<keyword>
  &tags=<genre_tag>          # 可选，按风格筛选
  &include=musicinfo         # 带曲风/BPM 等附加信息
  &audioformat=mp31           # 试听用低码率流；下载走 audiodownload 字段
```

**关键响应字段**（`results[]` 内每条）：`id`、`name`（标题）、`artist_name`、`album_name`、`duration`（秒）、`image`（封面 URL）、`audio`（试听流 URL）、`audiodownload`（下载 URL，若 `audiodownload_allowed=false` 则不可下载，只能试听）、`license_ccurl`（许可协议链接，必须展示）、`shareurl`（源站页面链接）。

**落地到 `SourceTrack`**：`sourceId="jamendo"`、`remoteId=id`、`license=license_ccurl`、`pageUrl=shareurl`、`downloadUrl` 仅在 `audiodownload_allowed=true` 时填充，否则下载按钮置灰并提示「该曲目不提供下载，仅可试听」。

**限速与合规**（对应 requirements.md FR-2.5）：客户端节流 ≤1 req/s、并发 ≤2；UA 固定为 `Yinxia/<app-version> (+<项目主页或联系方式>)`；搜索结果缓存 2 分钟、同关键词 24 小时内不重复请求；界面上每条结果展示 `license_ccurl` 对应的许可简称（如 "CC BY-NC-ND"）与指向 `shareurl` 的来源链接。

> 落地（2026-11-29）：`JamendoSource` 见 `app/lib/features/discover/data/jamendo_source.dart`，字段映射按上表写死在 `_parseTrack` 里；两个缓存数的冲突怎么取舍、`headers.status` 非 success 怎么归类，见 §6.4 的落地说明。用假 HTTP 顶替后 45 条用例零真实流量。**真接 Jamendo 联调时**若字段名对不上（上表自认是"起点不是最终真源"），改 `_parseTrack` 和本表一起改。

### 13.3 仓库初始化步骤（已完成，2026-11-27）

本节原本是「从空目录到能跑 M1」的操作清单，现在这些步骤**已经执行完毕并提交**，保留下来是为了说明仓库现状。

**已完成**：

- `git init`、`.gitignore`（覆盖构建产物、Flutter/Dart 中间文件、本地数据与配置）
- 顶层目录 `app/ core/ cli/ server/ tools/ legacy/`
- `convert_to_mp3.py` 与 `tests/` 移入 `legacy/`
- `flutter create app --platforms=windows,android --org com.yinxia --project-name yinxia`
- CMake 四件套（根 / `core/` / `core/tests/` / `cli/`），见 §16
- `core/include/yx/ffi.h` + `context.h`，`core/src/ffi/{dispatch,ffi_api}.cpp`——`app.info` 走通了完整的 C ABI 链路
- `core/src/util/{json.h,result.h}`
- `core/src/util/log.{h,cpp}`：spdlog 的轮转文件日志（§8.1 的 5×2MB），**按需装**——`yx_init` 的 `paths_json` 给了 `logDir` 才写盘（§14.8）
- `core/src/util/paths.{h,cpp}`：Windows 长路径三件套——`\\?\` 前缀（`win32Extended`）、走原生 `FindFirstFileW` 的目录枚举（`listDirectory`，libstdc++ 的 `directory_iterator` 在超长前缀路径上会**静默枚举 CWD**）、`createDirs`（`create_directories` 对前缀路径死循环）。核心全部文件系统调用点与三个枚举点（walker / 封面 sidecar / 转码输入收集）已接入（§14.8）
- `core/third_party/sqlite/`：SQLite 3.50.4 amalgamation 已 vendor
- `core/third_party/taglib/`：TagLib v2.3.2 源码快照已 vendor（§16.5），`meta/` 读写的都是真标签（扫描读 `tag_reader`，下载完成后写 `tag_writer`）
- `core/third_party/stb/`：stb_image / stb_image_write / stb_image_resize2 已 vendor（§16.5），`cover/` 的缩略图走它们
- `tools/gen_gb18030_table/`：`core/src/meta/gb18030_table.inc` 的生成器（一次性工具，产物已提交，构建不依赖它；见 §14.4）
- `core/third_party/curl/`：libcurl 8.23.0 源码快照已 vendor（§16.5；Windows 上 TLS 走 Schannel，无 OpenSSL），`test_http_client.cpp` 用本地 HTTP 服务器覆盖了真链路（§14.6）
- `core/tests/`：531 个用例，`ctest` 全绿（§14.2 有分层明细）
- `app/lib/core/ffi/`：手写绑定 + `CoreClient` + 事件流，41 个方法全部接上；Dart 侧 267 条用例（§15；含 `features/discover/` 的在线曲源层 48 条、UI widget 用例 53 条（29 条不加载 DLL）、队列/播放模式 13 条、PlayerService 状态机 23 条、AppConfig 7 条、崩溃落盘/日志导出/启动提示 9 条、壳层快捷键 6 条、下载分组/占用 5 条、歌词模型 7 条）
- `app/lib/features/discover/data/`：§6.4 的 `MusicSource` 抽象 + `JamendoSource`（限速/缓存/许可展示，45 条用例零真实流量，见 §6.4 落地说明）
- `app/lib/main.dart` + `app/test/widget_test.dart`：计数器模板换成了 M1 验收页（空状态卡 + `app.info` 展示 + 启动错误卡）；`pubspec.yaml` 加了 `path_provider`。语法层过了解析（`dart format`），`flutter run` 验证待 Flutter 升级
- `cli/main.cpp` + `core/src/transcode/`：`yinxia-convert` 已可用，退出码与 NDJSON 事件流按 `docs/transcode.md` 落地（§14.7）
- `core/src/{db,scan,meta,cover,download,transcode,sync}/README.md`：各自指回 §14 的职责说明

**M1 尚未完成的部分**：无——**2026-11-30 已盖章**。

| 待办 | 说明 |
|---|---|
| ~~`flutter run -d windows` 盖章~~ ✅ | 原来挡路的是 Windows 插件构建要求**符号链接支持**（系统「开发者模式」）。2026-11-30 开启后 `flutter build windows --release` 一次通过（只有 jni 插件一条无害的 C4090 警告）；顺手补了打包缺口——bundle 原本不带核心 dll，离开 `app/` 运行会 `CoreLibraryNotFound`，现在 install 段会拷进去、MinGW 运行时也静态进了 dll（§9.2 落地注）；窗口标题从模板的 `yinxia` 改成「音匣」（`runner/main.cpp`，用码点数组写，源文件保持 ASCII，否则 zh-CN 系统上 MSVC 按 936 读源码、C4819 被 `/WX` 升成错误）。验收：bundle 拷到仓库外启动，核心加载、建库、空状态页正常 |

（原来列在这里的「跑 `ffigen`」已经做完，但做法和计划的不一样：绑定是手写的，理由见 §15.1。「接 Android `externalNativeBuild`」也做完了（§18.5 落地说明），但它没在本机验证过——机器上没有 Android SDK/NDK，真跑一次 `flutter build apk` 算这条的收尾。「清空 Flutter 默认模板」同样做完了：`main.dart` 换成了正式 UI 的入口（ProviderScope + AppShell，M1 验收页的空状态/app.info 分别搬进了歌曲页和设置页），`widget_test.dart` 跟着重写。）

M1 的验收标准不变：App 能启动、显示空状态、`app.info` 调用返回正确的 `{name,abiVersion,dataDir,dbPath}`。**核心侧、Dart 接入层、UI 三条链路都通了**（`ctest` 531 条、Dart 侧 267 条可证——两边的计数随里程碑一路涨，M1 落地当时是 492/164；`flutter test` 直接跑，不再依赖 §15.7 的脚本）。代码层面 M1 已无待办。

### 13.4 版本锁定原则（不在本文档写死具体版本号）

本设计文档**刻意不写** Flutter SDK、media_kit、TagLib 等依赖的具体版本号，因为：

- 具体版本号应该在**真正开始写代码那一刻**锁定，而不是在设计阶段猜测一个未来可能已经过时甚至不存在的版本；
- 不同模型/不同时间接手，应该跑 `flutter --version`、`dart run ffigen --version` 等命令拿到当时的真实稳定版本，写入 `pubspec.yaml`（`environment.sdk`）、`.fvmrc`、`core/third_party/*/VERSION` 等 lockfile，并提交到仓库。

**版本号之外的硬约束，任何版本都必须满足**：

- Flutter：仅用 **stable 渠道**，不用 beta/dev/master。
- media_kit：必须支持 Windows + Android 的 libmpv 后端（这是选型的前提，见 §2.1）。
- TagLib：必须是**允许静态链接的许可分支**（MPL 或更宽松），不能引入 GPL 强传染依赖到闭源分发的二进制里。
- C++ 标准：至少 C++20（`std::jthread`、`concepts` 等在核心里会用到）。
- CMake：至少支持 `FetchContent` 或 vendored 子模块两种依赖方式之一（已选源码入库，见 §9.2，所以实际门槛很低）。

首次搭建环境的人/模型，装好之后应该把实际版本号回填进本节或各自的 lockfile，而不是留着让下一个人重新纠结。

**已锁定的版本（2026-11-27 实测环境，骨架 commit 时回填）**

| 依赖 | 版本 | 锁定位置 |
|---|---|---|
| SQLite amalgamation | 3.50.4 | vendored 源码 + `core/third_party/sqlite/SQLITE_VERSION.txt` |
| TagLib | v2.3.2（+ utfcpp 子模块快照） | vendored 源码 + `core/third_party/taglib/VERSION` |
| libcurl | 8.23.0 | vendored 源码 + `core/third_party/curl/CURL_VERSION.txt`（裁剪与开关见 §16.5） |
| stb_image / stb_image_write | v2.34 / v1.19 | vendored 源码 + `core/third_party/stb/STB_VERSION.txt` |
| stb_image_resize2 | v2.51 | 同上（注意它已从 stb 主仓库拆到 `nothings/stb_image_resize`） |
| nlohmann/json | v3.12.0 | `core/CMakeLists.txt` 的 `YINXIA_JSON_TAG` |
| spdlog | v1.17.0 | `core/CMakeLists.txt` 的 `YINXIA_SPDLOG_TAG`（Windows 上额外加 `SPDLOG_WCHAR_FILENAMES`，理由见 §14.8） |
| Catch2 | v3.16.1 | `core/tests/CMakeLists.txt` 的 `YINXIA_CATCH2_TAG` |
| CMake | 3.29.5（要求 ≥ 3.24） | 根 `CMakeLists.txt` 的 `cmake_minimum_required` |
| 编译器 | MinGW-w64 GCC 15.0.0 | 环境相关，不入仓库 |
| Flutter SDK | 3.50.1（stable，2026-11-29 升级） | 环境相关，不入仓库；`app/pubspec.yaml` 的 `environment.sdk` 为 `>=3.1.0 <4.0.0` |
| flutter_riverpod | 2.6.1 | `app/pubspec.yaml`（§2 选的 Riverpod 2 版本线；3.x 出了但没跟） |
| material_ui | 1.11.1 | `app/pubspec.yaml`（Flutter 3.47 起 material 拆出来的包，见 §15.7 的注记） |
| file_selector / path_provider | 1.0.3 / 2.1.x | `app/pubspec.yaml`（目录选择 / 应用数据目录） |

仍未锁定（对应模块开工时回填）：media_kit。

> TagLib 的许可硬约束（见上）在 v2.3.2 上是满足的：它是 LGPLv2.1 / MPL-1.1 双许可，我们取 MPL 那一支，静态链进闭源二进制没有传染问题；`COPYING.MPL` 随快照一起入库。

> Flutter 升级（3.10.6 → 3.50.1）附带的两个必知变化：一是 **material 拆包**——`package:flutter/material.dart` 弃用，新代码 import `package:material_ui/material_ui.dart`，且 pubspec 必须加 `material_ui` 依赖，否则 analyze 报一大片 undefined-name；二是本机 `flutter test` 跑加载 DLL 的用例时 PATH 里要有 MinGW 的 bin 目录（libstdc++-6.dll 等），`PATH="/c/mingw64/bin:$PATH" flutter test`。

### 13.5 Internet Archive 接口契约（`InternetArchiveSource` 实现参照）

2026-11-30 对真接口 curl 核对过；无需鉴权，UA 同 Jamendo（`Yinxia/<ver>`），合规闸门同样 ≤1 req/s、并发 ≤2（独立一道，§6.4）。

```
GET https://archive.org/advancedsearch.php
  ?q=(<keyword>) AND mediatype:(audio) AND licenseurl:*creativecommons.org*
  &fl[]=identifier&fl[]=title&fl[]=creator&fl[]=licenseurl
  &rows=<limit>&page=<offset ~/ limit + 1>&output=json
  [&sort[]=downloads desc]          # 仅 browse；风格标签 → AND subject:(<tag>)
```

- 关键词里的双引号换成空格再包括号（防注入 Lucene 语法）；`hiphop` 标签映射成 `subject:(hiphop OR "hip hop")`。
- 响应：`response.numFound`（总数）、`response.docs[]{identifier, title, creator, licenseurl}`；`creator` 可能是字符串或数组（数组用 ` / ` 拼）；`identifier` 为空的行丢掉；`licenseurl` 不是 creativecommons 的不要（查询已过滤，这里兜底）。
- 每条 doc → **专辑行**：`remoteId=identifier`、`isCollection=true`、`coverUrl=https://archive.org/services/img/<id>`、`pageUrl=https://archive.org/details/<id>`。

```
GET https://archive.org/metadata/<identifier>
```

- 响应：`metadata{title, creator, licenseurl}` + `files[]{name, source(original|derivative), format, original, title, track, length, album, artist, creator}`；未知 identifier 回 `{}`（→ `badResponse`）。
- `source=original` 且扩展名是音频（mp3 / flac / ogg / m4a / opus / wav / aiff）的文件，一个文件一首；`derivative` 按 `original` 字段挂到原件下当作同一首的另一版本。
- 版本排序（好→差）：FLAC 1000、其他无损 900、`NNKbps` 取数值、VBR MP3 220、Ogg 160、认不出 192。
- 字段回退：`artist` = 文件 artist → 文件 creator → item creator；`album` = 文件 album → item title；`length` 两种写法（`"92.02"` 秒 / `"01:32"`）都认；`track` 取 `"01/12"` 斜杠前的数字，按音轨号再按文件名排。
- 下载地址 `https://archive.org/download/<id>/<name>`，`name` 里的子目录保留、每段各自 URL 编码；`remoteId = <id>/<name>`。
- 错误：429 → `quota`，其余非 200 / 连不上 → `network`，坏 JSON / 缺 `response.docs` / 缺 `files` → `badResponse`。缓存：搜索 24h、浏览 2 分钟、item 清单 24h。

### 13.6 在线歌词接口契约（`QqLyricsSource` / `LrclibSource` 实现参照）

两家都是**没有官方文档的公开接口**，照 QQ 音乐网页版 / LRCLIB 站点自己在用的样子写；2026-12-01 对着真接口跑通过（`app/tool/lyrics_probe.dart`：晴天 / 周杰伦、Hello / Adele、Shape of You / Ed Sheeran 都取到了同步歌词）。接口变了就改这两个文件 + 各自的用例，调度、缓存、解析都不用动。整体规则在 §6.2「在线歌词」。

**QQ 音乐**（`features/lyrics/qq_source.dart`，id `qq`，排在第一个）

```
GET https://c.y.qq.com/soso/fcgi-bin/client_search_cp?cr=1&format=json&p=1&n=10&w=<标题 艺术家>&grzhcmd=4
  头：User-Agent: Yinxia/<ver>，Referer: https://y.qq.com/
  → {code:0, data:{song:{curnum, list:[{songmid, songname, interval(秒), albumname,
                                        singer:[{name}], …}]}}}
     没结果时没有 song.list；code ≠ 0 当没找到
GET https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?format=json&nobase64=1&songmid=<mid>
  头同上（不带 Referer 回 {code:-1310}；不加 nobase64 时 lyric / trans 是 base64）
  → {code:0, lyric:"<LRC 原文>", trans:"<LRC 译文，中文歌多半为空>"}
```

搜到的结果过一遍 §6.2「匹配」的打分再取词（头一条常是翻唱 / 伴奏）。它的 LRC 开头几行是制作人员名单（`词：` / `曲：`，带时间戳），照原样显示。

**「换一条」用的两个方法**（2026-12-09，§6.2「手动换一条」）：没有新接口。`candidates` 就是上面的搜索接口——QQ 取 `song.list`，候选的 key 是 `songmid`（没有 songmid 的条目丢掉），取词 (`fetch`) 时按这个 `songmid` 再调一次取词接口；LRCLIB 取 `/api/search` 的数组，候选的 key 是条目的 `id`（两段歌词都没有的条目丢掉），搜索结果里每条自带 `syncedLyrics` / `plainLyrics`，所以它的 `fetch` 不再发请求（候选上 `synced` 标出这一条有没有时间轴；QQ 的搜索结果里看不出来，不标）。

**LRCLIB**（`features/lyrics/lrclib_source.dart`，id `lrclib`，兜底；文档在 lrclib.net/docs）

```
GET https://lrclib.net/api/get?artist_name=&track_name=&duration=<秒>&album_name=
  → 200：一条 Track；404：没有。艺人 / 曲名要一字不差（不分大小写），时长 ±2 秒。
    带专辑问一次，404 后去掉专辑再问一次；本地没有时长就跳过这步。
GET https://lrclib.net/api/search?artist_name=&track_name=
  → 200：Track 数组（模糊）
Track = {id, name, trackName, artistName, albumName, duration(秒，浮点), instrumental,
         hasWordSync, syncedLyrics|null, plainLyrics|null, translatedLyrics|null}
```

带时间轴的（`syncedLyrics` 非空）优先，都只有 `plainLyrics` 时才拿纯文本的。`/api/get` 回来的也要再过一遍打分（去掉专辑那一次靠不住，同名不同人的会撞上来）。它要求 UA 带上身份、别多发——每家一道 ≤1 req/s 的闸 + 磁盘缓存就是为此。

共同约定：HTTP 走曲源那一层的 `SourceHttpClient`（`IoSourceHttpClient` 的超时在 main 里设成 8 秒，比曲源的 15 秒短——歌词就几 KB，某家在当前网络下连不通时别拖太久才换下一家）；响应不是 JSON / 状态码不对 / 形状对不上 → 当没找到（返回 null），不抛；连不上 / 超时 → `SourceHttpException` 原样抛给调度层。

---

## 14. `core/src` 目录职责与关键函数（C++ 实现骨架）

本节把 §9.1 的目录结构落到每个文件，供直接按文件名建空壳、填函数体。签名为**建议起点**，实现时可以调整参数顺序，但职责边界（哪层碰数据库、哪层碰网络）不应该变。

### 14.1 `ffi/` — FFI 边界

| 文件 | 职责 | 关键函数/类 |
|---|---|---|
| `ffi_api.cpp` | 实现 `ffi.h` 四个导出符号；持有 `yx_ctx`（内部是 `CoreContext*` 的 opaque 包装） | `yx_init` `yx_call` `yx_shutdown` `yx_string_free` `yx_abi_version` |
| `dispatch.h/.cpp` | 方法名字符串 → handler 的查找表；统一 try/catch，把 C++ 异常/`Result` 错误转成错误 JSON | `Json dispatch(CoreContext&, std::string_view method, const Json& args);`　`using Handler = Json(*)(CoreContext&, const Json&);` |
| `crash_record.h/.cpp` | §7.4「崩溃」的核心一半：`yx_call` 的 `catch(...)` 兜住未知异常后往 `<dataDir>\crash\` 落 `core-*.txt`（与 Dart 的 `flutter-*.txt` 同目录同管道） | `void writeCrashRecord(dataDir, method, what);` |
| `context.h/.cpp` | `CoreContext`：持有 db 连接池、线程池、EventBus、路径配置；生命周期等于一个 `yx_ctx` | `struct CoreContext { Database db; ThreadPools pools; EventBus events; Paths paths; };` |
| `event_bus.h/.cpp` | 把内部事件（扫描进度等）序列化成 JSON 并调用 `yx_event_fn`；按 (type, taskId) 做 250ms 节流 | `void emit(std::string_view type, Json payload);` |

**实现进度（2026-11-28）**：

| 文件 | 状态 |
|---|---|
| `ffi_api.cpp` | ✅ 已实现。`yx_init` 解析 `paths_json`（`dataDir` 必填，`dbPath` 可显式覆盖、测试可传 `":memory:"`，`logDir`/`logLevel` 可选、不给就完全不写日志，见 §14.8），建目录 → 开库 → 跑 migration → 取/生成 `device_id`，任一步失败就让整个 `yx_init` 失败（一个连不上库的 ctx 没有任何方法能正常工作）。`extractErrorCode` 拿到 `"前缀: 正文"` 的前缀后要**命中 §4.4 码表才算数**——`db/` 层抛的 `"repo_playlists: ..."` 和标准库异常是同样的形状，不过滤就会把实现细节当错误码漏给前端，认不出来的一律归 `internal`；失败的调用会顺手记一条 warn（成功的不记）。`yx_shutdown` 先析构 ctx（后台线程可能还在写日志）再卸日志。2026-11-30 补了 `catch(...)` 兜底（§7.4）：非 `std::exception` 的未知异常穿过 C ABI 是 UB（进程裸死），兜住后写 crash 记录（下行）+ 回 `internal` 信封 |
| `crash_record.h/.cpp` | ✅ 已实现（2026-11-30，M7）。`writeCrashRecord` 往 `<dataDir>\crash\` 写 `core-YYYYMMDD-HHMMSS-NN.txt`，格式对齐 Dart 侧 CrashLog 的 `flutter-*.txt`（time/kind/error 三要素；C++ 拿不到回溯，不写 stack）；dataDir 为空不写；留 10 份封顶**只停不删**（比"删最旧"少一个能出错的操作）；建目录/枚举走 `util/paths` 的 `createDirs`/`listDirectory`（fs::create_directories 对前缀路径死循环、directory_iterator 静默枚举 CWD，§14.8）；全程 `catch(...)` 吞错——兜底自己炸了就是套娃。**边界**：兜的是会 unwind 的异常类型；硬崩（访问违规/栈溢出那类 SEH）不走 unwind，GCC 也不转成 C++ 异常，那些仍带走进程——那属于系统级 minidump/WER 的领域 |
| `dispatch.h/.cpp` | ✅ 已实现。只做"名字 → handler"转发，不写业务逻辑；调用 handler 前统一加 `CoreContext` 上的一把互斥锁（§4.5 的 db-writer/db-reader 线程池落地前的过渡方案：`yx_call` 可能被多个 isolate 并发调到，而目前只有一条 sqlite 连接，`sqlite3_stmt` 不能跨线程同时用） |
| `context.h/.cpp` | ✅ 已实现（连接 + `device_id` + 一把锁；线程池/EventBus 待后续模块）。`context.h` 属于对外公开的 `core/include/yx/`，所以只前向声明 `db::Database`、用 `unique_ptr` 持有，构造/析构 out-of-line 放在 `src/ffi/context.cpp`——否则内部实现路径会泄露给所有使用方。`nowMs()` 是全核心唯一的"现在"来源：`db/` 层的写函数都要求调用方传 `now`，那个"调用方"就是 handler |
| `handlers_common.h` | ✅ 已实现。各 handler 共用的参数解析（`requireString`/`optString`/`intOr`/`boolOr`/`requireStringArray`/`parsePaging`）与 `optional<T> → JSON null` 的序列化约定。可选字段即使为空也出现在结果里（值为 `null`），前端拿到的记录形状固定，不用逐字段 `containsKey` |
| `handlers_library.cpp` | ✅ §4.2 的 `library.*` 全部方法：`addRoot`（重复路径返回原 id）/`removeRoot`/`roots`/`stats`/`tracks.get`/`tracks.query`/`albums.query`/`artists.query`/`folders.query`。分页接口的 `total` 与 `items` 共用同一套 WHERE，保证两者不打架（2026-11-29 给 filter 补的专辑/艺术家精确键同样走这套 WHERE/bind，语义见 §4.2 的注）；`addRoot` 只登记路径、不触发扫描（扫描是 `library.scan.start` 的事，分开才能先加几个目录再统一扫一次）。`scan.start/cancel/status` 三个方法只是 `scan::Scanner` 的薄包装：`start` 在当前线程（`dispatch` 已持有 `dbMutex`）内把 rootIds 解析完就把活甩给后台线程，立刻返回 `scanId`；`cancel` 找不到对应任务时返回 `{ok:false}` 而不是报错——前端的取消按钮和扫描自然结束之间天然有竞态。`cover.get` 也落在这个文件里（它按 trackId 或 coverId 查，跟 `library.*` 是同一类读操作；**coverId 分支是 2026-11-29 为专辑网格补的**——`Album.coverId` 是组内 `MAX(cover_id)`，借封面在聚合时已经发生，直取不再做第三级兜底，未知 id / 缓存缺文件同曲目分支一样返回 `path:null`）：`px` 只认 0/160/320，别的值直接 `invalid_arg` 而不是悄悄挑最近的一档；**"这首歌没有封面"返回 `{"path":null}` 而不是 `not_found`**——库里大半曲目没封面是常态，为此让 UI 处理一个异常分支不合理；缩略图不在缓存里（webp 解不开、或上次写到一半被打断）时回落到原图，调用方拿到的永远是"能显示的那一张"，`px` 只是建议 |
| `handlers_playlist.cpp` | ✅ `playlist.list/create/rename/delete/items/addItems/removeItems/moveItem` + `favorite.set/list`。`sort_key` 全部在这一层用 `fractional_index` 算好再传给 repo；批量操作要么全成要么全不成（异常触发 `Transaction` 析构回滚，不会留下删了一半的歌单）；对"改不存在的行"先查一次转成语义正确的 `not_found` |
| `handlers_playback.cpp` | ✅ `history.record/list/clear` + `playstate.get/set`。`playstate.get` 对没播过的曲目返回 `{positionMs:0, updatedAt:null}` 而不是 `not_found`——"没记录"本就等价于"从头播"，用 `null` 的 `updatedAt` 区分"真的播过且停在 0" |
| `handlers_download.cpp` | ✅ §4.2 的 `download.*` 七个方法 + §7.2 的 `removeAlbum`（2026-11-30，按专辑整组删除）。`enqueue` 只强制 `sourceId`/`remoteId`/`url`/`format` 四项，元数据能给多少给多少（§6.5 的落盘规则有兜底）；`removeAlbum` 的键是原始 (artist, album) 串——**空串合法**（那是「未知艺术家/未知专辑」分组）但键必须给全，`requireString` 把空串当缺失所以这里用 `optString` 补参数检查，返回 `removed`/`filesDeleted`/`bytesFreed` 三个实数；`pause`/`resume`/`cancel`/`remove` 对不认识的 id 一律 `{ok:false}` 而不是 `not_found`——按钮和任务自然结束之间天然有竞态；`list` 的 `state` 传了个认不出的字符串是 `invalid_arg`，而库里**存着**认不出的状态是 `db_error`（数据损坏），两者要分开报；`configure` 把设置合并进现有的那一份（省略的键保持原值），并在应用完之后调 `DownloadManager::start()` 放行队列，返回里带 `httpAvailable` |
| `event_bus.h/.cpp` | ✅ 已实现。节流键是 `(type, taskId)`，所以两次并发任务的 `*.progress` 不会互相压制；`emit()`（必发事件）除了无视节流，还会清掉该 taskId 的全部节流记录——一是防止下一个同 id 的任务被上一轮时间戳压住，二是这些条目不清理会随任务数无限增长。清理比较的是 `""+taskId` 整个后缀而不是裸 taskId，否则 taskId 为空的全局事件（`library.changed`）会把所有任务的窗口一起清空。回调在**锁外**调用：它会一路走到 Dart 侧，持锁期间阻塞会让所有发事件的线程互相卡死 |
| `handlers_relay.cpp` | ✅ 已实现（2026-12-11，跨设备播放接力的 `nowplaying.set/own/merge/list/resolve`，§21.3）。这一组都只碰 `now_playing` 一张表（`db/repo_now_playing`），**不发事件**。`set` 写本机那一行：不给曲目时只把原来那一行标成「没在播」（曲目 / 进度 / 队列留着），曲目已经不在库里时回 `ok:false` 且行不动；`merge` 落别的设备的卡片记录，比已有的行旧的不采纳，卡片里没有记录就删行；`list` / `resolve` 把记录里的曲目对到本机库（`db::resolveTrack`，按曲目身份而不是 id——两台设备上同一首歌的 id 不同）。时间戳一律取 `sync::nowMs` / 只读的 `sync::peekNowMs`（`sync/clock.h`），和别的设备写来的 `capturedAt` 是同一个钟。`core/tests/test_now_playing.cpp` 6 条 |

`c_string.h/.cpp` 单独存在是因为**分配器必须和 `yx_string_free` 配对**：后者就是 `std::free`，所以 `dupCString` 只能用 `std::malloc`，不能用 `new[]`。`ffi_api.cpp` 和 `event_bus.cpp` 共用它。

FFI 层测试：`core/tests/ffi_test_util.h`（临时目录 + ctx 的 RAII 脚手架 + 事件收集器 `EventSink`）、`test_ffi.cpp` 9 条（ABI 版本、`app.info`、建库、`:memory:`、参数错误、未知方法、`device_id` 跨重开稳定、`writeCrashRecord` 的落盘/封顶/坏路径三个 SECTION——§7.4 兜底）、`test_ffi_library.cpp` 13 条、`test_ffi_playlist.cpp` 15 条、`test_ffi_scan.cpp` 16 条（真的建文件、真的扫进库、真的收事件；其中 3 条用 `audio_fixture.h` 造出带真标签的合法 WAV，跑的是 TagLib 那条真分支）、`test_ffi_cover.cpp` 9 条（扫一遍带封面的目录再把缓存路径取回来，含缩略图缺失回落、缓存被清空、同专辑借封面、参数校验）、`test_event_bus.cpp` 11 条（含 `event json outlives the dispatch call`：把拿到的指针攒着、**回调返回之后**再解析，复现 Dart `NativeCallable.listener` 的真实时序，钉住 §4.1 的所有权契约）、`test_ffi_download.cpp` 10 条（第 10 条是 `removeAlbum` 的 JSON 契约：键必填但空串合法、整组清掉、没匹配全 0）。

`test_ffi_download.cpp` 里**一条都不测"下载成功"**：`yx_init` 建出来的 `DownloadManager` 拿的是真实的 `HttpClient`，这一层没有注入点。它只测 FFI 该负责的事——参数校验、JSON 形状、错误码，以及"不碰网络也成立"的那些状态流转（入队、按 id 查、取消一个还排着队的任务、`configure` 的回显与夹断）。队列本身的行为由 `test_download_manager.cpp` 用假 HTTP 覆盖（§14.6）。

§4.2 的 M1–M4 方法表到此已全部实现（含 `cover.get` 和不在原表里的 `history.clear`，共 **29 个方法**；M6 的三个 `transcode.*` 和 M5 的七个 `download.*` 在 2026-11-29 补上、§7.2 的 `download.removeAlbum` 在 2026-11-30 补上，合计 **40 个**；M7 的 `lyrics.get` 之后 **41 个**），TagLib 也已 vendor（§16.5），扫描链路读的是真标签、在 `readTags` 末尾顺手修掉 GBK 乱码（§14.4 `encoding_fix`），并且在 `parse_pool` 里顺手提取封面写进 `tracks.cover_id`（§14.5）。

① **Dart 侧接入层**（原计划的 `ffigen` + `CoreClient`）已完成，见 §15——绑定改成了手写，方法全部接上（这条写下时是 39 个，2026-11-30 `download.removeAlbum` 之后是 40 个、`lyrics.get` 之后是 41 个），Dart 用例也从当时"本机 Flutter 太旧还没跑过"的 95 条涨到 267 条全绿（见 §15.7）。③ **`transcode/` 与 `yinxia-convert`** 已完成，见 §14.7——八个文件、124 条用例，CLI 的退出码与 NDJSON 事件流按 `docs/transcode.md` §2.3/§3 落地，§9.1 的 `transcode.start` / `transcode.cancel` / `transcode.list` 三个 FFI 方法（M6）也已接上（**改成了进程内直接调 `transcode::run()`，不再监管 `yinxia-convert` 子进程**，理由见 §6.6）。⑥ **M5 的下载器**也已完成，见 §14.6 与 §6.5 的落地说明——三个文件，用例如今是 51 条（M5 落地时 40 条：manager 28 + task 11 + 降级构建里的 1 条 nullptr；vendor libcurl 后补了 7 条真链路、2026-11-30 `removeAlbum` 又加 5 条 manager 用例），全部走可注入的假 HTTP 或本地服务器，所以在没有 libcurl 的本机上照样跑得起来。核心侧的方法数因此到 **40 个**（M7 歌词的 `lyrics.get` 之后 41 个）。下一步按收益排（2026-11-30 的现状注）：② 安装/vendor libcurl，解开 `YINXIA_NO_CURL`——**已做**（§16.5，真链路 7 条也补了，§14.6）；④ 替换掉 `app/lib/main.dart` 的 Flutter 计数器模板，按 §7.2 建页面——**已做**（M2–M7 各页全落地，§7.2 落地注）；⑤ Android `externalNativeBuild`（§18）——**已落盘但没在本机真跑过**（§18.5）。§6.2 封面优先级的第四级（占位图）留给 UI，核心这边不做（UI 侧也已接，§7.1）。

> **前置依赖**：④ 需要先把本机 Flutter 从 3.10.6 升上去。§15.7 说明了为什么 ≥3.13 是硬要求，以及在那之前怎么用 `scripts/dart_check.sh` 验证这一层。

### 14.2 `db/`

| 文件 | 职责 | 关键函数/类 |
|---|---|---|
| `connection.h/.cpp` | 打开/迁移 SQLite；设置 WAL、busy_timeout、外键；分别提供只读/写连接句柄 | `class Database { Statement prepare(...); Transaction begin(); };` |
| `migrations.h/.cpp` + `migrations/0xx_*.sql` | 按 PRAGMA user_version 顺序执行迁移 | `void migrate(Database&, int targetVersion);` |
| `fractional_index.h/.cpp` | §5.3 的 base62 分数索引算法 | `std::string keyAfter(std::string_view last);`　`std::string keyBetween(std::string_view a, std::string_view b);` |
| `repo_tracks.h/.cpp` | tracks 表增删改查、分页、过滤、排序 | `upsertFromScan(...)`、`queryPage(Filter, Sort, offset, limit)`、`softDeleteMissing(rootId, seenPaths)` |
| `repo_playlists.h/.cpp` | playlists / playlist_items | `create/rename/remove`、`addItems`、`moveItem`（内部调 fractional_index） |
| `repo_favorites.h/.cpp` | favorites | `set(trackId, on)`、`list(offset, limit)` |
| `repo_history.h/.cpp` | play_history / play_state | `record(...)`、`getState(trackId)`、`setState(...)` |
| `repo_downloads.h/.cpp` | downloads 表 | `enqueue/updateProgress/markDone/markFailed/list` |
| `repo_changelog.h/.cpp` | 统一追加 change_log；P1 同步直接读这张表 | `void append(entity, entityId, op, rev, deviceId, payload);` |

> 约定：**每个写操作必须在同一事务里同时写业务表和 change_log**，否则 v1 预埋的同步字段会漏记。repo_* 不自行提交事务，事务边界由调用方（ffi handler）统一控制。
>
> 适用范围（2026-11-28 确认）：上述约定只覆盖会跨设备同步的业务表——`tracks` / `playlists` / `playlist_items` / `favorites`。`play_history` / `play_state` / `downloads` 属于**本机运行状态**，不写 `change_log`：播放历史跨设备合并的价值低而冲突成本高（同一首歌在两台设备各播一次是否去重、按什么窗口），"上次播放位置"和下载进度更是天然的单设备语义——另一台设备既没有那个临时文件、也接不上这次 HTTP 连接。真正需要同步的是下载完成后落进 `tracks` 的那一行，那条路径由 `repo_tracks` 负责。这也是 §5.2 里这三张表没有 `rev` / `deleted_at` 字段的原因。

**实现进度（2026-11-30）**：当前 `ctest` 总计 **531/531** 全绿（2026-11-30 之后又加了两批：全库 review 的回归用例 +12，§12.1；M7 歌词 +19，`[lyrics]` 标签，其中 `lyrics.get` 的 3 条同时算在 `[ffi]`，§6.2）。按 Catch2 标签看（下面各标签数截至 500 条那一版）：`[transcode]` 124 条、`[ffi]` 88 条（+2：`writeCrashRecord`，§14.1；`download.removeAlbum`，§7.2）、`[download]` 60 条（+6：`removeAlbum` 的 manager 5 条 + FFI 1 条）、`[cover]` 53 条、`[meta]` 46 条、`[scan]` 35 条、`[util]` 40 条、`db/` 的各 `repo_*` 加 `connection`/`migrations`/`fractional_index` 合计 89 条（+2：`listDownloadsByAlbum`、`softDeleteBySource`——标签有重叠——`transcode.*` 的 12 条同时算在 `[transcode]` 和 `[ffi]` 里，`download.*` 的 10 条同时算在 `[download]` 和 `[ffi]` 里，下载完写标签的那几条同时算在 `[download]`、`[meta]`、`[cover]` 里，所以这几个数加起来大于 500；明细见下表与 §14.1/§14.3/§14.4/§14.5/§14.6/§14.7/§14.8）。两个降级构建同样全绿：关 TagLib（`-DYINXIA_WITH_TAGLIB=OFF`）是 **495/495**，差的 36 条是真的要读写标签才有意义的那些（含读内嵌歌词的 2 条，§16.6）；关 libcurl（`-DYINXIA_WITH_CURL=OFF`）是 **523/523**，差的是本地 HTTP 服务器上的真链路用例（换成 1 条"空构建返回 nullptr"，§14.6）。另有 Dart 侧 267 条，见 §15 与 §10.2。

| 文件 | 状态 |
|---|---|
| `fractional_index.h/.cpp` | ✅ 已实现（`core/src/db/`），`core/tests/test_fractional_index.cpp` 8 条用例覆盖基本语义、非法参数、1000 次随机插入的顺序/长度不变式性质测试 |
| `connection.h/.cpp` | ✅ 已实现（`Database`/`Statement`/`Transaction` RAII 封装；`open()` 设置 `PRAGMA journal_mode=WAL`/`busy_timeout=5000`/`foreign_keys=ON`；`Transaction` 用 BEGIN IMMEDIATE，析构时未 commit 自动 ROLLBACK），`core/tests/test_connection.cpp` 5 条用例覆盖增删查改、NULL 绑定、事务未提交自动回滚、提交后持久化、外键约束生效 |
| `migrations.h/.cpp` + `migrations/001_init.sql` | ✅ 已实现（§5.2 的建表语句经 CMake `configure_file` 嵌入成 `generated/db/migrations_data.h`；`migrate()` 按 `PRAGMA user_version` 顺序执行，库版本比本构建内置的最新版本还新时拒绝启动），`core/tests/test_migrations.cpp` 6 条用例覆盖全新库迁移、幂等重跑、targetVersion 不降级、库版本过新时拒绝、v7 升到 v8 时已有的 `sync_peers` 行保留（2026-12-09 补）、v8 升到 v9 时已有的行原样留着（2026-12-11 补） |
| `repo_changelog.h/.cpp` | ✅ 已实现（`append()` 只负责写一行 `change_log`，不开启/提交事务——由调用方把它和业务表的写入包进同一个 `Transaction`；`rev`/`updatedAt` 都由调用方传入，内部不取"现在"，保持可测试），`core/tests/test_repo_changelog.cpp` 5 条用例覆盖字段写入、`ChangeOp` 到 TEXT 的映射、payload 为空/JSON 往返、未提交随事务回滚、多条追加的 seq 顺序 |
| `repo_tracks.h/.cpp` | ✅ 已实现（`upsertFromScan` 按 (root_id, path) 复用/新建一行，旧行复用原 id 且 rev+1、顺带把 deleted_at 清回 NULL；`softDeleteMissing` 把这次扫描没见到的 path 打墓碑；`getById`/`queryPage` 给 FFI 的 `library.tracks.get`/`library.tracks.query` 预留了现成实现，`queryPage` 的 search 目前是朴素 LIKE 子串匹配，FTS5 留作后续）。两个写操作都在内部调用 `repo_changelog::append`，`core/tests/test_repo_tracks.cpp` 10 条用例覆盖新建/复用/复活、墓碑范围（`softDeleteMissing` 按路径、`softDeleteBySource` 按 (source_id, remote_id)——后者只命中下载导入的行，用户扫进来的行 `source_id` 是 NULL 永远不会误伤；`removeAlbum` 靠它把库里的行一起收掉，墓碑可被同路径重下撤销，§6.5）、按 id 查找、过滤+排序+分页、loadScanIndex |
| `repo_playlists.h/.cpp` | ✅ 已实现（歌单与歌单项的增删改查，`sort_key` 一律由调用方传入——不在内部用 `fractional_index` 反推排序位置；`renamePlaylist`/`movePlaylist`/`deletePlaylist`/`removeItem`/`moveItem` 查不到对应 id 时抛 `std::runtime_error`；`addItem` 的 `trackId`/`trackRef` 两者都为空时抛 `std::invalid_argument`；`deletePlaylist` 软删歌单本身、不级联软删 `playlist_items`），`core/tests/test_repo_playlists.cpp` 9 条用例覆盖增删改查、未知 id 报错、软删不级联、排序与过滤 |
| `repo_favorites.h/.cpp` | ✅ 已实现（`favorites` 以 `track_id` 为主键，所以 `addFavorite` 用"先查后插/改"而不是 `INSERT OR REPLACE`——需要拿到旧 `rev` 才能 +1；重新收藏一条之前取消过的曲目会刷新 `added_at`，因为收藏列表按 `added_at DESC` 排序，用户期待"刚收藏的"排在最前，这点和 `repo_tracks` 保留原 `added_at` 的取舍不同，已在头文件注释里写明原因），`core/tests/test_repo_favorites.cpp` 7 条用例覆盖新增、重复收藏、取消后重新收藏刷新时间、未知 id 报错、`isFavorite` 语义、列表排序与过滤 |
| `repo_history.h/.cpp` | ✅ 已实现（`play_history` 只追加不去重——"最近播放"要不要折叠同一首歌是展示策略，不在 repo 层提前定死；`listHistory` 按 `played_at DESC, id DESC` 排保证同毫秒内顺序稳定；`clearHistory(before)` 返回实际删除行数，支持"只保留最近 N 天"。`play_state` 每曲一行、无 rev，所以直接用 `INSERT ... ON CONFLICT DO UPDATE` 而不是先查后写；`clearPlayState` 对不存在的行是 no-op——"没有记录"本就等价于"位置为 0"，不算调用方的逻辑错误），`core/tests/test_repo_history.cpp` 7 条用例 |
| `repo_downloads.h/.cpp` | ✅ 已实现（`enqueue` 处理 `UNIQUE(source_id, remote_id)` 冲突：已 `done` 的任务原样返回旧 id 不重下，其余状态复用旧行并重置为 `queued`、换上新 url——曲源的下载链接常带时效签名，旧的多半已失效；`updateProgress` 的 `bytesTotal` 传空表示"保持原值"，而 `setState` 的 `errorCode` 传空表示"清空"，两者语义不同已在头文件写明；`getDownloadById` 带前缀是为了避开 `repo_tracks::getById` 的同参不同返回类型冲突），`core/tests/test_repo_downloads.cpp` 11 条用例（第 11 条是 `listDownloadsByAlbum`：按原始 artist+album 精确匹配分组键、组内最新在前——`removeAlbum` 的查询半边，空串也是合法键） |
| `repo_now_playing.h/.cpp` | ✅ 已实现（2026-12-11，迁移 009 的 `now_playing` 表：跨设备播放接力「每个设备此刻在播什么」，§21.2）。**这张表不写 `change_log`**——它是「此刻」的状态，随设备卡片 `device.yxs` 原地更新，不进分段 / 快照 / 备份（理由见 §21.2）。`NowPlayingRecord` 存的是曲目的「身份提示」（`trackHint`：标题 / 艺术家 / 专辑 / 专辑艺术家 / 时长，外加 `trackRef`）而不是曲目 id，接收方用 `db::resolveTrack` 对到自己库里的行；`queue` 是最多 20 个身份提示的 JSON 数组（`kNowPlayingQueueMax`）。`nowPlayingToJson` / `nowPlayingFromJson` 是卡片里那一段的线格式（§21.3），读的时候不认识的对象、字段缺失都走兜底，倍速夹在 100–10000。用例在 `core/tests/test_now_playing.cpp`（和 FFI 那一层合在一起，6 条） |

`db/` 层至此全部完成，并在设计表之外补了三个文件：

- `repo_meta.h/.cpp`：`meta` 表的 key-value 读写与 `ensureDeviceId()`。`device_id` 必须跨进程稳定，否则 `change_log` 里会出现一堆"幽灵设备"；放在 `meta` 表里同时满足"跨进程稳定"和"跟库走而不是跟机器走"——用户把 `dataDir` 整个拷到另一台机器，那是同一个设备的延续。`core/tests/test_repo_meta.cpp` 4 条用例。
- `repo_roots.h/.cpp`：`roots` 表（本地根不写 `change_log`——`D:\Music` 在另一台机器上根本不存在，要同步的是扫出来的 `tracks` 而不是路径配置；**远程根在阶段 4 起写 `roots` 实体**，由 handler 写、不在 repo 里，见 §19.10.7；`rev` 列随迁移 007 补上）。`addRoot` 对已存在的路径返回原 id 而不是报 UNIQUE 冲突（重复添加同一个目录是常见误操作，等价于什么都没发生）；`removeRoot` 的 `deleteTracks` 语义见 §6.1 的补充说明；`listRoots` 用一次 LEFT JOIN 带出各根的存活曲目数，不做"列表里每行再查一次"。`rootSyncPayload(db, root)` 拼远程根进 change_log 的 payload（§19.10.7）。`core/tests/test_repo_roots.cpp` 7 条用例。
- `repo_library.h/.cpp`：`library.stats` / `albums.query` / `artists.query` / `folders.query` 背后的跨行聚合。和 `repo_tracks` 分开是因为两类查询的演进节奏不同（聚合将来可能要加物化缓存，行级 CRUD 不会）。专辑的唯一键是 `(album_artist, album)`，SQL 里用 `album_artist || char(31) || album` 拼出来去重；目录树在内存里建而不是在 SQL 里拼前缀（SQLite 没有现成的路径函数，`rtrim` 那套写法难读），一个根下的 path 量级就是曲目数，1 万首几百 KB 可接受。`FolderNode::trackCount` 只算**直接**挂在该层的曲目——要总数可以把子树加起来，反过来从累计值拆不回"这一层有多少"。另有 `findAlbumCoverId()`，为 §6.2 封面优先级的第三级（自己没封面就借同专辑其他曲目的）服务：`(album_artist, album)` **都为空时直接返回 nullopt**——那不是一张专辑，而是"所有没标签的歌"这一大堆，随便挑一张挂上去会让几百首不相干的曲目共用同一张图；结果按 `path` 取第一条，保证同一张专辑每次问到的都是同一张，否则 UI 上封面会随查询顺序抖动。`core/tests/test_repo_library.cpp` 12 条用例。

### 14.3 `scan/`

| 文件 | 职责 |
|---|---|
| `scanner.h/.cpp` | 编排 §6.1 四段流水线，对外暴露 start/cancel/status，内部用原子 flag 做取消 |
| `walker.h/.cpp` | 递归枚举；扩展名白名单与加密后缀名单常量都放这里 |
| `diff.h/.cpp` | 把某 root 下 (path,size,mtime) 读入内存 hash map，与文件系统枚举结果做差集，得出新增/变更/删除三个列表 |
| `parse_pool.h/.cpp` | 线程池包装，把 meta::parseFile 分发给 N 个 worker，结果汇总回单一队列交给 db 写线程 |

**实现进度（2026-11-28）**：四个文件全部落地，`scan/` 层共 33 条用例（`test_walker.cpp` 14 + `test_diff.cpp` 7 + `test_parse_pool.cpp` 12），加上 `test_ffi_scan.cpp` 的 16 条端到端用例。

| 文件 | 状态 |
|---|---|
| `walker.h/.cpp` | ✅ 已实现。用显式栈而不是 `recursive_directory_iterator`：要按文件名排序（结果可测）、要能整棵子树跳过、相对路径自己拼比每次 `lexically_relative` 便宜。目录名以 `.` 开头或命中 `$RECYCLE.BIN`/`System Volume Information`/`__MACOSX`/`lost+found` 的整棵跳过，跳过的子树**不计入** `skippedOther`（那个计数只给"看过但不要"的文件）。加密后缀按前缀认（`qmc*`/`mflac*`/`mgg*`/`ncm`），省得每出一个新变种就回来改名单。`resolvePath()` 负责在 Windows 上加 `\\?\` 前缀，并把相对路径里的 `/` 换成 `\`——带前缀的路径 Win32 **不做**正斜杠翻译，不换就直接打不开 |
| `diff.h/.cpp` | ✅ 已实现，纯函数（索引由调用方用 `db::loadScanIndex` 一次读好），所以能脱离 sqlite 单测。三种结果：`kAdded`/`kModified`/`kRevived`。墓碑行即便 size/mtime 和当初完全一致也要重新 parse——墓碑期间封面缓存可能已经被清掉了。`seenPaths` 含未变文件，直接喂给 `softDeleteMissing`；**walk 被取消时这个集合是残缺的，不能拿去打墓碑**，否则会把没扫到的曲目全删掉 |
| `parse_pool.h/.cpp` | ✅ 已实现。线程在构造时起好、整次扫描复用（一万首的规模下按批建线程的开销不可忽略），worker 数取 CPU 核数并钳到 `[1,8]`——再多只是在同一块盘上抢 IO。每批同步等待而不是全异步队列：commit 阶段每 200 条一个事务，顺序写入才能让 `scan.progress` 的计数单调。结果数组与输入等长，被取消时未处理的位置留 `nullopt`（已经开工的那条会跑完，不留半成品）；单个文件解析失败退化成"无标签"而不是让整批失败。封面（§6.2 前两级）也在这里顺手取：和标签解析同一批、同一个 worker，结果直接填进 `BuildResult.input.coverId`，随同一次 `upsertFromScan` 落库；同目录的 sidecar 封面有一层 memo，细节和它的取舍见 §14.5。**2026-12-08 起一批文件按所在目录交错派发**（`processingOrder()`：目录分组、各组轮流出一个，worker 按这个排列领活），同时开工的几个文件多半来自不同目录，存封面这一步才能真正并行；`parse()` 的返回值仍按输入顺序，不受派发顺序影响。用例在 `test_parse_pool.cpp`（名字里有 `directory by directory` / `input order across several directories` 的两条） |
| `scanner.h/.cpp` | ✅ 已实现。线程模型是这一块最容易踩的地方：`start()` 由 handler 调用，此时 `dispatch` 已经持有 `CoreContext::dbMutex`，所以 `start()` 内部**不能**再锁它（非递归 mutex，再锁就是死锁）；真正的扫描跑在 Scanner 自己的线程上，walk/parse 全程不持锁，只有 `loadScanIndex` 和每 200 条一次的 commit 才去抢锁，一次几万首的扫描因此不会把 UI 查询堵死。`CoreContext` 里 `scanner_` 必须是最后一个成员且在析构函数里显式 `reset()`——它的析构会 join 后台线程，而那个线程可能正拿着 `db_` / `covers_` 在干活。单个 root 失败（盘拔了）不拖垮其他 root，错误汇总进 `scan.done`。复活的行算 `updated` 不算 `added`（行还是原来那一行，歌单引用不能断） |

事件：`scan.progress` 走 250ms 节流，`scan.done` 必发且只发一次——取消和失败也走同一条路，用 `state` 字段（`done`/`cancelled`/`failed`）区分结局，Dart 侧只要监听一个事件就能把 UI 从"扫描中"切回去。有实际入库变化时额外发一条 `library.changed`。

### 14.4 `meta/`

| 文件 | 职责 |
|---|---|
| `tag_reader.h/.cpp` | 包一层 TagLib，统一输出内部 RawTags 结构（不关心具体标签格式） |
| `tag_writer.h/.cpp` | 反方向：把曲源给的元数据 + 封面写回文件（§6.5 下载完成后那一步） |
| `encoding_fix.h/.cpp` | GBK/GB18030 回转 + mojibake 启发式检测 |
| `title_fallback.h/.cpp` | 标题缺失时的兜底规则（§6.1） |
| `track_builder.h/.cpp` | RawTags + stat 信息 → Track 的组装与校验（时长/码率合法性） |
| `lyrics.h/.cpp` | 歌词：LRC 解析（含逐字时间、译文 / 音译分组、多段文本合并）+ 同名 `.lrc` / 内嵌歌词的查找（§6.2「歌词」，M7；2026-12-01 扩了逐字 / 分组，给在线歌词的 `lyrics.parse` 复用） |
**实现进度（2026-11-29）**：TagLib 已 vendor（v2.3.2，见 §16.5），`meta/` 五个文件全部落地，共 46 条用例。

| 文件 | 状态 |
|---|---|
| `tag_reader.h/.cpp` | ✅ 已实现。上层只认内部的 `RawTags`，不 include 任何 TagLib 头文件，所以 `YINXIA_NO_TAGLIB` 的降级分支一并保留着——没有 TagLib 的构建环境里整条扫描链路照样编译、照样跑（标题走文件名兜底）。统一走 `PropertyMap` 而不是 `Tag`：后者没有 `ALBUMARTIST`/`DISCNUMBER`，而 `PropertyMap` 的键名在 ID3v2/Vorbis/MP4/APE 之间是归一化过的。`optional` 为空 = 文件里没这一项；空字符串 = 有标签但内容为空，区分开才能让 `needs_meta` 的判断准。`"3/12"` 取前半截、`"2003-05-01"` 只取年份。**注意 TagLib 的 `isValid()` 比想象中宽松**：一个全是垃圾字节的 `.mp3` 照样被 `MPEG::File` 收下，只是标签空、时长 0——对扫描链路来说结论一样（入库 + 计入 `needs_meta`），不会让整批失败 |
| `tag_writer.h/.cpp` | ✅ 已实现（12 条用例）。和 `tag_reader` 对称：只认内部的 `TagEdit`，`YINXIA_NO_TAGLIB` 时 `writeTags` 恒返回 `Unsupported`（**不是 `Failed`**——下载链路要能照常走完）。三条规则值得记下来：①`optional` 的三种状态都有意义——`nullopt` = 不动、非空串 = 写成它、**空串 = 把这一项删掉**；②默认 `overwriteExisting=false`，**只补文件里缺的那几项**，理由见 §6.5；③"一项都不用改"返回 `Unchanged` 并且**完全不碰文件**——TagLib 的 `save()` 会重写整个文件，一张专辑十几次无谓的重写在机械硬盘上是看得见的。封面走 TagLib 2.x 的 `complexProperties("PICTURE")`，和 `cover_extractor` 读的是同一套归一化接口，所以不挑容器；`setComplexProperties` 返回 false（容器放不下图）不算失败，文字标签该写还是写 |
| `title_fallback.h/.cpp` | ✅ 已实现。音轨号前缀只认 1~3 位数字：四位数更可能是年份（`1984 Song` 原样保留）。**纯空格分隔时额外收紧到恰好两位数**，否则 `100 Years` 会被削成 `Years`；带 `.`/`-`/`_` 分隔符时没有这个歧义。剥完变空就说明它本身就是标题（`01` → `01`） |
| `track_builder.h/.cpp` | ✅ 已实现。`albumArtist` 缺失时回落到 `artist`——不然同一张专辑会按空字符串聚成一堆，`library.albums.query` 的分组（`album_artist \|\| album`）就废了。明显不合理的值直接丢（负数或 >24h 的时长、非正的码率/采样率/声道），宁可显示"未知"也不把垃圾写进库。`needsMeta` 由它产出，`scanner` 按 root 汇总进 `meta` 表的 `needs_meta:<rootId>` |
| `encoding_fix.h/.cpp` | ✅ 已实现。乱码的来源只有一个：ID3v2.3 的文本帧只允许 ISO-8859-1 和 UTF-16，而 2000 年代的国产软件往 Latin-1 帧里直接塞 GBK 字节，TagLib 按规范逐字节解成 U+0080..U+00FF。所以还原的第一步对两种变体是共用的——把码点倒回字节（**全部 ≤ 0xFF** 才继续，真中文/日文/emoji 在这一步就被挡掉），再问这堆字节是 UTF-8 还是 GBK。判定原则是**宁可不修，不要修坏**：误判一次把正确的 `Mötörhead` 变成汉字，漏修一次只是维持现状。因此 GBK 这一支设了四道 guard，每一道都对着一个具体反例：①每个高位字节都必须被一个合法双字节序列吃掉（尾部截断、`0x80` 开头一律否）；②解出来的码点不能落在 GBK 造字区（PUA，真实标签不可能有，出现就说明判断本身错了）；③至少两个汉字——`ação` 的 `ç+ã` 恰好是一个合法 GBK 对，只认一个就会把它改写；④至少一个 GB2312 基本区的字（两字节都 ≥ 0xA1）——`Björk` 的 `(0xF6,'r')` 是合法的扩展区序列，但基本区一个都没有。UTF-8-in-Latin-1 那一支（`Ã¤` 系列）条件可以松得多，UTF-8 自校验性强，西欧文字凑巧连成合法多字节序列的概率极低。整组标签**逐字段独立判定**：同一个文件"专辑名英文、曲名 GBK"很常见，绑在一起判会互相拖累。调用点在 `readTags` 末尾、`hasTags` 之后——修不修都不改变"有没有标签"这个结论，且修的结果随扫描一次性写库，之后不再重复猜 |
| `lyrics.h/.cpp` | ✅ 已实现（2026-11-30，M7；`test_lyrics.cpp` 现在 29 条，含 `lyrics.get` / `lyrics.parse` 端到端 4 条，降级构建无 TagLib 时少读内嵌的 2 条）。**2026-12-01 扩了三样**（在线歌词要用）：`LyricLine::words`（逐字时间，`splitWords`）、`LyricLine::kind`（同一时刻的行按文字分译文 / 音译并对齐到组首，容差 `kLyricGroupToleranceMs`）、`parseLrc` 的另外两个参数（单独给的译文 / 音译整段文本，`attach` 按时间戳挂到原文那一组后面）。规则全文在 §6.2「歌词」。配套两处小扩展：`tag_reader` 加 `readEmbeddedLyrics`（`LYRICS` → `UNSYNCEDLYRICS` → 第一个 `LYRICS:<描述>` 键，过 `fixMojibake`；无 TagLib 恒 nullopt）；`encoding_fix` 加 `decodeTextBytes`——给**整段文件字节**用的解码，和标签那套「宁可不修」的判定是两回事：`.lrc` 不是 UTF-8 就只可能是本地编码，猜错的代价是一行显示乱码而不是改坏库里的数据，所以 GBK 这里是**宽松**解（坏字节换 U+FFFD 继续），共用同一张 `gb18030_table.inc` |

测试侧有个专门的 `core/tests/audio_fixture.h`：手写 44 字节 WAV 头 + 一段静音造出**真的能被 TagLib 认出来**的音频文件，再用 TagLib 自己把标签写进去。这样不用往仓库里塞二进制 fixture，`test_tag_reader.cpp` / `test_tag_writer.cpp` / `test_ffi_scan.cpp` 就都能跑真分支（UTF-8 中文标签的端到端往返也在里面）。`test_download_manager.cpp` 里凡是要验标签写回的用例也都靠它——落盘的要是一串 `'A'`，`FileRef` 直接 `isNull`，那几条就只是在测"写不进去的时候不炸"。

GB18030 的双字节区（= GBK 全集）解码表是**自带的**，不调任何平台编码 API：Android NDK 既没有 iconv 也没有 `MultiByteToWideChar`，而且三端必须修出字节级完全一致的结果，否则同一个库在手机和 PC 上曲名会不一样。表由 `tools/gen_gb18030_table/` 生成（Windows-only，走 `MultiByteToWideChar(54936, MB_ERR_INVALID_CHARS, ...)` 枚举 lead `0x81..0xFE` × trail `0x40..0xFE`），产物 `core/src/meta/gb18030_table.inc` 提交进仓库——**构建时不跑生成器**，只有要升级映射表才需要重跑。表的布局是 `index = (lead - 0x81) * 190 + trailIndex(trail)`，`trailIndex` 把 `0x40..0x7E` 映到 0..62、`0x80..0xFE` 映到 63..189，23940 个槽位全部有映射。`.cpp` 里有 `static_assert` 盯着表的形状，改错了编译期就炸。GB18030 的四字节序列一律不认：会产生这种乱码的年代，写标签的软件只会 GBK，多认一种编码就多一份误判风险。

> 已知限制：`walker` 记的 `mtime` 只到**秒**（FAT/exFAT 的时间戳粒度本来就是 2 秒），而 ID3v2 标签区有 padding，改几个字符文件大小常常一字节不变。于是"同一秒内改标签"对 size+mtime 的 diff 是隐形的，要等下次有其他变化才会被发现。真实世界里标签编辑器不会这么快，但自动化测试会，所以 `test_ffi_scan.cpp` 的改标签用例显式把 `mtime` 推后两秒。彻底解决要引入内容哈希，成本远大于收益，暂不做。

### 14.5 `cover/`

| 文件 | 职责 |
|---|---|
| `cover_extractor.h/.cpp` | 从音频文件取内嵌图；找不到时按优先级找同目录图片 |
| `cover_cache.h/.cpp` | sha1 去重、落盘到分级缓存目录、生成缩略图（stb_image + stb_image_resize2，单头文件库，直接入库） |

**实现进度（2026-11-28）**：两个文件都已落地并**已接进扫描链路**，共 30 条用例（`cover_extractor` 17 + `cover_cache` 13），另有 5 条在 `test_parse_pool.cpp`、9 条在 `test_ffi_cover.cpp`、4 条在 `test_repo_library.cpp`（同专辑借封面）。

| 文件 | 状态 |
|---|---|
| `cover_extractor.h/.cpp` | ✅ 已实现。只负责 §6.2 优先级的**前两级**（内嵌 → 同目录 `cover.*`/`folder.*`/`album.*`）；后两级（同专辑其他曲目 → 占位图）要查库、要知道"同专辑"是谁，属于 scan/ 和 handler 的职责，塞进来会把一个纯函数模块变成要连数据库的东西。内嵌图走 TagLib 2.x 的 `complexProperties("PICTURE")`——它把 ID3v2 APIC、FLAC 的 `METADATA_BLOCK_PICTURE`、MP4 的 `covr`、APE 的 Cover Art 全归一化成同一个 `VariantMap`，不用再按容器写五份代码，这是 vendor 2.3.2 而不是 1.x 的直接好处。多张图时优先 `pictureType == "Front Cover"`，没有就取第一张（写标签的软件经常把类型留空或写错，有图总比没图好）。**格式一律按魔数判，不信标签里声明的 `mimeType`**：真实世界里 `image/jpg`、`JPG`、空字符串、甚至写着 png 实际是 jpeg 的都有。同目录找图是**列一次目录再比对**而不是逐个 `exists()`：一是 Linux 大小写敏感，`exists("folder.jpg")` 找不到 `Folder.PNG`；二是一个目录几十首歌，列一次比每首 stat 十二次便宜。认不出格式的一律当没有封面——`cover.jpg` 其实是个 HTML 错误页，下载封面时相当常见 |
| `cover_cache.h/.cpp` | ✅ 已实现。`cover_id` = **原始字节**的 sha1，也就是 `tracks.cover_id`；同一张封面被一百首歌引用只存一份，这是这一层存在的主要理由。布局 `covers/{orig,160,320}/<sha1 前 2 位>/<sha1>.<ext>`，分两级是因为几千张封面平铺在一个目录里在 Windows 和老文件系统上都会明显变慢。`put()` 幂等：已存在就直接返回路径，不重复解码编码（扫描一张专辑会连着调十几次）；原图在而缩略图缺（上次写到一半被杀进程）会补。**`put()` 会被 parse pool 的几个 worker 同时调用，2026-12-08 起同一张封面只让先到的那一个线程解码落盘，其余的等它写完直接拿结果**（下面的落地注）。落盘一律**临时文件 + rename**，否则断电会留下"存在但是半张"的缓存文件，`contains()` 说有、UI 加载却失败，比没有还糟；Windows 上两个 worker 同时 rename 到同一目标会失败，此时目标已存在就当成功（内容寻址的前提下，别人写的和我要写的是同一份字节）。缩略图一律存 JPEG（q=85）：320×320 的 PNG 往往比同尺寸 JPEG 大五到十倍，几千张封面差出来就是几百 MB；代价是透明区域会变成它底下的 RGB 值，相册封面基本没有有意义的 alpha，可以接受。等比缩放，**不裁切也不补边**，少数不方的封面让 UI 自己决定怎么摆——缓存层替它裁了就没法反悔。原图比缩略图还小时不放大。**解码失败不算失败**：原图照存、只是没有缩略图，webp 走的就是这一支（stb 不支持 webp，但原图交给 UI 一样能显示）。`locate()` 会校验 `cover_id` 的形状（40 位小写十六进制），否则 FFI 层把用户给的字符串直接传进来时，`"../../.."` 这种 id 会把路径拼到缓存目录外面去 |

安全边界：喂给 `stb_image` 的是**不可信输入**——用户音乐文件里的内嵌图、同目录随便一张图片，而 stb 自己的 README 写明"安全 bug 公开讨论、修复可能很慢，不接受这个风险就别用"。三道防线：①`cover_extractor` 先按魔数判格式，认不出的根本不交给解码器；②`kMaxCoverBytes`（32MB）挡住巨大的输入；③解码**前**先用 `stbi_info` 读图片头问尺寸，超过 `kMaxDecodePixels`（8000×8000）直接不解——图片头里的尺寸同样是不可信输入，一个 100KB 的 PNG 可以声称自己是 30000×30000，解出来就是 3.6GB，stb 不会替我们拦。另外 `stb_impl.cpp` 里只开 JPEG/PNG/BMP/GIF 四个解码器（`STBI_ONLY_*`），关掉 PSD/TGA/HDR/PIC/PNM 不是为了省那几 KB，是少一个解析器就少一类洞。

测试侧有 `core/tests/image_fixture.h`：手写一个最小 PNG 编码器（PNG 允许 deflate 用"存储"块，所以不依赖 zlib），造出**真的能被解码器读懂**的图。光拿几个魔数字节充数的话，`cover_extractor` 那一侧测得过去，到 `cover_cache` 要真解码缩略图就穿帮了。`audio_fixture.h` 里对应加了 `embedPicture()`，走的是 TagLib 的 `setComplexProperties`，和读的那一侧是同一套归一化接口，所以不挑容器格式。缩略图尺寸的断言不用 stb 去解，而是自己读 JPEG 的 SOF 段——否则就是拿被测代码验被测代码。

**接入扫描链路（2026-11-28）**：封面提取挂在 `scan::ParsePool::parseOne` 里，和标签解析同一批、同一个 worker 线程——它是纯 CPU+IO 的活，理应并行；更重要的是必须在 commit 之前算完，`tracks.cover_id` 和曲目本身是同一次 `upsertFromScan`，分两趟写就要多一次全表更新和多一轮 `change_log`。缓存实例挂在 `CoreContext::covers()` 上（根目录 `<dataDir>/covers`，在 `openDatabase()` 里一并建好，和库同生共死），`paths.dataDir` 为空时（只给了 `dbPath` 的测试场景）**返回 nullptr**，扫描照常跑、只是不写 `cover_id`，所以每个调用方都要判空。

一个性能上的取舍：`ParsePool` 为同目录的 **sidecar** 封面做了一层 memo（目录路径 → `cover_id`）。一张专辑十几首歌共用一个 `cover.jpg`，每首都去枚举一遍目录再读几 MB 图片的话，这件事会主导整次扫描的耗时（§6.1 的"1 万首 90 秒"）。memo 只活在一次扫描的范围内，单独一把锁，并且**允许两个 worker 同时撞上同一个目录各算一遍**——结果只取决于目录内容，两边算出来必然相同，为省这点重复工作去持锁做 IO 反而会把所有 worker 串起来。内嵌图**不能**这样缓存：同一目录下不同曲目完全可以带不同的内嵌封面（合辑、单曲集）。

> 已知成本：`extractEmbedded` 会把音频文件**再打开一次**（`meta::readTags` 刚开过一次），一次扫描因此多一轮 IO + 标签解析。要消掉它就得让 `readTags` 顺手把图片字节带出来，那会让 `RawTags` 背上几 MB 的 payload、并让 `meta/` 依赖 `cover/`，是个明显更大的改动。等 §6.1 的性能目标真被这件事卡住、有实测数据了再动，不在没有数据之前先优化。

> **落地注 · 同一张封面只让一个 worker 写（2026-12-08）**
>
> 起因是用户问「导入 1000 首歌会不会卡」。造了一个假库来量：1000 首、100 张专辑、每张 10 首，按专辑建文件夹；每首是一个 167 KB 的静音 MP3，带 ID3v2 标签，封面**内嵌**在文件里（1000×1000 的 JPEG，同专辑的歌嵌的是同一份字节）。条件：Release 核心 DLL、文件已经在系统缓存里、数据目录在 NVMe 上（i7-12700KF，20 线程 → 8 个 worker）。**修复前首次导入 2.7–3.0 秒，其中约六成是重复劳动。**
>
> 原因：`put()` 的「查到缓存里没有 → 解码 → 落盘」不是原子的。扫描顺序按路径排，同一张专辑的歌在一批里是连着的；一批 200 首交给 8 个 worker 时，它们手里常常是同一张专辑的歌，各自查到「这张封面还没存」，于是同一张图被各解码一遍、各编两张缩略图、各写三个文件。外置封面文件（专辑文件夹里的 `cover.jpg`）那一支同样中招——目录 memo（上一段）只省了「找图」，没省「存图」。对照实验：同一批 1000 个文件，只把同专辑的歌在扫描顺序上打散、内容一字不改，耗时就从 2.7–3.0 秒掉到 1.15 秒——差出来的就是重复劳动。
>
> 改了两处，各管一半：
>
> 1. **`CoverCache::put` 按 cover_id 排队**（`cover_cache.h/.cpp`）。新成员：`flightMutex_`、`flightCv_`、`inFlight_`（正在写入的 cover_id 集合）、`storeAttempts_`（计数器）。进 `put` 先等「没有别的线程在写这一张」，等到之后**在同一把锁里再查一次缓存**：命中且两张缩略图都在就直接返回；没命中（或者原图在、缩略图缺）才把自己登记进 `inFlight_`，放开锁去解码、落盘。离开时不管从哪条路走（成功、写盘失败、抛异常），作用域守卫 `Depart` 都把自己从 `inFlight_` 擦掉并 `notify_all`；被唤醒的线程重新查一遍，要么命中，要么自己再试一次——所以「上一次没解出缩略图（webp）」「上一次写盘失败」都不会被当成最终结果，也不会有人永远等着。`storeAttempts()` 只在真去动手时加一，命中不算：排查扫描耗时看它，按专辑存歌的库里它应该约等于不同封面的张数（修复前接近曲目数）。
>    - **踩过的坑：守卫里必须存 cover_id 的拷贝，不能存引用。** 第一版写的是 `const std::string& id`；Debug 构建不做返回值优化，`return stored;` 会先把 `stored` 移走，守卫析构时引用读到的是空串，`erase` 什么也擦不掉，等在条件变量上的线程永远醒不过来（表现为新加的多线程用例卡死）。原因写在 `cover_cache.cpp` 的注释里。
> 2. **`ParsePool::processingOrder`**（`parse_pool.h/.cpp`）：一批文件按所在目录分组，各组轮流出一个（`a/1、b/1、c/1、a/2、b/2、a/3`），worker 按这个排列领活。只做第 1 条的话，撞上同一张封面的后几个 worker 全在条件变量上干等，同一时刻只有一个 worker 在存封面；交错开之后同时开工的几个文件多半来自不同目录，存封面这一步才能真正并行。返回值是下标的一个排列，`parse()` 仍然把第 i 个文件的结果放回第 i 格，调用方看不出差别；取消检查、`nextIndex_++` 的派发方式都没动。目录名直接从相对路径字符串截到最后一个 `/` 或 `\` 之前，不绕 `fs::path`。
>
> | 库（都是 1000 首，封面 1000×1000、内嵌） | 修复前首次导入 | 修复后首次导入 | 没有变化的二次扫描 |
> |---|---|---|---|
> | 100 张专辑、每张 10 首，同专辑共用一张封面（常见布局） | 2.7–3.0 s | **0.72–0.84 s** | 0.05–0.09 s |
> | 同上，但同专辑的歌在扫描顺序上不相邻 | 1.15 s | 0.64–0.71 s | — |
> | 1000 首共用 1 张封面 | — | 0.44–0.63 s | — |
> | 没有封面 | — | 0.15–0.22 s | — |
> | 每首各带一张不同的封面 | 3.2–3.3 s | 2.9–3.1 s | 0.05–0.06 s |
> | 1000 张专辑、每张一首、各有一张封面 | 3.0–3.6 s | 2.9–4.0 s（两次运行之间本来就有 ±15% 的波动，没有变慢） | 0.08–0.10 s |
>
> 界面这一侧（`flutter test` 里挂上真壳量出来的；Debug / JIT 构建，比正式版慢，当上限看）：从点「添加文件夹」到扫描结束 3.0–3.1 s → **0.81 s**；干等扫描时最慢的一帧 42.8 ms → 26.0 ms；扫描期间界面线程调 `library.scan.status` 最长被挡的一次 8.3–13.8 ms → **1.7 ms**（它要排在一批 200 条的写库事务后面，这个数就是「界面最多卡多久」）。导入每首一张不同封面的库的同时滚动列表：慢滚每帧中位 16.7 ms → 13.1 ms（空闲时 10.0 ms）；快滚每帧中位 48.3 ms → 35.4 ms、最慢一帧 207 ms → 135 ms。
>
> 还剩的成本和**刻意没做的**：
> - 每首各带一张不同封面的库首次导入仍然要 3 秒左右。这是真活：1000 张图各解码一次、各写 3 个文件（磁盘上 419 MB），平均每张约 24 ms 的 CPU，8 个 worker 分摊。没有再去压单张封面的成本（比如先入库、缩略图放到扫描之后慢慢补）——3 秒里界面不卡死，等有真实用户的反馈再说。
> - 这种库在导入时快滚列表，帧时间比空闲时长（中位 25.7 → 35.4 ms），是 8 个扫描线程和界面线程抢 CPU。把扫描线程降到「低于正常」优先级能换来更顺的滚动，代价是导入慢一点。**没做**，缺省值记在 §13.1；要改的话在 `ParsePool` 的 worker 线程起来之后设一次线程优先级（Windows 是 `SetThreadPriority`，Linux / Android 那一侧接手时先查清楚用哪个接口，我没核实）。
> - 每批 200 条一个事务的粒度没动：首次导入期间界面线程最长被挡的一下已经降到 2 ms 以内，再调小只对「每首一张不同封面」的库有意义，而那一种的瓶颈不在这。
> - 首次导入时主内容区显示的是「没有匹配的曲目」（`songs_page.dart` 的 `_NoMatchView`：根目录已经加上、曲目还是 0 条、查询已经跑完），进度只在侧边栏底部的 `ScanProgressStrip` 里。导入已经缩到 1 秒以内，**没有**在主内容区另加整页进度；缺省值同样记在 §13.1。
> - **没测的**：冷缓存（机械盘、刚开机的 NVMe）、Android 真机（SAF / FUSE 上读文件慢得多）、正式版（AOT）的帧时间、真正的 1 万首。假库和量测用的临时用例没有进仓库，要重做的话照这个思路再写一遍：假库由一条设了环境变量才跑的 `Catch2` 用例生成（`writeSilentMp3` + `audio_fixture.h` 的 `tagFile` / `embedPicture`，封面是 `stbi_write_jpg` 现编的带渐变和噪点的 JPEG；「每首一张不同封面」的变体靠在 JPEG 的 EOI 之后追加唯一后缀把 sha1 区分开，像素不变，解码开销和真图相同）；量测是一个 `testWidgets`（`runAsync` 里 `addRoot`，之后按 16 ms 一帧真等，每帧量 `tester.pump` 的墙钟和 `library.scan.status` 的耗时）。
>
> 用例：`test_cover_cache.cpp` 的「cover cache stores an image once when workers race on it」（8 个线程同时 `put` 同一张图，`storeAttempts() == 1`，都拿到同一套文件）和「cover cache lets waiters retry a cover that got no thumbnails」（先到的没解出缩略图，后面每个都自己再试一次、都能返回）；`test_parse_pool.cpp` 的「parse pool hands a batch to workers directory by directory」和「parse pool keeps results in input order across several directories」。多线程用例里用 `std::atomic<bool> go` 让几个线程挤进同一段时间，图取 600×600——再小的话一次解码不到一毫秒，8 个线程撞不到一起。

### 14.6 `download/`

> **已落盘并实测通过**（2026-11-29；2026-11-30 补 §7.2 的 `removeAlbum`）。
> §4.2 的 `download.*` 七个 FFI 方法已接上，
> 由 `ctest` 的 60 条 `[download]` 用例覆盖（其中 10 条是 `[ffi][download]`，
> 7 条验的是落盘后的标签/封面写回，要 TagLib 才跑；7 条 `[download][http]`
> 走的是**真 libcurl**——`test_http_client.cpp` 在测试进程里起一个本地
> HTTP 服务器（127.0.0.1 随机端口，select 驱动的 accept 循环），覆盖 GET、
> 404-is-a-response、重定向只交最终头、206/Range、服务端不认 Range、
> onData 拒收中止为 cancelled、连接拒绝映射 `network`。不碰外网。这一组
> 是 vendor libcurl（§16.5）之后按新代码标准补上的——此前真链路零覆盖）。
> `removeAlbum` 的 5 条 manager 用例走的是注入的假 HTTP，两种降级构建里都
> 跑（§16.6）。实现与 §6.5 的差异列在那一节的落地说明里。

| 文件 | 职责 |
|---|---|
| `download_manager.h/.cpp` | 队列状态机、并发闸门、暂停/恢复/取消、落盘后写标签与入库，响应 download.* FFI 调用。`removeAlbum`（2026-11-30）：按原始 (artist, album) 整组清——文件/sidecar/`.part`/下载行/库里的墓碑一起收（文件按行里记下的 `file_path` 删，只删 `done` 行的；**不**按命名规则重算——重名时落成 `歌名 (2).mp3` 的那首、或失败行目标位置上用户自己的同名文件，按规则重算都会删错。2026-11-30 评审修正），正跑着的任务置 stop+removeAfter+removeFilesAfter 让 worker 自己收尾（runTask 的停止检查只在数据块之间做，最后一块落完就不再查，所以不能指望 cancel 拦住它）；删完 `softDeleteBySource` + 发一次 `library.changed`；目录只做**空目录剪枝**（`fs::remove` 对非空目录会失败，这正好是护栏——用户自己放进 `<root>/<artist>/<album>/` 的文件永远碰不到）。锁序见 §4.5 |
| `http_client.h/.cpp` | libcurl easy handle 封装，Range 续传、限速。抽成接口是为了能在测试里换掉（`core/tests/fake_http.h`）；没 vendor libcurl 时 `makeCurlHttpClient()` 返回 `nullptr` |
| `download_task.h/.cpp` | 单任务生命周期：写临时文件 → 校验 → 原子改名。**不碰数据库**，入库是 manager 的事 |

封面是 manager 用**同一个** `HttpClient` 去取的（同一份限速和 UA 设置），不另开一条网络路径——`download/` 之外没有任何地方会发 HTTP 请求，在线曲源的搜索走的是 Dart 侧的 `dio`（§6.4）。

配额（原计划的 `quota.h/.cpp`）没有实现，所以不在表里。它是 §6.5 里唯一一条「只产出建议、不自动删」的功能，做不做不影响下载本身。

### 14.7 `transcode/`（被 cli/ 与核心共用的实现放这里，cli/ 只做进程入口与退出码映射）

> **已落盘并实测通过**（2026-11-29）。`yinxia-convert` 的 §2 命令行、§3 NDJSON、
> §5 行为细节、§2.3 退出码全部实现，§4.2 的 `transcode.*` 三个 FFI 方法也已接上，
> 由 `ctest` 的 124 条 `[transcode]` 用例覆盖（其中 12 条是 `[ffi][transcode]`）。

| 文件 | 职责 |
|---|---|
| `options.h/.cpp` | §2.1 选项解析、§2.2 预设展开、取值范围校验。**不在 cli/ 里**，因为 `transcode.start`（§9.1，JSON 入参）必须和 argv 解析出完全一样的 `Options` |
| `plan.h/.cpp` | 输入递归展开、§2.1 输出目录推导、两种目录结构、重名 ` (2)`、DRM 判定、「已存在就跳过」「已是目标格式就复制」 |
| `encode.h/.cpp` | 把一次转换翻译成一条 ffmpeg argv；采样率/位深的解析规则；ffmpeg 查找 |
| `probe.h/.cpp` | 调 ffprobe 拿编解码、采样率、封面流、artist/album 标签 |
| `process.h/.cpp` | `CreateProcessW` / `fork+execv` 起子进程，分别收 stdout 与 stderr |
| `job_runner.h/.cpp` | §6.6 的任务编排：并行探测 → 串行规划 → 并行执行 → 事件与退出码。`RunHooks` 给进程内调用方两个口子：`cancelled()`（每取一个文件前问一次）和 `onEvent(Json)`（和 NDJSON 完全同一组对象） |
| `ndjson_writer.h/.cpp` | 按 transcode.md §3 的字段约定序列化每一行事件。事件的**构造**在 `events::` 命名空间里，和「往流上写」分开——同一组事件有两个消费者（NDJSON 和 `transcode.*`），分开才不会漂移 |
| `job_manager.h/.cpp` | §6.6 的任务队列：`transcode.start/cancel/list` 背后的那个对象。挂在 `CoreContext` 上，一条懒启动的后台线程串行跑任务，把 `RunHooks` 的事件翻成 `transcode.progress` / `transcode.done`。**它不碰数据库**，所以那条线程从不去抢 `dbMutex` |

**分层的理由**：除了 `process`/`probe`/`job_runner` 这三个，其余全是纯函数。
于是「位深写错」「少一个 `-map`」「重名编号不稳」这类**整批文件一起错、而且
听不出来**的 bug 可以在没有 ffmpeg 的机器上被单测钉死。原设计里按输出格式切
`encode_flac` / `encode_mp3` / `encode_aac` 三个文件，实际写出来三者共用的部分
（`-map`、`-map_metadata`、降采样、封面）比不同的部分多得多，合成一个 `encode.cpp`
反而看得清。

**几个落地时才暴露出来的决定**：

- **先写 `xxx.part` 再改名。** §5 承诺「可安全中断后重跑」，而直接写目标路径的话，
  中途 Ctrl-C 会留下一个"存在但是半截"的文件——重跑时它会被当成已完成跳过，
  用户永远拿不到完整的那一份。附带代价：ffmpeg 不能再靠扩展名猜容器了
  （`a.flac.part` 它不认），所以 `buildEncodeArgs` 对三种格式都显式写 `-f`。
- **并行探测 → 串行规划 → 并行执行**。规划阶段必须串行，否则重名的 ` (2)` 编号
  取决于线程调度，两次跑出来的文件名就不一样了。探测放在执行之前还有一个
  副作用好处：§3 的 `job` 事件第一条就要 `total`，而它只有在输入全部展开后才算得出来。
- **`--dry-run` 在事件流里发的是 `skip`（reason `dry_run`）。** §3 的 `type` 是闭集合，
  没有"计划"这一种；硬塞一条 `done` 会让消费者以为文件已经在那儿了。
  给人看的那一路不受这个约束，照常打印 `源 → 目标` 和完整的 ffmpeg 命令行。
- **有损源 + 默认 FLAC 输出 = 直接复制。** §1 写的是「不默认转 FLAC……只做直接复制
  或转 MP3」，两种都合规；取"复制"是因为用户要的是把这批歌搬过去，把一个 128k 的
  mp3 膨胀成五倍大的 FLAC 既占地方又骗人。要统一成 MP3 的话显式写 `-f mp3`。
- **`--dry-run` 也要求 ffmpeg 存在（否则退出码 4）。** 预览的意义在于和真跑一致，
  而"复制还是重编码"这个决定依赖 ffprobe 的探测结果；拿不到就只能给出一份会骗人的预览。
- **`NameRegistry` 只管本次任务内部的重名**，磁盘上已有的文件归 skip/overwrite 策略管。
  两者混在一起的话，`--overwrite` 重跑会把每个文件都写成 ` (2)`，一次翻一倍。

**`--structure` 的读法**：§5 开头那句「递归保留目录结构」和 §2.1 里 `flat` 是默认值
有张力。按 §2.1 的枚举实现：`flat` = 全部平铺到输出目录（冲突加 ` (2)`），
`artist-album` = `<艺术家>/<专辑>/<文件名>`，没有第三种。标签取不到时落到
`未知艺术家/未知专辑`，而不是让这个文件失败——用户一眼就能看出哪些需要补标签。
艺术家优先取 `album_artist`：合辑里每首歌的 `artist` 都不一样，按它建目录会把
一张专辑拆成十几个文件夹。

**测试用的假 ffmpeg**：`core/tests/fake/fake_ffmpeg.cpp` 同源编译成 `ffmpeg` 和
`ffprobe` 两个可执行文件放进构建树。探测模式下它把输入文件的内容原样吐出来，
于是一条用例只要把一段 ffprobe JSON 写进"音频文件"里，就能凭空造出"96kHz 的
有损源"这种现实中很难凑的组合；编码模式下输入路径里带 `fail` 就模拟一次解码失败。
这让 §7 的验收标准 2/3/5（失败隔离、中断重跑、DRM）在没装 ffmpeg 的机器上也能
每次构建都验一遍。真正验不了的只剩"转出来的声音对不对"，那本来就是人工验收。

### 14.8 `util/`

| 文件 | 职责 |
|---|---|
| `json.h` | nlohmann::json 的别名与常用转换辅助 |
| `log.h/.cpp` | spdlog 初始化、轮转策略（5×2MB，对应 §8.1）、运行期调级别、日志文件路径（M7 的「日志导出」要用） |
| `sha256.h/.cpp`、`sha1.h/.cpp` | content_id 与封面去重用 |
| `uuidv7.h/.cpp` | 实体主键生成 |
| `fs_name.h/.cpp` | 把标题/艺术家/专辑这类任意字符串变成一个安全的**单个**路径组件（`sanitizeComponent`），以及重名时的 ` (2)` 递增（`uniquePath`）。下载（§6.5）和转码（§2.1 的重名规则）共用这一份 |
| `paths.h/.cpp` | Windows 扩展长路径前缀（`\\?\`）、靠得住的单层目录枚举 `listDirectory`（libstdc++ 的 `directory_iterator` 对超长前缀路径会**静默枚举当前工作目录**，扫描/封面/转码的枚举必须绕开它）、`createDirs`（绕开 `create_directories` 对前缀路径的死循环）。`fs_name` 管单段长度，这里管整条 |
| `result.h` | 模板化的 Result 类型或等价错误传递类型，核心内部用它代替裸异常跨层传播，只在 ffi 边界转 JSON |

**实现进度（2026-11-29）**：`json.h` / `result.h` / `uuidv7` / `sha1` / `sha256` / `fs_name` / `log` / `paths` 已实现。数据目录解析最终没有做在核心里——由 Dart 侧算好经 `yx_init` 的 `paths_json` 传进来（§4.2），`paths` 实际交付的是 Windows 长路径三件套，全部接进了核心的文件系统调用点。

`log` 有两条立场性的决定。

一是 **spdlog 不出现在 `log.h` 里**，和 `tag_reader` 藏 TagLib、`http_client` 藏 libcurl 是同一个理由：日志调用散落在每个模块里，让第三方头文件跟着扩散到整棵依赖树，将来换实现就是一次全仓改动。代价是接口只收 `string_view` 而不是 fmt 的格式化串，调用方自己拼字符串——日志不在热路径上，这点开销无所谓。顺带堵掉一类事故：消息显式走 spdlog 的 `string_view` 重载，**绝不会被当成格式串**，否则一个带 `{}` 的文件名（`《某曲》{Live}.flac` 并不罕见）就能让 fmt 在日志里抛异常。

二是 **没调用过 `initLogging()` 时所有日志函数都是空操作**。核心是被 `yx_init` 装进别人进程里的一个库，不该在没人要求的情况下擅自往谁的磁盘上写文件。具体表现为 `yx_init` 的 `paths_json` 多了两个可选键：`logDir`（§8.1 的 `<dataDir>/logs`，App 启动时传）和 `logLevel`（`trace`/`debug`/`info`/`warn`/`error`/`off`，大小写不敏感，认不出来就退回 `info`——配置里写错一个词不该让核心起不来）。**不给 `logDir` 就整个不写盘**，这正是 `ctest` 的几百个用例保持安静的办法：默认按 `dataDir` 推出路径的话，每个用例的临时目录里都会留下一个打开的文件句柄，Windows 上那些目录随后删不掉。`initLogging`/`shutdownLogging` 按调用次数配对，所以一个进程里开两个 `yx_ctx` 时，第一个 `yx_shutdown` 不会把另一个的日志掐掉。

轮转**按文件大小**而不是 §8.1 画的 `yinxia-YYYYMMDD.log`：按日期切分没法保证"总共只占 10MB"，而扫一万首歌的那一天能写出几百兆。保住磁盘上限比保住文件名里那个日期重要，时间戳每一行里都有。实际文件是 `logs/yinxia.log`，轮转出来的是 `yinxia.1.log`…`yinxia.5.log`。每条消息都 flush：日志量低，而日志最有价值的时刻恰恰是进程没能正常退出的时候。

Windows 上给 spdlog 开了 `SPDLOG_WCHAR_FILENAMES`（见 `core/CMakeLists.txt`）。默认它走 `fopen(const char*)`，而那在 Windows 上按 ANSI 代码页解释字节——我们传的是 UTF-8，于是**中文用户名**的 `%APPDATA%\Yinxia\logs` 根本打不开，日志会静默消失。这是那种"开发机上永远复现不了、目标用户里却很常见"的问题。打开文件失败时 `initLogging` 返回 false 而不抛异常：为了记日志让核心起不来是本末倒置。

目前接上日志的地方：`yx_call` 的失败分支（§4.4 的错误码 + 方法名 + 原始消息；成功的不记——`library.tracks.query` 在滚动列表时每秒好几次，记下来只会把有用的行冲走）、`yx_init` 成功时的一行启动信息、以及 `download/` 里三处"失败但不该让任务失败"的分支（标签写回、许可 sidecar、任务本身的 `io_error`/`network`）。`test_log.cpp` 11 条 + `test_ffi.cpp` 里 2 条端到端（给了 `logDir` 就有文件、没给就连 `logs/` 目录都不建、`yx_shutdown` 必须把句柄还回去否则临时目录删不掉）。

`sha256` 和 `sha1` 一样是自己实现的，理由相同（不为一个几十行的算法拖一个平台相关依赖）。它只在下载的**可选**校验上用——曲源给了摘要才验，给不出来就只比 `Content-Length`。

`fs_name` 有四条值得单独说的规则。

一是**一律按 Windows 的保留字符来**，即使在 Linux 上也一样：那边只有 `/` 非法，但两边产出的目录名不一致的话，同步（§6.7）回来的路径就对不上了。顺带砍掉结尾的点和空格——Windows 上那种文件能创建，但之后打不开也删不掉。

二是**单段 200 字节的上限**（`kMaxComponentBytes`）。硬限制是文件系统给的：ext4 是 255 **字节**，NTFS 是 255 个 UTF-16 码元；取更严的字节口径，再给调用方留出余量——`sanitizeComponent` 的结果后面还要接 `"." + format`、`uniquePath` 还可能再加一个 ` (9999)`。超了不是名字难看，是 `open` 直接 ENAMETOOLONG，整首歌落不了盘。**截断点保证落在 UTF-8 字符边界上**：一个汉字三字节、200 不是 3 的倍数，一刀切必然切在字中间，产出的非法 UTF-8 会一路传染到 `tracks.path` 和 §4.1 的 JSON 序列化，比"名字太长"难查得多。截完还要再跑一遍边缘修剪，否则砍断的位置正好露出一个点时，第一条规则就白做了。注意这**管不了整条路径的长度**：Windows 不开长路径时整条限 260 字符，而 `<根>/<艺术家>/<专辑>/<标题>.flac` 四段很容易超过——那由 `paths` 的扩展长路径前缀兜底（§14.8）。

三是 **DOS 设备名的规避**：`CON`/`PRN`/`AUX`/`NUL`/`COM0–9`/`LPT0–9` 在 Windows 上任何目录里都不能用，`fopen("CON","w")` 写的是控制台而不是文件。两个容易漏的细节：扩展名不解围（Windows 只看第一个点之前那一截，`CON.mp3` 同样是设备），尾随空格也被忽略。处理方式是在设备名那一截末尾插一个 `_`（`Con.Man` → `Con_.Man`，而不是 `Con.Man_`——后者等于把扩展名也改了），用户还认得出这是哪首歌。这一步放在截断**之后**做：`CONcerto…` 砍短了也可能正好变成 `CON`。

四是 `uniquePath` 有一个**无法消除的 TOCTOU**：返回之后、真正创建之前别的进程可能抢先建出同名文件。下载器用它选临时文件的最终去向，而最后一步是 `rename`——真撞上了任务会标成 `io_error`，不会悄悄覆盖掉别人的文件。

以上由 `test_fs_name.cpp` 的 12 条用例覆盖，边界全部钉在"会在真机上炸"的那几个点上：200/201 字节、66 个汉字放得下第 67 个放不下、截断点正好是一个点、以及 `COM1` 是设备而 `COM10` 不是。

`paths` 是被三个 libstdc++（MinGW-w64，GCC 15）的实际行为逼出来的设计，先把实测结论摆出来——这三个都是"测试全绿但真机上静默出错"的类型：

1. **`fs::directory_iterator` 对超过约 260 个 UTF-16 码元的 `\\?\` 前缀路径，不报错也不失败，而是静默枚举当前工作目录的条目**。实测同一棵 5 层 ×60 字符的树：路径 ≤232 时枚举正确，≥293 时返回的是 CWD（构建目录）的 23 条，且 `error_code` 报"操作成功完成"。这是最阴的一个：扫描深层库目录时不是"看不见文件"，是"把 cwd 的文件当目录内容"（好在拼出来的完整路径后续 stat 会失败，深层文件表现为静默跳过而不是收进错误数据）。原生 `FindFirstFileW` 用同样的前缀路径到 415 码元都完全正常。
2. **`fs::create_directories` 对前缀路径死循环**：它按 parent_path 递归，而 libstdc++ 对前缀形式的分解不收敛。
3. **`fs::remove_all` 对树里含 >260 路径的树死循环**，哪怕树根本身是短的——它递归到超长那层时 directory_iterator 报错，它的处理不收敛（生产代码本来就没有 remove_all 调用点，这条只坑测试清理）。

另有两个分解层的怪癖：libstdc++ 把任何 `\\` 开头的原生路径（UNC、`\\?\`、`\\.\`）解析成空 root_name + root_directory，于是 `is_relative()` 对它们返回 **true**——相对性判断只对盘符路径做；`lexically_normal()` 会把 UNC 根的双反斜杠吃掉一个（`\\srv` 变 `\srv`），所以 UNC 永远不做词法规整。

于是 `paths.h` 的公开面就是三个函数，前缀形式**只拿去喂文件系统调用**（ofstream / rename / TagLib 的 FileRef），不落库、不进错误消息、不回传给 Dart——库和 UI 里存的永远是普通形式，前缀是每次进 syscall 时现场算的：

- **`win32Extended(p)`**：阈值版（文件操作用）。超过 `kLongPathThreshold = 240` 个 UTF-16 码元的绝对路径加 `\\?\` 前缀，UNC 改写成 `\\?\UNC\server\share\...`；相对路径与已带前缀的设备命名空间原样返回。长度按码元不按字节——那正是 MAX_PATH 的口径，130 个汉字不该被误判成超长。240 而不是 260 是给调用方留的余量：同目录还要拼 `.part`、` (2)`、`.tmp<counter>`。加前缀前先 `lexically_normal() + make_preferred()`：内核对带前缀的路径不做任何规范化，正斜杠和 `..` 会原样进内核（UNC 例外，理由见上）。单文件操作（open / stat / rename / remove / copy_file）在前缀形式上**任何长度都可靠**，坏的不是"前缀"而是上面那三个会自己递归/枚举的接口。
- **`listDirectory(dir, ec)`**：单层目录枚举，Windows 上直接走 `FindFirstFileW`。返回 `DirEntry{name, isDirectory, isSymlink}`：`name` 是纯文件名，`dir / name` 拼出来自然是普通形式（前缀不外漏）；`isSymlink` 按重解析点判定，junction 也算——对扫描器更安全，跟着 junction 走可能绕进环。`FindFirstFileW` 会吐出 `.` 和 `..`，必须拦掉：调用方拿 `..` 去拼"目录 / 名字"会得到父目录，按目录递归就是往上一层删。顺序是系统给的（NTFS B+ 树序），要稳定序调用方自己 sort。失败写 `ec`，失败前已拿到的条目仍返回。非 Windows 平台用 `fs::directory_iterator`（那边没这些坑）。
- **`createDirs(dir, ec)`**：语义对齐 `fs::create_directories`；超长时按反斜杠边界逐层 `create_directory`（单层在前缀形式上是好的），根段（`\\?\C:` 或 `\\?\UNC\server\share`）不 mkdir。

接入点：`download_task` 的临时文件打开/收尾 rename/remove、`download_manager` 的临时清理和许可 sidecar、`cover_cache` 的原子写、`cover_extractor` 与 `tag_reader`/`tag_writer` 的 TagLib FileRef（TagLib 2.3 的文件层就是 `CreateFileW`，前缀原样通过，它自己超长时还会加前缀）、`transcode` 的 plan/job_runner、`fs_name::uniquePath` 的 `exists` 探测。三个枚举点（`walker` 的目录遍历、`cover_extractor::findSidecar`、`transcode::collectInputs` 原来的 `recursive_directory_iterator`）全部改成 `listDirectory` 驱动的显式栈。`test_paths.cpp` 10 条用例：形式类（相对/空/短路径透传、阈值按码元计、前缀后的正斜杠与点段、设备命名空间透传、UNC 只在超长时转）、`listDirectory` 对深前缀路径**列对目录自己的内容**（回归那条 bug 的正主）且目录不存在时必须报错、深路径上建/写/读/rename/remove 的完整往返、TagLib 经长路径读写标签。`test_paths` 自身的清理也走 `listDirectory` 递归——`remove_all` 碰上残留的超长树就挂。

`sha1` 是自己实现的（几十行），不链 OpenSSL/CryptoAPI——核心要原样编进 Android/iOS，多拖一个平台相关依赖不值当。它**只用于内容寻址**（封面 `cover_id`，将来还有 `tracks.content_id`），抗碰撞强度不进入威胁模型：能构造碰撞的人也只能让自己的两张封面共用一个缓存文件。真要换 SHA-256，走一次迁移、把 `cover_id` 带上算法前缀即可。用例的期望值全部取自 RFC 3174 的测试向量和 `sha1sum` 的独立输出，不是从自己的实现里抄的；55/56/64 字节三个长度专门盯着补位块那条最容易写错的分支。

### 14.9 `sync/`（P1，✅ 核心合并逻辑已落地 2026-12-01；不含网络）

> 2026-12-02 设计的新文件：`sync/mailbox.*` 已落地（2026-12-04，见下表）；`meta/sparse_stream.*` 随阶段 1 落地（§19.16）。设计初稿里单列的 `db/root_uri.*`、`db/repo_accounts.*`、`db/repo_cache.*` **没有按独立文件实现**：账号与根的校验在 `ffi/handlers_sources.cpp`，根 URI 的拼 / 拆在 Dart 的 `features/sources/root_uri.dart`，缓存索引的 SQL 在 `ffi/handlers_cache.cpp` 和 `db/repo_tracks.cpp`。

| 文件 | 职责 |
|---|---|
| `change.h/.cpp` | `Change` 线格式（§6.7 落地注）、L1 实体清单、LWW 裁决 `compareVersions` |
| `pull.h/.cpp` | `pullChanges`：按 seq 增量导出 change_log（实体过滤 / 排除设备 / limit） |
| `apply.h/.cpp` | `applyChanges`（LWW + 幂等 + 回声）、挂起队列 `sync_pending`、游标、`resetSyncState` |
| `crypto.h/.cpp`、`library.h/.cpp` | 投递箱加密：PBKDF2 口令派生、AES-256-GCM 的 `.yxs` 封装、library.json 读写（§19.10.3 / §19.10.4 落地注，2026-12-04） |
| `clock.h/.cpp` | 同步用的单调逻辑时钟 `nowMs(db)` / `observe`（§19.10.9 落地注，2026-12-04） |
| `mailbox.h/.cpp` | 投递箱：分段 / 快照的打包（`buildSegment` / `buildSnapshot`）与合并（`ingest`）、`device.yxs` / `cursors.yxs` 的封装（`sealMeta` / `openMeta`）、每个同步位置的发布进度、对端台账 `sync_peers`、换设备 id（§19.10.5 / §19.10.6 / §19.10.8 落地注，2026-12-04） |
| `ffi/handlers_sync.cpp` | `sync.changes / apply / markPushed / status / retryPending / reset` 的 FFI 入口（yinxiad 模式那一半 + `sync.status`） |
| `ffi/handlers_mailbox.cpp` | `sync.library.* / sync.key.* / sync.mailbox.* / sync.pubCursor* / sync.peers.* / sync.rotateDeviceId` 共 16 个方法的 FFI 入口（§19.12） |
| `db/track_identity.{h,cpp}` | 跨设备身份：`trackRefOf` / `trackHintOf` / `resolveTrack`（§5.1 三级 + 远程根曲目的第零级 `root:<rootId>:<path>`，§19.10.7） |

配对码 / token / TLS 指纹那一半在 `server/`（§17），不在核心里。用例：`tests/test_sync.cpp`（合并逻辑 15 条）、`tests/test_ffi_sync.cpp`（FFI 3 条）、`tests/test_sync_crypto.cpp`、`tests/test_sync_clock.cpp`、`tests/test_local_only.cpp`、`tests/test_sync_mailbox.cpp`（投递箱核心 7 条 + FFI 1 条）、`tests/test_sync_roots.cpp`（`roots` 实体 4 条，`apply.cpp` 里的 `applyRoot` 和根的墓碑）。

---

## 15. Dart 侧的核心接入层

> **已落盘并实测通过**（2026-11-29）。本节和 §16 一样只讲**设计意图与约束**，不复制文件内容——真实内容以 `app/lib/core/` 和 `app/lib/features/*/data/` 为准，避免文档和代码两边漂移。
> 本节描述的全部代码由 `flutter test` 验证（Flutter 3.50.1）：**250 个用例全绿，0 跳过**（82 条对真的 `libyinxia_core.dll` 跑端到端——58 条数据层 + 24 条 UI widget（含 §7.5 快捷键的 5 条、§7.4 启动崩溃提示的 2 条、下载页分组/整组删除的 1 条）；157 条不加载 DLL——138 条纯逻辑（其中 45 条属于 `features/discover/` 的在线曲源层、13 条属于 `lib/playback/playback_queue.dart` 的队列/播放模式规则、16 条属于 `lib/playback/player_service.dart` 的状态机、7 条属于 `AppConfig` 的 §8.2 存取、9 条属于 `features/settings/` 的崩溃落盘/日志导出/启动提示、5 条属于 `features/downloads/album_groups.dart` 的分组与占用 stat、2 条属于下载模型的 `AlbumRemovalResult`，这几层不过 FFI，见 §6.4 与 §6.3 的落地说明）、5 条发现页 widget（假 HTTP，同样不碰 DLL）+ 2 条 main.dart 启动错误分支 + 6 条播放栏/播放页 widget（`FakePlayer` 假后端）+ 6 条设置页 widget（真 `AppConfig` 落盘断言，§15.7 陷阱 4））。

分层是固定的四层，上层只许依赖下层：

```
features/*/data/*Repository   ← 业务代码只碰这一层
        ↓
core/models/*                 ← 把 Map<String,dynamic> 收成类型
        ↓
core/ffi/CoreClient           ← 串行化 + 信封拆解 + 事件流 + 生命周期
        ↓
core/ffi/bindings.dart        ← dart:ffi 原始符号（5 个）
```

### 15.1 `bindings.dart` 是手写的，不是 ffigen 生成的

本文档 v0.1 写的是「`dart run ffigen` 生成 `bindings.g.dart`」。实现时改成了手写，理由：

- §4.1 的 ABI 是**冻结**的——一共 5 个导出符号、1 个函数指针 typedef、1 个 opaque struct，头文件自己就写明「新增能力一律通过 `yx_call` 的 method 字符串扩展，不新增导出符号」。它不会随功能增长而变化，所以「自动跟随头文件」这个 ffigen 的核心价值在这里基本为零。
- ffigen 需要本机装 LLVM/libclang。为了 ~40 行绑定，让每个贡献者和每个 CI 节点都背一个几百 MB 的本机依赖，不划算（这台开发机上就没有，这也是最初发现问题的原因）。

代价是绑定和 `yx/ffi.h` 之间靠人工保持一致。缓解办法：仓库里留着 `app/ffigen.yaml`，装上 LLVM 之后跑一遍就能和手写版本对拍，类名与成员名是**照 ffigen 的默认命名写的**，为的就是让那个 diff 干净。生成产物 `bindings.g.dart` 已 gitignore，不参与编译。

符号在 `YinxiaCoreBindings` 的构造函数里**一次性全部解析**：少一个符号就立刻抛 `ArgumentError`，而不是等第一次调用才炸——那时候堆栈里只剩 UI 代码，根本看不出是库版本不对。

### 15.2 `library_loader.dart` — 找到那个 .so/.dll

`openCoreLibrary({String? overridePath})`：

- 环境变量 `YINXIA_CORE_LIB` 或显式传参指定的路径**永不回退**。指错了就该报错，静默 fallback 到另一个库是更糟的结果。
- 否则按「裸名字（交给系统搜索路径）→ `../build/core` → `../build-notaglib/core`」的顺序试。
- Windows 上**两个名字都要试**：`yinxia_core.dll`（MSVC）和 `libyinxia_core.dll`（MinGW 会加 `lib` 前缀）。
- iOS 走 `DynamicLibrary.process()`（静态链进可执行文件）。
- 全试完还没有就抛 `CoreLibraryNotFound`，异常里**列出试过的每一条路径**。

> 实测坑：`DynamicLibrary.open` 底下是 Win32 `LoadLibrary`，它不认 MSYS 风格的 `/g/EvolMusic/...` 路径，脚本里传路径必须先 `cygpath -w`。另一个坑是 MinGW 产物依赖 `libstdc++-6.dll` 等运行时，机器上若存在**多份** MinGW（例如 Git for Windows 自带的那份排在 PATH 更前面），`LoadLibrary` 会找到文件却找不到符号，报的是 127 而不是 126，看起来像「库坏了」。第三个坑更阴：脚本靠 `CMakeCache.txt` 里的 `CMAKE_CXX_COMPILER` 找对那套运行时，但 cache 里那条记录的类型不固定（自探测是 `FILEPATH`，命令行 `-DCMAKE_CXX_COMPILER=` 指定过是 `UNINITIALIZED`），只匹配一种时脚本静默找不到运行时、对真 DLL 的几十条用例整组跳过——跳过理由看着还像「没构建」，2026-11-29 才被发现（那组跳过里还藏着一个真 bug：Dart 侧 `limit: 1000` 超了核心 `[1, 500]` 的上限，用例真跑起来立刻炸出来）。三者都在 `scripts/dart_check.sh` 里处理掉了。

### 15.3 `CoreClient` — 唯一的核心入口

`CoreClient.init({required String dataDir, String? dbPath, String? libraryPath, String? logDir, String? logLevel})`：

1. 打开库、解析符号；
2. **先查 ABI**：`yx_abi_version() != kExpectedAbiVersion` 直接抛 `CoreException(unsupported)`。握手失败要在任何业务调用之前发生（§4.1 的「只增不改」靠的就是这一步）。
3. 建 `NativeCallable<YxEventFn>.listener`。**必须是 `.listener`，不能是 `Pointer.fromFunction`**：§4.1 说了回调可能从核心任意工作线程触发，而 `fromFunction` 要求回调在调用线程上同步执行——从 scan-worker 线程调过去是**崩溃**，不是降级。
4. `yx_init` 失败时，`*err` 要用 `yxStringFree` 还回去再抛。

`logDir` / `logLevel` 只在给了的时候才塞进 `paths_json`，**这一层不替调用方兜底成 `<dataDir>/logs`**：要不要在用户磁盘上留文件是 App 的决定（§8.1 / §14.8）。

事件回调里做三件事：解码、校验 `type` 确实是 String、`events.add`；**`finally` 里无条件 `yxStringFree`**（§4.3 的所有权）。解码失败不吞——转成 stream 上的 error，否则事件悄悄消失是最难查的一类 bug。

`call(method, [args])`：

- 跑在一个 `Future` 串行队列里，同一时刻只有一个 `yx_call` 在执行。核心内部自己有线程池（§4.5），上层并发没有收益，只会放大指针生命周期的出错面。
- **一个调用抛异常不能把队列卡死**——有专门的用例钉这件事。
- `dispose` 之后再调 `call` 抛 `StateError` 而不是去碰已经 free 的 `ctx`。
- 释放返回指针放在 `finally`，**在**解析信封之前就已安排好。

信封拆解单独放在 `core_envelope.dart` 的 `unwrapEnvelope(String)` 里，**不依赖 dart:ffi**，所以可以在任何机器上纯逻辑测试。它对畸形输入一律兜底成 `CoreException(internal)` 而不是让 `jsonDecode` 的 `FormatException` 漏到 UI：`ok:true` 但 `data` 缺失/为 null/不是 map → 当成 `{}`；`ok:false` 但没有 error 对象 → `internal`；`code` 不是字符串 → `internal`，但 message 照样保留。

`dispose({scanDrainTimeout})` 按 §4.5 的关闭顺序来：先 `_cancelRunningScan`（查状态 → 取消 → 每 20ms 轮询直到超时）→ `yxShutdown` → `_callable.close()` → `_events.close()`。**幂等**：重复 dispose 不能二次 `yx_shutdown`，那是 double free。

> 本文档 v0.1 的 §15 代码示例有个编译不过的地方：静态方法 `init` 里引用了实例字段 `_eventsController`。实现里改成了在 `init` 内部建局部的 `StreamController` 再传进构造函数。

### 15.4 方法名与事件名是常量，不是裸字符串

`core_methods.dart` 里的 `CoreMethods`（40 个）和 `CoreEvents`（9 个）集中声明。价值在于**捕捉漂移**：核心改了个方法名、或者加了个新方法，光看代码不会发现 Dart 这边还停在旧名字上——直到某个按钮点下去才报 `method_not_found`。`core_methods_test.dart` 把 `kAllMethods` 逐个调过去，把所有返回 `method_not_found` 的收集起来一次性报告（空参数多半得到 `invalid_arg`，那同样证明方法名被认出来了）；反向用例确认核心不是对什么名字都说 ok。

### 15.5 模型也是手写的，不用 freezed / json_serializable

v0.1 的示例注释写的是「freezed / json_serializable 生成的模型」。实现时没用，理由：这些类是**纯粹的 FFI 边界 DTO**，没有 `copyWith`/union/模式匹配的需求，而 build_runner 会给每次改动加一轮代码生成，还要把生成物的入库策略也定下来。手写加起来约 600 行，读起来和 `trackToJson` 一一对应，更好核对。

关键约定在 `core/models/json.dart`：`asInt` / `asString` / `asList` 等转换函数对**类型不符一律走兜底值而不是抛**——一个字段的类型对不上不该让整页曲目加载失败；真正该拦的版本不一致问题由 §15.3 的 ABI 检查负责。

> 这个宽容也有代价：`history.record` 的 `id` 实际是 int，Dart 侧一开始按 String 读，`asString` 悄悄兜底成了空串，一直到 `recordPlay` 的硬转型才炸出来。所以 §5.1 现在明确写了哪些表的 id 是整数。

### 15.6 Repository 层

**一个 `*Repository` 包一组 FFI 方法 + 订阅相关事件**，业务代码里不出现裸字符串方法名。`features/*/providers.dart` 里用 Riverpod 把它暴露给 UI。

| 文件 | 覆盖的方法 | 事件流 |
|---|---|---|
| `features/library/data/library_repository.dart` | `library.*`（addRoot/removeRoot/roots/scan.start/cancel/status/stats/tracks.query/tracks.get/albums.query/artists.query/folders.query）+ `cover.get`（trackId 与 coverId 两分支；`TrackFilter` 含专辑/艺术家精确键，见 §4.2 注）+ `lyrics.get` / `lyrics.parse`（§6.2；后者是纯函数式的一次调用，输入文本、输出和前者同形状的行表） | `scanProgress` / `scanDone` / `libraryChanged` |` |
| `features/playlist/data/playlist_repository.dart` | `playlist.*` + `favorite.*` | —（这组方法不发事件：`features/playlist/providers.dart` 文件头有落地注，UI 改完显式 invalidate）。构造参数 `onLocalChange`：每个写方法之后调一次，接的是 `SyncTrigger.bump()`（§19.10.10） |
| `features/playback/data/playback_repository.dart` | `history.*` + `playstate.*` | —（`recordPlay` 之后同样调 `onLocalChange`，`playstate.set` 不调） |
| `features/transcode/data/transcode_repository.dart` | `transcode.start` / `cancel` / `list` | `progress` / `done` |
| `features/downloads/data/download_repository.dart` | `download.enqueue` / `pause` / `resume` / `cancel` / `remove` / `removeAlbum`（整组删除，键是原始 artist/album 串，返回 `AlbumRemovalResult` 三计数实账） / `list` / `configure` | `progress` / `done` / `errors`（`removeAlbum` 同样不发事件，UI 操作后自己 invalidate） |
| `features/sync/data/sync_repository.dart` | `sync.changes` / `apply` / `markPushed` / `status` / `retryPending` / `reset`（§6.7 落地注） | — |
| `features/sync/data/mailbox_repository.dart` | 投递箱那 17 个：`sync.library.*` / `sync.key.*` / `sync.mailbox.*` / `sync.pubCursor*` / `sync.peers.*` / `sync.rotateDeviceId`（§19.12 落地注）；另外实现 `RelayStore`，代为转发跨设备播放接力的 `nowplaying.*` 五个（§21.3；接力的业务代码只认 `features/relay/data/relay_store.dart` 这个接口，用例里换成假实现） | —（这两组都不发事件） |

`TrackSortField` 是 enum，但带一个 `wireName`，和核心 `parseSortField` 认的字符串一一对应——排序字段是闭集合，适合 enum；错误码（§4.4）是开集合，所以反过来用 String。`TranscodeFormat` / `Quality` / `Structure` / `Preset` 同理；但 `TranscodeJob.format` 这类**回显**字段仍然是 String，核心哪天多支持一种格式，旧版 App 不该因为认不出来就崩在 `fromJson` 里。

`TranscodeRepository.run()` 是「排一个任务并等它结束」的便利方法。它存在的唯一理由是**订阅必须先于 start**：`events` 是 broadcast 流，订阅之前发生的事件收不到，而一个小目录可能在 `await start()` 返回之前就转完了。让每个调用方自己记得这个顺序，早晚会有人写出偶发挂死的代码。UI 上通常不用它——转换对话框（`ui/transcode/transcode_dialog.dart`，已落地）要的是过程中的进度，它内部的 `_RunTracker` 自己做了同一套「先订阅 + 缓冲回放」，因为同一个竞态对 UI 同样成立。ffmpeg 的路径通过 `features/transcode/providers.dart` 的 `transcodeFfmpegPathProvider` 注入（§6.6 的 ffmpeg 入参；null = 自动查找，设置页/测试的注入口）。

`DownloadRepository` 按同样的结构建，`run()` 也在（理由一样：一个立刻失败的任务，`download.error` 很可能在 `await enqueue()` 返回之前就发出来了）。两处不同：

- 它多订阅一条 `download.error`，任务失败时 `run()` 抛 **`DownloadFailure`** 而不是 `CoreException`。两者在 UI 上的处理完全不同——`CoreException` 是"这次调用本身失败了"，多半是 bug；`DownloadFailure` 是调用成功了、**任务**失败了，该给用户一个"重试"按钮。
- **暂停不算结局**，`run()` 会一直等到超时。暂停是用户的决定，谁按的谁知道该怎么办，这一层替他决定只会猜错。

`DownloadTask.progress` 和 `DownloadProgress.fraction` 在总大小未知时返回 **null 而不是 0.0**：前者让 UI 画不确定进度条，后者会让进度条停在最左边装死。核心那边"未知"有两种写法——`download.list` 里是 JSON `null`，`download.progress` 事件里是 `-1`（那一侧是个 `int64_t`）——模型负责把它们统一掉。`get`/`active` 要拉全表，`limit` 用 **500**：核心对 `download.list` 的合法区间是 [1, 500]，传再大会被 `invalid_arg` 拒掉（这条就是 2026-11-29 从一组被静默跳过的用例里炸出来的，见 §15.2 的第三个坑）。

同步的 Dart 侧（2026-12-01，P1）分三层：`features/sync/data/sync_repository.dart`（FFI，变更原样透传成 `Map`，不建类——Dart 不读里面的字段）、`data/sync_server.dart`（`HttpSyncServer`：§17.2 的 health / pair.confirm / sync.pull / sync.push，`dart:io` + Bearer token；`SyncServerException.code` 是 HTTP 状态码，0 = 没连上）、`sync_engine.dart`（`SyncEngine.syncOnce`：health → 按页拉（500/页，带 `excludeDevice` 省掉自己刚推的）→ 按页推（200/页，服务器确认一页才推进一页游标）→ retryPending → 记 `sync.lastSyncAt`；`pair` / `unpair` 管 token）。`providers.dart` 里 `syncServerProvider` / `syncEngineProvider` 依赖可变的 AppConfig，配对后设置页要 `invalidate` 它们；`syncServerFactoryProvider` 只是给用例换假服务器的口子。用例：`test/features/sync/sync_engine_test.dart`（`FakeHub` 拿另一个真核心当服务器，echo 模式，A 推 → hub 转发 → B 拉的端到端）、`sync_server_test.dart`（dart:io 起假 yinxiad，验 URL / 头 / 参数 / 错误码）、`test/ui/settings_page_test.dart` 的同步卡两条。

网盘投递箱模式（2026-12-04，§19.10）在同一个目录里另起一套，和上面那套并存、按 `sync.mode` 二选一：`data/mailbox_repository.dart`（FFI 封装）、`mailbox_layout.dart`（纯路径函数）、`mailbox_locations.dart`（同步位置 = 账号）、`mailbox_files.dart`（StorageProvider 上的文件读写）、`mailbox_setup.dart`（创建 / 加入 / 退出）、`mailbox_engine.dart`（`MailboxEngine`，一轮的编排）、`data/mailbox_key_store.dart`（密钥存凭证存储）。`SyncScheduler` 改成只认 `SyncRunner` 接口，`syncSchedulerProvider` 按模式挑引擎；`SyncTrigger` 是本机改动 → 同步的 10 秒防抖入口。细节和取舍见 §19.10.10 落地注。

在线歌词的 Dart 侧（2026-12-01，`lib/features/lyrics/`，不走 FFI，只在最后解析那一步调 `lyrics.parse`）分四块：`lyric_match.dart`（候选打分，纯函数）、`online_lyrics.dart`（`OnlineLyricsProvider` 接口 + 几个 JSON 取值的兜底小函数）、`qq_source.dart` / `lrclib_source.dart`（两家接口，§13.6）、`lyrics_cache.dart` + `lyrics_service.dart`（磁盘缓存 + 调度）。装配在 `features/lyrics/providers.dart`；取用入口还是 `playback/player_providers.dart` 的 `lyricsProvider`（本地 → 在线）。`lyrics_sidecar.dart` 是「保存到歌曲旁边」那一个函数。规则全文见 §6.2「在线歌词」。测试替身集中在 `test/features/lyrics/fakes.dart`（`MemoryLyricsCache` 盖掉缓存的存取三件套——widget 用例等不到真 IO；`FakeLyricsProvider`、`simpleParse` 不碰核心）。

M3 的播放层（2026-11-29）在 Repository 之上另立一层：`lib/playback/player_providers.dart` 的 `playerServiceProvider`（ChangeNotifierProvider）拼装 `MediaKitAudioBackend` + 三个持久化回调（recordPlay → `PlaybackRepository.recordPlay` 并 invalidate `recentPlaysProvider`，savePosition → `playstate.set`，persistSession → `AppConfig.setLastSession` + 落盘）+ resolvePath（`getTrack` + `absoluteTrackPath`，曲目不在库里返回 null 走「通知 + 自动下一首」）；`nowPlayingProvider` watch `service.currentId` 的 select——只有换曲才重查 `getTrack`，进度 tick 不动它；`playTrackList(ref, tracks, index)` 是六个列表页点行播放的共用入口。**AppShell 级 widget 用例都得拼 `fakePlayerOverrides()`（`test/fake_player.dart`）**：壳挂了播放栏，不 override 会去构造真 media_kit `Player`（`MediaKit.ensureInitialized` 没跑，测试里也起不来）——`appConfigProvider` 一并给测试实例（`AppConfig.forTesting()`，save 空操作）。播放栏本身的用例直接拿 `FakePlayer` 拼自己的 overrides，断言走假后端的 `opened`/`seeks`。M5 收尾加了 `FakePlayer.overridesWith(config)` 变体（`test/fake_player.dart`）——给的是真文件 `AppConfig` 而不是 `forTesting()`，转码对话框「默认值/写回 config.json」那条用它；设置页用例更进一步只 override `appConfigProvider`（不加载 DLL，页面 watch 的 FutureProvider 无 override 时进错误视图照常 build），断言「改了 → 重新 load 盘上真有」。

M5 的 UI 消费层（2026-11-29）照同一套结构建：`features/discover/providers.dart` 的 `musicSourceProvider` 把 `JamendoSource` 包在 `ThrottledSourceHttpClient`（§6.4 合规层）里暴露给 UI，`DiscoverSearchController` 是歌曲页 `TrackQueryController` 的同款骨架（竞态令牌 + copyWith 状态机），browse 没有 offset 所以翻页判据在搜索模式才有效；`features/downloads/providers.dart` 只放仓库 provider 和 `downloadsProvider`（FutureProvider，事件到了 invalidate 重查）——**事件订阅刻意放在页面层而不是 provider 里**（文件头的取舍）：没页面看着的下载没人刷新是无所谓的，队列真相在 `downloads` 表里，重开一次 `list()` 拿全量。两处坑：**pause/resume/cancel/remove/removeAlbum 不发事件**（和 `favorite.*` 同款问题），下载页的操作按钮在 await 之后自己 invalidate，别等一个永远不来的事件；**排队中的行不能画不确定进度条**——无限动画会让 `pumpAndSettle` 系的用例挂死（转码对话框那条的教训反过来用），进度条只在 running 时画。下载页后来（2026-11-30，M7 收尾）加了按专辑分组、组头存储占用与整组删除——分组与 stat 在 `features/downloads/album_groups.dart`（纯 Dart，键与核心 `removeAlbum` 共用原始 (artist, album) 串），整组删除走 `removeAlbum`，`AlbumRemovalResult` 的三计数直接进 SnackBar 报账，见 §7.2 落地注。

### 15.7 工具链要求与 `scripts/dart_check.sh`

`NativeCallable`（§15.3 的第 3 步）是 **Dart 3.1** 才有的 API，对应 **Flutter ≥ 3.13**。`app/pubspec.yaml` 的 `environment.sdk` 因此写死 `>=3.1.0 <4.0.0`：版本不够时 `pub get` 会给出一句话就能看懂的失败，比让 `analyze` 报一堆「NativeCallable 未定义」强。

**Flutter 已于 2026-11-29 升到 3.50.1**（Dart 3.50），`flutter analyze` 零 issue、`flutter test` 267 条全绿（2026-11-30）。`scripts/dart_check.sh` 由此**功成身退**（它自己的文档里就写了「Flutter 升到 ≥3.13 之后这个脚本就可以删掉」），已随 2026-11-29 的首次提交删除。两个升级后才知道的坑：

- **material 拆包**：`package:flutter/material.dart` 弃用（还能用，但 analyze 会唠叨），新写法是 `package:material_ui/material_ui.dart` + pubspec 里的 `material_ui` 依赖。本仓库全部 Dart 文件已切到新 import。
- **Windows 插件构建要符号链接支持**：path_provider / file_selector 都是插件，`flutter build windows` 前必须开系统「开发者模式」，否则直接拒绝构建（不是警告）。
- **加载 DLL 的测试要 MinGW 运行时**：`flutter test` 前把 `/c/mingw64/bin` 垫进 PATH（`PATH="/c/mingw64/bin:$PATH" flutter test`），否则 `LoadLibrary` 错 127、端到端组整组跳过。（2026-11-30 起共享库在 MinGW 下 `-static` 链运行时，§9.2 落地注，dll 自己不再依赖这三个运行时 dll；PATH 照垫无妨，cmake 本来就要。）

**testWidgets 的十六个陷阱**（前五个是 2026-11-29/30 排查真 CoreClient + FakeAsync 时记下的，`CoreFixture.open` 的注释里有完整机制；后十一个是之后写用例踩到的）：

1. **teardown 阶段不泵微任务**。testWidgets 把用例跑在 FakeAsync 里，body 结束后的 teardown 中**第一个 `await core.*` 就永远挂住**——`CoreClient._serialized` 的微任务链没人驱动。所以加载真核心的 widget 用例必须 `CoreFixture.open(registerTeardown: false)`，在 body 里显式 `await f.finishInBody()` 收尾；普通 `test()` 没这个问题（默认路径不变）。
2. **`Future.delayed` 不走真实时间**。`core_test_util.waitForScan` 这种轮询在 testWidgets 里会挂死（fake timer 只在 pump 时推进）。widget 用例里等扫描用 `core_test_util.pumpUntilScanFinishes(tester, core)`——循环「`call` 查状态 + `tester.pump(50ms)`」，pump 既推进 fake 时钟，也让真实时间流逝给扫描线程。**上限按真实时间算（缺省 30 秒），不按 pump 的次数**（2026-12-10）：界面上还没东西的时候一次 pump 不到一毫秒，以前各份用例里写的「最多 400 次」在机器忙时不够，扫描没结束就放行，用例拿到空的曲库、报出来的却是 `trackIds must not be empty` 这种看不出由来的错；现在到上限还没扫完直接报「扫描没有结束」。
3. **`NativeCallable.listener` 的事件不 pump**（2026-11-29 写转码对话框用例时踩到）。核心的 progress/done 事件经原生端口消息回到 Dart isolate，FakeAsync 只管 timer 和微任务，**端口消息要真实事件循环转一圈才送达**——`tester.pump` 一百次也等不到。要收事件的用例得在每个循环里 `await tester.runAsync(() => Future.delayed(50ms))` 让真实循环转起来，再 `pump` 送帧。此前所有 widget 用例都走「轮询查状态 + 手动 invalidate」，没踩过这条；M5 下载页的用例用这个模式。**M3 播放栏反而不需要**（2026-11-29 落地时确认）：假后端的事件是纯 Dart `StreamController`（微任务投递），FakeAsync 的 `pump` 就能收到——这条坑只锁原生端口消息，别把它扩大化。
4. **真异步文件 IO 永远悬着**（2026-11-30 写设置页用例时踩到，陷阱 3 的近亲）。`await File.writeAsString(...)` / `File.rename(...)` 这类真异步 IO 在 FakeAsync 里**永远不完成**——它等的是真实事件循环的完成通知，`pump`/`pumpAndSettle` 都驱动不了。症状极具迷惑性：按钮回调全 fired、内存里的 config 断言全过，**挂死的偏偏是「重新 load 读回来」那一步**，而且 no-op（看起来什么都没发生）而不是超时红条。解法是釜底抽薪：`AppConfig.save()` 改用 `writeAsStringSync` + `renameSync`（`load` 同款，文件就几 KB 不构成卡顿）——于是 widget 用例可以直接断言「点了保存 → 盘上真的有」（`test/ui/settings_page_test.dart` 的重载断言就吃这个红利）。反过来说：**业务代码里要等真异步 IO 的路径，别指望 testWidgets 能等到**，要么同步化，要么用例里 `runAsync`。
5. **`runAsync` 里点起来的流程，续体排在真事件循环上**（2026-12-01 写歌词「保存到歌曲旁边」用例时踩到，陷阱 4 的续篇）。`tester.runAsync(() => tap(按钮))` 里起的那次 `_save`，它后面每一步 `await` 的续体都挂在真事件循环上；`runAsync` 结束后普通的 `tester.tap` + `pumpAndSettle` 冲不走它们——按钮看着恢复了、其实还灰着（`_busy` 没来得及清），下一次点下去没反应。所以同一条流程后面的按钮（对话框上的「替换」之类）也得在 `runAsync` 里点。详见 §7.1 落地注。
6. **同一个 `testWidgets` 里第二次 `pumpWidget` 换掉 `overrideWith` 的闭包，不生效**（2026-12-09 写歌词「换一条」的用例时踩到）。以为再 pump 一遍 `ProviderScope(overrides: [...])`、换一个新的 `lyricsServiceProvider.overrideWith(...)` 闭包，就能让同一个用例的后半段读到另一份服务——读到的还是第一遍那个（用一条临时探针确认过：第二遍 pump 之后新 provider 的计数不动，用例末尾读到的仍是第一遍的值）。被 override 的 provider 第一遍就已经按那个闭包建好了，Riverpod 不会因为闭包换了就重建它。**一个场景一个用例**；同一个用例里真要变行为，让 provider 依赖的那个 `Notifier` 的 state 变，别换 override。顺带：`find.byTooltip('…')` 找到的是包在外面的 `RawTooltip`，不是按钮本身，要按钮用 `find.widgetWithIcon(IconButton, icon)`。
7. **会出错的 Future，交给 `FutureBuilder` 之前就得有人接**（2026-12-09，同一条用例顺带查出产品里的一个洞）。`final f = 起搜索(); await 别的; showDialog(... FutureBuilder(future: f))` 这种写法里，搜索在对话框建出来之前就失败了的话，这个错误没有人接，`testWidgets` 直接报未处理的异步异常（产品里对话框晚一拍也能显示出错的那句话，但这个错误照样会被当成未处理异常报上去，调试控制台里一条红字）。写法是**给 `FutureBuilder` 传函数、由它在 `initState` 里起 Future**，起完紧接着的 build 就接上了，中间不插微任务。样板：`ui/playback/lyrics_pick_dialog.dart` 的 `showLyricsCandidateDialog`。
8. **鼠标的双击用例，每点一下都要新建一个手势**（2026-12-10 写曲目行「双击播放」的用例时踩到）。`final g = await tester.createGesture(kind: PointerDeviceKind.mouse); await g.down(at); await g.up(); await g.down(at);` 第二下 `down` 撞框架断言 `arena.dart: 'isOpen': is not true`——同一个 pointer 编号复用时，双击识别器还攥着上一下的擂台。真实使用里每次按下都是新的 pointer 编号，用例照这个来：**一下一个 `createGesture`**（`test/ui/track_table_test.dart` 的 `click`）。但也别同时挂两根鼠标指针：前一根没 `removePointer` 就再加一根，撞 `mouse_tracker.dart` 的断言（一台设备只算一个「鼠标位置」）。顺带三条：右键是 `createGesture(kind: mouse, buttons: kSecondaryButton)` 再 `down` / `up`（`down` 自己没有 `buttons` 参数）；行外面挂了双击识别器之后，鼠标单击的 `onTap` 要等过 `kDoubleTapTimeout`（300 ms）才来，用例里先 `pump(400ms)` 再断言；截图的 `RepaintBoundary` 要包住 `MaterialApp`，右键菜单画在 Navigator 的 overlay 里，包在里面拍不到。
9. **在 `runAsync` 里调过核心之后，FakeAsync 这边的 `core.call` 会挂住——收尾的 `finishInBody` 也算**（2026-12-10 写音乐源页「走代理」的用例时踩到）。`CoreClient` 把每次调用串在同一条队列上（`_serialized`，`_lock = previous.then(...)`），而一个 Future 的完成是排在**它被创建时所在的那个 zone** 的微任务队列里的。在 `runAsync` 里（真 zone）调一次 `core.call`，队列的尾巴就成了真 zone 里的 Future；`runAsync` 结束后在 FakeAsync 这边再调一次，它要等真事件循环先转一圈，接着才排一个 FakeAsync 的微任务——而 FakeAsync 的微任务只在一轮 `pump()` 里冲（或者有 `runAsync` 挂着时由测试循环代冲），测试正停在 `await` 上，两边都不触发，永远挂着。症状是「did not complete」的 10 分钟超时，停在 `await fixture.finishInBody()`（它头一步就是 `core.call`）；排查时在收尾前后插临时 `print` 看停在哪一行最快。两条规矩：**要读核心来断言的，放在和动作同一个 `runAsync` 里**；**在 `runAsync` 里调过核心之后，收尾写成 `await tester.runAsync(fixture.finishInBody)`**。整条用例没碰过 `runAsync` 的，照旧在 body 里直接 `await fixture.finishInBody()`（陷阱 1）。样板：`test/ui/sources_page_test.dart` 的「账号的「⋯」菜单里有「走代理」开关」。
10. **`MediaQuery.removePadding` / `removeViewInsets` 的 `context` 要从里面取**（2026-12-10 写手机二级页的用例时踩到，同时查出产品里的一个错位）。这几个函数是按传进去的 `context` **当场**找一份 MediaQuery 来改的：拿外层的 context，取到的是 `SafeArea` / `Scaffold` 让留白**之前**的那份，等于把刚扣掉的留白又加了回去。症状是二级页的 AppBar 高 80 而不是 56、整页下移一条——**只在有状态栏留白时才看得出来**（桌面窗口和测试的默认视口留白都是 0），所以用例里要专门给：`tester.view.padding = const FakeViewPadding(top: 24)`，收尾 `addTearDown(tester.view.reset)`（`reset` 把留白、尺寸、像素比一起还原）。写法是在 `SafeArea` 里面套一层 `Builder`，用它的 `context`。样板：`app_shell.dart` 窄屏内容区外面那层 `Builder`；用例 `test/ui/app_shell_mobile_test.dart` 的「二级页里的右键菜单开在鼠标处」。
11. **`showMenu` 开在离 `context` 最近的 Navigator 上，位置按那一层的 overlay 算**（2026-12-10，同一条用例查出的产品错位）。`showMenu` 的 `useRootNavigator` 缺省是 **false**（和 `showDialog` 相反）：菜单画在最近的 Navigator 的 overlay 里，`position`（`RelativeRect`）相对的是**那一层 overlay**。页面都推在根 Navigator 上时两层 overlay 重合，看不出差别；手机上曲目行进了内容区自己的 Navigator（§7.1 落地注「手机端重排第二批」）之后，那一层比整窗小一圈、也不从 (0,0) 开始，按「整窗、从 (0,0) 开始」算出来的位置就偏下去一截。写法：`final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;`，`position: RelativeRect.fromRect(Rect.fromPoints(position, position), overlay.localToGlobal(Offset.zero) & overlay.size)`（`ui/common/track_cells.dart` 的 `showTrackContextMenu`）。`PopupMenuButton` 自己按它所在的 overlay 算，不用管；以后手写 `showMenu(position:)` 都照这个来。
12. **截图用的 `GlobalKey` 在换 `ProviderScope` 时会把整棵树搬过去**（2026-12-10 给手机布局截图时踩到）。把界面存成 PNG 的做法是 handoff.md「用户偏好」末尾那个（`RepaintBoundary` + `GlobalKey` + `toImage`）。一个用例里换着宽度 / 主题截好几张图时，第二次 `pumpWidget` 传的是新的 `ProviderScope`，**同一个 GlobalKey 会让框架把原来那个子树连同它的 State 原样搬进新树**——上一轮停在哪个 Tab，下一张图就还在哪个 Tab。每一轮换一个新的 `GlobalKey`。同一个 `PlayerService` 也不能跨两次 `ProviderScope` 复用（它里边的监听跟着上一个容器）；两次 `ProviderScope` 的 override 数量要一样，不一样会撞 Riverpod 的断言 `Tried to change the number of overrides…`——真要换数量，给新的 `ProviderScope` 一个新的 `Key`（比如 `UniqueKey()`），让框架当它是另一个。推成路由的页面这么截是黑的，要看的页面直接当 `home` 画。

13. **鼠标悬停过的那一行，滚远了也还挂在列表上**（2026-12-10 写曲目表「光标挪出视口」的用例时踩到）。`ListView` 只建视口附近的行，但 `InkWell` 带着悬停高亮的时候要列表把这一行留着（`AutomaticKeepAliveClientMixin`，`ink_well.dart`）——鼠标点过一行再把列表滚远，别的行都拆了，被点的这一行还在。它没有位置：`localToGlobal` 算出来是 NaN。凡是「按建出来的行算位置」（拿某一行的坐标估另一行在哪、`Scrollable.ensureVisible`）的地方，用之前都要看它量没量出位置（`SelectableTrackList._laidOut`：`mounted` + `attached` + `hasSize` + 坐标是有限数），没有的当它没建出来。用例里的表现是 `Found 0 widgets with text "曲 13"`——光标行其实建出来了，只是参照行拿错了，跳到了 NaN 的位置。

14. **`ConsumerState` 里 `late final x = ref.read(...)` 写成带初始化的字段，会在 `dispose` 里炸**（同一个用例里踩到）。`late final TrackSelectionNotifier _selection = ref.read(…notifier)` 是懒的：第一次读它的时候才求值。只在 `dispose` 里读它的 State，求值就发生在拆掉之后，报 `Bad state: Cannot use "ref" after the widget was disposed.`（拆的时候要留着 notifier 用，恰恰是为了这个）。要在 `initState` 里赋值：`late final T _x;` + `initState` 里 `_x = ref.read(…)`。

15. **路由的退场动画只认假时间；`runAsync` 里点了按钮之后，等「出现了什么」，别等「文件在了」「页面没了」**（2026-12-10 写「播放页 → 编辑歌词 → 保存 → 歌词区换成新的」这条端到端用例时踩到，陷阱 3、5 的续篇）。`runAsync(() => tap(保存))` 里起的保存要写文件、问核心，都得走真实时间。等它做完，条件要写成**出现了什么**（SnackBar 的那句「已保存到歌曲旁边」）；「`.lrc` 文件存在」这种条件本来就成立，「编辑页从树里没了」又永远不成立——页面退场是个 `AnimationController`，只认假时间，不带时长的 `tester.pump()` 一帧都不往前走。`pumpAndSettle()` 也不行：编辑页一退场，下面的播放页就露出来了，唱片在转（§7.3），永远有动画在跑，直接超时。写法分三步：`runAsync`（让真实时间走 50 ms）和 `pump()` 交替，直到要等的东西出现；再用**固定步长**把退场动画走完（`pump(500ms)` + `pump()`）；这时才能断言页面没了。两个顺带：`runAsync` 里点编辑页上的按钮之前先 `pumpAndSettle()` 把进场动画走完（这时播放页被一条不透明的路由盖着，它的动画是停的，settle 得下来；动画没走完时整页还偏在右边，点不到）；收尾把 SnackBar 的定时器走完（`pump(5s)` + `pump(1s)`），不然框架报「还有 timer」。样板：`test/ui/lyrics_editor_page_test.dart` 的「编辑歌词 → 保存：写回歌曲旁边的 .lrc，歌词区换成新的」。**同一天又撞到它更隐蔽的一个形态**：「等到文件出现，再干等 150 毫秒」——`lyrics_view_test.dart` 的「添加歌词」用例原先这么写，单跑这个文件一直是绿的，整个 suite 一起跑时红了一次（文件写出来之后还有收尾：去掉覆盖层里的那一份、关页面、重读歌词，机器忙的时候 150 毫秒不够）。改成等这条链上**最后一个在界面上出现的东西**（歌词区里出现了新写的那句、SnackBar 的那句提示）。规矩：`until` 的条件别取中间产物（文件在不在），取收尾做完才有的那个。

16. **provider 里要等另一个 provider 就绪，写 `await ref.watch(它.future)`；读 `.valueOrNull` 碰运气会白跑一遍**（2026-12-10 给 `lyricsProvider` 加「先看在 App 里改过的那一份」时踩到）。`ref.watch(xProvider).valueOrNull` 也登记了依赖：x 还在加载时这个 provider 先按「null」跑一遍，x 一就绪**又重建一遍**。放在在线歌词那条线上，第一遍会把在线歌词找一遍（查网络、写缓存），白找。被等的如果是 autoDispose 的 provider、又没有人挂着监听，只在某个函数里读一次它的 `.future`，它会在加载途中被回收，报 `Bad state: The provider … was disposed during loading state, yet no value could be emitted`。写法：**在第一个 `await` 之前**把 Future 取出来（`final store = ref.watch(lyricsEditStoreProvider.future);`，autoDispose 的 provider 过了第一个 `await` 就不能再碰 `ref`），后面 `await` 它——代码只跑一遍，拿到的就是就绪的值。用例里要读一个 autoDispose provider 的 `.future`，先给它挂监听（`ProviderContainer.listen`），读完再关。样板：`playback/player_providers.dart` 的 `lyricsProvider`、`test/features/lyrics/lyrics_providers_test.dart` 的 `readLyrics`。**反过来也一样——在界面之外（一个普通的 async 函数里）要拿一个 autoDispose provider 的值**：没人盯着它的时候 `ref.read(x).valueOrNull` 读到的是「还没有」，不是它的值。写法相同：先 `container.listen(x, …)` 把它按住，`await container.read(x.future)`，`finally` 里关掉监听；`ProviderContainer` 从 `ProviderScope.containerOf(context, listen: false)` 拿（flutter_riverpod 2.6.1 的 `WidgetRef` 没有 `container`）。踩到它的地方：`showLyricsEditor` 在手机上打开时文本框是空白的——窄屏的播放页不建歌词区，没人盯着 `lyricsProvider`（§6.2「打开编辑器时先等「现在的歌词」」）。用这种 provider 的值做断言的用例也要注意：别处有没有人在盯着它，决定了它在被读之前有没有跑过——桌面宿主支不支持悬浮歌词，会改变这条用例的前提，所以那条用例拿 `FakeDesktopHost(supported: false)` 把悬浮歌词那条线掐掉。

### 15.8 语义树里的「孤儿节点」：滑块的浮层与 Windows 引擎的崩溃（2026-12-02）

**现象**：Windows 上，启动后第一次改窗口大小（拖边、最大化都算）进程直接没——事件
查看器里是 `yinxia.exe` 在 `flutter_windows.dll` 里访问违例（`0xc0000005`，偏移
`0x3cf16`）。**v0.1.0 那版就有**，和自绘标题栏无关：把标题栏的代码全部暂存、
用上一个提交（`d5090aa`）编 Release 版，同样的流程照样崩。

**触发条件**：机器上有程序在启动时查询窗口的无障碍信息（读屏软件、自动化 / 划词 /
输入法一类；这台开发机上从终端拉起就必然有）。Flutter 的 Windows 引擎收到
`WM_GETOBJECT` 就启用语义树。

**根因（三层叠在一起）**：

1. Flutter 的 `Slider` 内部有一个**一直显示**的浮层（拖动时的数值提示；
   `material_ui` 的 `slider.dart` 里 `OverlayPortalController(...)..show()`）。
   `OverlayPortal` 让浮层的语义节点成为「遍历子节点」（traversal child），并在滑块
   所在的那个语义节点上记一个「遍历父节点」标记，建树时把浮层挂到它下面。
2. 一个语义节点只记得住**一个**这样的标记。播放栏的进度、音量两个滑块落进同一个
   语义节点时，后一个把前一个盖掉：前一个滑块的浮层节点既不在任何节点的遍历顺序
   里，也不在点击顺序里。它还留在树里（`SemanticsNode.visitChildren` 走得到），但
   从根节点沿着发给引擎的那份遍历顺序走不到——下面叫它**孤儿节点**。
3. 引擎建树（`accessibility_bridge.cc` 的 `CommitUpdates`）时要给一棵空树定根：
   它从这批待更新的节点里任取一个，沿遍历顺序把走得到的收成一个表，重复到收完，
   然后取**最后一个表的第一个节点**当根。这依赖「其余节点都能从根走到」——孤儿
   节点让它不成立，于是把孤儿当成了根。第一次提交就失败，引擎的 stderr 里是：

   ```
   [ERROR:flutter/shell/platform/common/accessibility_bridge.cc(114)] Failed to update ui::AXTree, error: 0 will not be in the tree and is not the new root
   ```

   之后的提交接着失败（`N will not be in the tree…`、`Nodes left pending by the
   update: …`），引擎里那棵树一直是坏的。等来一批「父节点列出了子节点、而子节点在
   坏树里没有父亲」的更新——改窗口大小会让整棵树重新报一遍——
   `CreateRemoveReparentedNodesUpdate` 里解引用空指针，进程就没了。

**修法**（`lib/ui/common/isolated_semantics.dart`，`IsolatedSemantics`）：就是一层
`Semantics(container: true)`。包在 Slider 外面，滑块连同它的浮层挂接标记就落在自己
单独的一个语义节点里，两个滑块不再共用一个节点，谁也盖不掉谁。现在所有 Slider 都
包着：`ui/playback/player_bar.dart`（宽屏进度、宽屏音量、MiniPlayer 进度）、
`ui/playback/player_page.dart`、`ui/settings/settings_page.dart`（均衡器那一排）。
读屏软件照常读得到滑块（数值、增 / 减动作都在），只是层级上多一层。

**以后的规矩**：新写 Slider（或别的内部带 `OverlayPortal` 浮层的控件）外面套
`IsolatedSemantics`。

**回归用例**：`test/ui/isolated_semantics_test.dart` 把宽屏的真壳搭起来、打开语义，
然后比较两份节点集合——`visitChildren` 走得到的（全部）和沿着
`debugListChildrenInOrder(traversalOrder)` 走得到的（发给引擎的）——差集必须为空。
去掉播放栏那两层包装，这条用例在「第一帧之后」那一步就红。单独摆两个 Slider 的
简化布局**复现不出**（试过禁用 + 启用、`Expanded`、带音量按钮几种），所以它必须对着
真的 `AppShell` 跑。真窗口上的那一半由 `tool/window_frame_check.ps1` 兜：它截下引擎
的 stderr，出现 `Failed to update ui::AXTree` 就算失败。

**排查时用过、以后还用得上的办法**：

- **先看引擎的 stderr，再查崩溃**。`Start-Process -PassThru -RedirectStandardError`
  起一个自己的实例（`APPDATA` 指到临时目录，不动用户的配置），窗口出来后
  `SetWindowPos` 改一次尺寸，看日志里有没有上面那行、进程还在不在。那两行错误日志
  比崩溃地址好查得多。
- **看语义树**：帧后回调里从 `PipelineOwner.semanticsOwner.rootSemanticsNode` 出发，
  把每个节点的 id、父节点、遍历顺序的子节点、点击顺序的子节点打出来
  （`debugListChildrenInOrder`）。孤儿一眼就看得出：父节点的两个子节点表里都没有它。
- **是不是自己的改动引起的**：`git stash` 掉改动，用上一个提交编一版跑同样的流程。
  这次就是这样确定「旧版本也崩」的。
- **崩没崩**看事件查看器的「应用程序」日志（来源 `Application Error`、事件 1000），
  比猜进程为什么没了可靠。

**以后**：这是框架（孤儿节点）和引擎（选根）各出一半力的问题。Flutter 升级之后可以先
去掉 `IsolatedSemantics`，跑一遍 `isolated_semantics_test` 和
`window_frame_check.ps1`，都绿了再决定要不要留这层包装。要是出现别的「同一个语义节点
里有两个 `OverlayPortal` 浮层」的控件，同样处理。

---

## 16. CMake 构建骨架

本节给出可以直接落盘的 `CMakeLists.txt` 骨架，对应 §9.1 的仓库结构（`core/`、`cli/`、`server/`）。具体依赖版本号按 §13.4 的版本锁定原则回填，不在此处写死。

> **这些文件已经落盘并实测通过**（2026-11-27 的骨架 commit）。下面只讲**设计意图与约束**，不再复制文件内容——真实内容以仓库里的 `CMakeLists.txt` 为准，避免文档与代码两边漂移。

### 16.1 根目录 `CMakeLists.txt`

- `cmake_minimum_required(VERSION 3.24)`，`project(yinxia LANGUAGES C CXX)`——**必须带 `C`**，理由见 §16.7。
- C++ 标准 20，开 `CMAKE_EXPORT_COMPILE_COMMANDS`（给 clangd 用）。
- 三个开关：`YINXIA_BUILD_TESTS`（默认 ON）、`YINXIA_BUILD_CLI`（ON）、`YINXIA_BUILD_SERVER`（**默认 OFF**，桌面/移动端开发机通常不需要编译 P1 的 NAS 服务端）。
- `include(CTest)` 在这里调用，不在 `core/tests/` 里调用，理由见 §16.7。

### 16.2 `core/CMakeLists.txt`

依赖分三类处理：

| 类别 | 依赖 | 方式 |
|---|---|---|
| FetchContent 按 tag 锁定 | nlohmann/json、spdlog | tag 提到文件顶部的 `YINXIA_*_TAG` 变量集中管理，升级只改一处 |
| vendored 源码 | SQLite amalgamation | `add_library(sqlite3 STATIC third_party/sqlite/sqlite3.c)`，定义 `SQLITE_THREADSAFE=2 SQLITE_ENABLE_FTS5` |
| 可选、缺失则降级 | TagLib、libcurl | 见 §16.6 |

目标结构（这是本文件的核心设计）：先把 `src/*.cpp` 编成 `yinxia_core_obj`（OBJECT 库），再由它派生出 `yinxia_core_static`（给 `cli/` 和 `tests/` 链接，不走 FFI ABI）和 `yinxia_core`（SHARED，Flutter `dart:ffi` 只能加载共享库，这是真正打进 App 的产物）。两个目标共享同一份编译产物，避免重复编译。

Android 交叉编译时，Flutter 的 Gradle 插件通过 `externalNativeBuild` 调用同一个文件（§18.5），产物会被自动拷进 APK 的 jniLibs；Windows 侧产物由 `app/` 的构建脚本拷到可执行文件同目录。

### 16.3 `core/tests/CMakeLists.txt`

Catch2 经 FetchContent 按 tag 引入，`file(GLOB_RECURSE ... *.cpp)` 收集全部用例编成 `yinxia_core_tests`，链接 `yinxia_core_static`。`catch_discover_tests` 需要 `DL_PATHS` 参数，理由见 §16.7。

对应 §10 的测试策略：`ctest` 一条命令跑完全部 C++ 单测，CI 直接复用这个目标（§9.2「CI」落地注）。当前已有 `test_ffi.cpp`，覆盖 M1 验收标准（`yx_init` → `yx_call("app.info")` → `yx_shutdown` 全链路、未知方法的错误信封、非法 `paths_json` 的失败路径）。

### 16.4 `cli/CMakeLists.txt`（`yinxia-convert`）

```cmake
add_executable(yinxia-convert
  main.cpp
  arg_parser.cpp
  ndjson_output.cpp
)
target_link_libraries(yinxia-convert PRIVATE yinxia_core_static)

# ffmpeg 不链接，作为外部进程调用（见 design.md §6.6、transcode.md §4）；
# 这里只需要能找到系统或随包分发的 ffmpeg 可执行文件，不需要 find_package(FFmpeg)。
```

`cli/` 刻意不直接链接 libavcodec：转码走子进程调用 ffmpeg 二进制（§14.7 `transcode/` 的注释已说明原因），`CMakeLists.txt` 因此也不需要处理 ffmpeg 的库依赖，只要确保发布包里带上 `ffmpeg(.exe)`。

### 16.5 third_party 占位

`core/third_party/` 下预期有：

| 目录 | 内容 | 状态 | 获取方式 |
|---|---|---|---|
| `sqlite/` | `sqlite3.c` / `sqlite3.h` / `sqlite3ext.h`（amalgamation） | **已 vendor（3.50.4）** | 从 sqlite.org 下载对应版本的 amalgamation 包，解压放入，不建子模块 |
| `taglib/` | TagLib 源码（取 MPL 许可分支）+ `3rdparty/utfcpp` | **已 vendor（v2.3.2）** | `git clone --depth 1 --branch <tag> --recurse-submodules`，然后按下述裁剪规则处理，不留子模块 |
| `curl/` | libcurl 源码（release tarball 解压裁剪后 ~10MB） | **已 vendor（8.23.0）** | 从 curl.se 下载 release tarball 解压，裁剪规则记在 `CURL_VERSION.txt` |
| `stb/` | `stb_image.h` / `stb_image_write.h` / `stb_image_resize2.h` + 我们自己写的 `stb_impl.cpp` | **已 vendor（v2.34 / v1.19 / v2.51）** | `curl` 直接抓三个头文件，命令记在 `STB_VERSION.txt` 里 |

TagLib 的快照怎么来、怎么裁，记在 `core/third_party/taglib/VERSION` 里（上游 commit、utfcpp commit、删掉了什么）。三件事值得单独说明：

- **删掉上游的 `tests/`**（3MB 二进制素材）和 `.gitignore`/`.github/` 等 VCS 元数据。后者尤其重要：TagLib 自己的 `.gitignore` 里有一条 `.*`，原样留着会在本仓库里继续生效，把 `third_party/taglib` 下的点文件全部悄悄忽略掉。
- **开关全部用普通变量而不是 `CACHE ... FORCE`**。根 `CMakeLists.txt` 要求 CMake ≥ 3.24，`CMP0077` 为 NEW，于是 `option()` 会让位于已存在的同名普通变量——这样 `BUILD_SHARED_LIBS`/`WITH_ZLIB`/`BUILD_BINDINGS` 这些开关只在 TagLib 那棵子树里生效，不会把用户命令行上设的 cache 值改掉。`BUILD_TESTING` 要额外在 `add_subdirectory` 之后 `unset()` 还原——根目录的 `include(CTest)` 把它置成了 ON，不遮住的话 TagLib 会去找 CppUnit 然后 `message(WARNING)`。
- **头文件布局要自己铺一遍**。`tag` 这个 target 只声明了 `INSTALL_INTERFACE` 的头文件路径，而源码树里头文件是按 `toolkit/`、`mpeg/`、`ogg/` 分散放的，走 `add_subdirectory` 引进来谁都 include 不到。`core/CMakeLists.txt` 照它自己的 `PUBLIC_HEADER` 清单，把公开头文件复制成「安装后」的扁平布局 `<binary>/taglib_include/taglib/*.h`，于是 `#include <taglib/tstring.h>` 照常可用，将来换成系统装的 TagLib 或 `find_package` 时 `meta/` 一行都不用改。这条 include 路径必须包在 `$<BUILD_INTERFACE:...>` 里——`tag` 是个会被 `install(EXPORT)` 导出的 target，直接塞构建目录路径会让 generate 阶段直接失败。

两者都不用 FetchContent 在构建时联网拉取，理由一致：**构建环境可能没有网络**（尤其是未来做 CI 或离线打包时），核心的大依赖固定 vendor 进仓库比运行时下载更可靠。`nlohmann_json`、`spdlog`、`Catch2` 相对小且接口稳定，继续用 FetchContent 按 tag 固定版本即可。

curl 的快照（release tarball 天生不带 VCS 元数据，省掉 TagLib 那个 `.gitignore` 坑）裁掉 `tests/`、`docs/`、`projects/` 和 Autotools 全家（`configure*` / `Makefile*` / `m4/` 等，只走 CMake），`docs/` 留一个空壳 `CMakeLists.txt`——根 CMakeLists 在**装了 Perl 的机器上**（Git 自带）会无条件 `add_subdirectory(docs)`，目录整个没了 configure 就失败。构建侧五条踩出来的规则：

- **别名是 `CURL::libcurl` 不是 `curl::libcurl`**。curl 的根 `project()` 写的是大写 `CURL`，`lib/CMakeLists.txt` 里 `add_library(${PROJECT_NAME}::${LIB_NAME} ALIAS ...)` 照抄了它；小写拼法 generate 阶段直接报 target not found。
- **`PICKY_COMPILER` 必须关**。curl 8.23 的警告清单按最新 GCC 写，`-Wleading-whitespace=spaces` 等三个开关 GCC 15 还不认识，`gcc` 对不认识的 `-W` 选项是**硬错误**。第三方代码的警告政策也不该和我们的绑在一起。
- **`CURL_USE_LIBPSL` 必须显式关**。它默认 ON 且"找不到 libpsl"是 **FATAL** 而不是降级——这台机器没装，configure 直接断。
- **静态链的消费方需要 `CURL_STATICLIB`**。curl 的 static target 只给自己的编译单元加这个定义；不传给使用方的话 `curl.h` 里的函数声明全带 dllimport，MinGW 上链接满屏 undefined reference。`core/CMakeLists.txt` 给 `libcurl_static` 补了一条 `INTERFACE` 定义。
- 协议只留 HTTP(S)（`CURL_DISABLE_FTP/LDAP/TELNET/DICT/FILE/SMTP/POP3/IMAP/MQTT/RTSP/TFTP/GOPHER`），可选外部依赖（zlib/brotli/zstd/libidn2/libssh2/libpsl）一概不捡；Windows 上 TLS 走 **Schannel**（`CURL_USE_SCHANNEL`）——证书在系统库里，不拖 OpenSSL、不随包分发 CA bundle。非 Windows 平台留 curl 自己的默认探测（有 OpenSSL 就用，没有就无 TLS），Android 那一支等 §18.5 真接上时再定。

stb 那边有两个坑：**`stb_image_resize2.h` 已经从 stb 主仓库拆到 `nothings/stb_image_resize` 了**（主仓库里只剩 `deprecated/` 下的旧副本），照着主仓库的路径抓会 404 或抓到过期版本；另外三个头文件是**单头文件库**，`*_IMPLEMENTATION` 必须恰好在一个翻译单元里定义，我们把它放在 `third_party/stb/stb_impl.cpp` 并编成独立的 `stb` target——核心自己的源码将来要开 `-Wall -Wextra`，六十多万行第三方代码的警告不该混进来。`stb_impl.cpp` 里只开 JPEG/PNG/BMP/GIF 四个解码器，理由见 §14.5 的安全边界。

> **版本记录文件不要叫 `VERSION`。** `core/third_party/sqlite/` 和 `core/third_party/stb/` 都在 include path 上，而 Windows 文件系统大小写不敏感，一个叫 `VERSION` 的文本文件会被 `#include <version>`（C++20 标准头，`<nlohmann/json.hpp>` 间接包含）抢先命中，导致 `too many decimal points in number` 这种看不出所以然的编译错误。本仓库统一用 `SQLITE_VERSION.txt` / `STB_VERSION.txt` 这类带后缀的名字。`taglib/` 不在 include path 上（它的头文件被复制到了 `<binary>/taglib_include/`），所以那一个可以叫 `VERSION`。

### 16.6 可选依赖的降级策略

TagLib（§14.4 标签读写）和 libcurl（§14.6 下载）都已 vendor。`core/CMakeLists.txt` 对两者都做了「vendored 源码在就链上、不在就（libcurl 再看一眼系统装的）定义宏并继续」的处理：

| 依赖 | 缺失时 | 宏 | 现状 |
|---|---|---|---|
| TagLib | configure 阶段打印提示，跳过 | `YINXIA_NO_TAGLIB` | 已 vendor，正常路径下不会触发 |
| libcurl | 同上（先找 vendored，再 `find_package`） | `YINXIA_NO_CURL` | 已 vendor（8.23.0，§16.5），正常路径下不会触发 |

这样骨架在依赖齐备之前也能编译、能跑测试。**TagLib 的降级分支即便在 vendor 之后也保留着**：`tag_reader.h` 对外只暴露内部的 `RawTags`，`YINXIA_NO_TAGLIB` 下 `readTags` 恒返回 `nullopt`、`tagReadingAvailable()` 返回 false，整条扫描链路退化成"文件名兜底"而不是报错——这让"拿到仓库但不想编 3MB 第三方源码"的人仍然能跑起核心。写回那一侧同理：`tagWritingAvailable()` 返回 false，`writeTags()` 恒返回 `Unsupported`（**不是 `Failed`**），于是下载链路照常走完，只是落盘的文件保持服务器给的原样。`cover_extractor` 同理：`extractEmbedded()` 退化成恒 `nullopt`，但**同目录找图那一半照常工作**（列目录找 `cover.*` 根本不需要 TagLib），于是降级构建里封面功能是"只少了内嵌图"而不是整个没有。测试也跟着分叉（`test_tag_reader.cpp` / `test_tag_writer.cpp` / `test_cover_extractor.cpp` 用 `#ifndef YINXIA_NO_TAGLIB` 把真标签用例圈起来）。

`YINXIA_NO_CURL` 走的是同一套路数，但降级的位置更靠外一层：`http_client.h` 只暴露一个 `HttpClient` 接口和一个工厂 `makeCurlHttpClient()`，缺 libcurl 时工厂返回 `nullptr`，`hasHttpSupport()` 返回 false。`DownloadManager` 拿到 `nullptr` 之后**照常受理入队和增删改查**，只是每个任务一开跑就以 `unsupported` 失败并发一条 `download.error`——比让 `download.enqueue` 直接报错好：下载列表里仍然看得见这首歌和失败原因，而不是一个没有上下文的弹窗。`download.configure` 的返回里带 `httpAvailable`，设置页据此把在线曲源整块灰掉。

因为传输层是个可注入的接口，`[download]` 里走 `fake_http.h` 的那些用例在两种构建下都跑——和 libcurl 在不在无关。真 libcurl 那一侧原先零覆盖，vendor 之后按"新代码"补上了：`test_http_client.cpp` 在测试进程里起本地 HTTP 服务器（§14.6），7 条真链路用例只在链上 libcurl 的构建里跑，降级构建里换成 1 条"工厂返回 nullptr + `hasHttpSupport()` 为 false"。

降级分支写完就没人跑 = 迟早烂掉，所以 `core/CMakeLists.txt` 上有 `YINXIA_WITH_TAGLIB` / `YINXIA_WITH_CURL` 两个开关专门用来验证它们：

```bash
cmake -S . -B build-notaglib -G Ninja -DYINXIA_WITH_TAGLIB=OFF
cmake --build build-notaglib && ctest --test-dir build-notaglib
cmake -S . -B build-nocurl -G Ninja -DYINXIA_WITH_CURL=OFF
cmake --build build-nocurl && ctest --test-dir build-nocurl
```

2026-11-30 实测：`build-notaglib` 466/466 全绿（比完整构建的 500 少 34 条，正是被 `#ifndef` 圈掉的那些：`meta/tag_reader` 9 条真标签用例 + `cover/` 6 条内嵌封面用例 + 接进扫描链路后新增的 2 条内嵌封面用例（`test_parse_pool.cpp` / `test_ffi_cover.cpp` 各 1 条）+ `meta/tag_writer` 10 条（12 条里有 2 条两边都跑：降级分支本身，以及"文件不存在时不抛异常"）+ `test_download_manager.cpp` 里验标签写回的 6 条（7 条真分支用例换成降级构建里的 1 条"没有 TagLib 也照样下完，只是没标签"）+ `test_paths.cpp` 里"TagLib 经长路径读写标签"的 1 条。`encoding_fix` 的 12 条、`cover_cache` 的 13 条、同目录找图那几条都不在 `#ifndef` 里面——它们只吃字节，跟 TagLib 在不在无关——所以两边都跑。`[transcode]` 的 124 条也全在，它只调外部 ffmpeg 进程，跟 TagLib 无关。`[download]` 的其余用例同样全在：那组用例走的是注入的假 HTTP，而落盘后的"写标签 + 入库"两步在降级构建里分别变成空操作和空标签，断言盯的是 `sourceId`/`remoteId` 有没有跟着曲目走，不依赖标签内容。`[http]` 的 7 条也全在——那个构建里 curl 是链着的。**降级构建里封面功能只瘸一半**：内嵌图取不出来、也写不进去，同目录的 `cover.*` 照样找得到、照样进缓存、`cover.get` 照样返回路径）。`build-nocurl` 494/494 全绿（少 6 条：真 libcurl 的 7 条换成 1 条 nullptr 用例；"without an http client…"那条改成显式 `setHttpClient(nullptr)`，两种构建下都验的是 manager 的同一分支）。改动 `meta/`、`cover/` 或 `download/` 之后应当顺手跑一次。`build-*/` 已经在 `.gitignore` 里，开第三个构建目录不会弄脏 `git status`。

### 16.7 已验证的构建命令

以下命令在 Windows + MinGW-w64 (GCC 15) + CMake 3.29 + Ninja 下实测通过：

```bash
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Debug
cmake --build build
ctest --test-dir build --output-on-failure
```

产物：`build/core/libyinxia_core.dll`（Flutter FFI 加载的目标）、`build/core/libyinxia_core_static.a`、`build/cli/yinxia-convert.exe`。

四个踩过的坑，换平台/换工具链时仍可能遇到：

1. **根 `project()` 必须声明 `LANGUAGES C CXX`**。核心自身全是 C++，但 vendored 的 `sqlite3.c` 是 C；只写 `CXX` 会在 generate 阶段报 `CMake can not determine linker language for target: sqlite3`。
2. **MinGW 下 `catch_discover_tests` 需要 `DL_PATHS`**。它在构建期要运行一次测试 exe 来枚举用例，而该 exe 依赖编译器目录下的 `libstdc++-6.dll` 等运行时库；拿不到会以 `0xc0000139` 失败。把 `${CMAKE_CXX_COMPILER}` 所在目录传给 `DL_PATHS` 即可，该参数同时作用于枚举期和 `ctest` 运行期。
3. **`enable_testing()` / `include(CTest)` 必须在根 `CMakeLists.txt` 调用**，只在 `core/tests/` 里调用会导致 `ctest` 在顶层构建目录报 `No tests were found!!!`。
4. **`TEST_CASE` 名字必须是 ASCII**，不能用中文。`catch_discover_tests` 在构建期要跑一次测试 exe 把用例名抓出来再生成 ctest 过滤条件，这一步在 Windows/MinGW 下经过非 UTF-8 的控制台代码页往返，中文名会被转成乱码；二进制里的真实名字和生成的过滤条件对不上，表现为「单独跑测试 exe 一切正常，但 `ctest` 报 `No tests ran`」。中文可以照常用在 `SECTION`/注释里，只是 `TEST_CASE` 的第一个参数（名字）要避开非 ASCII 字符。

---

## 17. `yinxiad` HTTP 路由骨架（P1，服务模式）

> 2026-12-02 起为可选的高级模式，见 §19.15。

承接 §7.1 服务模式与 §8 多端同步，给出 `server/` 的路由表与 C++ 路由注册骨架，便于 P1 阶段直接按此搭建。

### 17.1 技术选型

用 cpp-httplib（header-only，MIT 协议）：vendor 到 `server/third_party/httplib.h`，与 SQLite/TagLib 一样走 vendor 策略，不用 FetchContent 联网拉取（理由同 §16.5）。

`yinxiad` 直接链接 `yinxia_core_static`（§16.2），不经过 FFI 的 JSON 字符串往返——服务端与核心同在一个 C++ 进程里，直接调用 §14.1 的 `ffi::dispatch()` 更高效；只有 Flutter 客户端才需要经过真正的 C ABI 边界。

### 17.2 路由表

| 方法 | 路径 | 对应核心方法 | 鉴权 | 说明 |
|---|---|---|---|---|
| GET | /api/v1/health | - | 无 | 存活探测，供 Docker healthcheck 用 |
| POST | /api/v1/pair/start | - | 无（局域网限定） | 生成 6 位配对码，5 分钟有效（§8.5） |
| POST | /api/v1/pair/confirm | - | 配对码 | 换发 device token |
| GET | /api/v1/tracks | library.tracks.query | token | 分页查询 |
| GET | /api/v1/tracks/:id/stream | - | token | HTTP Range 流式/下载（§8.4） |
| GET | /api/v1/playlists | playlist.list | token | |
| POST | /api/v1/playlists/:id/items | playlist.addItems | token | |
| GET | /api/v1/sync/changes | - | token | ?cursor=，对应 change_log 增量拉取（§8.3） |
| POST | /api/v1/sync/push | - | token | 客户端离线写入回传 |
| GET | /* | - | 无 | Flutter Web 静态资源兜底 |

### 17.3 路由注册骨架（简化示意）

```cpp
// server/src/http_server.cpp
#include "httplib.h"
#include "ffi/dispatch.h"

namespace yinxia::server {

void registerRoutes(httplib::Server& svr, CoreContext& ctx, TokenStore& tokens) {
  svr.Get("/api/v1/health", [](const httplib::Request&, httplib::Response& res) {
    res.set_content("{\"status\":\"ok\"}", "application/json");
  });

  svr.Post("/api/v1/pair/start", [&](const httplib::Request&, httplib::Response& res) {
    auto code = tokens.issuePairingCode();
    res.set_content(Json{{"code", code.value}, {"expiresInSec", 300}}.dump(), "application/json");
  });

  // 统一鉴权中间件：health/pair/静态资源之外，其余路由要求 Authorization: Bearer token
  svr.set_pre_routing_handler([&](const httplib::Request& req, httplib::Response& res) {
    static const std::vector<std::string> kPublic = {"/api/v1/health", "/api/v1/pair/start", "/api/v1/pair/confirm"};
    bool isApi = req.path.rfind("/api/", 0) == 0;
    bool isPublic = std::find(kPublic.begin(), kPublic.end(), req.path) != kPublic.end();
    if (!isApi || isPublic) return httplib::Server::HandlerResponse::Unhandled;
    if (!tokens.verifyBearer(req.get_header_value("Authorization"))) {
      res.status = 401;
      return httplib::Server::HandlerResponse::Handled;
    }
    return httplib::Server::HandlerResponse::Unhandled;
  });

  svr.Get("/api/v1/tracks", [&](const httplib::Request& req, httplib::Response& res) {
    Json args = {{"offset", std::stoi(req.get_param_value("offset", "0"))},
                 {"limit",  std::stoi(req.get_param_value("limit", "200"))}};
    res.set_content(ffi::dispatch(ctx, "library.tracks.query", args).dump(), "application/json");
  });

  svr.Get(R"(/api/v1/tracks/([^/]+)/stream)", [&](const httplib::Request& req, httplib::Response& res) {
    auto path = ffi::resolveTrackFilePath(ctx, req.matches[1].str());
    if (!path) { res.status = 404; return; }
    res.set_file_content(path->string());
  });

  svr.Get("/api/v1/sync/changes", [&](const httplib::Request& req, httplib::Response& res) {
    Json args = {{"cursor", req.get_param_value("cursor", "0")}};
    res.set_content(ffi::dispatch(ctx, "sync.changes.pull", args).dump(), "application/json");
  });

  svr.set_mount_point("/", "./web");
}

}
```

`main.cpp` 只需要：初始化 CoreContext（复用 §14.1 `yx_init` 的等价逻辑，内部直接 new 一个 CoreContext，不走 C ABI）、构造 `httplib::Server`、调用 `registerRoutes`、`svr.listen("0.0.0.0", 8720)`（端口对应 §7.1）。

### 17.4 待办与边界

- 鉴权只做「有效 token / 无效 token」二元判断，不区分权限等级——个人自用场景（D7）暂不需要多用户权限体系。
- `/api/v1/tracks/:id/stream` 返回原始文件，不做按需转码；若要支持按 §8.4 的格式协商在线转码，v1 不实现。
- TLS：`httplib::SSLServer` 配合自签证书，证书生成与指纹展示放进 `yinxiad` 首次启动流程，不在本节路由骨架范围内。

### 17.5 落地注（2026-12-01，P1：`yinxiad` 第一版，纯 HTTP）

- **目录**：`server/src/http_server.{h,cpp}`（路由 + 鉴权，编成 `yinxiad_lib`）、`pairing_store.{h,cpp}`（配对码 / 设备 token）、`main.cpp`（参数 + listen）；`server/tests/test_yinxiad.cpp` 起一个真的 `httplib::Server` 在回环地址临时端口上打（5 条）。cpp-httplib v0.18.3 vendor 在 `server/third_party/`（`HTTPLIB_VERSION.txt`）。根 CMake 的 `YINXIA_BUILD_SERVER=ON` 才编（Windows CI 已开，和核心用例同一棵 ctest 树）。
- **核心接入**：直接链 `yinxia_core_static`，拿 `CoreContext`（`openDatabase`）+ `ffi::dispatch()` 跑 library.*，同步路由直接调 `sync::pullChanges` / `sync::applyChanges(echoToLog=true)`（§6.7 落地注）。**`dispatch()` 自己会拿 `dbMutex`，外面不能再套一层**（非递归锁，首跑死锁过）；只有直接调 `sync::*` 的两处要自己加锁。
- **已实现路由**（和上面 17.2 表的差别：`pair/start` + `pair/confirm` 两条，`sync/pull` + `sync/push`，没有 `sync/changes`）：
  `GET /api/v1/health`（公开，`{status:"ok", name, version, tracks}`）、`POST /api/v1/pair/start`（公开，签发 6 位码 5 分钟有效，同时只有一个）、`POST /api/v1/pair/confirm {code, deviceName} → {token}`（码不对 / 过期 / 已用过 403）、`GET /api/v1/sync/pull?cursor&limit&excludeDevice`、`POST /api/v1/sync/push {changes}` → apply 报告、`GET /api/v1/tracks`（`library.tracks.query` 透传）、`GET /api/v1/tracks/:id/stream`（原文件，httplib 自带 Range）、`GET /api/v1/devices` / `DELETE /api/v1/devices/:token`。鉴权在 `set_pre_routing_handler` 里统一做：`/api/*` 除 health 和 `pair/*` 外都要 `Authorization: Bearer <token>`（401）。
- **配对状态**落在 `<dataDir>/paired-devices.json`（tmp + rename），重启不丢；token 是 16 字节随机 hex，明文——它只是局域网门禁，不是密码学秘密（§8.5）。
- **命令行**：`yinxiad [--data <dir>] [--port 8720] [--bind 0.0.0.0] [--music <dir>] [--pair] [--web <dir>]`。`--music` 把目录登记为库根并开扫（服务器自己有库才能解析别的设备推来的收藏）；`--pair` 启动时打一个配对码（listen 阻塞前必须 `endl` 刷出来）。版本号从 `app/pubspec.yaml` 的 `+` 前半段取（CMake 正则）。
- **DS712+ / 老 glibc**：`-DYINXIA_SERVER_STATIC=ON` 全静态链（非 Windows）；或按 §6.8 在老发行版容器里编。本机只验过 MinGW 构建 + 回环冒烟；Linux 版由 `.github/workflows/server.yml` 编 + 跑 server/tests（含 TLS 握手那条），产物 `yinxia-linux-x64` Artifact。
- **TLS（2026-12-01 第二块）**：`server/src/tls.{h,cpp}`——编译时 `find_package(OpenSSL)`，找到就开 `YINXIA_HAVE_OPENSSL` + `CPPHTTPLIB_OPENSSL_SUPPORT`（PUBLIC，所有 include httplib 的 TU 要一致），找不到出一个只能 `http://` 的版本。`yinxiad --tls`：首次启动自签一对（EC P-256，CN=yinxiad，SAN localhost/127.0.0.1，10 年；`<dataDir>/cert.pem` + `key.pem`，只剩一个文件就全部重生成），把 SHA-256 指纹（冒号分隔大写，和 `openssl x509 -fingerprint -sha256` 一个格式）打在终端；`httplib::SSLServer` 用 **内存版构造函数**（`X509*` / `EVP_PKEY*`，`SSL_CTX_use_*` 各自 up_ref，我们那两份引用用完就还）——路径版构造函数走 `fopen(narrow)`，中文数据目录会打不开。health 和 `pair/confirm` 的响应都带 `fingerprint`。**客户端**（`features/sync/data/sync_server.dart`）：对 `X509Certificate.der` 算 SHA-256（`crypto` 包），`HttpClient.badCertificateCallback` 里比对 config `sync.fingerprint`；配对那一次接受任意证书（TOFU，`acceptAnyCertificate`），指纹从握手里看到的那张取（响应里的 `fingerprint` 只做交叉核对，health 时声称的和看到的不一致就拒绝）；之后不一致 → 明确报「证书和配对时固定的指纹不一致，解除配对重配」。明文 HTTP 两边指纹都是空串，照旧。开发机 MinGW 没带 OpenSSL，TLS 代码只在本机编过降级分支，真握手靠 CI。
- **刻意没做**：Flutter Web 前端（`--web` 只是挂静态目录的口子）；`/api/v1/library/...` 的浏览 / 搜索（只有 `/tracks`）；L2 文件按需同步；客户端校验主机名（没有域名可验，靠指纹就够）。
- **mDNS 自动发现（2026-12-01，§6.8）**：`server/src/mdns.{h,cpp}`——自己写的迷你应答器，不依赖 avahi / Bonjour。绑 `0.0.0.0:5353`（`SO_REUSEADDR`，Linux 再加 `SO_REUSEPORT`），**每张非回环网卡都加入 224.0.0.251**（`INADDR_ANY` 只加默认接口，多网卡会漏），收到 `_yinxia._tcp.local` 的 PTR（或实例 / 主机名的 SRV / TXT / A）就答：PTR → `yinxiad-<指纹前8位>._yinxia._tcp.local`、SRV（端口）、TXT（`name / version / port / tls / fp=`）、每个本机 IPv4 一条 A；TTL 按 RFC 6762（PTR / TXT 4500，SRV / A 120）。**应答单播发给发问的人**（带回它的事务 id、回显问题），不往组里广播——客户端不用加入组就能收，Android 也就不用 MulticastLock。`--no-mdns` 关掉，`--name` 改显示名；5353 绑不上只记一行、服务照跑。实例 id 用 TLS 指纹前 8 位（没 TLS 全 0）。
  - **Windows 坑**：别的程序（系统、ChatGPT 之类）常绑着同一个 5353；`SO_REUSEADDR` 下**单播**到 127.0.0.1:5353 的数据报只送其中一家，所以「往回环地址发单播」的用例在这台机器上必挂——套接字用例得发多播（发送方 `IP_MULTICAST_IF` 指到第一张网卡 + 开 `IP_MULTICAST_LOOP`，应答器因为加入了组才收得到）。`localIPv4Addresses`：Windows `GetAdaptersAddresses`（头文件要 `_WIN32_WINNT` / `NTDDI_VERSION` 钉到 Vista+，MinGW 缺省按老版本；链 `iphlpapi`），Linux `getifaddrs`。
  - **Dart 客户端**（`features/sync/mdns_discovery.dart`，不引 multicast_dns 包）：`RawDatagramSocket` 绑临时端口，把 PTR 查询发到 224.0.0.251:5353（每 600ms 重发），`StreamIterator` 等事件，2 秒窗口；解析 PTR / SRV / TXT，**主机取数据报来源地址**（所以不用查 A）；`syncDiscoveryProvider` 给用例 override。设置页同步卡没配对时首帧后自动找一轮 + 「重新找」按钮，列表点一条把地址（`http(s)://host:port`）填进地址框，副标题带版本 / HTTPS 与否 / 指纹前三组。多网卡机器上查询走系统默认接口（Dart 没给设出口接口的 API……有 `multicastInterface`，按需再加）。
  - 用例：`server/tests/test_mdns.cpp` 5 条（报文构造 / 解析纯函数 + 回环多播走真套接字 + 本机地址枚举）、`test/features/sync/mdns_discovery_test.dart` 5 条（报文 + 假应答器）、设置页 2 条。本机 `app/tool/mdns_probe.dart` 对着真 yinxiad 验过一轮。
- **均衡器补记（2026-12-01 晚；结论已被 2026-12-10 推翻）**：当时换了 `media_kit_libs_windows_video`（libmpv 14.8 → 28.4 MB，Release 目录 52 → 84 MB）用探针再试，还是 `aresample not present`，于是写下「两个 flavor 的 libmpv 都没有可用的 libavfilter、要自己带一份完整 ffmpeg 的 libmpv」——**这是错的**：缺的只是格式转换滤镜，App 这边在 lavfi 前面挂一个 `format` 滤镜就解决了，不用换库（§6.3 落地注「均衡器」）。已回退到 audio flavor（pubspec 没动）。这一条里仍然有效的只有后半句：换 flavor 后要删 `build/windows/x64/libmpv`，插件见到目录非空就不重新解压，会一直拷旧的 DLL。

> **§6.7 补遗（2026-12-01，自查遗漏后补）**
>
> - **升级**：同步落地前写的 change_log 行没有快照，接收方合不进去。**迁移 003** 按当前还在的行一次性回填（纯 SQL `json_object`，形状和 C++ 写的一致）；行已级联删掉的（老 `removeRoot` 带走的收藏）补不了，留 NULL——接收方对**没有 hint 的收藏变更报 `failed`**（不再进挂起队列积灰）；歌单项没有 hint 时以占位落库但不挂起（重试多少次也一样）。
> - **启动 / 定时同步**：`features/sync/sync_scheduler.dart` 的 `SyncScheduler`——配对过（`sync.token` 非空）且 `sync.autoSync`（缺省开）时，`start()` 先立刻跑一轮（顶替「启动时同步」）再每 `sync.autoSyncMinutes`（缺省 15，夹在 5–1440）分钟一轮；上一轮没结束就跳过这一次，失败只记一行不弹窗。它挂在 `syncSchedulerProvider`（非 autoDispose）上，壳 `ref.watch` 一次活到退出；设置页「同步」卡的开关 / 间隔下拉改完 `invalidate` 它。三条入口（启动、定时、设置页手动）都走 `SyncEngine.syncOnce()`，引擎内部排成一条队，不并发。`main.dart` 只留 `scan.done` → `sync.retryPending` 的订阅（配对过才订）。
> - **游标**：拉到空页（都是自己推的 / 不同步的实体）时游标直接跳到服务器的 `latestSeq`，不然每次同步都从老地方重扫。
> - **Android**：清单加了 `usesCleartextTraffic="true"`——服务器不带 `--tls` 时是明文 HTTP（家局域网里允许的降级）；只配 HTTPS 的话可以去掉。
> - **TLS + 指纹固定**：见 §17.5（服务端 `--tls`、客户端 TOFU 固定 `sync.fingerprint`），2026-12-01 第二块。
> - **L2 文件同步落地注（2026-12-01，requirements §8.4）**
>   - **选择性同步 = 歌单级「随身携带」**：歌单详情页 AppBar 的下载图标（配对了同步服务器才出；`_CarryButton` 自己持状态，因为 AppConfig 是可变对象）。标记存 config `sync.carryPlaylists`。`features/sync/l2_sync.dart` 的 `L2Sync.plan()`：收集这些歌单的条目 → 每条一个 hint（本机有的从 Track 取，占位项从 `trackRef` 拆回：`cid:` / `src:` / `fp:` 三种格式）→ 按身份去重 → `GET /api/v1/tracks` 分页拉全服务器曲库 → `matchHint` 三级匹配（content_id → source+remote → 指纹 ±2s，和核心 `resolveTrack` 同一套）→ 本机已有的算已有、队列里已有的（`kind=l2` 且 `remoteId` 相同）跳过、匹配不上的记「服务器上没有」、其余 `download.enqueue`。每轮 L1 同步成功后跟着跑（`SyncEngine.afterSync`，`providers.dart` 接的），标记切换时也立刻跑一次并 SnackBar 报账。`download.wifiOnly` 开着 + 计费网络 → 这一轮不入队。
>   - **传输 = 复用下载队列**：`download.enqueue {kind: "l2", headers: {Authorization}}`。迁移 004 给 `downloads` 加 `kind`（`source` | `l2`）和 `headers`（JSON 对象）两列；`HttpRequest::extraHeaders` → curl `HTTPHEADER`（假 HTTP 也记）。`l2` 的行落盘后**不写标签、不嵌封面、不写许可 sidecar**（文件本来就是我们自己的库的），入库 `source_id='yinxia-l2'` + 服务器曲目 id；入库后核心顺手 `sync::retryPending`——手机上「歌单先同步过来、文件后到」正是 L2 的常规顺序。地址是 `GET /api/v1/tracks/<服务器曲目 id>/stream`（Bearer，Range 续传由下载器自己的 `.part` 机制用）；扩展名取服务器曲目的 `format`，不像扩展名就从 `path` 取，兜底 flac。
>   - **服务端两处修**（真机冒烟抓的）：`resolveTrackPath` 原来在 `library.tracks.get` 返回的最外层找 `path`，而曲目在 `{"track": …}` 键下 → `/stream` 永远 404；`set_file_content` 在 httplib 0.18.3 里把「换成 content provider」放在 Range 校验**之后**，校验时 content_length 还是 0 → 任何 Range 都 416，改成自己 mmap + `set_content_provider(大小已知)`（`serveFile`）。`test_yinxiad.cpp` 的 stream 用例盯着这两条。
>   - **内容寻址按 v1 的口径**：`content_id` 仍是预留（`cid:` 没人算），去重靠 (source_id, remote_id) 的 UNIQUE 和三级身份；「同一首歌的不同副本不重复传」= 身份匹配上了、本机已有就不入队。
>   - **没做**：本地存储配额 + 按最近最少播放淘汰；让服务器按音质档位转码后再传（§8.4 默认关，NAS 性能弱）；全量镜像。用例：`test_download_manager.cpp` 2 条（鉴权头到 curl、不写 sidecar、入库来源、入库后挂起项解析）、`test_ffi_download.cpp` 1 条、`test_yinxiad.cpp` stream 1 条、Dart `l2_sync_test.dart` 7 条（两个真核心：hub 有库、A 只有占位项 → 入队；已有 / 队列里 / 服务器没有 / 计费推迟 / 没标记；hint 拆解与匹配）、`playlist_detail_carry_test.dart` 2 条。`app/tool/l2_probe.dart` 对着真 yinxiad 跑通了「Dart 核心 → curl 带 token → 落盘 → 入库」。

---

## 18. Android 端 Gradle/SAF 集成（对应 FR-1.10）

### 18.1 核心约束

Android Scoped Storage 下第三方音乐文件分两类来源，都不一定能给到可直接 fopen 的路径：

1. SAF 用户选中目录（`ACTION_OPEN_DOCUMENT_TREE`）：拿到的是 `content://` URI。
2. 系统媒体库（`MediaStore.Audio`）：可查询到已索引的音频元信息，但是否能拿到可直接打开的真实路径随 SDK 版本和权限情况变化，本节不断言具体版本号的行为。

播放环节比扫描/建库环节简单：media_kit 对 `content://` URI 有内置支持，可以直接把 URI 交给播放器。下面的方案只解决扫描、打标签、取封面这三步的文件访问问题。

### 18.2 默认策略（v1，可被后续否决）

| 来源 | 读取方式 | 核心侧怎么处理 |
|---|---|---|
| SAF 用户选中目录 | Kotlin 端用 `ContentResolver.openFileDescriptor(uri, "r")` 取 fd，并持久化 URI 权限 | fd 经平台通道传给 Dart，再经 FFI 传给核心；核心用 `FdFileAccessor` 封装读取，不依赖路径 |
| MediaStore 系统音乐库 | 优先尝试拿真实路径；拿不到时退化成跟 SAF 同样的 fd 方式 | 同上 |

### 18.3 核心侧改造点（补充 §14 的文件表）

| 文件 | 职责 |
|---|---|
| `util/file_accessor.h` | 定义接口 `IFileAccessor`（open/size/析构），两个实现：`PosixFileAccessor`（桌面端默认，按路径 fopen）与 `FdFileAccessor`（Android 默认，基于已打开的 fd，dup() 一份避免被上层意外关闭） |
| `scan/walker.cpp` | 桌面路径走 Posix 递归枚举；Android 不自己 walk 目录，而是接收 Dart/Kotlin 枚举好的清单（见 18.4 的 `library.scanManifest`） |
| `meta/tag_reader.cpp` | 给 TagLib 自定义一个基于 `IFileAccessor` 的 IOStream 实现，替代其默认按路径打开的 FileStream |
| `meta/tag_writer.cpp` | **不用改**：写回只发生在下载落盘之后（§6.5），而下载目录是 App 自己选的、有真实路径的目录，不经 SAF。真要支持"编辑 SAF 里某首歌的标签"才需要可写的 accessor（TagLib 的 IOStream 要同时实现 insert/removeBlock），那是另一个功能，不在 §18 范围里 |
| `cover/cover_extractor.cpp` | 同理，通过 accessor 读字节流 |

### 18.4 Dart/Kotlin 平台通道骨架

Kotlin 侧（`app/android/app/src/main/kotlin/.../SafBridge.kt`）用一个 `MethodChannel` 处理三个方法：`pickDirectory`（发起 SAF 目录选择）、`listAudioFiles`（用 `DocumentsContract` 递归游标查询，产出 uri/displayName/size/mtime 的扁平列表）、`openFd`（按 uri 调 `openFileDescriptor` 并 `detachFd` 传回）。

Dart 侧 `lib/features/library/data/saf_import.dart` 调用 `listAudioFiles` 拿到清单后，直接调用新增的核心方法 `library.scanManifest`（而不是走桌面端的 `library.scan`），核心内部需要读取某个文件内容时再按需调 `openFd` 拿 fd，避免一次性打开几千个 fd；两条路径最终都汇入同一条 `scan/diff.cpp` 的 diff 逻辑。

> **M8 实际落地没走 §18.2–18.4 这条 fd 主线**（2026-11-30），改成「SAF 只用来选目录 + 还原真实路径 + 按路径读」，见 §18.8。理由：有了 `READ_MEDIA_AUDIO`（13+）/ `READ_EXTERNAL_STORAGE`（≤12，Android 10 再加 `requestLegacyExternalStorage`），本机共享存储和 SD 卡上的音频文件按路径 `fopen` 是放行的（11+ 走 FUSE 按媒体权限过滤），核心的 walker / TagLib / 封面 / mpv **一行都不用改**，和桌面同一套。`IFileAccessor` / `scanManifest` / `SafBridge.kt` 都没有建；只有 U 盘、云盘这类还原不出路径的 DocumentsProvider 不支持（选到时给提示），真有需求再按上面的 fd 方案补，架构上不冲突。

### 18.5 Gradle 侧骨架要点

`app/android/app/build.gradle.kts` 中：`applicationId` 设为 `com.yinxia.app`；`externalNativeBuild.cmake.path` 指向 `../../../core/CMakeLists.txt`（与 §16.2 的核心 CMake 脚本共用，不为 Android 单独维护一份）；`ndk.abiFilters` 覆盖 `arm64-v8a` / `armeabi-v7a` / `x86_64`；`minSdk` 的具体数值待开发到这一步时按 media_kit 与 FFI 插件的最低要求查官方文档回填，本节不猜测。

> 落地（2026-11-29，`app/android/app/build.gradle`）。本机的 Flutter 3.10.6 模板生成的是 **Groovy** 的 `build.gradle` 而不是 `.kts`（上面那段按新模板写的；等 Flutter 升级重新生成骨架时如果要换成 kts，把这几块搬过去即可）。实际写入的几条，以及模板没写、实现时补上的规矩：
>
> - `applicationId` 改成 `com.yinxia.app`，但 **`namespace` 保持 `com.yinxia.yinxia` 不动**：Manifest 里 `.MainActivity` 按相对名解析，Kotlin 源码也在那个包下，两者动了就崩；applicationId 与 namespace 本来就允许不同。
> - `externalNativeBuild` 的 cmake `arguments` 传了三个开关：`-DYINXIA_BUILD_TESTS=OFF`（Catch2 走 FetchContent，gradle 构建不该依赖网络）、`-DYINXIA_BUILD_CLI=OFF`（FR-3.11：转码只在 PC）、`-DYINXIA_WITH_CURL=OFF`（**Android 的 curl TLS 后端未定**——Schannel 是 Windows 专属，定了再开；在那之前 Android 构建里下载走 §16.6 的降级分支，`download.configure` 的 `httpAvailable` 会让 UI 提前知道）。
> - `minSdkVersion` 暂时跟 `flutter.minSdkVersion` 走，接 media_kit 时按其官方最低要求回填（上面"不猜测"的立场不变，这里只是先给个能跑的默认值）。
> - 已知限制：nlohmann_json / spdlog 仍是 FetchContent，**首次 gradle 构建需要网络**；后续如果要严格离线构建，把它们 vendor 进 `core/third_party/`（同 sqlite/taglib/curl 的待遇）即可，`core/CMakeLists.txt` 已经预留了这条路。
> - 这一步**没在本机验证过**（机器上没有 Android SDK/NDK），语法按 AGP 的 Groovy DSL 标准写法落的；第一次真跑 `flutter build apk` 时若有小毛病，改的是构建脚本的边角，不动架构。
>
> **M8 更新（2026-11-30，以此为准，上一段的 Groovy / CURL=OFF / 未验证都已过时）**：
>
> - Flutter 升到 3.50.1 后整个 `app/android/` 按新模板重新生成，现在是 **`build.gradle.kts`**（Kotlin DSL）；namespace / applicationId 的规矩照旧。
> - `externalNativeBuild.cmake.path` 指向**仓库根**的 `CMakeLists.txt`（`../../../CMakeLists.txt`）——`core/` 没有自己的 `project()`，不能单独当入口；`cmake.version = "3.31.6"`（根 CMakeLists 要 3.24+，SDK 缺省的 3.22.1 不够）。
> - cmake `arguments`：`-DYINXIA_BUILD_TESTS=OFF`、`-DYINXIA_BUILD_CLI=OFF`、**`-DYINXIA_WITH_CURL=ON`**（TLS 后端定为 vendored Mbed TLS，见 §18.9）。三个都要**显式写**：gradle 的 CMake 缓存在 `app/android/app/.cxx/<Debug|Release>/<hash>/<abi>/CMakeCache.txt`，删掉参数不会让缓存里的旧值消失（踩过：去掉 `CURL=OFF` 后 curl 仍是关的）。
> - `ndk.abiFilters` = `arm64-v8a` / `armeabi-v7a` / `x86_64`，但 `flutter build apk --split-per-abi` 时（项目属性 `split-per-abi`）不设——AGP 不许它和 `splits.abi` 同时出现。
> - `minSdk` / `targetSdk` / `ndkVersion` 都跟 `flutter.*` 走（本机 NDK 28.2.13676358），媒体那套没要求更高。
> - **本机工具链全放 D 盘**（C 盘空间紧）：SDK `D:\Android\Sdk`、`GRADLE_USER_HOME=D:\Android\gradle-home`、`PUB_CACHE=D:\Android\pub-cache`、`ANDROID_USER_HOME=D:\Android\.android`、`JAVA_HOME` 用 Android Studio 自带的 jbr。Git Bash 下还要 `MSYS_NO_PATHCONV=1`，否则 adb 的 `/sdcard/...` 参数会被改写成 Windows 路径。
> - 一次 Dart-only 的增量 `flutter build apk --debug` 约 20–60 秒；动了 C++ 要重编三个 ABI 的核心，约 8 分钟（调试时加 `--target-platform android-x64` 只给模拟器编）。
> - release 签名见 §18.10。
> - 本机 `tools/build-android.ps1` 沿用 `flutter build apk --release --split-per-abi`，构建成功后将三个架构的 APK 复制到 `G:\YinXia\Android`。

### 18.6 权限清单

`AndroidManifest.xml` 需要 `READ_MEDIA_AUDIO`（现代 Android），以及一条 `maxSdkVersion` 封顶的 `READ_EXTERNAL_STORAGE` 作为旧系统的后备权限；`maxSdkVersion` 的具体数值随目标 SDK 核实。

> 落地（M8，`app/android/app/src/main/AndroidManifest.xml`）：
>
> | 权限 / 属性 | 为什么 |
> |---|---|
> | `READ_MEDIA_AUDIO` | 13+ 按路径读音频文件（§18.8）。运行时申请，`requestAudioPermission` |
> | `READ_EXTERNAL_STORAGE`，`maxSdkVersion="32"` | 12 及以下的同一件事；封顶 32 免得新系统上多一条用不到的权限 |
> | `android:requestLegacyExternalStorage="true"` | Android 10 没有它按路径读共享存储会被分区存储拦下；11+ 被忽略 |
> | `INTERNET` | 下载 / 在线曲源 / 试听。debug 模板自动加，release 不写就断网 |
> | `ACCESS_NETWORK_STATE` | 仅 Wi-Fi 下载判计费网络（§18.9），普通权限不弹框 |
> | `FOREGROUND_SERVICE` + `FOREGROUND_SERVICE_MEDIA_PLAYBACK` | 后台播放的前台服务（§18.7）；14+ 要按类型声明，服务上写 `foregroundServiceType="mediaPlayback"` |
>
> | `WRITE_EXTERNAL_STORAGE`，`maxSdkVersion="28"` | 9 及以下导出下载到公共 Music（FR-3.8，§18.12）；10+ 走 MediaStore 不需要 |
>
> 不申请 `POST_NOTIFICATIONS`：媒体会话的播放通知不受 13+ 的通知权限管。

### 18.7 后台播放与系统媒体控制（M8 落地）

原先这里是「待确认标注」；那段立场（具体行为以实测为准）已被 §18.8 的实现取代，本节改记后台播放。

- **原生两件**：`MediaBridge.kt`（`MediaSession` + 通知 + 音频焦点）和 `PlaybackService.kt`（前台服务，本身不出声，只负责播放时把进程钉在前台；同进程直接持有实例，不走 `startService`——App 在后台时 `startService` 会被拦）。
- **通道复用 Windows SMTC 那条 `yinxia/desktop` 的媒体一半**（协议见 `lib/platform/desktop_host.dart`）：Dart → 原生 `media {status,title,artist,album,coverPath,canPrevious,canNext,positionMs,durationMs}`；原生 → Dart `mediaButton play/pause/stop/next/previous`、`mediaSeek ms`。`DesktopHost` 在 Android 上 `supported=false`（没托盘）、`mediaSupported=true`，托盘方法不发。Dart 侧 `media_controls.dart` 和 Windows 共用。
- **行为**：播放中前台服务 + 通知（锁屏卡片、进度条可拖）；暂停退出前台但通知留着，点 ▶ 接着播；`closed` 撤通知停服务。首次真正开始播放前不发通知（启动恢复的上次会话是 paused，冒通知只会让人困惑）。
- **音频焦点**：别的 App 抢焦点（来电、视频）暂停；临时失去（来电等 LOSS_TRANSIENT）回来自动续播，可压低音量的（导航播报）交给系统自己 duck；拔耳机（`BECOMING_NOISY`）暂停。耳机线控 / 蓝牙按键经 `MediaSession` 进来。
- **返回键 = 退到后台**：`app_shell.dart` 在 Android 上包一层 `PopScope(canPop:false)`，根页面按返回调 `moveTaskToBack`（`MediaBridge` 里 `activity.moveTaskToBack(true)`），Activity 不销毁、不停播；再点图标回到同一个任务。**从最近任务里划掉 = 杀进程**，播放随之停止——这是有意的：那是用户「我要关掉它」的唯一明确手势。**2026-12-10 起（`146c8f9`）手机布局的内容区有了自己的 Navigator**：内容区上压着二级页时，返回键先退二级页（`NavigatorPopHandler`），这条「退到后台」只在内容区回到根（`_mobileNav.stacked == 0`）时才生效——详见 §7.1 落地注「手机端重排第二批」。这条分支在开发机和 CI 上都走不到（`Platform.isAndroid` 是 false），只对着框架源码推过，**真机没验**（handoff「待人工验收」第 43 条）。
- **日志导出**：手机上没有「打开文件夹」，设置页「导出日志…」把日志和崩溃记录复制到 `<filesDir>/log-export/` 后经 `FileProvider` 交给系统分享面板（`StorageBridge.shareFiles`，目录外的路径拒绝）。
- **落地注（2026-12-18：锁屏切歌同步修复与类网易云锁屏卡片打磨）**：
  - **后台/锁屏切歌不再卡在上一首**：修掉两处根因——(1) Dart 层 `MediaControlsController`（`lib/platform/media_controls.dart`）原先只靠 `AppShell` 里的 `WidgetRef.listenManual(nowPlayingProvider)` 换曲，手机锁屏后 UI 帧暂停会导致只推送旧歌信息；现直连 `lookupTrack` / `lookupFavorite` / `setFavorite`，监听到 `player.currentId` 变化立即在后台查新曲并推送（并在缓冲期间用 `track.durationMs` 兜底时长，同时与 `favoriteIdsProvider` 双向同步）；(2) Android `PlaybackService.startForeground` 在已在前台或后台被拦截时不再重复调用 `startForeground()` 吞异常，改为返回是否由前台接管、统一走 `NotificationManager.notify` 刷新卡片，并在 `MediaMetadata` 补全 `METADATA_KEY_MEDIA_ID` / `DISPLAY_TITLE` / `DISPLAY_SUBTITLE` / `ART` 确保 Android 13–15 与 OEM 锁屏识别换曲。
  - **锁屏 UI 参照网易云升级**：协议 `MediaState` 新增 `trackId`、`isFavorite` 与 `MediaButton.favorite`（Windows SMTC 忽略多余键保持兼容）。Android 端（`MediaBridge.kt`）用 6 枚现代圆角矢量图标（`ic_media_prev/next/play/pause/fav/fav_filled.xml`）替换旧 Holo 图标，第二行统一格式化为 `歌手 / 专辑`，无封面时绘制暗酒红黑胶唱片占位图（供系统提取暖色调卡片背景），并接入 `PlaybackState.CustomAction`（Android 13+ 锁屏收藏星标）与通知栏收藏按钮；iOS 端（`MediaState.swift` / `MediaBridge.swift` / `MediaStateTests.swift`）接入 `MPRemoteCommandCenter.likeCommand`（显示锁屏左下角星星收藏键）、`MPNowPlayingInfoPropertyExternalContentIdentifier`、`歌手 / 专辑` 副标题及同风格暗酒红黑胶默认封面；网页端新增 `web_media_session*.dart`（`navigator.mediaSession`）并挂入 `DesktopHost`，让手机与桌面浏览器锁屏卡片也随切歌同步。

### 18.8 选音乐目录：SAF 选 + 还原真实路径（M8 落地）

- 设置页「添加音乐文件夹」在 Android 上走 `AndroidStorage.pickMusicFolder()`（`lib/platform/android_storage.dart`，通道 `yinxia/storage`，原生 `StorageBridge.kt`）：先 `requestAudioPermission`，拒绝就提示去系统设置开「音乐和音频」权限，不弹选择器；有权限再 `ACTION_OPEN_DOCUMENT_TREE`。
- 原生把树 URI 还原成真实路径：`primary:Music/xx` → `/storage/emulated/0/Music/xx`；`XXXX-XXXX:...`（SD 卡卷 ID）→ `/storage/XXXX-XXXX/...`。还原不出来（U 盘 / 云盘 / 其他 DocumentsProvider）返回 `path=null`，Dart 提示「暂只支持本机存储和 SD 卡」。
- 拿到路径后和桌面完全同一条：`library.addRoot` → 核心 walker 扫描 → TagLib 读标签 → mpv 按路径播放。不持久化 URI 权限（不需要，读文件靠的是媒体权限，不是 URI 授权）。
- 下载目录在 Android 上是 App 私有目录 `<applicationSupport>/Music/Yinxia`（`main.dart` 的 `defaultDownloadDir`），不需要任何存储权限。它不在任何音乐目录之下，**由核心自己登记成库根**（`DownloadManager::ensureLibraryRoot`，规则见 §6.5 落地注）：第一首歌下完时就入库，设置页「音乐目录」里随后能看到标着「下载目录」的那一行。**2026-12-08 之前这里写的是「下载目录本来就是库根之一」，那句是错的**——那时入库只在「下载目录位于某个已登记的库根之下」时才发生，而手机上这个私有目录没有任何库根管着，所以在线曲源下载的歌进不了曲库（只有下载页「导出到系统音乐目录」再重新扫描这一条绕法）。修完之后核心和 Dart 的用例都过了，**真机上还没验**（handoff.md 待验收）。

### 18.9 下载：libcurl + Mbed TLS，系统 CA，仅 Wi-Fi（M8 落地）

- **TLS 后端**：NDK 里没有 App 能链的 TLS 库（系统 BoringSSL 不对 App 公开），于是 vendor **Mbed TLS 3.6 LTS**（`core/third_party/mbedtls/`，只留 `include/` 和 `library/`，版本见 `MBEDTLS_VERSION.txt`）。`core/CMakeLists.txt` 的 `elseif(ANDROID)` 分支自己 `add_library(yx_mbedtls STATIC library/*.c)`，不走它上游那套 CMake（要 framework 子模块和 Python）；用户配置 `yx_mbedtls_config.h` 只开线程支持（`MBEDTLS_THREADING_C` + `PTHREAD`），以 PUBLIC 宏 `MBEDTLS_USER_CONFIG_FILE` 让 curl 看到同一份结构体布局。curl 侧 `CURL_USE_MBEDTLS=ON`，`MBEDTLS_INCLUDE_DIR` / `MBEDTLS_LIBRARY` / `MBEDX509_LIBRARY` / `MBEDCRYPTO_LIBRARY` 预填（库名直接写 target 名 `yx_mbedtls`），`HAVE_MBEDTLS_DES_CRYPT_ECB=0`（它的 try_compile 拿不到项目内 target；我们也不要 NTLM）。
- **坑**：**不要**设 `CURL_CA_BUNDLE` / `CURL_CA_PATH`（哪怕设成 `none`）——在我们给 curl 打开的 CMP0126 NEW 下，普通变量会挺过 curl 的 `unset(CACHE)`，`none` 被当成文件名编进去，运行时报「mbedTLS: error reading CA cert file none」。交叉编译时 curl 本来就不探测，留空即可。
- **证书**：运行时在 `core/src/download/http_client.cpp` 里按 `CURLOPT_CAPATH` 指到系统 CA 目录：优先 `/apex/com.android.conscrypt/cacerts`（14+ 可经 Mainline 更新），没有再 `/system/etc/security/cacerts`；结果缓存一次。证书校验（`VERIFYPEER` / `VERIFYHOST`）保持 curl 默认的开启，从不关闭。用户自装的 CA（`/data/misc/user/0/cacerts-added`）不信任——和 Android 7+ 对普通 App 的默认策略一致。
- **验证**：模拟器上经核心下了一首 Jamendo 曲目（8.9 MB / 7.6 s），Dart 侧的 Jamendo API 本来就走 Dart HTTP（系统证书），不经核心。
- **仅 Wi-Fi 下载**：config `download.wifiOnly`（缺省 `true`，§8.2），设置页只在手机上出「下载 → 仅在 Wi-Fi 下下载」开关。发现页点下载时若开着且 `StorageBridge.isMeteredNetwork`（`ConnectivityManager.isActiveNetworkMetered`）为真：不入队，SnackBar「正在用移动数据，已设为仅 Wi-Fi 下载」+ 动作「仍要下载」（只放行这一次，不改设置）。原生没接 / 出错一律当不计费（不挡下载）；桌面恒为不计费。判的是「计费」而不是「是不是 Wi-Fi」：手机热点通常也被系统标成计费，正好一起拦。**已在队列里的任务不受影响**——只在入队时把关，切到移动数据后正在下的不会被暂停（P2 再说）。

### 18.10 release 签名与 CI 出包（M8 落地）

- **签名**（`build.gradle.kts`）：密钥不入库，两条来路先到先用——`app/android/key.properties`（`storeFile` 相对 `app/android/`、`storePassword`、`keyAlias`、`keyPassword`；`.gitignore` 已挡 `key.properties` / `*.jks` / `*.keystore`），或环境变量 `YINXIA_KEYSTORE` / `YINXIA_KEYSTORE_PASSWORD` / `YINXIA_KEY_ALIAS` / `YINXIA_KEY_PASSWORD`。都没有就退回 debug 签名：照样出包能装，只是不能覆盖装正式签名的版本。读 `key.properties` 的代码放在脚本顶层——写在 `android {}` 里 `java.util` 会被解析成 java 扩展而编不过。
- **生成正式 keystore**（一次性，**丢了就再也发不了能覆盖安装的更新**，自己备份好）：`keytool -genkeypair -keystore yinxia-release.jks -alias yinxia -keyalg RSA -keysize 4096 -validity 36500`。
- **CI**（`.github/workflows/android.yml`，ubuntu-24.04）：JDK 21（17 上 release lint 会 NoSuchMethodError `List.removeLast`，首跑踩的）→ sdkmanager 装 `cmake;3.31.6` 和 NDK → Flutter 3.50.1 → `flutter build apk --release --split-per-abi` → 检查三个 APK 都带 `lib/<abi>/libyinxia_core.so`，且 arm64 的核心库里有 `mbedTLS` 字样（curl 真接上了 TLS）→ 改名 `yinxia-<版本>-android-<abi>.apk` 上传 Artifacts；推 `v*` 标签时一并挂到 GitHub Release（和 Windows 的同一个 Release）。签名 secrets：`YINXIA_KEYSTORE_BASE64`（`base64 -w0 yinxia-release.jks`）+ 上面三个密码/别名；没配（fork / PR）就是 debug 签名。Dart / C++ 用例只在 Windows workflow 里跑，这里只管能编、能出包。

### 18.11 进度与待验收（2026-11-30）

已在模拟器（API 37，x86_64）上验过：首个 APK 启动、选目录扫描播放、竖屏布局、后台播放 / 通知卡片 / 返回键退后台、日志分享、HTTPS 下载、仅 Wi-Fi 开关。**留给真机验收**（作者手上的手机）：

1. 选「内部存储/Music」和 SD 卡目录各一次，扫描出歌、能播、封面正常。
2. 锁屏后连续播放 30 分钟不被杀；锁屏卡片和通知的 上一首/播放/下一首/拖进度都生效。
3. 有线耳机线控、蓝牙耳机按键；拔耳机暂停；来电暂停、挂断后自动续播（来电是临时失焦 LOSS_TRANSIENT）；另一个音乐 App 开播则暂停且不再自动续播（永久失焦 LOSS）；导航播报时系统自己压低音量。
4. 关 Wi-Fi 用移动数据点下载：被拦、「仍要下载」能下；开 Wi-Fi 直接下；下完出现在曲库。（最后这一小句在 2026-12-08 之前不会通过，原因和修法见 §18.8；修完之后还没在真机上验过。顺带看一眼：设置页「音乐目录」里多出一行标着「下载目录」的，这一行没有删除按钮。）
5. 返回键退后台不停播；从最近任务划掉后播放停止、通知消失。
6. 设置 → 导出日志，分享到微信/邮件能收到文件。
7. 「发现」页点一条结果行尾的「查看来源」（2026-12-08 修，design.md §6.4 落地注「查看来源」）：系统浏览器打开这首歌的 Jamendo 页面（Internet Archive 的结果是 archive.org 的条目页）。修复前这个按钮在 Android 上点了没有任何反应。没装浏览器的设备上应该看到「没能打开浏览器，请手动打开：…」，而不是没反应。

已知不做（M8 范围外）：U 盘 / 云盘目录；下载中途切到移动数据不暂停；Android 端转码（FR-3.11 本来就只在 PC）；iOS。

### 18.12 导出下载到公共 Music（FR-3.8，2026-11-30）

下载目录是 App 私有的（§18.8），别的播放器、文件管理器、USB 连电脑都看不见。下载页专辑组头的「导出到系统音乐目录」把已下好的文件**复制**一份到公共 `Music/Yinxia/<艺术家>/<专辑>/`（Dart 侧规则同桌面，见 §7.2 下载页落地注）。

- **通道**（`yinxia/storage`，`StorageBridge.kt`）：`requestExportPermission → Boolean`（10+ 恒 true；9 及以下申请 `WRITE_EXTERNAL_STORAGE`，拒绝则 SnackBar 提示去系统设置）；`exportToMusic(source, relativeDir, fileName) → Boolean`（false = 已存在没拷；失败报 `export_failed`；参数里 `relativeDir` 含 `..` 或 `fileName` 含 `/` 报 `bad_args`）。拷贝在后台线程，结果 post 回主线程。
- **10+（MediaStore）**：先按 `RELATIVE_PATH` + `DISPLAY_NAME` 查，同大小 → 跳过；否则 `insert`（`IS_PENDING=1`，MIME 按扩展名）→ 写流 → `IS_PENDING=0`，中途失败删掉那一行。同名不同大小**不覆盖**，交给 MediaStore 自动改名成 `x (1).flac`——那可能是用户自己放的文件，或 App 重装后看不见的旧条目。
- **9 及以下（路径）**：`getExternalStoragePublicDirectory(MUSIC)/Yinxia/...`，同大小跳过，否则 `.part` + 改名，再 `MediaScannerConnection.scanFile` 让系统媒体库收录。
- **sidecar 不跟**：MediaStore 的音频集合不收 `.json`；CC 许可信息标签里本来就写了（§6.5）。
- **待真机验收**：导出后系统「文件」和别的播放器里能看到；重复导出不出 `(1)` 副本。
- **唱盘页下载的文件**（2026-12-04，§7.2 下载页落地注）：走的是同一条通道——下载页「已保存的曲目」一节的导出、唱盘页下载成功提示里的「导出」动作，都把 `<下载目录>/…` 下的原文件经 `exportToMusic` 复制进 `Music/Yinxia/<艺术家>/<专辑>/`。原文件留在私有目录（离线缓存语义不变，§18.9）。同样待真机验：提示里的「导出」可用、文件在系统「文件」里看得到、重复导出不堆副本。

---

## 19. 多源音乐库与无服务器同步（P1，2026-12-02 定设计；**阶段 1–6 代码已落地，阶段 4 / 5 待真机验收**，进度见 §19.16）

> **本节是这块工作的权威设计**，写给接手实现的模型 / 开发者：照着它分阶段做（§19.16），每做完一阶段在对应小节末尾补「落地注」。需求侧见 requirements.md D9–D12、4.7、4.8、第 8 章。
>
> 与旧设计的关系：§6.7 的合并逻辑（`sync::applyChanges`、挂起队列、三级身份、change_log）**全部复用**；§6.7 的星型 HTTP 传输、§6.8 / §17 的 `yinxiad`、§6.7 补遗里的 L2「随身携带从服务器拉」**降为可选的高级模式**（§19.15），代码不删。

### 19.1 总览

**两个功能，共用一层「存储源」：**

| 功能 | 一句话 | 主要在哪 |
|---|---|---|
| 多源音乐库 | 本地文件夹、WebDAV（NAS / 坚果云）、Google Drive、百度网盘都能当「库根」：扫描入库、边下边播、离线缓存；同一首歌在多个源里合并显示 | Dart（存储访问、授权、代理、缓存）+ 核心（标签解析、入库、去重查询） |
| 无服务器同步 | 收藏 / 歌单 / 历史 / 进度 / 远程源清单，经各存储里的加密「投递箱」交换；每台设备只写自己的目录、读别人的目录，合并在本机做 | 核心（打包、加密、合并、游标）+ Dart（读写文件、调度） |

```mermaid
flowchart TB
  subgraph UI["Flutter UI"]
    SRCUI["设置 > 音乐源"]
    SYNCUI["设置 > 同步"]
    LIBUI["曲库 / 歌单 / 播放"]
  end
  subgraph DART["Dart 服务层 (app/lib/features/sources, features/sync)"]
    ACC["AccountRepository + CredentialStore"]
    SP["StorageProvider 接口<br/>WebDav / GDrive / Baidu"]
    RS["RemoteScanner"]
    PROXY["MediaProxy (127.0.0.1)"]
    CACHE["OfflineCache"]
    MB["MailboxEngine"]
  end
  subgraph CORE["C++ 核心"]
    SCANR["library.scan.remote.* (SparseStream + TagLib)"]
    DB[("SQLite: roots / tracks / accounts / track_cache / sync_peers")]
    MBX["sync.mailbox.* (打包/加密/合并)"]
  end
  SRCUI --> ACC
  LIBUI --> PROXY & CACHE
  SYNCUI --> MB
  RS --> SP & SCANR
  PROXY --> SP
  CACHE --> SP
  MB --> SP & MBX
  ACC --> SP
  SCANR --> DB
  MBX --> DB
```

**名词**

| 词 | 含义 |
|---|---|
| 账号（account） | 一个已授权的存储：一台 WebDAV 服务器 + 用户名、一个 Google 账号、一个百度账号。表 `accounts`，只在本机 |
| 存储源适配器（StorageProvider） | Dart 里每种存储一个类，把差异藏在 `list / stat / readRange / openRead / write / delete` 后面 |
| 库根（root） | 原来的「音乐根目录」，现在多了类型：`local` / `webdav` / `gdrive` / `baidu`。远程根 = 某账号里的某个文件夹 |
| 同步位置 | 勾了「用作同步位置」的账号；里面有投递箱目录 |
| 投递箱 | `.yinxia-sync/v1/...`，每台设备一个子目录，放加密的分段 / 快照文件 |
| 对端（peer） | 投递箱里出现过的其他设备 |
| 曲目组（group） | 跨源的「同一首歌」，`tracks.group_key` 相同的行 |

### 19.2 决策与缺省值（实现时不用再问）

| # | 问题 | 定了 / 缺省 |
|---|---|---|
| 1 | NAS 用什么协议 | **WebDAV**（DSM 自带「WebDAV Server」套件，HTTPS 5006）。SMB 只在 Windows 上作为 `\\nas\share\...` **本地根**用（现有扫描器已支持 UNC，走 `util/paths`）；Android 不做 SMB |
| 2 | 坚果云 | 作为 WebDAV 预设（地址 `https://dav.jianguoyun.com/dav/`，应用密码），不单独写适配器 |
| 3 | 远程标签怎么读 | 只取文件头 512 KB + 尾 64 KB，核心用「稀疏流」喂 TagLib；缺的区间核心报回来，Dart 补取，最多 3 轮、单文件累计 ≤ 8 MB，超了按文件名兜底入库（§19.7） |
| 4 | 远程文件怎么播 | App 内的**本机媒体代理**（`127.0.0.1` 随机端口 + 每次启动随机路径前缀），libmpv 播 `http://127.0.0.1:<port>/<secret>/t/<trackId>`；代理按 Range 去存储取数据、自动刷新令牌 |
| 5 | 不播的时候要不要后台预取 | 不做（v1）。只有显式缓存 / 随身携带才下载整首 |
| 6 | 同一首歌多源 | 缺省合并显示（`sources.mergeDuplicates=true`）；选播顺序：已缓存 > 根优先级（缺省 local 10 / webdav 20 / gdrive 30 / baidu 40，可拖拽调） > 码率高 |
| 7 | 离线缓存上限 | 桌面 8 GB、Android 2 GB（`cache.maxBytes`）；LRU 淘汰未钉住的；随身携带的歌单 = 钉住 |
| 8 | 播放时顺手缓存 | 缺省开（`cache.autoCacheOnPlay=true`），可在设置关闭 |
| 9 | 同步写到哪 | 所有 `use_for_sync=1` 且已授权的账号；本地根不参与 |
| 10 | 同步数据加密 | AES-256-GCM；密钥 = PBKDF2-HMAC-SHA256(口令, 随机盐, 600 000 次)；用 vendored Mbed TLS（改成所有平台都编，§19.10.4） |
| 11 | 时钟 | 不换成 HLC 编码；`updated_at` 仍是毫秒，但本机写入时取 `max(系统时间, 见过的最大时间 + 1)`（§19.10.9） |
| 12 | 自动同步频率 | 启动后 5 秒一轮、回到前台一轮、本机资料改动后 10 秒（防抖）一轮、此外每 `sync.autoSyncMinutes`（网盘模式缺省 **5**，夹 2–1440） |
| 13 | 每个分段多大 | ≤ 500 条变更 |
| 14 | 何时合快照 | 自己的分段 > 64 个或合计 > 2 MB；快照里历史只留最近 5000 条、删除记录只留 180 天内的 |
| 15 | 何时删自己的旧分段 | 已被快照覆盖，且（所有 30 天内出现过的对端都读过它 **或** 它已超过 30 天） |
| 16 | 别的设备的目录 | 永不自动删；设置页「隐藏设备」只是不在列表里显示 |
| 17 | 同步歌单 → 仅本机 | 发 `detach`，各设备保留副本并改成仅本机（用户选定） |
| 18 | 仅本机 → 同步 | 换新 UUID 整份发布（§19.11） |
| 19 | 收藏能否仅本机 | 不能（用户未要求；保持全局） |
| 20 | 播放历史 | 缺省同步；`sync.shareHistory=false` 时历史与进度都不发布 |
| 21 | 远程根删除同步到别的设备 | 别的设备上：若那个根还没绑定账号（`needs_auth`）就删掉；已绑定、扫过的保留，标「其他设备已移除」 |
| 22 | 远程曲目改标签 / 转码 / 存歌词到歌曲旁 | 改标签：不支持（按钮隐藏）；转码：只对已缓存的；歌词：读同目录 `.lrc`（只读），「保存到歌曲旁边」对远程曲目隐藏 |
| 23 | 代理 | `network.proxy.mode`：`system`（缺省；Windows 读注册表里的系统代理，Android / iOS 读不到系统代理、等于直连）/ `manual`（`network.proxy.url`）/ `none`；每个账号 `config.useProxy`（Drive 缺省 true，其余 false）。只支持 HTTP 代理，本机回环地址一律直连。**2026-12-10 落地，取舍和没做的见 §19.5.5、§13.1** |
| 24 | `yinxiad` | 保留为「同步模式：yinxiad 服务器（高级）」，与网盘同步**二选一**（`sync.mode`） |
| 25 | 构建期密钥（OAuth client id / 百度 AppKey） | `--dart-define-from-file=app/dart_defines.local.json`（gitignore），CI 用 secrets；缺了对应适配器在 UI 里显示「此构建未配置」并禁用 |

### 19.3 数据模型（迁移 005、006、007）

迁移文件放 `core/src/db/migrations/`，照 001–004 的方式在 `core/CMakeLists.txt` 里 `file(READ ...)` 进 `migrations_data.h`。**005 在阶段 1 加，006 在阶段 4 加**，不要提前合并。

**005_storage_sources.sql**

```sql
-- design.md §19.3：多源音乐库。accounts 只在本机（凭证不在这里，在系统安全存储）。
CREATE TABLE accounts (
  id           TEXT PRIMARY KEY,               -- UUIDv7
  kind         TEXT NOT NULL,                  -- webdav | gdrive | baidu
  display_name TEXT NOT NULL,
  identity     TEXT NOT NULL,                  -- webdav: 规范化 base URL + '|' + 用户名；gdrive: 邮箱；baidu: uk
  config       TEXT NOT NULL DEFAULT '{}',     -- JSON，非机密：baseUrl / certFingerprint / useProxy / syncHome ...
  use_for_sync INTEGER NOT NULL DEFAULT 1,
  created_at   INTEGER NOT NULL,
  UNIQUE (kind, identity)
);

ALTER TABLE roots ADD COLUMN kind         TEXT NOT NULL DEFAULT 'local';  -- local | webdav | gdrive | baidu
ALTER TABLE roots ADD COLUMN account_id   TEXT REFERENCES accounts(id) ON DELETE SET NULL;
ALTER TABLE roots ADD COLUMN display_name TEXT;
ALTER TABLE roots ADD COLUMN locator      TEXT;          -- 根文件夹在存储里的定位：webdav 路径 / Drive folderId / 百度绝对路径
ALTER TABLE roots ADD COLUMN priority     INTEGER NOT NULL DEFAULT 100;
ALTER TABLE roots ADD COLUMN sync_enabled INTEGER NOT NULL DEFAULT 0;   -- 根「定义」是否同步给其他设备；local 恒 0
ALTER TABLE roots ADD COLUMN state        TEXT NOT NULL DEFAULT 'ready';-- ready | needs_auth | removed_elsewhere
ALTER TABLE roots ADD COLUMN updated_at   INTEGER NOT NULL DEFAULT 0;   -- 根定义的 LWW
ALTER TABLE roots ADD COLUMN device_id    TEXT NOT NULL DEFAULT '';

ALTER TABLE tracks ADD COLUMN locator   TEXT;   -- 存储里的文件定位：Drive fileId / 百度 fs_id；webdav、local 为 NULL（用 path）
ALTER TABLE tracks ADD COLUMN group_key TEXT;   -- §19.9 曲目组；C++ 写，打开库时回填 NULL 的行
CREATE INDEX ix_tracks_group ON tracks(group_key) WHERE deleted_at IS NULL;

CREATE TABLE track_cache (                       -- §19.8.3 离线缓存
  track_id     TEXT PRIMARY KEY REFERENCES tracks(id) ON DELETE CASCADE,
  file         TEXT NOT NULL,                    -- 相对当前会话的离线缓存目录
  size         INTEGER NOT NULL,
  src_mtime    INTEGER NOT NULL,                 -- 缓存时远端的 mtime；≠ tracks.mtime 即作废
  cached_at    INTEGER NOT NULL,
  last_used_at INTEGER NOT NULL,
  pinned       INTEGER NOT NULL DEFAULT 0
);
```

- `roots.path` 仍是 `UNIQUE NOT NULL`：本地根照旧存绝对路径；远程根存**规范 URI**（不含凭证）：`webdav+https://host:5006/home/music`、`gdrive://folder/<folderId>`、`baidu://<uk>/<绝对路径>`。规范化函数在 Dart `features/sources/root_uri.dart` 与核心 `db/root_uri.{h,cpp}` 各一份，用同一组用例（`test/features/sources/root_uri_test.dart` 与 `core/tests/test_root_uri.cpp` 共享一张输入→输出表）。
- `tracks.path` 仍是**相对所属根**、`/` 分隔——远程根也一样，`absoluteTrackPath` 只对 `kind=local` 有意义（§19.13 改造点）。
- `group_key` 回填：`db::backfillGroupKeys(db)` 在 `openDatabase` 迁移之后跑，`WHERE group_key IS NULL` 每批 500 行，幂等。
- `track_cache` 行随曲目级联删，**文件不会跟着删**：Dart `OfflineCache.reconcile()` 启动时扫描当前缓存目录，清理没有索引行的缓存文件。
- `repo_roots.h` 头注里「这张表不写 change_log」**在阶段 4 已改**（迁移 007）：`sync_enabled=1` 的远程根写 `roots` 实体的 change_log（§19.10.7）；本地根永远不写。

**006_mailbox_sync.sql**

```sql
-- design.md §19.10 / §19.11：投递箱同步 + 仅本机。
ALTER TABLE playlists ADD COLUMN local_only INTEGER NOT NULL DEFAULT 0;

CREATE TABLE sync_peers (                        -- 每个对端一行：读到它发布流的哪里
  device_id    TEXT PRIMARY KEY,
  name         TEXT NOT NULL DEFAULT '',
  platform     TEXT NOT NULL DEFAULT '',
  last_seq     INTEGER NOT NULL DEFAULT 0,       -- 已应用的、该设备发布流里的最大 seq
  acked_seq    INTEGER NOT NULL DEFAULT 0,       -- 它读到了本机发布流的哪里（来自它的 cursors.yxs，清理旧分段用）
  last_seen_at INTEGER NOT NULL DEFAULT 0,       -- 它 device 文件里的 lastSeenAt
  hidden       INTEGER NOT NULL DEFAULT 0
);
```

meta 表新键：`sync_library_id`、`sync_clock_floor`、`sync_pub_cursor:<accountId>`（每个同步位置一个发布进度）。旧的 `sync_pull_cursor` / `sync_push_cursor` 只给 yinxiad 模式用，不动。

**落地注（2026-12-04，迁移 006）**

- 文件 `core/src/db/migrations/006_mailbox_sync.sql`；`sync_peers` 比最初的草案多一列 `acked_seq`（§19.2 #15：删自己的旧分段前要知道对端读到了哪里，这个数从对端的 `cursors.yxs` 来）。
- 新旧库混用时注意：0.1.0 及更早的版本打不开 schema 6 的库（它只认到 5）。

**007_roots_rev.sql**

```sql
-- design.md §19.10.7：远程根的定义进 change_log。
ALTER TABLE roots ADD COLUMN rev INTEGER NOT NULL DEFAULT 0;

-- roots 行是物理删除的（path 带 UNIQUE），「这个根已经删了」另外记一笔。
CREATE TABLE sync_root_tombstones (
  root_id     TEXT PRIMARY KEY,
  updated_at  INTEGER NOT NULL,
  device_id   TEXT NOT NULL,
  rev         INTEGER NOT NULL
);
```

**落地注（2026-12-04，迁移 007）**

- 文件 `core/src/db/migrations/007_roots_rev.sql`，`kLatestVersion = 7`。`roots.rev` 的含义是「这个根发布出去过几个版本」：本地根恒为 0；远程根只在真的写了一行 `roots` 变更时 +1（启用 / 停用、同步开关不动它）。
- `sync_root_tombstones` 是根的墓碑：`playlists` / `favorites` 靠行上的 `deleted_at` 挡住更早的改名，`roots` 行却是物理删的（path 带 UNIQUE，留着删掉的行同一个文件夹就挂不回来），所以另记一张。根很少，**不清理**。谁写它：`library.removeRoot` 删一个正在同步的远程根；`applyRoot` 处理 delete（不论本机是删了行还是标 `removed_elsewhere`，以及本机根本没有这个根的时候）。谁读它：`applyRoot` 的 LWW——变更比墓碑旧就 `stale`，一样就 `duplicate`；比墓碑新的 upsert（没见过这次删除的第三台设备改的名）照常落地并删掉墓碑，和歌单 delete 之后再收到改名同一个语义。
- `db::RootRecord` 多了 `rev`、`deviceId` 两个字段（`kRootColumns` 末尾追加，`listRoots` 的 `track_count` 列序相应后移）。

**008_peer_locations.sql**

```sql
-- design.md §19.14「<设备> 只出现在 <位置>」：对端台账记下「本机在哪些同步位置上
-- 见过这台设备」——账号 id 的 JSON 数组，由 Dart 引擎每轮维护（这一轮读得到的位置上
-- 没有它就删掉，读不到的位置上原先记着的留着）。空数组 = 不知道。
-- 某台设备的目录只在某个本机现在读不到的位置上时，设置页据此提示收不到它的更新。
ALTER TABLE sync_peers ADD COLUMN locations TEXT NOT NULL DEFAULT '[]';
```

**落地注（2026-12-09，迁移 008）**

- 文件 `core/src/db/migrations/008_peer_locations.sql`，`kLatestVersion = 8`。这一列只由 Dart 引擎整组改写（`sync.peers.touch` 的 `locations`），核心自己不推它；空的含义是「不知道」，不是「哪儿都没有」。`sync.peers.list` 每项多了 `locations`，`PeerRecord` / `PeerInfo` 相应多一个字段，别处的读写不受影响。它解决什么问题、引擎怎么维护、设置页怎么提示，见 §19.14 落地注「设备只在别的同步位置上时的提示」。
- 新旧库混用时注意：0.3.0 及更早的版本打不开 schema 8 的库（它只认到 7）。

**009_now_playing.sql**（2026-12-11，`kLatestVersion = 9`）不属于这份同步数据：它新建的 `now_playing` 表是跨设备播放接力的「每个设备此刻在播什么」，只随设备卡片走、不进 `change_log` / 分段 / 快照，文件和取舍见 **§21.2**。新旧库混用同理：0.3.0 及更早的版本打不开 schema 9 的库（它只认到 7）。

### 19.4 存储源层（Dart，`app/lib/features/sources/`）

```dart
/// 存储里的一个条目。path 相对该账号的「根」（webdav: baseUrl；gdrive: My Drive / appDataFolder；
/// baidu: 网盘根），'/' 分隔、不以 '/' 结尾。
class RemoteEntry {
  final String path;
  final String name;
  final bool isDir;
  final int size;          // 目录为 0
  final int mtimeSec;      // unix 秒
  final String? locator;   // Drive fileId / 百度 fs_id；webdav 为 null
  final String? etag;
}

class StorageCaps {
  final bool canWrite;          // 百度只在 /apps/<应用名>/ 下可写
  final bool rangeRead;
  final int maxConcurrent;      // 扫描探针并发：webdav 4 / gdrive 4 / baidu 1
  final double requestsPerSec;  // 令牌桶：webdav 8 / gdrive 8 / baidu 2
}

abstract class StorageProvider {
  String get kind;
  StorageCaps get caps;
  Future<void> ensureAuthorized();                       // 刷令牌；失败抛 StorageException(authRequired)
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator});
  Stream<RemoteEntry> walk(String dir, {String? dirLocator});   // 默认实现：BFS 调 list；百度覆盖为 listall
  Future<RemoteEntry?> stat(String path);
  Future<Uint8List> readRange(RemoteEntry f, int offset, int length);
  Future<RemoteBody> openRead(RemoteEntry f, {int? start, int? endInclusive}); // 给代理 / 缓存，流式
  Future<void> writeFile(String path, Uint8List data);   // 原子覆盖写（各适配器自己保证，§19.5）
  Future<void> delete(String path);
  Future<void> mkdirs(String dir);
}

class RemoteBody { final Stream<List<int>> stream; final int? totalLength; final int? contentLength; final String? contentType; }

enum StorageErrorCode { authRequired, notFound, rateLimited, offline, quota, conflict, unsupported, protocol }
class StorageException implements Exception { final StorageErrorCode code; final String message; final Duration? retryAfter; }
```

公共部件（同目录）：

| 文件 | 管什么 |
|---|---|
| `storage_provider.dart` | 上面的接口与类型 |
| `rate_limiter.dart` | 每账号一个令牌桶；`rateLimited` 时按 `retryAfter`（缺省 2^n 秒，最多 5 次）退避 |
| `http_factory.dart` | 造 `HttpClient`：超时（连 10s / 读 30s）、代理（`findProxy` 参数，不传 = 直连；返回 `PROXY [用户名:密码@]主机:端口`，由调用方按 §19.2 #23 / §19.5.5 给）、自签证书指纹固定（把 `features/sync/data/sync_server.dart` 的 `formatFingerprint` + `badCertificateCallback` 逻辑挪到 `core/net/cert_pin.dart` 共用） |
| `credential_store.dart` | `CredentialStore` 接口 + `SecureCredentialStore`（走通道 `yinxia/credentials`，三端的原生实现：Windows 凭据管理器、Android Keystore、iOS 钥匙串——设计初稿里的 `flutter_secure_storage` 没有采用，见 §19.16 的落地注）+ `MemoryCredentialStore`（用例）。id 是账号的 UUID（WebDAV 等的 `{username, password}`、百度的令牌都按账号存）；投递箱同步的密钥是一条固定 id 的凭证（§19.10.3）。**id 必须是 36 位十六进制加连字符**，三端的原生端都按这个形状校验 |
| `account_repository.dart` | `account.*` FFI 的包装 + 按账号造 provider（`providerFor(accountId)`，带缓存）；按「全局网络代理 × 账号的『走代理』开关」给每个连接池指定 `findProxy`（§19.5.5） |
| `root_uri.dart` | 远程根 URI 规范化（§19.3） |
| `provider_health.dart` | 每账号最近一次成功 / 失败时间；失败后 60 秒内选播跳过它（§19.8.2） |

> 新增依赖（版本按 §13.4 原则选当时稳定版）：`flutter_secure_storage`、`url_launcher`（开浏览器授权）、`xml`（WebDAV PROPFIND）。Android 上 Google 授权可选 `google_sign_in`（§19.6）。HTTP 一律 `dart:io` `HttpClient`，和现有代码一致，不引 `http` / `dio`。

### 19.5 各适配器契约

> 各家接口细节按 2026-12 的认知写，**动手前对照官方文档核一遍**（§19.18 列了要核的点）；核出不一致时改代码也改这里。

#### 19.5.1 WebDAV（`webdav_provider.dart`）——NAS、坚果云、Nextcloud

- **配置**：`baseUrl`（如 `https://192.168.1.10:5006/` 或 `https://dav.jianguoyun.com/dav/`）、用户名、密码（进凭证存储）。`identity = 规范化 baseUrl + '|' + 用户名`。
- **鉴权**：Basic（只在 HTTPS 下允许；明文 HTTP 要用户勾「我知道这是明文」才保存）；服务器回 `WWW-Authenticate: Digest` 时走 Digest。
- **自签证书**：首次连接 TOFU 固定 SHA-256 指纹存 `accounts.config.certFingerprint`，之后不一致直接拒绝（复用 `cert_pin.dart`）。
- **list**：`PROPFIND <dir>/`，`Depth: 1`，请求体只要 `resourcetype / getcontentlength / getlastmodified / getetag`；解析 `multistatus`（`xml` 包；注意 href 要 URL 解码、去掉 baseUrl 前缀、跳过自身那条）。**不用 `Depth: infinity`**（DSM / 坚果云常禁）。
- **readRange / openRead**：`GET` + `Range: bytes=a-b`；回 200（不支持 Range）时 readRange 自己丢弃前缀字节，并把 `caps.rangeRead` 记成 false（代理会因此退化为整段转发）。
- **writeFile**（原子）：`PUT <path>.tmp-<8位随机>` → `MOVE` 到目标（`Overwrite: T`）；MOVE 失败则 `DELETE` 临时文件再报错。`mkdirs` 逐级 `MKCOL`（405 = 已存在）。
- **坚果云**：免费版有请求频率与流量限额，`requestsPerSec` 预设 2；只建议用作同步位置，不建议放大量音乐。

#### 19.5.2 Google Drive（`gdrive_provider.dart`）

- **作用域**：`https://www.googleapis.com/auth/drive.readonly`（读用户选的音乐文件夹）+ `https://www.googleapis.com/auth/drive.appdata`（投递箱放应用专用隐藏目录 `appDataFolder`）。
- **路径 → id**：Drive 按 id 寻址、同名可重复。适配器内存里缓存 `path → fileId`（`dirLocator` / `RemoteEntry.locator` 优先用），扫描时由 walk 填充；曲目 id 落 `tracks.locator`，播放不再查路径。
- **list**：`GET /drive/v3/files?q='<folderId>' in parents and trashed=false&fields=nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum)&pageSize=1000`；文件夹 `mimeType = application/vnd.google-apps.folder`；Google 文档类（`application/vnd.google-apps.*`）跳过。
- **openRead**：`GET /drive/v3/files/<id>?alt=media` + `Range`，`Authorization: Bearer`。
- **投递箱**：`spaces=appDataFolder`，父目录 `appDataFolder`；按名字建子文件夹模拟路径。`writeFile` = 先按 (父 id, 名字) 查，有则 `PATCH upload/drive/v3/files/<id>?uploadType=media` 覆盖，无则 `POST ...?uploadType=multipart` 新建；list 时同名多份 → 保留 `modifiedTime` 最新的，其余删掉。
- **落地注（2026-12-04 夜，Drive 当同步位置）**：
  - **路径约定**：音乐文件夹那边照旧是 `<folderId>/<名字>/…`（第一段是文件夹 id，只读）；`appDataFolder/<名字>/…` 表示应用数据目录，按名字一层层找 / 建，可以写。投递箱在 Drive 上的 `syncHome` 因此是 `appDataFolder/yinxia-sync`（`MailboxLayout.googleSyncHome`），引擎、创建 / 加入、向导都不用知道 Drive 的存在。没有哪个文件的 id 叫 `appDataFolder`，两种写法不会撞。
  - **列目录**：`GET files?q=['name = '<名字>' and ]'<父>' in parents and trashed=false&spaces=appDataFolder&fields=…&pageSize=1000`，分页走完；父目录是 `'appDataFolder'` 这个字面量（Google 认的别名）或某一层的文件夹 id。列出来的同名文件只留 `modifiedTime` 最新的一份，其余 `DELETE files/<id>`（删不掉不影响这次结果）。列一个不存在的目录抛 `notFound`（`listMailboxDir` 当空的），`stat` 找不到回 null。
  - **写**：`mkdirs` 逐层 `_ensureFolder`（先 `GET files?q=name = … and '<父>' in parents`，没有就 `POST files`，JSON `{name, mimeType: folder, parents: [父]}`）；`writeFile` = 建好父目录 → 按名字查 → 没有就 `POST /upload/drive/v3/files?uploadType=multipart`（`multipart/related`，第一段 JSON 元数据 `{name, parents}`、第二段 `application/octet-stream` 内容；一次请求，不先建空文件），有就 `PATCH /upload/drive/v3/files/<id>?uploadType=media` 覆盖最新那份，多出来的同名删掉；`delete` = `DELETE files/<id>`（应用数据目录里的文件不走回收站）。上传地址是另一个 base（`/upload/drive/v3`），构造时可注入 `uploadEndpoint` 给用例。
  - **文件夹 id 缓存**：查过 / 建过的每一层按路径记在 `_folders` 里（一轮里同一条路径要写好几次，不用每次逐层问）。用户在 Google Drive 里清过应用数据后缓存的 id 会 404：`_withFolders` 碰到 `notFound` 且缓存非空就清掉重来一遍（只重试一次）。
  - **错误**：401 先换一次令牌；403 看 `error.errors[0].reason`——`storageQuotaExceeded` → `quota`「Google Drive 空间不够」，`*RateLimit*` → `rateLimited`，别的 → `authRequired`「拒绝了请求（没有权限；老账号请到「音乐源」里重新授权一次）」；404 → `notFound`；409 / 412 → `conflict`；429 → `rateLimited`；5xx → `offline`。401 的文案改成「Google Drive 登录已失效，请重新授权」。
  - **能不能写**：`GoogleDriveProvider(token, canWrite: …)`，`caps.canWrite` 跟着它。桌面授权申请的 scope 是 `googleDriveScopes`（`drive.readonly` + `drive.appdata`，`google_auth.dart`），`connectGoogle` 把它连同 refresh token 一起存进凭证（`{'secret','refresh','scopes'}`）；**升级前连的账号凭证里没有 `scopes`**，refresh token 只带当时点头的 `drive.readonly`，`providerFor` 给它的 `canWrite` 是 false，`writeBlocked` 说明「需要重新授权一次才能存同步数据」——引擎那一轮报 `authRequired`（这句话），向导里灰着并显示它；到「音乐源」点「重新授权」即可（桌面那条路每次都 `prompt=consent`）。Android 那边 `GoogleAuthBridge.kt` 的 `AuthorizationRequest` 同时申请这两个 scope，Google Play 服务自己处理增量授权，所以没有这个标记。音乐文件夹那一侧的写操作一律 `unsupported`（不发请求）。
  - **默认值**：连 Google Drive 时 `useForSync` 和 WebDAV 一样缺省 true（原来固定 false）；音乐源页 ⋯ 里的「用作同步位置」对所有账号都能点。
  - **没验证的**：没对真的 Google Drive 跑过（用例是回环假服务 `test/features/sources/fake_drive_server.dart`）；Google Play 服务对增量 scope 的实际表现；`drive.appdata` 的 7 天 refresh token 问题（§19.18 表第 1 行）不因加 scope 而变化。
  - **用例**：`gdrive_provider_test.dart`（应用数据目录的建目录 / multipart 新建 / 覆盖 / 列目录去重 / stat / 删除、只读那一侧、老凭证的 `writeBlocked`、403 配额、桌面授权申请两个 scope）、`account_repository_google_play_test.dart`（凭证里有无 `scopes` → `canWrite`）、`mailbox_engine_test.dart`（引擎对着真的 `GoogleDriveProvider` + 假 Drive 跑两台设备）。
- **国内**：走代理（`useProxy` 缺省 true）。代理怎么设、怎么判、哪些连接经过代理，见 **§19.5.5**（2026-12-10 落地）。

#### 19.5.3 百度网盘（`baidu_provider.dart`）

- **开发者**：百度网盘开放平台（pan.baidu.com/union）建应用，拿 AppKey / SecretKey / 应用名；个人开发者需实名。写入路径限制在 `/apps/<应用名>/`。
- **list**：`GET https://pan.baidu.com/rest/2.0/xpan/file?method=list&dir=<dir>&access_token=...`；**walk 覆盖为** `xpan/multimedia?method=listall&path=<dir>&recursion=1&start=&limit=1000`（分页；有频控，`requestsPerSec=2`）。
- **openRead**：先 `xpan/multimedia?method=filemetas&fsids=[<fs_id>]&dlink=1` 拿 `dlink`（有效期约 8 小时，按 fs_id 缓存 7 小时），再 `GET <dlink>&access_token=...`，**请求头必须 `User-Agent: pan.baidu.com`**，跟随 302，支持 Range。非会员下载限速严重 → UI 在百度源的曲目上提示「播放可能卡顿，建议先缓存」。
- **writeFile**（≤ 4 MB 的小文件，投递箱足够）：`precreate`（`autoinit=1`、`block_list=[md5]`、`rtype=3` 覆盖）→ `superfile2 upload`（单分片）→ `create`。`create` 成功即原子可见。
- **delete**：`xpan/file?method=filemanager&opera=delete`。

**落地注（2026-12-04，代码 + 用例完成；没有应用凭证，没对真的百度网盘发过一个请求——见末尾「没验证的」）**

- **文件**：适配器 `features/sources/baidu_provider.dart`、设备码授权 `baidu_auth.dart`、构建期应用配置 `build_secrets.dart`（`BaiduApp{appKey, secretKey, appName}`，`BaiduApp.environment` 读 `YINXIA_BAIDU_APP_KEY / YINXIA_BAIDU_SECRET_KEY / YINXIA_BAIDU_APP_NAME`，三项缺一为 null）。核心 `core/src/ffi/handlers_sources.cpp`：`account.upsert` 认 `kind=baidu`（身份 = uk，`config` 只留 `appName`），`library.addRoot` 校验根 URI 必须等于 `baidu://<uk>/<编码后的 locator>`，百度根缺省优先级 40。UI 在 `ui/settings/sources_page.dart`（§19.16「阶段 5」）。
- **账号 / 根路径**：账号 `kind=baidu`、`identity=<uk 数字>`、`config={appName}`。根 URI `baidu://<uk>/<相对应用目录的子路径>`（Dart `root_uri.dart` 的 `baiduRootUri`，子路径按段百分号编码；账号根 `baidu://<uk>` 没有尾斜杠），`locator` 是未编码的相对子路径（`''` = 整个应用目录 `/apps/<应用名>`）。开放平台只能看 `/apps/<应用名>/` 这一层，所以账号根就是它，没有「往上」可浏览。同步数据放 `yinxia-sync/`（`MailboxLayout.syncHome` 对 baidu 固定回它，不吃 config）。
- **授权（设备码）**：`AccountRepository.connectBaidu({onCode, openBrowser, cancelled, reconnect})`：`device/code` → `onCode(code)` 给界面显示 `user_code` → `openBrowser(verificationUri)` → `waitForApproval` 按 `interval` 轮询 `token`（`slow_down` 时间隔 +5 s；`expired_token` / 超时 / `authorization_declined` / `invalid_client` 各报各的）→ 用拿到的 access_token 调 `xpan/nas?method=uinfo` 认账号（uk、网盘名）→ `account.upsert` → 凭证落盘 → 建好缓存的 `BaiduProvider`，顺手 `mkdirs('')` 把应用目录建出来（失败不算授权失败）。`reconnect` 的 uk 和原账号不同时报「请用原来的百度网盘账号授权」。开放平台的接口一律要 `User-Agent: pan.baidu.com`。授权页地址只信 `https://openapi.baidu.com`（接口回的 `verification_url` 不在这个域上就用文档里的 `/device`）。**二维码（`qrcode_url`）没渲染**，用户看用户码手输。
- **凭证**：`(username: 'baidu', password: JSON{access, refresh, expiresAt(毫秒)})`，AppKey / SecretKey 不在里面（来自构建期）。`providerFor` 对 baidu 账号：配置缺了或凭证解不出令牌 → authRequired「百度网盘需要重新授权」。
- **令牌续期**：缓存的 access_token 用到过期前 1 小时；之后用 refresh_token 换新的，同一时刻只发一次；**开放平台的 refresh_token 只能用一次，换到新的先 `_saveBaidu` 落盘再返回**（进程在两步之间死掉的话下次只能重新授权，不会丢令牌）。续期失败 → authRequired「百度网盘授权已失效，请重新授权（error）」，不拿旧的再试。接口回 errno -6 / 20016 / 20017 / 31045 时 provider 用 `forceRefresh` 重试一次。
- **接口实现（和上面设计初稿的差别）**：
  - `walk` = `xpan/multimedia?method=listall&path&recursion=1&start=<游标>&limit=1000`：响应里的 `cursor` 是不透明游标（下一次 `start` 原样带上），`has_more` 为真才翻下一页，页间隔 `listAllGap`（2 s）；游标和上一页相同按协议错误处理（免得死循环）。`list` = `xpan/file?method=list&dir&start&limit`，按 `start` 翻页。
  - `stat` = `xpan/file?method=meta&path`（空路径回一个合成的应用根目录）；`openRead` 先 `xpan/multimedia?method=filemetas&fsids=[<fs_id>]&dlink=1` 取 `dlink`（按 fs_id 缓存），再 `GET <dlink>&access_token=`（UA、跟 302、Range）。dlink 约 8 小时有效：下载回 errno 31360 就重取一次 dlink 再试，回 -6 就强刷令牌一次；下载拿到 JSON 错误体（HTTP 200 里带 errno）也按这个处理。区间请求必须收到 206 且 `Content-Range` 的首尾和总长都对，否则按协议错误。
  - **上传没用 precreate / superfile2 三步**，用的是 `GET d.pcs.baidu.com/rest/2.0/pcs/file?method=locateupload&appid=250528&method=locateupload…` 先问上传域名（`servers` / `bak_servers`，取 https 的那个），再向它 `POST /rest/2.0/pcs/file?method=upload&path&ondup=overwrite&uploadid=<随机>` 发 multipart（字段 `file`，单步 ≤ 2 GB，投递箱文件远小于此）。`uploadid` 是本地随机生成的；**真接口对单步上传要不要带 `uploadid` 没核实**（带了没坏处，是文档里的可选参数）。
  - `mkdirs` 逐段 `POST xpan/file?method=create`（表单 `path&isdir=1&rtype=0`），已存在（-8）当成功并留在缓存里；`delete` = `POST xpan/file?method=filemanager&opera=delete`（`async=0&filelist=[…]`），看 `info[].errno`。
  - errno 归类：-6 / 20016 / 20017 / 31045 → authRequired（重试一次）；-3 / -9 / 31066 → notFound；-8 / 31061 → conflict；-10 → quota；31034 / 20012 → rateLimited（10 s）；111 → rateLimited（5 s）；6 → rateLimited（10 分钟）；20013 / 20020 / 31024 / 42213 → unsupported；其余 → protocol「百度网盘请求失败（errno N）」。限流：`StorageRateLimiter(2)`、`maxConcurrent 1`、`requestsPerSec 2`。
- **构建期配置怎么进来**：`app/dart_defines.local.json`（已 gitignore，仓库里 `dart_defines.example.json` 是值留空的模板）→ `tools/build-windows.ps1` / `tools/build-android.ps1` 在本机有这个文件时加 `--dart-define-from-file`；CI 的 `windows.yml` / `android.yml` 配了 secrets `YINXIA_BAIDU_APP_KEY / YINXIA_BAIDU_SECRET_KEY / YINXIA_BAIDU_APP_NAME` 才生成这个文件。没带的构建里 `baiduSupportedProvider` 为 false：按钮「连接百度网盘」禁用，下面显示「此构建未配置」。
- **打开已知页面**：`DesktopHost.openUrl(Uri)`（通道 `yinxia/desktop` 的 `openUrl {url}`，Windows `desktop_host.cpp` 和 Android `MediaBridge.kt` 都实现）只放行四个前缀——Google 的授权页、`https://openapi.baidu.com/device`，以及 2026-12-08 起为发现页「查看来源」加的 `https://www.jamendo.com/` 和 `https://archive.org/`（§6.4 落地注）——别的地址 `invalid_url`，没有浏览器能接收时回 false（调用方提示手动打开的地址）。`openGoogleAuthorization` 保留，和它共用同一张白名单。**两份白名单必须保持一致**：Windows 在 `kAllowedUrls`，Android 在 `ALLOWED_URL_PREFIXES`。
- **用例**：`app/test/features/sources/baidu_provider_test.dart`（11 条，回环假服务 `fake_pan_server.dart`：游标翻页、list 翻页、stat、dlink + Range、302、令牌失效重试、建目录已存在、locateupload + multipart 上传、删除、JSON 错误体只刷一次、errno 归类）、`baidu_auth_test.dart`（4 条）、`account_repository_baidu_test.dart`（8 条仓库 + 2 条 `baiduRootUri`，真核心 + 假授权服务 `fake_baidu_oauth.dart`）、`test/ui/sources_page_test.dart`（未配置禁用；对话框显示用户码 → 原生打开授权页 → 账号进列表）、核心 `test_ffi_accounts.cpp`（百度账号 / 根校验 2 条）。widget 用例里要让回环服务真的收发：假服务要在 `tester.runAsync` 里起、对话框那一帧也要在 `runAsync` 里 pump（§15.7）。
- **刻意没做 / 默认值**：不渲染二维码；移除账号不调开放平台的撤销接口（只删本地凭证，和 WebDAV 一致）；`listall` 的页大小固定 1000；非会员限速只在扫描完成的提示里说一句（「直接播放可能卡顿，建议先缓存到本机」），曲目行不另加标记；不处理共享网盘。
- **没验证的（都要有应用凭证 + 真账号）**：设备码授权在真浏览器里走通；`listall` / `filemetas` / dlink 的真实行为和频控数值；**上传权限**——开放平台的上传接口要应用有对应权限（没开通时 `locateupload` / `upload` 回 31024 / 42213，会被归到 unsupported），所以「当同步位置」要等应用开通上传权限后才能用；应用目录是否真的要显式创建；非会员限速到底多慢。用户要做：在 pan.baidu.com/union 建应用（需实名认证），把 AppKey / SecretKey / 应用名填进 `app/dart_defines.local.json`，重新打包后按 handoff.md「待人工验收」验。

#### 19.5.4 本地（不走 StorageProvider）

`kind=local` 的根继续用核心现有扫描器（`library.scan.start`）与文件路径播放，**这条路径一行不改**。Windows 上 `\\nas\music` 这类 UNC 路径就是本地根。

#### 19.5.5 网络代理（FR-7.7）

**落地注（2026-12-10，代码 + 用例完成；没对真的代理软件和真的 Google Drive 跑过——见末尾「没验证的」）**

- **两层开关，都为真才经过代理**：
  - 全局的「网络代理」三选一，存 config.json 的 `network.proxy.mode`（`system` 跟随系统 / `manual` 手动填写 / `none` 不使用）和 `network.proxy.url`（`AppConfig.proxySettings`）。没存过 = 跟随系统，存了不认识的值也按跟随系统算。换回「跟随系统」/「不使用」时地址留在盘上，下次选回「手动填写」不用重填。地址里可能有密码，所以不跟着日志走（`ProxySettings.toString()` 只带模式）。
  - 每个账号一个「走代理」开关，存 accounts 表的 `config.useProxy`：Google Drive 缺省 true，WebDAV / 百度网盘缺省 false。升级前存的账号没有这个键——Dart 的 `StorageAccount.useProxy` 和核心的 `account.upsert` 都按这个缺省补，老账号不用重新连接。
- **文件**：
  - `core/net/proxy.dart`：纯逻辑，不碰网络和注册表（任何平台的用例都能跑）。`ProxySettings` / `ProxyMode`、`parseProxyAddress`、`SystemProxy`（系统代理原文怎么读）、`ProxyRules`（`decide` 判定，`findProxy` 交给 `HttpClient`）、`proxyStatusLine`（设置页的状态行）、连不上时的 `offlineHint`。
  - `platform/system_proxy.dart`：读 Windows 的系统代理。`dart:ffi` 直接调 `advapi32.dll` 的 `RegGetValueW`（只读四个值，不值得为它开一条原生通道），读的是 `HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings` 下的 `ProxyEnable` / `ProxyServer` / `ProxyOverride` / `AutoConfigURL`——「设置 → 网络和 Internet → 代理」写的就是这里。**只读不写**。每次建连接都重读（一次几微秒），不缓存：在系统里刚打开代理，音匣下一次连接就认。别的平台没有普通应用能读的系统代理，一律当「系统代理没开」。
  - `features/sources/account_repository.dart`：`AccountRepository.production` 多一个 `proxySettings`（现读配置的闭包；`providers.dart` 和 `main.dart` 各传一份）。它建的连接池一律由 `_httpClientFor(useProxy:)` 指定 `findProxy`——开了「走代理」的账号用 `ProxyRules.findProxy`，其余一律 `DIRECT`。各个 provider / `BaiduAuth` / `GoogleDesktopAuth` 不传 `client` 时缺省直连（以前缺省看环境变量）：走不走代理只在仓库这一处决定。
  - `ui/settings/sources_page.dart`：「网络代理」卡（`_ProxySettings`）和账号 ⋯ 菜单里的开关。
  - 核心 `core/src/ffi/handlers_sources.cpp`：`account.upsert` 对三种账号都认 `config.useProxy`（不是布尔值 → `invalid_arg`），没带就按种类补缺省。
- **怎么判**（`ProxyRules.decide`，每次建连接时现算，所以改了设置不用重启）：
  1. 本机回环地址（`127.0.0.0/8`、`::1`、`localhost`、`*.localhost`）一律直连——代理软件多半连不到这台机器自己的回环地址，回环上的 NAS 端口转发、用例里的假服务也不该被代理；系统代理的例外名单不用列它们。
  2. 「不使用代理」→ 直连。
  3. 「手动填写」：`parseProxyAddress` 认 `127.0.0.1:7890`、`http://127.0.0.1:7890`、`http://用户名:密码@主机:端口`、`[::1]:7890`；**端口必须写**；首尾空白和结尾的 `/` 去掉。没填 → 直连，原因「还没有填写代理地址」；地址不对 → 直连，原因「代理地址没法使用（……）」，括号里就是输入框下面那句。`socks5://` 开头的是「音匣只支持 HTTP 代理，不支持 SOCKS。代理软件一般同时提供 HTTP 代理端口，请填那一个」。
  4. 「跟随系统」：系统代理开着 → 按协议取 `ProxyServer` 里那一条（`http=a:80;https=b:443`；不带协议名的那一条对所有协议生效；没写端口按 80），在例外名单（`ProxyOverride`，支持 `*` / `?` / `<local>`，每条可以带端口和 `协议://` 前缀）里的地址直连。系统代理没开 → 直连，并且 `findProxy` **退回 `http_proxy` / `https_proxy` 环境变量**（和做这个功能之前的行为一样，`HttpClient.findProxyFromEnvironment`）。
  5. 系统代理设了但音匣用不了的，都说明原因并按直连处理：只配了自动配置脚本（`AutoConfigURL`，Dart 的 `HttpClient` 不会执行 PAC；系统代理同时开着的话按开着的那个走）、只配了 SOCKS、没覆盖这个协议、值写坏了。
- **只支持 HTTP 代理**：Dart 的 `HttpClient` 认识的代理指令只有 `PROXY [用户名:密码@]主机:端口` 和 `DIRECT`，没有 SOCKS。https 的请求经 HTTP 代理的 CONNECT 隧道，TLS 仍是端到端的。用户名密码直接写进指令，`Proxy-Authorization` 由 `HttpClient` 自己发——第一个请求就带上，不等代理回 407（Dart SDK `http_impl.dart` 的 `_ProxyConfiguration` 按最后一个 `@`、第一个 `:` 拆）——所以用户名里不能有 `:` 和 `@`，密码里可以有。
- **用户名密码里的特殊字符**（2026-12-10 续，`df2de9b` 之后补的）：地址里的用户名和密码按 URL 的规矩写，`parseProxyAddress` 解码以后再交给代理——密码里的 `@` 写成 `%40`、`%` 本身写成 `%25`，中文可以直接写（`Uri` 原样保存的是 `%E7…`，不解码的话发出去的就是这串）。地址里出现两个 `@` 时单独提示「密码里的 @ 请写成 %40，用户名里不能有 @」（`Uri` 遇到第二个 `@` 整个地址都解析不了，不给这句话的话用户看到的是「看不懂这个地址」）；解不出 UTF-8 的 `%FF` 这类按填错处理。解码以后用户名和密码里不能有空格、密码里不能有分号，都直接说明原因——`HttpClient` 解析指令时会把密码两头的空格去掉（发出去的密码就少了字符），分号被当成两条指令的分隔（指令整个作废，报出来的错里还带着整条指令）。
- **哪些连接经过代理**：Google 登录里换令牌的请求（`GoogleDesktopAuth` 的 `findProxy`；浏览器里打开的授权页走浏览器自己的代理设置，和这里无关）、Google Drive（桌面授权和 Android 的 Google Play 服务两条路都一样），以及开了「走代理」的 WebDAV / 百度网盘账号（含设备码授权、令牌续期、上传下载）。**不经过代理**：在线歌词、发现页的音乐源、yinxiad 同步、核心用 libcurl 的下载、libmpv 的直连播放。账号没开「走代理」时它自己直连，不受全局设置影响。
- **什么时候生效**：对之后新建的连接生效，不用重启。开关账号的「走代理」时仓库丢掉这个账号缓存的连接池（正在进行的请求会断一次，和重新授权一样），同步引擎手里可能还拿着旧的连接池，所以音乐源页顺手重建位置列表相关的几个 provider（`mailboxEngineProvider` / `mailboxPeersProvider` / `syncSchedulerProvider`）。
- **界面**（`sources_page.dart`）：
  - 「设置 → 音乐源」页尾的「网络代理」卡：三个单选（跟随系统 / 手动填写 / 不使用代理，各带一句说明；手机上「跟随系统」的说明写的是「这台设备读不到系统代理，选它等于直连」）；「手动填写」时多一个「代理地址」输入框和「保存」——**先验地址再落盘**，填错的原因显示在框下面，保存成功提示「已保存」。地址框是明文（遮起来没法改，和「连接 WebDAV」的服务器地址一样处理）。卡片下面是状态行（`proxyStatusLine`，拿 Google 的地址按现在的设置判一次），再一句说明只对哪些连接生效。
  - 账号行的 ⋯ 菜单多一项：现在在走的给「不经代理（直连）」，没在走的给「走代理」；点下去落库并提示「「NAS」的连接将经过网络代理」/「……不再经过网络代理」。
  - 连不上 Google 的提示（`_describe` → `AccountRepository.googleOfflineHint`）后面接一句代理方面的说明：账号没开「走代理」→ 说怎么打开；已经经过代理还连不上 →「请确认代理软件在运行、当前节点可用」；开了但没有可用的代理 → 按模式给改法（打开代理软件的「系统代理」开关 / 检查「手动填写」的地址和端口 / 别选「不使用代理」）。
- **核心**：`account.upsert` 是整行覆盖，没带 `useProxy` 就按缺省补回——所以 Dart 每次改账号的别的字段时都要把它原样再发一遍（`setUseForSync` / `setUseProxy` 都带着原来的 `config`；重新授权时沿用原账号的值）。
- **顺手修的两个问题**（都是做这个功能时查出来的）：① 重新授权会把「走代理」重置成缺省（`connectGoogleOnDevice` 原来固定写 true）——现在沿用原账号的值；② 地址输入框的控制器原来是懒初始化的 `late final`，卡片没进过「手动填写」就被销毁时，`dispose` 里那次初始化会在 widget 已经销毁之后才碰 `ref`、直接抛——改成在 `initState` 里建。
- **用例**：
  - `test/core/net/proxy_test.dart`（18 条）：解析各种写法和填错时的说明（含用户名密码的 `% 编码`：`%40` 解码成 `@`、中文、写坏的编码、空格和分号不给用）、`toString` 不带地址；`decide` 的每条分支（回环直连、不使用、手动填写、跟随系统的开 / 关、按协议取、例外名单、PAC / 只配 SOCKS / 写坏了）；`offlineHint` 的几种说法；`proxyStatusLine`。
  - `test/platform/system_proxy_test.dart`（3 条）：读注册表不抛异常、值是原样的整数 / 字符串；Windows 上和 `reg query` 的结果一致；四个值变成规则（关着的地址不外传）。
  - `test/features/sources/account_repository_proxy_test.dart`（9 条）：回环 `HttpServer` 当假代理，记下每个收到的请求——开了「走代理」的账号，Google 登录 / Drive / WebDAV 的请求真的到了代理手里；关掉之后不再经过、连接池换掉；全局设成「不使用代理」时也直连；重新授权、「用作同步位置」都不冲掉这个开关；升级前没有这个键的账号按缺省算；`GoogleDesktopAuth` 不传 `findProxy` = 直连；带用户名密码的代理：假代理收到的 `Proxy-Authorization` 是「用户名:密码」的 Basic 认证，密码里解码出来的 `@` 没有把指令拆坏。
  - `test/ui/sources_page_test.dart`（2 条）：手动填写时先验地址再保存、状态行跟着设置变；账号 ⋯ 菜单里的开关（Google Drive 给「不经代理」，WebDAV 给「走代理」，点下去落库、菜单文字跟着变）。
  - `test/config/app_config_test.dart`（1 条：缺省跟随系统、落盘读回、不认识的值回跟随系统）。核心 `test_ffi_accounts.cpp`（1 条：三种账号的缺省值、整行覆盖、非布尔值拒绝、别的键照旧不存）。
- **刻意没做**：
  - PAC / WPAD 和 SOCKS：`HttpClient` 用不了，要做得自己处理 CONNECT 之后的字节流或者换网络栈，有需求之前不动。
  - Android / iOS 的系统代理：系统不把它开放给普通应用，手机上要用代理就选「手动填写」。
  - 「测试连接」按钮：代理通不通只有连真正的 Google 才算数，状态行已经写明经过哪个代理或者为什么直连（§13.1）。
  - 只有连 Google 时的提示会说代理。百度网盘的授权对话框、「连接 WebDAV」对话框、同步卡上「位置连不上」、播放出错这几处**不带代理方面的提示**（`offlineHint` 的措辞是按 Google 写的，别的音乐源别拿它拼提示）。
- **没验证的**：没对着真的代理软件和真的 Google Drive / Google 登录跑过（用例里的「代理」是回环上的假代理）；Windows 上「跟随系统」要系统里「使用代理服务器」的开关打开才生效，这台开发机上它是关着的；这张卡和菜单项在真窗口里的样子没看过。验收步骤在 handoff.md「待人工验收」第 42 条。

### 19.6 授权

| 存储 | 桌面（Windows） | iOS | Android |
|---|---|---|---|
| WebDAV | 表单：地址 + 用户名 + 密码；点「测试连接」做一次 `PROPFIND Depth:0` | 同左 | 同左 |
| Google Drive | OAuth「桌面应用」客户端，**回环重定向** `http://127.0.0.1:<随机端口>/` + PKCE(S256)，`url_launcher` 开系统浏览器；拿 refresh token，存凭证 | **和桌面同一条流程、同一份 OAuth JSON**，只是授权页由系统的授权窗口弹出来（`ASWebAuthenticationSession`，通道 `yinxia/web_auth`），不开系统浏览器；凭证存钥匙串。2026-12-09 落地，设计取舍和没核实的地方见 §20.4 阶段 2 落地注「Google 登录」、§20.6 #16 | 注册 Android OAuth 客户端，通过 Google Play 服务的 `AuthorizationClient` 获取 Drive 访问令牌。访问令牌到期时再次请求授权。无 GMS 机型暂不提供 Drive 源，另行验证受支持的授权方式（§19.18）。（2026-12-04 落地，通道契约和注册步骤见 §19.16「阶段 3 Android 授权」；无 GMS 机型不显示入口。） |
| 百度网盘 | **设备码模式**：`GET https://openapi.baidu.com/oauth/2.0/device/code?response_type=device_code&client_id=<AppKey>&scope=basic,netdisk` → 显示 `user_code` 与 `verification_url`（可附二维码）→ 按 `interval` 轮询 `oauth/2.0/token?grant_type=device_token`。（2026-12-04 落地，细节见 §19.5.3 落地注；二维码没做，用户看用户码手输；授权页由原生 `openUrl` 打开。） | 同左（同一条路，没有平台分叉） |

- **令牌刷新**：`ensureAuthorized()` 在过期前 2 分钟刷新；刷新失败（refresh token 失效）→ 账号状态 `needs_auth`，该账号下的根显示「需要重新授权」，不删任何数据。
- **Google 应用状态**：OAuth 同意屏幕若停在「测试」，refresh token **7 天失效**。个人自用的做法是发布到「正式版」不做验证（会有「未经验证的应用」警告页、上限 100 个用户）；`drive.readonly` 属受限作用域，**实现前核实**这样做仍可用（§19.18）。
- **构建期密钥**（§19.2 #25）：`YINXIA_BAIDU_APP_KEY`、`YINXIA_BAIDU_SECRET_KEY`、`YINXIA_BAIDU_APP_NAME`。读取：`const String.fromEnvironment(...)`，集中在 `features/sources/build_secrets.dart`。`app/dart_defines.local.json` 已加进 `.gitignore`，仓库放一份 `dart_defines.example.json`（值留空）；本机的 `tools/build-windows.ps1` / `tools/build-android.ps1` 看到这个文件才传 `--dart-define-from-file`；CI 的 `windows.yml` / `android.yml` 配了同名 secrets 才生成它。没带的构建里百度网盘入口禁用并显示「此构建未配置」。（2026-12-04 落地。）Google 桌面端**不走这一套**——它用用户现选的 OAuth JSON 文件（§19.6 桌面流程），所以 `build_secrets.dart` 里没有 Google 的键；初稿里列的 `YINXIA_GOOGLE_DESKTOP_*` 两个变量没有实现。

### 19.7 远程扫描

**分工**：Dart 负责「列目录、取字节」，核心负责「比对、解析、入库」。核心不碰网络。

```mermaid
sequenceDiagram
  participant D as Dart RemoteScanner
  participant P as StorageProvider
  participant C as 核心 library.scan.remote.*
  D->>C: begin {rootId}
  C-->>D: {sessionId}
  loop walk 每 500 个文件
    D->>P: walk(root)
    D->>C: diff {sessionId, entries}
    C-->>D: {changed:[{path, kind, existingId}]}
  end
  loop 每个 changed（按 caps.maxConcurrent 并发）
    D->>P: readRange 头 512KB / 尾 64KB
    D->>C: parse {sessionId, path, size, mtime, locator, chunks}
    alt 缺区间
      C-->>D: {status:"need", ranges}
      D->>P: readRange(ranges)
      D->>C: parse（带上所有 chunks，第 2/3 轮）
    end
    C-->>D: {status:"ok"|"fallback"}
  end
  D->>C: finish {sessionId, complete}
  C-->>D: 汇总；发 scan.done
```

- **只扫音频扩展名**（与 `scan/walker` 的白名单同一份：核心新增 FFI `library.scan.extensions` 返回列表，Dart 不另写）；同时记下每个目录里 `cover.jpg / folder.jpg / front.jpg / cover.png`（≤ 2 MB），`finish` 前把它们取回交给核心当目录封面（`chunks` 同格式，`library.scan.remote.folderCover {sessionId, dir, file}`）。
- **diff**：核心复用 `scan::diffAgainstIndex`（按 path + size + mtime），会话内累积 `seenPaths`。
- **parse**：
  - chunks = `[{offset, file}]`，`file` 是 Dart 写在 `<dataDir>/cache/probe/<sessionId>/` 下的临时文件（核心用 `util/paths` 打开，路径可能含中文）。
  - 核心新类 `meta/sparse_stream.{h,cpp}`：实现只读 `TagLib::IOStream`；`length()` = 文件真实大小；`readBlock` 命中 chunk 就给数据，没命中**填 0 并记下缺口**；`name()` 返回原文件名（TagLib 靠扩展名选格式）。
  - `tag_reader` / `cover_extractor` 各加一个「从 IOStream 读」的内部入口，现有按路径读的函数改成包一层 `TagLib::FileStream` 调它，行为不变。
  - 解析后若缺口非空且总缺字节 ≤ 8 MB 且轮数 < 3 → 回 `{status:"need", ranges:[[offset,length],...]}`（相邻缺口合并、按 64 KB 对齐）；否则用已得结果入库（标签全空就按文件名兜底，计 `needs_meta`），回 `ok` / `fallback`。
  - 入库复用 `meta::buildTrack` + `db::upsertFromScan`，另写 `tracks.locator`、`group_key`；每 200 条一个事务（与本地扫描一致），`finish` 时把余下的提交。
- **finish**：`complete=true`（walk 完整跑完、没被取消、没有目录读失败）才对 `seenPaths` 之外的行打墓碑（`db::softDeleteMissing`）——**半截扫描绝不删**（与 §6.1 同一原则）。发 `scan.progress` / `scan.done`（带 `rootId`），`main.dart` 现有的 `scan.done → sync.retryPending` 照常生效。
- **何时扫（2026-12-18 落地注：新增远程定时自动增量扫描 + 显式「重新扫描」按钮）**：
  - 添加根后立刻扫一次；
  - 手动触发：音乐源页每个远程文件夹宽屏直接显示带文字的 **「重新扫描」** 按钮（窄屏保留刷新图标，扫描中切为「取消扫描」），区标题栏提供 **「全部重新扫描」**；多端同步页网盘同步卡也提供 **「扫描云端新歌」** 快捷按钮；
  - 定期自动增量扫描（2026-12-18 用户新增需求）：`config.json` 新增 `library.remoteAutoScan`（缺省 `true`）、`library.remoteAutoScanMinutes`（范围 `15..1440`，缺省 `360` 即每 6 小时）与 `library.remoteLastAutoScanAt`。由 `features/sources/remote_scan_scheduler.dart` + 开关文件 `remote_scan_scheduler_provider{,_io,_stub}.dart` 实现、`AppShell` 常驻 watch（无远程就绪目录时不挂定时器）；冷启动延迟 10 秒检查距上次扫描是否满一个周期，未满则顺延到剩余时间，满周期则跑一轮并在运行期间（含缩到托盘）按周期静默增量扫描。与手动扫描共用互斥锁（`runExclusive`），扫完有新增/变更时自动 `syncTriggerProvider.bump()` 通知多端同步，Google Drive 目录在开启省流副本自动同步时顺带触发增量转码。`main.dart` 的 `_scanOnStart` 收窄为只扫本地根目录，不再与调度器重复扫远程源。设置页在 **设置 → 音乐源** 与 **设置 → 同步（网盘模式）** 两处均提供开关与间隔下拉。
- **不算 `content_id`**：远程文件不下载整首，`content_id` 保持 NULL；跨设备身份靠 `root:` 引用（§19.10.7）。

### 19.8 播放、选源与离线缓存

#### 19.8.1 本机媒体代理（`features/sources/media_proxy.dart`）

- 启动时 `HttpServer.bind(InternetAddress.loopbackIPv4, 0)`；路径前缀是每次启动随机的 16 字节 hex（防同机其他进程乱用）。随 App 生命周期，**不是独立服务**。
- `GET|HEAD /<secret>/t/<trackId>`：查曲目 → 找 provider → `openRead(start, end)` → 回 `206`（带 `Content-Range`、`Content-Length`、`Accept-Ranges: bytes`、按扩展名的 `Content-Type`）或 `200`；客户端断开即取消上游请求。mpv 拖进度会并发开新连接，代理要能同时服务多个请求。
- 上游失败 → 回 `502`；PlayerService 现有的「播放失败 → 提示 + 下一首」接住。
- Android：代理在主 isolate，后台播放时由 audio_service 的前台服务保活；libmpv 用自己的网络栈访问 `127.0.0.1`，按理不受 Android 明文流量策略限制——**实测确认**，不行就在 `network_security_config` 里只放行 `127.0.0.1`。

#### 19.8.2 选源（`features/sources/track_resolver.dart`）

`player_providers.dart` 的 `resolvePath` 改为调 `TrackResolver.resolve(trackId)`，返回本地路径或代理 URL：

1. 本曲或同组任一曲目有**有效缓存**（`track_cache.src_mtime == tracks.mtime` 且文件在）→ 缓存文件路径，并 `cache.touch`。
2. `library.tracks.alternates {trackId}`（核心按 §19.9 的顺序返回本曲 + 同组其他曲目）逐个试：`local` 根 → 文件存在就用 `absoluteTrackPath`；远程根 → 账号已授权且 `provider_health` 没在 60 秒内失败过 → 代理 URL。
3. 都不行 → `null`（现有「不在库里」流程）。

#### 19.8.3 离线缓存（`features/sources/offline_cache.dart`）

- 文件：默认 `<dataDir>/cache/audio/<trackId>.<ext>`，Windows 可用 `cache.dir` 指定父目录，实际使用 `<cache.dir>/YinxiaCache/audio`。下载到 `.part` 再改名；一首一个任务，并发 2；Android 遵守 `download.wifiOnly`（计费网络下暂停排队）。
- FFI `cache.put / touch / remove / list / stats`（读写 `track_cache`）；淘汰：总量超 `cache.maxBytes` 时按 `last_used_at` 删未钉住的。
- **`last_used_at` 严格递增（2026-12-07 修）**：`cache.put` / `cache.touch` 写的时间戳取「现在」和「表里最大的 `last_used_at` + 1」里较大的那个（`ffi/handlers_cache.cpp` 的 `nextUsedAt`）。以前直接取 `nowMs`：同一毫秒里的两次访问时间戳相同，淘汰只能按 `track_id` 兜底排序，刚放进去的那条可能被当成最久没用而立刻淘汰（返回 `stored=false`）。本机两次写入不同毫秒所以复现不了，CI runner 上偶发红过一次（`cache.put evicts least recently used entries and preserves pinned entries`）。回归用例在 `core/tests/test_ffi_cache.cpp`：把一条记录的时间戳直接写成一小时以后，不靠撞毫秒。Dart 侧不读 `lastUsedAt`，时间戳比墙上时钟快几毫秒没有影响。
- **随身携带**：沿用 config `sync.carryPlaylists` 和歌单详情页的开关（`_CarryButton` 现在只在配对 yinxiad 时显示，改为「歌单里有远程曲目」就显示）；被携带歌单里的远程曲目自动缓存并 `pinned=1`；取消携带 → `pinned=0`（不立刻删，交给 LRU）。yinxiad 模式下仍走旧的 `L2Sync`。
- 下载页新增「离线缓存」分区：占用 / 上限 / 清空未钉住的。

### 19.9 多源去重（曲目组）

- `db::groupKeyOf(track)`（`db/track_identity.{h,cpp}` 里加）：
  1. 有 `source_id` + `remote_id` → `src:<source>:<remote>`；
  2. 有 `content_id` → `cid:<hex>`；
  3. 否则 `fp:<norm(album_artist 或 artist)>|<norm(album)>|<norm(title)>|<(duration_ms + 1500) / 3000>`（时长 3 秒一桶，边界上的会分开，接受）。
  `norm` = 去首尾空白、连续空白压成一个、全角 ASCII 转半角、ASCII 转小写（不做繁简转换）。
- `library.tracks.query` / 专辑 / 艺术家 / 搜索新增参数 `dedupe`（Dart 传 config `sources.mergeDuplicates`）：用窗口函数每组取一行，`ROW_NUMBER() OVER (PARTITION BY group_key ORDER BY 有缓存 DESC, roots.priority ASC, bitrate DESC, id)`；专辑 / 艺术家的计数也按组算。「文件夹」浏览不去重（它本来就是按根看的）。
- `library.tracks.alternates {trackId}` → 本曲 + 同组其他存活曲目，按上面同一顺序。`library.tracks.getMany` 仍按入参 ID 原样返回（不做去重），播放时走 §19.8.2 自动切到可用的同组曲目。
- **收藏**：组内任一曲目被收藏即显示为已收藏；取消收藏 = 删掉组内所有收藏行（否则会「取消不掉」）。收藏操作落在代表行上。
- 歌单条目仍指向具体 `track_id`，播放时经 §19.8.2 自动换源。
- 曲目行显示来源小标（云 / NAS 图标）与「已缓存」标；右键「下载到本机 / 移除缓存 / 查看所有来源」。

### 19.10 资料同步：投递箱协议

#### 19.10.1 目录布局（每个同步位置一份）

```
<syncHome>/v1/
  library.json                          ← 明文：同步库描述（§19.10.3）
  lib-<libraryId>/
    devices/
      <deviceId>/
        device.yxs                      ← 设备名、平台、最后出现时间、App 版本
        cursors.yxs                     ← 它读到了各对端的哪里（给 GC 和 UI 看）
        seg-<from:012>-<to:012>.yxs     ← 分段：本机 change_log 里 seq ∈ [from, to] 的变更
        snap-<upTo:012>.yxs             ← 快照：seq ≤ upTo 的最终状态
```

- `syncHome`：WebDAV = `<baseUrl>/.yinxia-sync`（可在账号设置里改，`accounts.config.syncHome`）；Drive = `appDataFolder` 下的 `yinxia-sync`；百度 = `/apps/<应用名>/yinxia-sync`。
- 序号补零到 12 位，字典序 = 数值序。
- 读的时候忽略 `*.tmp-*` 和不认识的文件名。
- **只有 `<deviceId>` 本人写自己的目录**，别人只读——这是不会写冲突的根本。

#### 19.10.2 文件格式 `.yxs`

```
偏移  长度  内容
0     4     魔数 "YXS1"
4     1     flags = 0（保留）
5     12    nonce（随机）
17    n     AES-256-GCM 密文
17+n  16    GCM tag
AAD = UTF-8( libraryId + "\n" + 作者 deviceId + "\n" + 文件名 )
```

明文是 UTF-8 NDJSON：第一行是头 `{"kind":"segment"|"snapshot"|"device"|"cursors","author":"<deviceId>","from":1,"to":500,"createdAt":<ms>,"app":"0.2.0","schema":1}`，之后每行一个 `Change`（`sync::changeToJson` 原样）；`device` / `cursors` 第二行是一个 JSON 对象：

- device：`{"name":"书房台式机","platform":"windows","lastSeenAt":<ms>,"app":"0.2.0"}`
- cursors：`{"peers":{"<deviceId>":<last_seq>,...},"updatedAt":<ms>}`

AAD 里带文件名和作者，所以把文件挪到别人目录、改名、拿旧文件顶替，都会解密失败（报 `tampered`，跳过该文件并记日志）。

#### 19.10.3 同步库与口令（`library.json`，明文）

```json
{
  "format": "yinxia-sync", "version": 1,
  "libraryId": "<UUIDv7>", "createdAt": 0, "createdBy": "<deviceId>",
  "kdf": { "alg": "pbkdf2-sha256", "iterations": 600000, "salt": "<base64 16B>" },
  "keyCheck": "<base64：用派生密钥按 .yxs 格式加密常量 \"yinxia-key-check\"，AAD = libraryId + \"\\nkeycheck\">"
}
```

- **创建**（设置页「创建新的同步」）：核心 `sync.library.create {passphrase}` → `{libraryJson, key}`；Dart 写到所有勾选的同步位置（已有 library.json 的位置先问「覆盖 / 改为加入」），密钥进凭证存储，`sync_library_id` 进 meta。
- **加入**：读任一位置的 library.json → `sync.library.unlock {libraryJson, passphrase}` → `{ok, key}`；口令错 `ok=false`。
- **启动**：Dart 从凭证存储取密钥 → `sync.key.set {key, libraryId}`（核心只放内存）。
- **新增同步位置**：如果那里没有 library.json，写入本机持有的那份；有但 `libraryId` 不同 → 设置页提示「这里是另一套同步数据」，用户选「加入它」（需要它的口令，本机会换到那个库）或「不用这个位置同步」。
- **重新创建**（忘记口令）：新 libraryId + 新盐，覆盖各位置的 library.json；旧 `lib-<旧id>/` 目录留着，设置页给「清理旧同步数据」按钮（2026-12-09 落地，`features/sync/mailbox_cleanup.dart`，规则见 §19.14 落地注「清理旧同步数据」和 §13.1）。本机所有发布进度清零，从快照重新发布（§19.10.5）。

**落地注（2026-12-04，核心部分 + Dart 的 `MailboxSetup`；设置向导界面已落地，见 §19.14 落地注）**

- `sync.library.create {passphrase}` → `{libraryJson, libraryId, key}`；`sync.library.unlock {libraryJson, passphrase}` → `{ok, key, libraryId}`。口令错是 `ok:false` + `key:null`（不抛）；`libraryJson` 不是合法的 library.json 才抛 `invalid_arg`；空口令抛 `invalid_arg`。`key` 是 32 字节密钥的 base64，之后原样传给 `sync.key.set`。
- `sync.key.set {key, libraryId, appVersion?}` → `{ok, libraryId}`。密钥只放 `CoreContext` 的内存（`hasSyncKey / syncKey / syncLibraryId / appVersion`，`core/include/yx/context.h`），**核心不把它落盘**；`libraryId` 另外写进 meta `sync_library_id`（`sync.status` 报出来，设置页据此知道本机属于哪个库）；`appVersion` 只进文件头的 `app` 字段。本机 meta 里已经有**另一个** `libraryId` 时视为换库：同一个事务里清掉全部发布进度（`sync_pub_cursor:*`）和 `sync_peers`。`key` 不是 32 字节的 base64、`libraryId` 为空 → `invalid_arg`。
- `sync.key.clear {}` → `{ok}`：只清内存里的密钥，meta 不动（下次 `sync.key.set` 同一个库不必重新开始）。没设密钥时所有 `sync.mailbox.*` 报 `invalid_arg: sync key is not set`——「同步没开」是调用方的状态，不算 internal。
- **Dart 存什么**（阶段 3 定，缺省值写在这里）：凭证存储里存**密钥**（base64）和 `libraryId`，不存口令；每次启动取出来直接 `sync.key.set`，不用再跑 PBKDF2。代价是本机没法把口令显示给用户（口令只在创建 / 加入时输入一次），设置页的文案要写清「忘了口令只能重新创建同步库」。
- **Dart 的创建 / 加入 / 退出**（`features/sync/mailbox_setup.dart` 的 `MailboxSetup`，接口给设置向导用）：
  - 密钥存储是 `data/mailbox_key_store.dart`：`MailboxKeyStore {read, write, clear}`，线上实现 `CredentialMailboxKeyStore(CredentialStore)`——凭证 id 是固定的 `00000000-0000-4000-8000-000000000001`（原生端只认 36 位十六进制加连字符的 id，账号 id 是 UUID；**2026-12-09 之前写的是 `sync-mailbox-key`，三个原生端都回 `invalid_arg`，创建 / 加入同步库在存密钥这一步就失败**——用例都换成内存实现所以没暴露，现在 `mailbox_key_store_test.dart` 把 id 的形状钉住了），username = `libraryId`，password = JSON `{"key": …, "libraryJson": …}`（旧版只存裸密钥的也认）。**多存一份 `libraryJson`**：往新的同步位置加一份时不必再去哪个位置上读。`StoredMailboxKey {libraryId, key, libraryJson}`。
  - `create(passphrase, locations) → libraryId`：核心建库 → 把 `libraryJson` 写到每个位置的 `<home>/v1/library.json`（`MailboxSetup.writeLibraryJson`）→ `_install`。**某个位置写失败就把这次已经写过的几个删掉再抛 `MailboxSetupException`**（文案「同步库描述写不到「<位置名>」：…」），不留下半套。「位置上已有 library.json 先问覆盖 / 改为加入」是向导的事（第 6 步），向导先用静态方法 `readLibraryJson(location)` / `libraryIdOf(json)` 探一下再决定调哪个。
  - `join(passphrase, locations) → bool`：按位置顺序找第一个读得到的 library.json → `sync.library.unlock`；口令错返回 false、**不落密钥**；一个位置都读不到抛 `MailboxSetupException`。成功后 `_install`。
  - `_install`：密钥进凭证存储 → `sync.key.set(key, libraryId, appVersion)` → `syncMode` 不是 mailbox 就改成 mailbox → `syncLastSyncAt = 0` → `save()`。
  - `leave()`：核心 `clearKey` + 凭证清掉；模式是 mailbox 就改回 off，`syncLastSyncAt = 0`。**各位置上的文件不动**（别的设备还在用）；本机的目录由设置卡的「清理本机留下的同步数据」来删（2026-12-09 落地，§19.14 落地注「清理旧同步数据」）。退出时顺手把 `sync.leftoverCleaned` 清回 `false`——这是「本机留下的目录清理过没有」的标记，退出一次就该重新提示一次。核心的 meta `sync_library_id` 和各位置的发布进度**不清**（只是切到「关闭」再切回来的用户，重新 `sync.key.set` 同一个库就能接着发，不用从头发布）。

#### 19.10.4 加密实现

- `core/src/sync/crypto.{h,cpp}`：`deriveKey(passphrase, salt, iterations)`（`mbedtls_pkcs5_pbkdf2_hmac_ext`）、`seal(key, aad, plaintext)` / `open(key, aad, blob)`（`mbedtls_gcm_*`），随机数用 `mbedtls_ctr_drbg` + 平台熵源。
- **CMake**：把 `core/CMakeLists.txt` 里 `elseif(ANDROID)` 分支的 `yx_mbedtls` 目标**提到所有平台都编**，`yinxia_core` 链它；Windows 上 curl 仍用 Schannel（`CURL_USE_MBEDTLS` 只在 Android 打开，别动）。`yx_mbedtls_config.h` 确认开了 `MBEDTLS_GCM_C`、`MBEDTLS_AES_C`、`MBEDTLS_PKCS5_C`、`MBEDTLS_MD_C`、`MBEDTLS_SHA256_C`、`MBEDTLS_CTR_DRBG_C`、`MBEDTLS_ENTROPY_C`。`server/` 若也要链核心，同样受益。
- 600 000 次 PBKDF2 在低端手机上约 1–2 秒：只在创建 / 加入时做一次，UI 显示进度圈；核心在 dispatch 线程里做会卡住其他 FFI 调用 1–2 秒，可以接受（只发生在设置向导里）。

**落地注（2026-12-04，核心部分）**

- `core/src/sync/crypto.{h,cpp}`：`SyncKey = std::array<unsigned char,32>`；`deriveKey(passphrase, salt, saltLen, iterations)`；`seal(key, aad, plaintext)` / `open(key, aad, blob)`；`fileAad(libraryId, author, name)` 拼三段 AAD；`randomBytes` 每次重新播种 CTR_DRBG（调用频率是每个文件一次，不值得维护一个要加锁的全局上下文）。`sealWithNonce` 只给单测复现固定向量用。
- `open` 抛 `CryptoError`，分两种 `Reason`：**`kBadFormat`**（太短 / magic 不是 `YXS1` / flags 非 0——将来若定义了 flags 位，老版本按「不认识就跳过」处理）和 **`kTampered`**（GCM 认证失败：密钥不对、字节被改、AAD 对不上）。FFI 层把 `kBadFormat` 也翻成 `tampered` 码（对调用方处置一样：跳过、不推进游标），`tampered` 已加进 `ffi_api.cpp` 的错误码白名单和 Dart 的 `CoreErrorCodes`。
- `core/src/sync/library.{h,cpp}`：`LibraryHeader` + `libraryToJson` / `parseLibraryJson`（校验 format / version / kdf.alg / iterations ≥ 1 / salt ≥ 8 字节 / keyCheck 是 base64，不对抛 `invalid_arg`）；`createLibrary(passphrase, deviceId)` → `{header, json(文本), key}`，空口令拒绝；`unlockLibrary(text, passphrase)` → `optional<SyncKey>`（keyCheck 解不开就是口令错，不抛）；`makeKeyCheck(key, libraryId)`。**keyCheck 的 nonce 每次随机**，所以同一把密钥每次算出的 keyCheck 密文不同——它的用途只是「解得开 = 口令对」，不能拿它当密钥指纹比较。library.json 用 nlohmann 默认的字典序 dump，同一份 header 在任何平台 dump 出的字节相同。
- CMake：`yx_mbedtls` 目标提到 curl 那段之前、所有平台都编，`yinxia_core_obj` 直接链它（不再只是 Android 上给 curl 用）；Windows 上 `target_link_libraries(yx_mbedtls PRIVATE bcrypt)`（`entropy_poll.c` 走 `BCryptGenRandom`）；`CURL_USE_MBEDTLS` 和 FindMbedTLS 那四个变量仍只在 Android 分支里设，Windows 的 curl 照旧走 Schannel。`yx_mbedtls_config.h` 没动（默认配置已含 AES/GCM/PKCS5/MD/SHA256/CTR_DRBG/ENTROPY，文件里只加了线程支持）。
- `core/src/util/base64.{h,cpp}`：标准字母表带填充；解码严格（长度不是 4 的倍数、字母表外字符、填充位置不对、非规范编码一律 nullopt），不替坏数据猜。
- 用例：`tests/test_base64.cpp`（RFC 4648 向量 + 坏输入）、`tests/test_sync_crypto.cpp`（PBKDF2 对 RFC 7914 §11 两条向量、GCM 对 McGrew–Viega 测试向量 13 / 14、往返 / 换密钥 / 改 AAD / 逐字节翻转、library.json 建库 / 解锁 / 坏文件）。

#### 19.10.5 发布（本机 → 每个同步位置）

核心 `sync.mailbox.build {afterSeq, limit}` → `{name, data(base64), from, to, count}` 或 `{count:0}`：

- 取 `change_log` 里 `seq > afterSeq` 的行，实体 = `favorites / playlists / playlist_items / history / playstate / roots`；`config sync.shareHistory=false` 时 Dart 传 `excludeEntities:["history","playstate"]`。
- **双保险**：`local_only=1` 的歌单及其条目即使在 change_log 里也剔除（正常情况下它们根本不写 change_log，§19.11）；`roots` 只出 `kind≠local AND sync_enabled=1` 的。
- `from` / `to` 是这批里真实的首尾 seq（中间有被过滤掉的空洞没关系）。

Dart `MailboxEngine.publish(account)`：

```
cur = meta["sync_pub_cursor:<accountId>"]
if cur == 0 且 本机 change_log 超过 2000 行:          # 老用户第一次启用：先发快照，别把历史一条条推
    snap = sync.mailbox.snapshot {upTo: latestSeq}; write(snap); cur = latestSeq; 存进度
loop:
    seg = sync.mailbox.build {afterSeq: cur, limit: 500}
    if seg.count == 0: break
    provider.writeFile(".../devices/<me>/" + seg.name, seg.data)   # 失败 → 这个位置本轮停，下轮从 cur 重来
    cur = seg.to; meta[...] = cur
写 device.yxs（每轮）、cursors.yxs（有变化时）
```

- **库被还原的检测**：第一次向某位置发布前列自己的目录，若已有分段的 `to` > 本机 `latestSeq`（说明本机库是从旧备份 / 旧拷贝还原的，seq 倒退了）→ 核心 `sync.rotateDeviceId`（meta 换新 device_id、清所有发布进度），再按「老用户第一次启用」发快照。旧 deviceId 的目录留着，别的设备照常能读。

**落地注（2026-12-04，核心部分）**

- 代码：`core/src/sync/mailbox.{h,cpp}`，FFI 入口 `core/src/ffi/handlers_mailbox.cpp`。
- `sync.mailbox.build {afterSeq, limit?, excludeEntities?}` → `{name, data(base64), from, to, count}`；没有可发的行时 `{name:null, data:null, from:0, to:0, count:0}`。
  - `afterSeq` **必填**：发布进度是「每个同步位置一份」，由 Dart 存取（核心不替它挑游标）。`limit` 缺省 500、上限 500（`kSegmentMax`），越界报 `invalid_arg`。`excludeEntities` 里出现不认识的实体名报 `invalid_arg`（这些名字要拼进 SQL，不替调用方过滤）。
  - **可发布** = 同步实体 − 调用方排除的 − 下面两类行（SQL 里直接过滤）：
    1. 仅本机歌单（`playlists.local_only = 1`）的 `upsert / delete` 和它名下条目的任何变更；`detach` 行照发。正常情况下这些行根本不会写进 change_log（§19.11），这里挡的是老库、备份导入回声（§19.10.6）这类来路。
    2. **任何接收方都应用不了的残行**（对应 `apply.cpp` 里报 `failed` 的几个分支）：收藏 / 进度没有 `track` hint；历史既没有 `trackRef` 也没有 `track`；歌单 / 条目的 `upsert` 缺 `name + sortKey` / `playlistId + sortKey`。这些行只在老库里有。留着的后果不是「接收方少一条」，而是整份文件回滚、那个作者的游标在这台设备上永远卡住（§19.10.6）。
  - `from / to` 是这批里第一条和最后一条**真正发出去的行**的 seq。被过滤掉的行不占 `limit` 的名额（SQL 不加 LIMIT，攒够 `limit` 条就停止扫描），所以 `to` 之后不会再出现 seq 更小的可发行。`roots` 只出 `kind≠local AND sync_enabled=1` 的那条规则已落地（§19.10.7 落地注：按 roots 行**当前**的状态过滤，`delete` 行放行）。
  - 文件名 `seg-<from:012>-<to:012>.yxs`（`segmentName`）。`buildSegment` 只负责打包：不写文件、不推进进度。
- **发布进度**（每个同步位置一份，meta 键 `sync_pub_cursor:<accountId>`）：
  - `sync.pubCursor {accountId}` → `{seq, latestSeq, logRows}`。`logRows` 是 change_log 里同步实体的行数——上面伪代码里的「超过 2000 行」（`kFirstPublishSnapshotRows`）拿它比；`latestSeq` 含 `tracks` 这类不同步的行，不能直接拿来比。
  - `sync.pubCursor.set {accountId, seq}` → `{ok, seq}`；`sync.pubCursor.clear {}` → `{removed}`（换库、换设备 id、重新创建同步库时核心会自己调同样的清理）。
- **换设备 id** `sync.rotateDeviceId {}` → `{deviceId, previous}`：meta `device_id` 换成新的 UUIDv7；旧 id 追加进 meta `sync_retired_devices`（JSON 数组、去重；`sync.status` 的 `retiredDeviceIds` 原样报出，设置页列设备时用它把旧目录折叠成「本机以前的身份」）；全部发布进度清零；`sync_peers` 不动（那是「别人发到哪了」，与本机身份无关）。`CoreContext` 里缓存的 deviceId 同步换成新值。
- **元信息文件**：`sync.mailbox.sealMeta {name, body}` → `{data}`；`sync.mailbox.openMeta {author, name, data}` → `{body}`。`name` 只认 `device.yxs` / `cursors.yxs`（别的报 `invalid_arg`），头里的 `kind` 由文件名决定，AAD 照常带作者和文件名；读的时候核对头里的 `kind` 与 `author`。`body` 是什么内容由 Dart 定（§19.10.2 的两个形状），核心不校验字段。
- **错误码**（ingest / openMeta 共用）：解不开文件——密钥不对、字节被改、AAD 对不上、根本不是 `.yxs`——一律 `tampered`（坏格式的消息以 `not a yxs file:` 开头），Dart 的处置统一是「跳过这个文件、不推进游标、记日志」；头不对（`author` 和目录不一致、`kind` 不认识、`schema` 比本机新、缺字段）和「明文不是 NDJSON / 行不是合法的 Change」是 `invalid_arg` / `unsupported`；`data` 不是 base64、参数缺失是 `invalid_arg`。
- 用例：`core/tests/test_sync_mailbox.cpp`（§19.17）。

**落地注（2026-12-04，Dart 的发布流程：`mailbox_engine.dart` 的 `_publish`）**

- 一个「同步位置」= `SyncLocation {id = accountId, displayName, kind, config, provider}`（`mailbox_locations.dart`），`AccountSyncLocations.locations()` 把 `useForSync = 1` 的账号按**账号列表的顺序**列出来（这个顺序就是拉取时找对端的优先级；`providerFor` 失败的位置 `provider = null`，本轮记一条 `authRequired`「这个账号需要先在本机授权」，不拖累别的位置）。`provider.caps.canWrite == false` 的位置报 `unsupported`「这个网盘还不能写入，暂时不能当同步位置」；网盘自己给了原因（`provider.writeBlocked`，比如升级前连的 Google Drive「需要重新授权一次才能存同步数据」，§19.5.2 落地注）就用它那句话和它的 code（`authRequired`）。第 6 步的向导里把这类位置灰掉，副标题显示同一句话。
- 库被还原的判定有两条，满足任一就 `rotateDeviceId`：① `cur.seq > cur.latestSeq`（进度在、本机 change_log 倒退了）；② `cur.seq == 0` 且自己目录里已有分段的 `to > cur.latestSeq`（账号删了又加、进度丢了，目录里留着旧身份发的更新的东西——此时按 ① 比不出来，因为进度是 0）。换完重新取进度、重列目录。旧目录**不删不改**，拉取时按 `retiredDeviceIds` 跳过。
- 第一次往一个位置发布（`cur.seq == 0`）：`logRows > 2000` **或目录里已经有文件** → 先发一份快照（`upTo = latestSeq`）、进度直接设到 `upTo`。后一条覆盖「账号删了又加」的情况——目录里有旧分段但进度丢了，不补快照的话新分段会从 1 起和旧文件撞名。
- 分段循环按上面伪代码；`seg.count < 500` 就不再 build（省一次 FFI）。`build` 的结果 `count == 0` 也退出。
- `device.yxs` 每轮最后写（`{name: config.syncDeviceName, platform, lastSeenAt, app: appVersion}`），写失败算这个位置本轮失败。
- 每个位置写成功一段就把 `sync_pub_cursor` 推一格；写失败（`StorageException`）这个位置本轮到此为止，下一轮从上次推进的进度重来。

#### 19.10.6 拉取（各同步位置 → 本机）

```
peers = 所有可连接的同步位置里 lib-<id>/devices/ 下的目录名之并集 − 本机
for peer in peers:
    last = sync_peers[peer].last_seq
    for account in 可连接且有 peer 目录的位置（按账号优先级）:
        files = list(peer 目录)
        segs  = files 里 to > last 的 seg，按 from 排序
        if segs 为空 或 segs[0].from > last + 1:            # 有缺口（旧分段已被对方合进快照删掉）
            snap = files 里 upTo ≥ (segs 为空 ? last+1 : segs[0].from − 1) 的最新快照
            if snap 存在: ingest(snap)
            elif segs 为空: continue                          # 这里什么新东西都没有，换下一个位置看
            else: 记一条「对端 <peer> 在 <account> 上有缺口」，换下一个位置；都不行就照样 ingest 后面的分段（LWW 容忍）
        for seg in segs: ingest(seg)
        break（这个位置能读到的都读完了；最新的已到，其他位置只会更旧或一样）
    读 device.yxs（名字 / 平台 / lastSeenAt）→ sync_peers
retryPending()
```

核心 `sync.mailbox.ingest {author, name, data}`：解密（AAD 用 `author` + `name` 校验）→ 头里的 `author` 必须等于入参 → 取 `seq > sync_peers[author].last_seq` 的变更 → `sync::applyChanges(echoToLog=false, serverMode=false, requireComplete=true)` → 同一事务里 `sync_peers.last_seq = max(last_seq, 头.to 或 upTo)` → 返回 `ApplyReport` + `{from, to}`。任一条 `failed` 则整段与 `last_seq` 一起回滚并报错（沿用 §6.7 同步收尾重构的整页事务语义；`stale` / `duplicate` / 进挂起队列的 `unresolved` 均为正常结果）。解密失败或 AAD 校验失败报 `tampered`，跳过该文件并记日志，不推进 `last_seq`。

- **不回声**：投递箱模式人人直接读每个作者的流，接收方不把别人的变更写进自己的 change_log（与 §6.7 的客户端模式相同）。
- **作者 ≠ 变更里的 deviceId 没关系**：备份导入会把别人的变更回声进本机 change_log（§6.9），它们由本机发布、`deviceId` 保持原样；游标按「作者目录」记，去重按 `(entity, entityId, deviceId, rev)`，两不相干。
- `ApplyOptions` 新增 `std::optional<PeerCursor> peerCursor {deviceId, seq}`，与现有 `pullCursor` 同样在事务内落地。

**落地注（2026-12-04，核心部分）**

- `sync.mailbox.ingest {author, name, data}` → `{applied, stale, duplicate, unresolved, failed, from, to, total, skipped, results:[{index, entityId, status, error?}]}`。
- 流程照上面的设计：解密并核对头（头里的 `author` 必须等于入参，否则 `invalid_arg`——密钥是整个库共享的，AAD 挡不住「用自己的密钥往别人的目录里放文件」，只有头里的作者能对出来）→ 只取 `seq > sync_peers[author].last_seq` 的行（其余计入 `skipped`）→ `applyChanges(requireComplete = true, peerCursor = {author, 头里的 to 或 upTo})`。
- **整份回滚时不抛异常**：有 `failed` 就事务回滚、`sync_peers.last_seq` 不动，但函数照常返回报告，由调用方看 `failed > 0`。`results[].index` 是**文件里的行号**（不是过滤后那批的下标），方便对着文件排查。
- 一份文件里一行都不剩（全在游标之前，或者空快照）时仍然把游标推到 `to` / `upTo`——空快照就是靠这个对齐游标的。
- 已知局限：某个作者的分段里只要有一行在**这台**设备上应用失败，这个作者后面的分段在这台设备上就永远进不来（每轮都从这一份重来，见 §19.10.8 的处置）。发布侧已经把「一定失败」的行挡掉了，能留到分段里的只有「看接收方脸色」的失败——典型是老库里带曲目 hint、没有 `trackRef` 的历史行，接收方解析不出那首歌。新写的行都带 `trackRef`，不会这样。
- Dart 拉取一轮的最后调一次 `sync.retryPending`（挂起队列里的曲目等本地扫描到之后补上）。

**落地注（2026-12-04，Dart 的拉取流程：`mailbox_engine.dart` 的 `_pull` / `_pullPeer`）**

- 对端 = **够得着的位置**（这一轮发布成功的）的 `devices/` 目录名并集 − 本机 − `retiredDeviceIds`；每个对端记着它出现在哪几个位置，按位置顺序逐个试。
- 缺口规则比伪代码多一条：`hole = fresh.isEmpty || (last > 0 && fresh.first.from > last + 1)`。**第一次读某个作者（`last == 0`）时第一段不从 1 开始不算缺口**——新库里 seq 1 通常是扫描写的 `tracks` 行（不可发布），第一个分段一般从 2 起；按伪代码会每次都去找快照、找不到就记一条「有缺口又没有快照」的日志。
- 有缺口：在**这个位置**的文件里找 `upTo ≥ (fresh 为空 ? last + 1 : fresh.first.from − 1)` 的最新快照；有就 ingest 快照、游标对齐到 `upTo`，再把 `to > upTo` 的分段读掉，**这个对端到此为止**（最新的已到）。没有快照：`fresh` 为空 → 换下一个位置；不为空 → 记下这些分段换下一个位置，都不行就照样 ingest（LWW 容忍空洞）。
- 一份文件 `failed > 0`（整份回滚）→ 这个对端本轮到此为止，不读后面的分段，下轮重试。`tampered` / `invalid_arg` → 记一行、跳过这份文件、**继续读后面的**（游标没推进，下轮还会试这份；卡住的处置见 §19.10.8）。
- 元信息：每个对端只在**第一个有它目录的位置**读 `device.yxs` / `cursors.yxs`（`openMeta`），`cursors.yxs` 里 `peers[本机]` 就是它的 `ackedSeq`；四个字段有一个读到了就 `sync.peers.touch`（读不到 / 解不开只记日志）。
- 拉完所有对端之后，每个够得着的位置写 `cursors.yxs`（`{peers: {对端 → 本机读到的 last_seq}, updatedAt}`）：**一个对端都没有时不写**（没人会读它）；和上次在这个位置写出去的内容一样也不重写（`_cursorsWritten` 按位置记）。写失败只记日志。

#### 19.10.7 远程源清单同步与 `root:` 身份

- 新实体 `kRoots = "roots"`，`entity_id = roots.id`（UUIDv7，跟着变更走，两边一样）。payload：`{kind, path(规范 URI), locator, displayName, priority, accountHint:{kind, identity}}`——**没有任何凭证**。
- 接收方 apply：本机没有该 id 的根 → 先按 `(kind, identity)` 找本机账号，有则 `state='ready'` 直接可扫，无则 `state='needs_auth'`、`enabled=0`；已有 → LWW 更新显示名 / 优先级。delete → §19.2 #21。
- 远程根的 `path` UNIQUE 冲突（本机已经手动挂过同一个文件夹，id 不同）→ **把本机那行的 id 改成远端的 id**（`tracks.root_id` 级联更新：建新行、迁曲目、删旧行，一个事务），保证 `root:` 引用两边一致。
- **第零级身份**：`trackRefOf` 对远程根的曲目返回 `root:<rootId>:<path>`；hint 里加 `rootId`、`path` 两个字段；`resolveTrack` 先按 `(root_id, path)` 精确找，找不到再走原来的三级。本地根的曲目不出 `root:`（别的设备没有那个根）。

**落地注（2026-12-04）**

- 实体常量 `sync::kEntityRoots`（进了 `syncEntities()`，所以 yinxiad 模式的 pull / push 也带着它）；`RootRecord` 多了 `rev` / `deviceId`；迁移 007（§19.3）。payload 由 `db::rootSyncPayload(db, root)` 拼：`{kind, path, locator, displayName, priority, accountHint}`，`accountHint` 是 `accounts` 行的 `(kind, identity)`，没绑账号为 `null`；**`accounts.config` 不碰**，用例里断言密码和 `baseUrl` 都不出现在 change_log。
- **谁写 `roots` 行**（`ffi/handlers_sources.cpp` 的 `logRootChange`，和 roots 行的写入同一个事务）：
  - `library.addRoot`（远程）：缺省 `syncEnabled = true`（§19.11），写一条 upsert，`rev = 1`。显式传 `syncEnabled: false` 的根不写，`rev` 留 0。
  - `library.updateRoot`：只在该根**发布得了**（远程且同步开着）、并且「之前没在发布，或者 payload 和写入前不一样」时写一行。启用 / 停用、同步开关本身不算定义：不写行，**`updated_at / device_id / rev` 也不动**——否则本机点一下开关的时间戳会在接收方的 LWW 里压过别的设备真正的改名。同步关着时改的名不发布；之后重新打开同步会补一条完整定义（所以之前的改名行也会重新出现在新的发布里，按 roots 行当前的状态过滤）。
  - `library.removeRoot`：删一个正在同步的远程根时，先取整份 payload，再写一条 delete（`rev + 1`）和一条墓碑。同步关着的根、本地根被移除不通知别的设备——已发布过的不撤回，别的设备上那个根留着（它们各有各的账号，照样能用）。
  - `account.remove` 不写行：账号是本机的事，别的设备各有自己的。
- **接收方 `applyRoot`**（`core/src/sync/apply.cpp`）：
  - 先和本机的行、和墓碑各比一次 LWW，哪个说本机更新都不应用。
  - upsert 缺 `kind` / `path`、或者 `kind = local` → `failed`（这种行在来源那边就被 `certainlyFails` 滤掉了）。
  - 本机已有同 id 的行：`kind` / `path` 对不上（同一个 id 指了两个文件夹）→ `stale`，不算失败。否则显示名 / 优先级按远端的来，本机的账号、启用、同步开关、状态不动；**本机还没绑账号而提示所指的账号本机有 → 顺手绑上、`needs_auth → ready`、启用**（用户先加了账号、还没点授权的那种情况）。
  - 本机没有同 id 的行、但 **同一路径已经挂着一个同 kind 的根**（id 不同）：谁改 id 必须和到达顺序无关，否则两台设备各自挂了同一个文件夹时会各改各的、永远对不上。规则：**id 小的（UUIDv7 更早的）赢**。远端的小 → 把本机那行的 id 换成远端的（外键没有 `ON UPDATE CASCADE`、`path` 又 UNIQUE：先把旧行的 path 挪开，建新行、迁 `tracks.root_id`、删旧行；账号 / 启用 / 同步开关 / 扫描进度这些本机的东西都带过去，显示名本机起过就留着，`updated_at / device_id / rev` 用变更里的）。本机的小 → 留着本机的（`stale`），并把本机的定义**再发一行**，挂了远端那个 id 的设备收到后照同一条规则改过来。例外：本机那行已经是 `removed_elsewhere` → 死掉的 id 不再赢，照远端的改。
  - 新根：按 `(kind, identity)` 找本机账号，有 → `state='ready'`、`enabled=1`；没有 → `needs_auth`、`enabled=0`。两种都 `sync_enabled=1`，`added_at` 用变更的 `updated_at`。
  - 同一路径本机挂着的是别的东西（比如碰巧同名的本地根）：`stale`（`path` UNIQUE 插不进去，也不该插）。
  - delete（§19.2 #21）：本机没有这个根 → 记墓碑，`duplicate`；没绑账号、也没扫出过曲目 → 物理删行；否则 `state='removed_elsewhere'`（启用状态不动，这台设备上它还能用，删不删由用户决定）。三种都写墓碑。之后比墓碑新的改名照常改显示名，但状态仍是 `removed_elsewhere`。
- **第零级身份**（`db/track_identity.cpp`）：`loadIdentity` 联 `roots` 取 `kind`；`trackRefOf` 对 `kind≠local` 的曲目返回 `root:<rootId>:<path>`（排在 `cid:` 前面——远程文件不下载整首，`content_id` 本来就是 NULL）；`trackHintOf` 只给远程根的曲目加 `rootId` / `path` 两个键，本地根的 hint 和以前一字不差（老库里的快照照常能比）；`resolveTrack` 先按 `(root_id, path)` 找，找不到再走三级。接收方没挂那个根时按三级走，标题不同就对不上，收藏进挂起队列，等扫描完 `retryPending`。
- **发布过滤**（`sync/mailbox.cpp` 的 `kPublishable`）：`entity='roots' AND op<>'delete'` 的行要求 roots 行**现在**存在且 `kind<>'local' AND sync_enabled=1`；delete 行放行（行已经删了，而且只有发布过的根才会记 delete）。`certainlyFails` 把缺 `kind` / `path` 或 `kind=local` 的 upsert 滤掉。
- 用例：`core/tests/test_sync_roots.cpp` 4 条（handler 发布规则与不带凭证 / apply 的 ready·needs_auth·LWW·墓碑·删除 / id 冲突收敛 / `root:` 身份与收藏往返）。

#### 19.10.8 快照与清理

- `sync.mailbox.snapshot {upTo}`：对本机 change_log 里 `seq ≤ upTo` 的同步实体，每个 `(entity, entity_id)` 只留 seq 最大的那条；history 只留最近 5000 条；`op=delete` 只留 180 天内的；结果打成 `snap-<upTo>.yxs`。
- 触发：§19.2 #14；写成功后删自己目录里被覆盖的旧快照，旧分段按 §19.2 #15 删（对端读到哪看它们的 `cursors.yxs`）。
- 已知局限（v1 接受）：离线超过 180 天的设备回来后，可能错过一些删除（它那边删掉的东西会留着）；设置页对 `last_seen_at` 超过 180 天的对端标「太久没同步，建议在那台设备上重新加入同步」。

**落地注（2026-12-04，核心部分）**

- `sync.mailbox.snapshot {upTo?, excludeEntities?}` → `{name, data(base64), upTo, count}`；`upTo` 缺省取当前的 `latestSeq`，负数报 `invalid_arg`。文件名 `snap-<upTo:012>.yxs`（`snapshotName`）。
- 取行规则（在 §19.10.5「可发布」的基础上）：
  1. `seq ≤ upTo` 的同步实体行，每个 `(entity, entity_id)` 只留 seq 最大的那条。
  2. 再丢掉三类**到了接收方那里会失败**的行。快照是新设备进门的唯一通路，不能让它有机会整体回滚：没有 `trackRef` 的历史（接收方解析不出 hint、又没有引用串，就是 `failed`）；所属歌单在来源这边已经删除的条目 `upsert`（歌单删除不逐条记条目，接收方会报 `playlist not found`）；以及 §19.10.5 列的残行。歌单自己的 `delete` 行照常带着，接收方靠它落墓碑。
  3. 历史从最新的往前只留 5000 条（`kSnapshotHistoryKeep`）；`delete` 行只留 180 天内的（`kSnapshotDeleteKeepMs`，按行自己的 `updatedAt` 和**系统时间**比，不走逻辑时钟）。
- 顺序：**歌单（含 detach / delete）→ 条目 → 其余**，同一类里按 seq。只按 seq 排是错的：歌单「最后一次出现」的行（比如一次改名）可能比它条目的行更晚，接收方会先碰到 `playlist not found`。
- 一行都不剩时也产出一份合法的空快照（`count = 0`，文件头照常），接收方 ingest 之后游标对齐到 `upTo`。
- **卡住的对端怎么解**（§19.10.6 的已知局限）：在作者那台设备上整理一次——发一份快照、删掉被它覆盖的旧分段（§19.2 #14 / #15）。接收方下一轮发现缺口改读快照，游标跳到 `upTo`，那份坏文件因为 `to ≤ 游标` 不再被读。快照里没有会失败的行（见第 2 条），所以这一步一定解得开。
- `roots` 的过滤（`kind≠local AND sync_enabled=1`）已落地，见 §19.10.7 落地注。

**落地注（2026-12-04，Dart 的整理：`mailbox_engine.dart` 的 `_compact`）**

- 触发：发布前（`cur.seq > 0` 时）列自己目录，分段数 **> 64**（`kCompactSegments`）或总字节 **> 2 MB**（`kCompactBytes`）就整理。两个阈值都是经验值，按「一台设备每轮写 1 段」算 64 段≈两个月的日常改动。
- 整理 = `snapshot(upTo: 已发布进度)` 写进自己目录（同 `upTo` 的快照已经在就不重写）→ 删旧文件，只动**自己目录**：
  - 旧的快照（`upTo` 更小的）删；
  - 被快照覆盖的分段（`to ≤ upTo`）：**近 30 天出现过的对端都读到了它**（`ackedSeq ≥ to`，看 `sync_peers`）**或它自己已经放了 30 天**（按远端 mtime）→ 删；否则留着并记一行「还有对端没读到」。没在近 30 天出现过的对端不算数（它们可能早就不用了；真回来了走快照，§19.10.8 的 180 天局限）。
- 整理后新快照的 `count` 计进本轮 `pushed`（它确实要传），旧文件删除失败只记日志。

#### 19.10.9 时钟

- `core/src/sync/clock.{h,cpp}`：`int64_t nowMs(Database&)` = `max(系统毫秒, meta.sync_clock_floor + 1)`，并把结果写回 floor；`observe(Database&, int64_t remoteUpdatedAt)` 在 apply 时调：`floor = max(floor, min(remote, 系统毫秒 + 24h))`（防止一台时钟快一年的设备把所有人带偏）。
- 所有写用户资料的 handler（收藏、歌单、歌单项、进度、根定义）把现在的 `now` 换成 `sync::nowMs(db)`；`play_history.played_at` 仍用真实时间（要显示给人看）。

**落地注（2026-12-04）**

- `core/src/sync/clock.{h,cpp}`：`nowMs(db)` / `observe(db, remote)`；meta 键 `sync_clock_floor`，坏文本当 0，负数当 0。`applyChanges` 对每条入站变更先调 `observe` 再 apply（同一个事务里）；`retryPending` 不调（那些变更进来时已经观察过）。
- 已换成 `sync::nowMs(db)` 的 handler：`playlist.create / rename / delete / addItems / removeItems / moveItem`、`favorite.set`、`playstate.set`、远程根的 `library.addRoot` / `library.updateRoot` / `library.removeRoot`（§19.10.7；`removeRoot` 对本地根也用逻辑时钟——它只影响曲目墓碑的 `updated_at`，那些行不同步）（`history.record` 的 `playedAt` 不动）。备份导入的 `now` 兜底值也还是系统时间——导入的东西用的是备份里自己的 `updatedAt`。
- 用例：`tests/test_sync_clock.cpp`（单调性、`observe` 的三种区间、坏 floor、apply 之后的本机写入排在后面）。

#### 19.10.10 调度与状态（Dart）

- `features/sync/mailbox_engine.dart`：`syncOnce()` = 检查密钥 → 对每个可用位置 `publish` → `pull` → `retryPending` → 需要时合快照 → 记 `sync.lastSyncAt` → 返回 `SyncReport`（沿用现有类，`pulled/pushed/applied/...` 语义不变，另加 `locations: [{accountId, ok, error}]`）。
- 与现有 `SyncEngine` 一样**内部排成一条队**，不并发；`SyncScheduler` 复用，按 `sync.mode` 选引擎。
- 触发：§19.2 #12。本机资料改动的信号：`favorite.* / playlist.*` 这些 FFI 不发事件（AGENTS.md），由 Dart 的 Repository 包装方法调 `SyncTrigger.bump()`（10 秒防抖）。
- 连不上某个位置：只在设置页显示，不弹窗；**所有位置**都连不上连续 3 轮 → 设置页同步卡显示黄色状态。

**落地注（2026-12-04）**

- 代码：`features/sync/mailbox_engine.dart`（`MailboxEngine implements SyncRunner`）、`mailbox_locations.dart`（`SyncLocation` / `SyncLocationSource` / `AccountSyncLocations`）、`mailbox_files.dart`（列目录、读文件、写文件三个小函数：`listMailboxDir` 把 `notFound` 当空目录、`writeRemoteFile` 每个目录只 `mkdirs` 一次、`readRemoteFile` 上限 64 MB）、`sync_trigger.dart`、`sync_scheduler.dart`、`providers.dart`。
- `syncOnce()` 的顺序和 `SyncEngine` 一样排成一条队（`_inFlight`，手动和定时重叠共用一轮）：`unlock` → 逐个位置发布 → 拉取 → `retryPending` → 写 `cursors.yxs` → 记 `sync.lastSyncAt` → 返回 `SyncReport`。
- **密钥**：`unlock()` 先看 `sync.status`，核心内存里没有就从 `MailboxKeyStore` 取出来 `sync.key.set`。没加入过（没存密钥）抛 `MailboxNotSetUp`，调度器只记一行，设置页按「同步没开」处理。
- **`SyncReport`** 多了 `locations: [{accountId, displayName, ok, error}]`（每个位置一条，顺序同账号列表）；`summary()`：没有任何收发且没有连不上的位置 → 「已是最新，没有需要同步的变更。」；有连不上的 → 在末尾加「「<位置>」连不上」或「N 个同步位置连不上」。
- **黄色状态**：`locations` 非空而本轮一个位置都没成功 → `failedRounds++`，否则清零；`unreachable = failedRounds ≥ 3`（`kUnreachableRounds`）。一个同步位置都没勾的时候永远不算连不上。`sync.lastSyncAt` 只在至少一个位置成功时记。
- **触发（§19.2 #12）**：`SyncTrigger {run, debounce = 10 s}`，`bump()` 重开防抖计时器、`kick()` 立刻跑。`PlaylistRepository` / `PlaybackRepository` 多了 `onLocalChange` 回调（收藏、歌单、歌单项的每个写方法，以及 `recordPlay`——**playstate 不算**，否则每换一首歌都触发一轮；拉下来的变更不算，它们不走这些方法），`providers.dart` 里接 `ref.read(syncTriggerProvider).bump()`。`AppShell` 的 `AppLifecycleListener.onResume` 两种模式都 `kick()`。
- **调度器按模式选引擎**（`syncSchedulerProvider`）：`off` → 没有调度器；`mailbox` → `mailboxEngineProvider`（只在 mailbox 模式下建，`ref.onDispose(engine.dispose)`），启动后**先等 5 秒**再跑第一轮（`SyncScheduler.start(initialDelay:)`，给 `unlock` 和账号初始化留时间；yinxiad 模式和以前一样立刻跑）；`yinxiad` → 原来的 `syncEngineProvider`。`SyncScheduler` 现在只认 `SyncRunner` 接口（`syncOnce()`），两个引擎都实现它。
- **一个接线环**：歌单 provider → trigger → 调度器 → 引擎 → `l2SyncProvider` → 歌单 provider。破法是 `SyncTrigger.run` 做成**可变字段**：trigger 本身不依赖任何东西，调度器建出来时把 `tick` 赋给它（`trigger.run = scheduler.tick`），销毁时比对同一个 tear-off 再清掉。`sync_providers_test.dart` 盖这条链。
- 用例：`test/features/sync/mailbox_engine_test.dart`（5 条，两个真核心共用一个内存网盘：双机同步收藏 / 歌单 / 仅本机不出现、对端台账与 `cursors.yxs`；一个位置离线只记它头上 + 三轮黄色 + 恢复；对端整理后的缺口用快照补齐；库还原 → 换设备 id（两条规则各一次）；没加入抛 `MailboxNotSetUp`），`sync_trigger_test.dart`（3 条），`sync_scheduler_test.dart` 多一条 `initialDelay`，`sync_providers_test.dart`（1 条）。整份 Dart 用例现在 642 条 + 1 条缺省跳过。

### 19.11 仅本机（D12）

- **歌单 `local_only`**（迁移 006）：
  - `repo_playlists` 的每个写函数在写 change_log 前查所属歌单 `local_only`，为 1 就**不写**（业务表照写）。
  - `playlist.create {name, localOnly?}`；新 FFI `playlist.setLocalOnly {id, localOnly}`。
- **同步 → 仅本机**：本机 `local_only=1`，写一条 change_log：`entity=playlists, op="detach", entity_id=<id>, payload={id}`（这是这个歌单最后一条会被发布的变更）。
  - 接收方 apply `detach`：有这行 → 置 `local_only=1`（不删、不动条目）；没有 → 忽略。之后对 `local_only=1` 的歌单及其条目的**任何**入站变更一律判 `stale` 丢弃——「一旦解除，永不再合」，所以并发的加歌只留在加的那台设备上（符合用户选定的语义）。
  - `sync::Change::op` 的合法值加 `"detach"`，`changeFromJson` 放行。
- **仅本机 → 同步**：一个事务里：新建歌单（新 UUID，同名、同 `sort_key`）→ 逐条复制条目（新 UUID，保留 `sort_key` 与 `track_ref`）→ 物理删除旧的仅本机歌单（它从没进过 change_log，不需要墓碑）→ 新歌单与条目正常写 change_log。UI 上看起来就是「这个歌单开始同步了」；`sync.carryPlaylists` 里的旧 id 换成新 id。
- **根**：`kind=local` 恒 `sync_enabled=0`，UI 不给开关；远程根缺省 1（已落地：`library.addRoot` 的 `syncEnabled` 缺省 `true`，§19.10.7）。
- **历史**：`sync.shareHistory`（缺省 true）。
- **备份**：`backup.export` 带上 `localOnly`（可选字段，format version 不变；老版本读到会忽略）。

**落地注（2026-12-04，核心部分；歌单「仅本机」的 UI 已落地，见 §19.14 落地注）**

- `db::PlaylistRecord::localOnly`；`db::createPlaylist(db, name, sortKey, now, deviceId, localOnly = false)`。`renamePlaylist / movePlaylist / deletePlaylist` 在 `rec.localOnly` 时不 `append`；`addItem / removeItem / moveItem` 看条目所属的歌单。`playlistSnapshot` 也带 `localOnly`（只是让 change_log 行自己说清楚，接收方不读它）。`playlist.list` 的每一项带 `localOnly`。
- `playlist.setLocalOnly {id, localOnly} → {id}`（`db::setPlaylistLocalOnly`）：
  - 打开：id 不变，`local_only = 1`，写一条 `op = "detach"`（payload `{"id": …}`）之后这个歌单再无变更可写。已经是仅本机时再打开不重复写 detach。
  - 关掉：按上面「仅本机 → 同步」重建，**返回的是新 id**，旧 id 的行已物理删除。调用方手里凡是存着旧 id 的（当前打开的歌单详情页、`sync.carryPlaylists`）都要换成返回值。
- apply（`core/src/sync/apply.cpp`）：
  - `detach` 不走 LWW（它的意思是「从此别再合并」，永远赢）：本机有这行 → `local_only = 1`、rev 取合并值、`updated_at / device_id` 用变更里的；本机没有这行或已经是仅本机 → `duplicate`（即「忽略」）。
  - 歌单行 `local_only = 1` 时，它的任何 upsert / delete → `stale`。歌单项：已有条目看它**现在所属**的歌单，新条目看 payload 里的 `playlistId`，是仅本机就 `stale`。
  - 服务器模式（yinxiad）回声 `detach` 和回声别的变更一样，所以走 yinxiad 的设备之间也能把「仅本机」传开。
- 备份导入**不走 `applyChanges`** 处理仅本机歌单：apply 会把仅本机歌单下的条目判 stale（导进来是空壳），回声又会替用户把它发布出去。`backup/backup.cpp` 的做法：本机没有同 id 的歌单 → 连同条目原样建一个仅本机的（条目的曲目按 hint 找本机的行，找不到就留空、靠 `track_ref` 兜底，**不进挂起队列**），计入 `applied`；本机已有同 id 的歌单（不论是否仅本机）→ 歌单和条目都不动，条目计入 `duplicate`。
- 已知局限：仅本机歌单里「曲目在本机还没有」的条目没有补全的机会（没有别的设备会替它发布）；重新扫描到那首歌后也不会自动接上。
- 用例：`core/tests/test_local_only.cpp`（不进 change_log、detach 之后不再写、对端收到 detach 之后一律 stale、换新 id 重建、备份、`changeFromJson` 放行 detach），`core/tests/test_ffi_playlist.cpp` 里 `playlist.setLocalOnly` 一条。

### 19.12 新增 FFI 方法

「阶段」列的 ✅ 表示核心已实现并有用例；Dart 侧的常量和模型在 `core_methods.dart` / `core/models/` 里补齐之前，这些方法只能从测试里直接调。

| 方法 | 入参 → 出参 | 阶段 |
|---|---|---|
| `account.list` | `{}` → `{accounts:[{id,kind,displayName,identity,config,useForSync,createdAt}]}` | 1 |
| `account.upsert` | `{id?,kind,displayName,identity,config?,useForSync?}` → `{id}` | 1 |
| `account.remove` | `{id}` → `{}`（其下的根 `account_id` 置 NULL、`state='needs_auth'`） | 1 |
| `library.addRoot`（扩展） | 原参数 + `{kind?, displayName?, accountId?, locator?, priority?, syncEnabled?}`；`kind` 缺省 `local`，行为与现在一致。远程根的 `syncEnabled` 缺省 `true`（§19.10.7 落地注） | 1 ✅ |
| `library.updateRoot` | `{id, displayName?, priority?, syncEnabled?, accountId?, enabled?, state?}`。绑账号（`accountId`）会把 `enabled` 置真；只有定义变了才写 `roots` 的变更行（§19.10.7） | 1 ✅ |
| `library.removeRoot`（扩展） | 行为不变；删一个正在同步的远程根时另写一条 `roots` 的 delete 和一条墓碑（§19.10.7） | 4 ✅ |
| `library.roots`（扩展） | 每行多 `kind/displayName/accountId/locator/priority/syncEnabled/state` | 1 |
| `library.scan.extensions` | `{}` → `{extensions:[...]}` | 1 |
| `library.scan.remote.begin` | `{rootId}` → `{sessionId}`（同一时刻全局只允许一个扫描会话，含本地扫描；冲突报 `busy`） | 1 |
| `library.scan.remote.diff` | `{sessionId, entries:[{path,size,mtime,locator?}]}` → `{changed:[{path,kind,existingId?}]}` | 1 |
| `library.scan.remote.parse` | `{sessionId,path,size,mtime,locator?,round,chunks:[{offset,file}]}` → `{status:"ok"\|"need"\|"fallback", ranges?}` | 1 |
| `library.scan.remote.folderCover` | `{sessionId, dir, file}` → `{}` | 1 |
| `library.scan.remote.finish` | `{sessionId, complete}` → 与 `library.scan.status` 同形；发 `scan.done` | 1 |
| `library.tracks.alternates` | `{trackId}` → `{tracks:[...]}`（每项带 `rootKind`、`cached`） | 2 |
| `library.tracks.query` 等 | 加 `dedupe?: bool`（`library.tracks.getMany` 不做去重，原样按 ID 返回） | 2 |
| `cache.put / touch / remove / list / stats` | 读写 `track_cache` | 2 |
| `sync.library.create` | `{passphrase}` → `{libraryJson, libraryId, key}` | 4 ✅ |
| `sync.library.unlock` | `{libraryJson, passphrase}` → `{ok, key\|null, libraryId}` | 4 ✅ |
| `sync.key.set` / `sync.key.clear` | `{key, libraryId, appVersion?}` → `{ok, libraryId}`；`{}` → `{ok}`（密钥只进内存，§19.10.3 落地注） | 4 ✅ |
| `sync.mailbox.build` | `{afterSeq, limit?, excludeEntities?}` → `{name, data, from, to, count}`（没有可发行的行时 `name / data` 为 null，§19.10.5 落地注） | 4 ✅ |
| `sync.mailbox.snapshot` | `{upTo?, excludeEntities?}` → `{name, data, upTo, count}` | 4 ✅ |
| `sync.mailbox.ingest` | `{author, name, data}` → `{applied, stale, duplicate, unresolved, failed, from, to, total, skipped, results}` | 4 ✅ |
| `sync.mailbox.sealMeta` / `openMeta` | `{name, body}` → `{data}`；`{author, name, data}` → `{body}`（`device.yxs` / `cursors.yxs`） | 4 ✅ |
| `sync.pubCursor` / `sync.pubCursor.set` / `sync.pubCursor.clear` | `{accountId}` → `{seq, latestSeq, logRows}`；`{accountId, seq}` → `{ok, seq}`；`{}` → `{removed}`（每个同步位置的发布进度） | 4 ✅ |
| `sync.peers.list` / `sync.peers.touch` / `sync.peers.hide` | `{}` → `{items:[{deviceId, name, platform, lastSeq, ackedSeq, lastSeenAt, hidden}]}`；`{deviceId, name?, platform?, lastSeenAt?, ackedSeq?}` → `{ok}`；`{deviceId, hidden}` → `{ok}` | 4 ✅ |
| `sync.rotateDeviceId` | `{}` → `{deviceId, previous}` | 4 ✅ |
| `sync.status`（扩展） | 多出 `hasKey, libraryId, retiredDeviceIds` | 4 ✅ |
| `playlist.create`（扩展）/ `playlist.setLocalOnly` | §19.11 | 4 ✅ |

方法名常量照 §15.4 进 `core_methods.dart`（**同步更新 `CoreMethods.kAllMethods`**，否则 `core_methods_test.dart` 会红）；模型照 §15.5 手写进 `core/models/`（新文件 `account.dart`、`storage.dart`、扩展 `library.dart` 的 `LibraryRoot`、`sync.dart`）。**这些 FFI 都不发事件**（`library.scan.remote.finish` 除外，它发 `scan.done`），Dart 改完自己 `ref.invalidate`。

**落地注（2026-12-04，Dart 侧的常量 / 模型 / 封装）**

- `core_methods.dart`：上表阶段 4 的 16 个方法和 `playlist.setLocalOnly` 都有了常量并进了 `kAllMethods`（现在 dispatch 表和 Dart 名单又是一一对应的）。封在 `features/sync/data/mailbox_repository.dart`（`MailboxRepository`：建库 / 解锁 / 交密钥、build / snapshot / ingest、sealMeta / openMeta、pubCursor 三个、peers 三个、rotateDeviceId、retryPending），和 yinxiad 模式用的 `SyncRepository` 分开；二进制过 FFI 的 base64 在这里原样透传，解 / 编在引擎读写文件时做。
- `core/models/sync.dart`：`SyncStatus` 多了 `hasKey / libraryId / retiredDeviceIds`；新增 `MailboxSegment`、`MailboxSnapshot`、`MailboxIngestReport`（继承 `SyncApplyReport`，多 `from / to / rows / skipped`——文件里的行数在 FFI 里叫 `total`，Dart 侧改叫 `rows`，免得盖掉父类的 `total` getter）、`SyncPubCursor`、`SyncPeer`。`Playlist.localOnly`；`PlaylistRepository.create(name, localOnly:)` 和 `setLocalOnly(id, value) → 新 id`（换 id 的规矩见 §19.11）。
- `config/app_config.dart`：`syncMode`（线上值 `sync.mode` = `off / mailbox / yinxiad`；老配置没这个键时配对过 yinxiad 的取 `yinxiad`，其余 `off`）、`syncShareHistory`（缺省 true）、`syncAutoSyncMinutes` 网盘模式缺省 5、夹 2–1440，服务器模式沿用缺省 15、下限 5。
- `features/sync/mailbox_layout.dart`：路径和文件名的拼 / 认（`syncHome` / `libraryDir` / `deviceDir`、`parseSegment` / `parseSnapshot` / `nameOf`），没有任何依赖。WebDAV 的 `syncHome` 可由 `accounts.config.syncHome` 改，缺省 `.yinxia-sync`；Drive 固定 `appDataFolder/yinxia-sync`（`MailboxLayout.googleSyncHome`，第一段是应用数据目录的标记，`gdrive_provider` 按名字一层层找 / 建，§19.5.2 落地注）。
- 用例：`test/features/sync/mailbox_layout_test.dart`（4 条）、`test/features/sync/mailbox_repository_test.dart`（两个真核心经 build → ingest 同步收藏和歌单、发布进度与换设备 id、对端台账与元信息文件、仅本机换 id，4 条）、`app_config_test.dart` 多一条同步模式的缺省与回退。

### 19.13 Dart 文件清单

```
app/lib/features/sources/
  storage_provider.dart  rate_limiter.dart  http_factory.dart  credential_store.dart
  account_repository.dart  root_uri.dart  provider_health.dart  build_secrets.dart
  webdav_provider.dart  gdrive_provider.dart  baidu_provider.dart
  auth/google_auth.dart  auth/baidu_auth.dart
  remote_scanner.dart  media_proxy.dart  track_resolver.dart  offline_cache.dart
  providers.dart                       ← Riverpod：accountRepositoryProvider、mediaProxyProvider（非 autoDispose，活到退出）…
app/lib/core/net/cert_pin.dart         ← 从 sync_server.dart 挪出的指纹逻辑
app/lib/core/net/proxy.dart            ← 网络代理的判定（§19.5.5）：ProxySettings / ProxyRules / 状态行和连不上时的提示
app/lib/platform/system_proxy.dart     ← 只读 Windows 注册表里的系统代理（§19.5.5）
app/lib/features/sync/
  mailbox_engine.dart  mailbox_layout.dart（路径与文件名的拼 / 解析）  sync_trigger.dart
  mailbox_locations.dart（同步位置 = 勾了「用于同步」的账号）  mailbox_files.dart（列 / 读 / 写三个小函数）
  mailbox_setup.dart（创建 / 加入 / 退出，给向导用）  data/mailbox_key_store.dart  data/mailbox_repository.dart
  （现有 sync_engine.dart / sync_server.dart / l2_sync.dart 保留给 yinxiad 模式）
app/lib/ui/settings/sources_page.dart  ← 音乐源管理页
app/lib/ui/settings/sync_wizard.dart   ← 创建 / 加入同步
app/lib/ui/settings/sync_settings_card.dart  ← 改版现有同步卡（已在 ffda9a1 独立出来）
```

**现有代码的改造点**

| 位置 | 改什么 |
|---|---|
| `features/library/data/library_repository.dart` `absoluteTrackPath` | 只对 `kind=local` 的根有意义；远程曲目调用它的地方（歌词 sidecar、转码、改标签、`track_cells.dart`、`album_detail_page.dart`）先判 `isRemote`，按 §19.2 #22 处理 |
| `playback/player_providers.dart` `resolvePath` | 改调 `TrackResolver`（§19.8.2） |
| `features/lyrics/lyrics_sidecar.dart` | 远程曲目：经 provider 读同目录同名 `.lrc`（只读，结果进现有歌词缓存） |
| `config/app_config.dart` | 新键：`sync.mode`（`off`/`mailbox`/`yinxiad`，已配对过 yinxiad 的老用户升级后取 `yinxiad`，其余 `off`）、`sync.shareHistory`、`sources.mergeDuplicates`、`cache.maxBytes`、`cache.autoCacheOnPlay`、`network.proxy.{mode,url}`；`sync.autoSyncMinutes` 网盘模式缺省 5 |
| `main.dart` | 启动 `MediaProxy`；`SyncScheduler` 按 `sync.mode` 选引擎；App 回前台触发同步 |
| `ui/library/folders_page.dart` | 根名显示 `displayName`；远程根带图标 |
| 歌单详情 `_CarryButton` | §19.8.3 |

### 19.14 界面（照 §7.3 网易云风格，令牌走 `YxColors`，列表用 `track_table.dart`）

- **设置 → 音乐源**（新页，取代设置页里现有的「音乐文件夹」卡，卡上只留一个入口）：
  - 「存储账号」：列表（图标 / 名称 / 状态：正常·需要重新授权·连不上）；「添加」→ 选类型（NAS / WebDAV、坚果云、Google Drive、百度网盘）→ 各自的授权流程（§19.6）；每个账号：「用作同步位置」开关、「走代理」开关、重新授权、移除。页尾另有「网络代理」卡（2026-12-10，§19.5.5）。
  - 「音乐文件夹」：本地 + 远程混排，拖拽调优先级；「添加本地文件夹」（现有）/「添加远程文件夹」（选账号 → 目录浏览器，用 `provider.list` 一层层点进去）；每项：显示名、曲目数、上次扫描、启用开关、「同步到其他设备」开关（远程才有）、刷新、移除。`needs_auth` 的项（从别的设备同步来的）显示「在本机授权后可用」+ 授权按钮。
- **设置 → 同步**（改版现有 `ui/settings/sync_settings_card.dart`）：
  - 模式：关闭 / 网盘同步 / yinxiad 服务器（折叠在「高级」里，展开后是现有的配对 UI）。
  - 网盘同步未启用：「启用同步」→ 向导：勾选同步位置 → 检测到已有同步库 → 「加入」（输入口令）/ 没有 → 「创建」（口令输两次 + 提示「忘了只能重新创建」）。
  - 已启用：本机名称、上次同步、立即同步、各同步位置状态、设备列表（名称 / 平台 / 最后出现 / 隐藏）、「本机播放记录不上传」、自动同步间隔、「重新创建同步」「清理旧同步数据」。
  - 没在同步库里（关闭，或网盘模式还没加入）而本机在各位置上还留有自己的设备目录时：一句说明 + 「清理本机留下的同步数据」（和「清理旧同步数据」是同一个动作，2026-12-09 补）。
  - 所有设备没有共同同步位置的风险（2026-12-09 落地，见下方落地注「设备只在别的同步位置上时的提示」）：某台设备所在的同步位置本机现在全都读不到时，在设备列表里它那一行下面写明原因；两台还在出现的设备没有共同的同步位置时，在设备列表前面提示一句。
- **歌单**：新建对话框加「仅本机」复选框；侧栏与详情头部对仅本机歌单显示一个小图标（`Icons.phonelink_lock` 一类，tooltip「仅本机，不同步」）；右键菜单「设为仅本机」（确认文案：「其他设备上的这个歌单会保留，但从此不再同步」）/「开始同步」。
- **曲目行**：来源小标、已缓存标、源不可用时整行降低不透明度（沿用「不可用条目」样式）；右键「下载到本机 / 移除缓存 / 查看所有来源」。
- **下载页**：新增「离线缓存」分区（§19.8.3）。

**落地注（2026-12-04，同步设置卡 / 向导 / 歌单「仅本机」；音乐源页和下载页那两条在阶段 2 / 3 已落）**

- **同步卡**（`ui/settings/sync_settings_card.dart` 整个重写，`settings_page.dart` 的 `SyncSettingsCard(onOpenSources: …)`）：
  - 顶部是 `SegmentedButton<SyncMode>`，**只有「关闭」/「网盘同步」两档**（2026-12-09 阶段 6 收尾；在那之前还有第三档「自建服务器」，现在 yinxiad 收在下面「高级」里）。点哪档就把 `sync.mode` 写进去并让同步相关的 provider 重建（`syncServerProvider` / `syncEngineProvider` / `mailboxEngineProvider` / `mailboxPeersProvider` / `mailboxSetUpProvider` / `syncSchedulerProvider`——AppConfig 是可变对象，不重建界面不会变）。经 yinxiad 同步时两档都不选中（`emptySelectionAllowed`），上面那句说明是「正在经自建的 yinxiad 服务器同步。地址、配对和「立即同步」都在下面「高级」里。」；再点一下已经选中的那档会报「空选」，这时模式不变。
  - **老配置的升级路径不做迁移**：没有 `sync.mode` 但有 `syncToken` 的，`syncMode` getter 按 yinxiad 算——已配对 yinxiad 的老用户升级后照旧经它同步（调度器、自动同步的开关和间隔、「立即同步」都不变），第一次在两档里做了选择才把 `sync.mode` 写进文件（§13.1）。
  - 「网盘同步」那一半看 `mailboxSetUpProvider`（系统安全存储里有没有密钥）：没有 → 一段说明 + 「启用同步」开向导；有 → 「本机名称」（改了出现「保存」）、「上次同步：…」、「立即同步」、每个同步位置一行（`MailboxEngine.lastReport.locations`：✓ 正常 / ✕ 连不上：原因）、设备列表、「本机播放记录不上传」开关（写 `sync.shareHistory` 取反）、自动同步行、「同步位置…」（再开一遍向导：改勾选后本机已在库里、位置上没有别的库 → 走「铺过去」，新勾的位置顺手补上 library.json）、「重新创建同步库」「退出同步」。**引擎每跑完一轮会 `rounds.tick()`**，卡在 build 里 `_trackEngine(ref.watch(mailboxEngineProvider))` 盯着它，收到就 setState + invalidate 设备列表——定时跑的那几轮 widget 本来不会重建。
  - 黄色状态：`engine.unreachable`（所有位置连续 3 轮连不上，§19.10.10）→ `Card` 底色 `YxColors.of(context).warning` 14% 透明 + 一行「所有同步位置都连不上好几轮了…」。`warning` 是这次加进 `YxPalette` 的令牌（亮 `#FFC53D` / 暗 `#E09A1B`）。
  - 设备列表（`mailboxPeersProvider`）：名字 / 「平台 · 上次出现 …」；隐藏的（`hidden`）默认不显示，「显示已隐藏的设备（N）」展开；每行尾部有「不再显示这台设备」/「取消隐藏」（`sync.peers.hide`）。平台名 windows / android / linux / macos / ios 映射成中文。某台设备所在的同步位置本机现在全都读不到时，它那一行下面多一句警告色的说明（见下面「设备只在别的同步位置上时的提示」）。
  - 「高级（自建 yinxiad 服务器）」是一个 `ExpansionTile`，里面就是原来的配对 UI（§6.7 落地注那一套，文案没动）；已配对或在 yinxiad 模式时缺省展开，副标题显示「已配对 · 上次同步 … 证书指纹 …」。在这里配对成功就把 `sync.mode` 切成 yinxiad（「配对上了就按 yinxiad 走」），解除配对时切回「关闭」。**配对还在、但之后在两档里选了「关闭」或「网盘同步」**：配对不清，副标题变成「已配对，当前没有经它同步 · 上次同步 …」，展开后有一句「已经和这台服务器配对，但现在没有经它同步。」和「改用这台服务器同步」按钮（写回 `sync.mode = yinxiad`）——不然只能解除配对再配一次（2026-12-09，阶段 6）。**注意**：`ExpansionTile` 要带自己的 `PageStorageKey`，并且它的内容包在一层独立的 `PageStorage` 里——Expansible 会把「展没展开」按 key 链写进页存储，而设置页的 ListView 本身带 `PageStorageKey('settings-overview')`，不隔开的话展开一次之后卡里每个输入框都会把这个 bool 当滚动位置读出来直接崩（settings_page_test 的配对用例抓到的，`type 'bool' is not a subtype of type 'double?'`）。
- **向导**（`ui/settings/sync_wizard.dart`，`showDialog<SyncWizardResult>`）：第一步列出**全部**存储账号（`mailboxLocationsProvider.locations(includeUnused: true)`），没勾「用作同步位置」的也列；能写的缺省勾上（先按账号上有的标记，一个都没有就全勾）；不能写的（`provider.writeBlocked?.message`，比如升级前连的 Google Drive「需要重新授权」）和没在本机授权的灰着不能选，副标题说明原因。一个账号都没有 → 文案 + 「去连接存储账号」，`SyncWizardResult.openSources` 让设置页切到音乐源页。
  - 「下一步」先逐个探所选位置上的 `library.json`（`MailboxSetupApi.libraryJsonAt`，连不上的这一次挡住不让往下走，下次点「下一步」会重试）：没有一处有、本机也没加入过 → **创建**（口令 ≥ 8 位、输两遍；位置上已有别人的库 / 「重新创建」时要勾「我知道会覆盖…」）；只有一套别人的库 → **加入**（输它的口令，`join` 返回 false 显示「口令不对」；本机已在另一个库里时给一行警告，可以点「改为创建新的同步库」）；不止一套 → 挡住提示只留一套；位置上都没有但本机已加入 → **直接铺过去**（`propagateLibraryJson`，不问口令）。`recreate: true`（设置卡「重新创建同步库」）跳过探测直接走创建 + 覆盖确认。
  - 做成之后把勾选写回账号（`syncLocationToggleProvider` → `AccountRepository.setUseForSync`，只动和现在不一样的），弹出 `SyncWizardResult(done: true, note: 没铺上的位置…)`；设置卡收到后重建 provider、提示「同步已启用，5 秒后做第一轮同步」。
  - `MailboxSetup` 为此抽了接口 `MailboxSetupApi`，多了 `libraryJsonAt` 和 `propagateLibraryJson`（位置上已是另一个库的、连不上的，原样返回不碰）。`SyncLocation` 多了 `useForSync`（缺省 true）和 `writable`；`SyncLocationSource.locations({includeUnused})`。
- **音乐源页**：账号行的 ⋯ 菜单多一项「用作同步位置」/「不再用作同步位置」（`sources_page.dart`；所有账号都能勾，Google Drive 从 2026-12-04 夜起也能当同步位置，§19.5.2 落地注）。改完同样重建引擎 / 设备列表 / 调度器，勾上时 `bump` 一下触发器。
- **歌单「仅本机」**：`syncMode != off` 时才有入口——新建对话框多一个「仅本机（不同步到其他设备）」复选框（`promptNewPlaylist(offerLocalOnly: syncOn)`）；列表行 ⋯ 菜单和详情页顶栏 ⋯ 多「设为仅本机」（确认：「其他设备上的「X」会保留，但从此不再同步」）/「开始同步」。`setPlaylistLocalOnlyFromUi` 封装了 `playlist.setLocalOnly`：**从仅本机改回同步时核心会换一个新 id**，它顺手把 `syncCarryPlaylists` 里的旧 id 换成新的；`PlaylistDetailPage.onReplaced` 把新 id 交回 `AppShell`（桌面端详情内嵌时靠它继续停在这个歌单），push 路由的分支自己 `pushReplacement`。侧栏「歌单」组和列表行对仅本机歌单显示 `Icons.phonelink_lock_outlined`（tooltip「仅本机，不同步」），详情头部的 meta 是「仅本机 · N 首 · …」。
- **调度器顺手修的一处**：`SyncScheduler.start(initialDelay)` 那 5 秒的一次性定时器以前 `stop()` 不取消（到期后看 `isRunning` 再决定，功能上没事），现在记成 `_initial` 一起取消。
- **清理旧同步数据**（2026-12-09，`features/sync/mailbox_cleanup.dart`；规则本身是 §13.1 的默认值，核心没改）：
  - **能删的只有两类**，别的都不碰（`library.json`、`v1/` 本身、不认识的目录、别人的设备目录）：① **以前的同步库** `v1/lib-<旧id>/` 整个目录——重新创建同步库之后留下的；② **本机自己的设备目录** `v1/lib-<id>/devices/<本机的 id>`——退出同步之后留下的（现在的 id 和轮换以前的 id 都算，不删的话其他设备的列表里会一直列着本机）。
  - 「哪个库算以前的」逐个位置判断，不看本机：位置上的 `library.json` 不再指向某个 `lib-*` 目录 → 那里已经不是它的地盘，整个删（别的设备如果还在用那个旧库，要重新加入现在的库——对话框里写明了）；`library.json` 还指着它 → 那里仍是那个库的地盘，别的设备可能还在用，**只删本机自己的目录**。本机正在用的库（系统安全存储里有密钥）永远不整个删。
  - 流程是「扫 → 列清单 → 确认 → 删」：`scanMailboxCleanup(locations, myLibraryId, myDeviceIds, hasKey)` 扫**所有**账号（`locations(includeUnused: true)`，旧数据可能留在后来不再用作同步位置的账号上），没授权 / 不能写 / 连不上的位置进 `CleanupPlan.skipped` 并带上原因，不挡别的位置；设置卡把它们和要删的目录一起列在对话框里（每个位置一行：「「客厅NAS」：以前的同步库（2 台设备的数据），本机自己的目录 2 个」），点「清理」才调 `runMailboxCleanup`。删除逐个目录进行，一个失败不挡后面的，没删干净的进 `CleanupReport.failed`，最后的提示是「已删掉 N 个目录；「X」没删掉：…；「Y」这次没法检查：…」。
  - 三个真网盘的 `StorageProvider.delete` 都是给一个目录整棵删；删完 `stat` 一次，还在就从里往外逐个删（先文件、再目录，深的先），应付只肯删空目录的 WebDAV 实现（用例里用 `FakeStorageProvider.refuseNonEmptyDelete` 模拟）。
  - **删本机的目录要顺手清发布进度**：`CleanupPlan.clearsPublishCursors` 在「没有密钥 + 删的里面有本机在最后加入的那个库里的目录」时为真，`MailboxCleanup.run` 这时调 `repo.clearPubCursors()`（已有的 `sync.pubCursor.clear`）。不清的话，以后重新加入**同一个**库时核心发现 `sync_library_id` 没变、不会自己清进度，而进度指着的那一段文件已经被删了——本机以前的收藏 / 歌单永远不会重新发布（真核心的用例钉住了这一条）。
  - 入口有两个，走同一个 `_cleanupOld`：已加入时卡上「重新创建同步库」旁边的「清理旧同步数据」；不在同步库里时（`mailboxLeftBehindProvider`：配置里 `sync.leftoverCleaned` 为假、系统安全存储里没有密钥、核心还记着一个 `sync_library_id`）在「高级」上面多一段「本机在同步位置上还留着自己的同步数据，其他设备的列表里还会显示本机。」+「清理本机留下的同步数据」。只是把模式切到「关闭」的（密钥还在）不算。各处都检查过且没有可删的（或删干净了）才把 `sync.leftoverCleaned` 记成 true；有位置这次没检查到就先不记，下次进设置页还会提示。`MailboxSetup.leave()` 把这个标记清回 false。
  - 扫描和删除期间卡片显示忙；对话框开着时不占忙状态（卡片上的转圈在对话框后面一直转，用例里 `pumpAndSettle` 也过不去）。
  - 用例：`app/test/features/sync/mailbox_cleanup_test.dart`（对着内存网盘的 5 条：旧库整个删 / `library.json` 还指着旧库时只删本机的 / 退出后的清理和发布进度 / 跳过的位置 / 服务器不肯整棵删；对着真核心的 1 条：退出 → 清理 → 重新加入同一个库会把以前的变更重新发布）、`settings_page_test.dart` 的同步卡 2 条（清单和确认、退出后的提示和「清理过」）、`app_config_test.dart`、`mailbox_layout_test.dart`。
  - **没验证的**：只对着内存网盘和真核心跑过；没有对真实的 WebDAV / Google Drive / 百度网盘删过东西（三种服务对「删一个非空目录」的实际行为只有代码层面的把握），也没有在真窗口里看过这个对话框。
- **设备只在别的同步位置上时的提示**（2026-12-09；核心是迁移 008，§19.3 落地注；Dart 是 `features/sync/mailbox_peer_hint.dart`、`mailbox_engine.dart` 的 `mergePeerLocations` 和设置卡的 `_peersSection`；什么时候提示是 §13.1 的默认值）：
  - **台账先记下「在哪些位置上见过这台设备」**。投递箱里位置之间不转发，本机读不到的位置上有什么无从知道，所以能记住的只有「本机在哪些位置上见过它的目录」：`sync_peers.locations` 是一个 JSON 数组（账号 id），`sync.peers.list` 每项带 `locations`，`sync.peers.touch` 认可选的 `locations`（整组替换，`[]` 清空，不传不动）。
  - 引擎每轮拉取时维护它（`_pull` 里列各个位置的 `devices/` 之后）：**这一轮列到了设备目录的位置**才改写记录——在那里见到就加上、没见到就删掉；列目录失败的和根本没去列的（连不上、没授权、没勾「用于同步」）这一轮不下结论，那里原先记着的原样保留（`mergePeerLocations(known, seen, checked)`），断一次网不会把记录冲掉。已经在台账里的对端在读它的文件之前先 `touchPeer(locations:)`，记失败只打一行日志、不挡这一轮的拉取；新看到的对端照旧等读到元信息文件才建行（空目录不留行），这时一并写 `locations`。换同步库（`sync.key.set` 带不同的 libraryId）时整张 `sync_peers` 清空，记录跟着没了。
  - **单台设备的提示**（`peerLocationHint`）：对端没隐藏、30 天内出现过（`kPeerActiveWindow`，和整理分段时「近 30 天出现过的对端」同一个窗口）、台账里记着至少一个位置，而这些位置**本机现在全都读不到**（`locationUnreadable`）→ 在设备列表里它那一行下面用警告色写一句，按原因分四种：
    - 账号在、凭证没了：「本机还没授权「X」，收不到这台设备的更新。」
    - 账号上没勾「用作同步位置」：「本机没有把「X」用作同步位置，收不到这台设备的更新。」
    - 用作同步位置、上一轮连不上：「本机这次连不上「X」，收不到这台设备的更新。」（看的是上一轮的账 `MailboxEngine.lastReport`）
    - 账号已经从本机移除：「本机已经移除了这台设备所在的同步位置，收不到这台设备的更新。」——账号 id 是核心生成的一串 UUID，账号删了就对不上名字，所以这一句不带位置名。
    
    几个位置都读不到时按账号顺序取第一个还叫得出名字的（已移除的排最后，「没授权」「没用作同步位置」比「账号已经移除了」更有可操作性）。读得到其中任何一个位置就不提示；还没跑过一轮（没有账）时「授权了、勾了用于同步」算读得到。
  - **两台设备没有共同的同步位置**（`splitLocationsHint`）：两台都 30 天内出现过、没隐藏、各自记着的位置都不为空且没有交集 → 设备列表前面一句「按本机看得到的位置：「A」只出现在「N」、「Q」，「B」只出现在「G」。它们没有共同的同步位置，互相看不到对方的改动。」（只报按设备顺序的第一对；没有名字的设备叫「未命名设备」）。它们互相看不到对方的改动，哪怕本机两处都看得到。措辞留余地，是因为依据只有本机看得到的位置——它们也许还共用着一个本机没加的位置；记着的位置里有本机已经移除的账号（叫不出名字）时干脆不下结论。这一句不看位置现在读不读得到。
  - **设置卡怎么拿到「本机现在读得到哪些位置」**：`mailboxAllLocationsProvider`（全部账号当同步位置看的样子，含没勾「用于同步」的；没授权的 `provider` 为 null），不是网盘模式时为空列表。账号可能在别的页面上增删过，所以每轮同步（`_onRound`）和手动刷新连接时都 invalidate 它。上一轮的账取 `_listened?.lastReport`。用例里不是网盘模式时它是空列表；是网盘模式而用例既没覆盖它、也没有核心时，它进错误状态，设置卡按「没有账号」继续画（`valueOrNull`）。
  - 用例：`app/test/features/sync/mailbox_peer_hint_test.dart`（9 条纯函数：四种读不到的原因、按账号顺序挑原因、读得到一个就不提示、隐藏 / 超过 30 天 / 没记位置不提示、成对提示的三种情况和「叫不出名字不下结论」）；`mailbox_engine_test.dart` 多 1 条（两个位置、三台设备：A 只往 NAS 发布、C 只往 U 盘发布、B 两处都用 → B 的台账里 A 记 `['acct-nas']`、C 记 `['acct-usb']`；U 盘离线时记录不动；U 盘回来、上面已经没有 C 的目录 → 记录清空、台账行留着；C 重新发布 → 记回来）和 `mergePeerLocations` 2 条；`settings_page_test.dart` 的同步卡多 1 条（没授权的那一句在那一行下面、成对的那一句在列表前面、点「立即同步」后出现「这次连不上」的那一句）。核心：`test_migrations.cpp` 多 1 条（v7 里已有一台设备的行，升级到 v8 后行还在、新列是 `[]`），`test_sync_mailbox.cpp` 里 `listPeers` / `sync.peers.list|touch` 对 `locations` 的往返和形状不对回 `invalid_arg`。
  - **没验证的**：界面只在 widget 用例里看过，没在真窗口里看过；引擎只对着内存网盘和真核心跑过，没有对真实的 WebDAV / Google Drive / 百度网盘跑过。
- **刻意没做**：从「加入歌单…」对话框里就地新建的那个入口没加「仅本机」复选框（按同步歌单建，要仅本机去歌单页菜单改）。

### 19.15 与现有代码的关系

| 现有 | 处理 |
|---|---|
| `sync::applyChanges` / 挂起队列 / `track_identity` / change_log / 分数索引 | 复用；只加 `peerCursor`、`detach`、`roots` 实体、`root:` 身份 |
| `sync::pullChanges` | `sync.mailbox.build` 内部复用 |
| meta `sync_pull_cursor` / `sync_push_cursor` | 只给 yinxiad 模式 |
| `features/sync/sync_engine.dart` / `sync_server.dart` / `mdns_discovery.dart` / `l2_sync.dart` | 保留，`sync.mode=yinxiad` 时用 |
| `SyncScheduler`、`SyncReport` | 复用 |
| `server/`（yinxiad） | 不动；文档里降为可选 |
| 备份 / 恢复（§6.9） | 复用；加 `localOnly` 字段 |
| 本地扫描器、文件夹监视 | 不动，只服务 `kind=local` |

### 19.16 分阶段实施与验收

每个阶段一个或几个提交（`feat(sources): ...（FR-7.x）` / `feat(sync): ...（FR-8.x）`），阶段内先核心 + 用例，再 Dart + 用例，最后 UI。**每阶段结束在本节对应条目后补「落地注」**，并更新 handoff.md。

| 阶段 | 范围 | 完成标准 |
|---|---|---|
| **1 存储源 + WebDAV + 远程扫描 + 播放** | 迁移 005；`account.* / library.addRoot|updateRoot|roots / library.scan.extensions|remote.*`；`sparse_stream`、tag_reader / cover_extractor 的流入口；Dart `storage_provider`、`credential_store`、`http_factory`、`cert_pin`、`webdav_provider`、`remote_scanner`、`media_proxy`、最简 `track_resolver`（无去重、无缓存）；音乐源页（账号 + 远程文件夹） | Windows 与 Android 上各挂一个 DSM WebDAV 文件夹（≥ 500 首，含 MP3 / FLAC / M4A，含中文路径）：扫描完成、封面正常、能播能拖进度；断网后播放报错跳下一首不崩；重扫只处理变化的文件；半截取消不删曲目 |
| **2 选源 / 去重 / 离线缓存** | `group_key` + 回填；`dedupe` 查询；`library.tracks.alternates`；`track_cache` + `cache.*`；`offline_cache`；随身携带钉住；曲目行标记；下载页缓存分区 | 同一张专辑放本地 + WebDAV 两处：列表只显示一份；拔网线后播放走本地；缓存超限按 LRU 淘汰；钉住的不被淘汰 |
| **3 Google Drive** | `gdrive_provider`、`google_auth`（桌面回环 + PKCE；Android 经 Google Play 服务授权）；代理设置；构建期密钥接入 CI | 两端授权、挂 Drive 文件夹、扫描、播放；令牌过期后自动续；代理关掉时给出明确错误 |
| **4 投递箱同步 + 仅本机** | 迁移 006；`sync/crypto`、`sync/clock`、`sync.mailbox.*`、`sync.library.*`、`peerCursor`、`detach`、`roots` 实体、`root:` 身份；Mbed TLS 全平台编；Dart `mailbox_engine`、`sync_trigger`、同步向导与设置页改版；歌单仅本机 UI | 两台设备 + 两个同步位置（WebDAV + Drive）：A 收藏 / 建歌单 / 拖顺序 → B 一轮内出现；关掉一个位置仍能同步；A 设歌单仅本机 → B 保留副本且之后互不影响；仅本机 → 同步 后 B 出现新歌单；口令错误无法加入；A 挂的 Drive 文件夹在 B 上显示为待授权、授权后可播 |
| **5 百度网盘** | `baidu_provider`、`baidu_auth`（设备码）；百度源播放卡顿提示 | 授权、扫描、缓存、作为同步位置读写；直接播放能用（慢可接受）。**2026-12-04 代码完成**（下方落地注），完成标准一条都还没验——没有应用凭证 |
| **6 收尾** | 设置页把 yinxiad 收进「高级」；老用户升级路径（`sync.mode` 迁移）；文档与 handoff。**2026-12-09 代码完成**（下方落地注） | 已配对 yinxiad 的老配置升级后行为不变 |

#### 阶段 1 落地注

- `core/src/db/migrations/005_storage_sources.sql` 新增账号表、根目录与曲目字段和阶段 2 预留的缓存表。旧根继续按本地根使用。`roots.last_scan_at` 记录远程扫描成功结束的毫秒时间，可执行启动扫描的六小时间隔。WebDAV 账号与根校验在 `core/src/ffi/handlers_sources.cpp`，根 URI 必须匹配账号地址与编码后的目录。移除账号会把所挂的根标为待授权，重新连接同一地址并选回同一目录会复用根 ID。
- `core/src/scan/remote_scan.cpp` 复用本地增量比对和入库。Dart 的 `remote_scanner.dart` 按 500 条提交目录清单，按存储源并发上限取探针。核心用 `meta/sparse_stream.cpp` 把探针交给 TagLib，按扩展名识别格式。音频探针三轮、总量 8 MB，单目录封面上限 2 MB。扫描取消或目录读取失败时保留此前的曲目。远程文件保存毫秒时间戳供曲库比较。内容指纹、曲目组键计算和缓存由后续阶段实现。
- `features/sources/webdav_provider.dart` 逐目录请求 `PROPFIND Depth: 1`，检查同源、根前缀和目录自身状态。支持 Basic、Digest、HTTP 429 退避，以及 `PUT → MOVE` 写入。HTTPS 首次连接固定证书 SHA-256，之后联网时逐连接校验；允许明文须在表单勾选。WebDAV 与 yinxiad 共享 `core/net/cert_pin.dart` 的指纹格式。本阶段的请求调度按账号间隔发放，WebDAV 默认每秒 8 次，坚果云预设 2 次。系统及手动代理设置留到阶段 3（**2026-12-10 已落地**，§19.5.5）。

#### 阶段 2 进行中（2026-12-03）

- `db/track_identity.{h,cpp}` 增加 §19.9 的 group_key 算法（来源 / 内容 / 元数据指纹优先级；全角 ASCII、ASCII 大小写与空白归一化）及每批 500 行的 NULL 回填。`repo_tracks.cpp` 在扫描写入与标签编辑时维护 group_key；`CoreContext::openDatabase()` 迁移后执行幂等回填。
- `library.tracks.query` 接受 `dedupe`，按有效缓存、根 priority、码率和 id 选代表曲目；`library.tracks.alternates` 返回同组候选。Dart 全库 / 专辑 / 艺术家列表默认从 config `sources.mergeDuplicates`（缺省 true）传入该参数；`TrackResolver` 依候选顺序检查本地存在性与远程账号状态。
- 专辑 / 艺术家查询也支持 dedupe；新增 `library.tracks.alternates` Dart 仓库接口。`repo_favorites` 以 group_key 判断收藏状态，列表每组只呈现一个代表，取消时为组内活跃收藏行逐条写墓碑；`favorite.set` 对同组重复设置保持幂等。
- 离线缓存已有 `cache.*` FFI 和 `features/sources/offline_cache.dart`：下载到 `.part` 后校验长度再改名，索引由核心维护，LRU 超限优先淘汰未钉住项；播放先查缓存，自动缓存可选；网络限制尊重 Wi-Fi-only。曲目行显示来源 / 缓存状态，右键可缓存或移除缓存，下载页展示用量与清理入口，随身携带开关会钉住远程曲目缓存，已配置 yinxiad 时也保留原来的随身携带入口。
- `app/test/features/sources/offline_cache_test.dart` 使用真核心和内存存储源覆盖成功下载、命中缓存、移除缓存，以及长度校验失败时清理 `.part` 且不登记索引。阶段 2 尚未完成：重编核心 DLL 后，音乐源测试共 7 项通过，含这两条用例；播放、断网回退、缓存淘汰与歌单钉住仍需端到端 / 人工验收。Google Drive 的阶段 3 进度见下方落地注。
- 凭证走 `yinxia/credentials` 通道。Windows 用 Credential Manager，Android 用 Keystore 的 AES-GCM 密钥和 `noBackupFilesDir` 的原子密文文件，iOS 用系统钥匙串（2026-12-09 补，`app/ios/Runner/CredentialStore.swift`，design.md §20.4）。三端共用 Dart `CredentialStore` 接口。此阶段用原生实现替代设计初稿里的 `flutter_secure_storage`，依赖新增 `xml`。SQLite 保存地址、身份与证书指纹，密码存于上述系统凭证存储。三端都要求 id 是 36 位十六进制加连字符（账号 id 是 UUID）。
- `media_proxy.dart` 在第一次远程播放时绑定随机 IPv4 回环端口，使用随机令牌和曲目 ID。支持 GET、HEAD、单 Range 和上游建流错误的 502 响应。WebDAV 忽略 Range 时按流丢弃所需前缀再送请求的区间，远距离跳转取决于上游速度。远程同名 UTF-8 LRC 为只读，沿用现有歌词解析及 provider 生命周期。远程曲目隐藏文件改标签、转换格式与保存歌词入口。
- 入口为设置页「音乐源」。远程页可连接账号、逐层浏览文件夹、挂载和扫描远程根；本地目录仍用原卡片。启动扫描先本地、后到期的远程根。重扫和取消可从音乐源页操作。优先级拖拽、代理开关和同步位置开关随对应阶段补齐（代理开关 2026-12-10 补齐，§19.5.5）。
- 主要回归用例见 `core/tests/test_ffi_scan.cpp`、`core/tests/test_sparse_stream.cpp`、`app/test/features/sources/`。真实 DSM、Windows 和 Android 的 500 首验收仍按阶段表执行。进入 Drive 和百度适配器前仍须完成 §19.18 对应的账号与设备实测。

#### 阶段 3 Windows 首版（2026-12-03）

- 「设置 → 音乐源 → 连接 Google Drive」选择 Google Cloud 导出的桌面 OAuth JSON。 `google_auth.dart` 用 Windows 默认浏览器、IPv4 回环回调、随机 state 和 PKCE S256 换取令牌。SQLite 存账号邮箱与显示名，OAuth 客户端信息及 refresh token 保存在 Windows 凭证管理器。访问令牌只驻留内存，即将过期时刷新，HTTP 401 后刷新并重试一次。账号行提供重新授权入口。
- `gdrive_provider.dart` 通过 Drive v3 分页浏览「我的云端硬盘」，用文件夹 ID 建根（缺省优先级 30），同一目录同名项生成独立路径并保留原显示名。扫描把文件 ID 存入 `tracks.locator`，播放和探针用 ID 走 `files.get?alt=media`。区间请求必须收到与曲库大小吻合的 HTTP 206，文件变更后可重扫。已接入原有本机媒体代理和离线缓存。
- Windows 首版采用用户导入的客户端，网络当时只用 Dart 支持的代理环境变量——**应用内代理设置 2026-12-10 落地**（跟随系统 / 手动填写 / 不使用，加每个账号的「走代理」开关，§19.5.5）。Android Google Play 服务授权（2026-12-04 落地，见下一节）、CI 内置客户端、共享云端硬盘、快捷方式和投递箱留后续。授权范围当时只请求 `drive.readonly`；2026-12-04 夜起为了当同步位置同时申请 `drive.appdata`（§19.5.2 落地注），升级前连的账号要重新授权一次。
- Windows 通过 `desktop_host.cpp` 的 `openGoogleAuthorization` 调用系统默认浏览器；系统返回打开失败时显示错误码。音乐源页保留授权失败提示，可区分回调端口、Google 网络或 TLS 请求和 Windows 凭证保存失败。提示不含 OAuth URL、令牌或客户端密钥。
- OAuth 客户端单独启用 HTTP 响应解压，令牌 POST 携带准确的 Content-Length；换码测试从真实回环回调开始，由假令牌端点校验 PKCE 和表单参数，并返回 gzip JSON。音频 Range 请求继续按原字节处理。
- 音乐源选目录窗口区分「添加整个 My Drive」和「添加当前文件夹」。扫描结果留在页面，显示扫描的根、找到的音频数，或在零匹配时显示访问到的子目录和文件数。Drive 回归用例覆盖 `musice/王菲/歌.mp3` 递归入库及文件 ID 保存。
- 若 My Drive 根目录列表找不到目标，请在选目录窗口「粘贴 Drive 文件夹链接」。适配器从 `drive.google.com` 文件夹路径提取 ID，用同一个已授权账号读取目标元数据，若链接指向文件夹快捷方式则查询目标并以目标 ID 入库。Drive 列目录及读文件时附加共享云端硬盘支持参数。账号列表显示授权邮箱，方便核对网页账号。链接只传递文件夹 ID，因此仅凭资源密钥获得访问权限的文件夹需先给该账号授权。
- 统一入口叫「音乐库」，顶栏提示为「搜索音乐库」。曲目表与窄屏歌曲行共用 `trackSourceCaption` 显示「本机」「Google Drive」「WebDAV」等来源。已缓存的远程曲目保留原来源，额外显示「已缓存」。
- Windows「设置 → 下载目录 → 更改目录」保存 `download.dir`，重启后由 `main.dart` 应用到普通下载。已完成的下载仍留在原目录。离线缓存独立存于应用数据下的 `cache/audio`，界面显示实际路径；`cache.autoCacheOnPlay` 默认开启，已明确关闭的配置仍有效。远程播放时在后台缓存，之后优先读已完成的缓存；曲目菜单提供「缓存到本机」和「移除离线缓存」。调整自动缓存开关不会重建播放代理。
- Windows「设置 → 离线缓存 → 更改目录」验证选定目录内的 `YinxiaCache/audio` 可写，保存 `cache.dir`，也可点「恢复默认」。`features/sources/providers.dart` 保留当前会话的目录，重启后 `OfflineCache.reconcile()` 按新目录校对 SQLite 索引。旧文件留在旧目录，缓存不自动迁移，播放时可按需重新缓存。普通下载路径独立保存。本机播放与远程直读的缓存故障回退沿用 `TrackResolver`。
- Windows 下载与离线缓存的目录选择在 `ui/settings/settings_page.dart` 共用冲突检查。下载目录不能与缓存所选父目录或实际存放目录相同，恢复默认时也检查实际默认缓存路径。优先比较已保存的待重启配置，未自选时用默认目录；比较时规范化路径、解析已有目录的链接，并忽略 Windows 路径大小写。遇到冲突保留原设置并提示另选。设置页用例覆盖两种更改顺序和恢复默认。
- 「音乐源」在 `SettingsPage` 的内容区内打开，桌面侧栏、顶栏和播放栏保持可见；返回后恢复设置列表的滚动位置。 `sources_page.dart` 分别显示存储账号和远程文件夹，按显示名、来源和曲目数展示。远程根的扫描与移除入口集中在此页，设置里的音乐目录只列本机文件夹。

#### 阶段 3 Android 授权（2026-12-04，待注册客户端 + 真机）

- Android 上「设置 → 音乐库 → 连接 Google Drive」落地，复用桌面的文件夹选择、分页扫描、媒体代理和离线缓存。`features/sources/google_auth.dart` 新增 `GoogleTokenSource`（`token({forceRefresh, staleToken})`、`revoke(account)`、`available()`）、`GoogleAccessToken` 和实现类 `GooglePlayAuth`（通道 `yinxia/google_auth`）。原生侧是 `android/app/src/main/kotlin/com/yinxia/yinxia/GoogleAuthBridge.kt`，用 `com.google.android.gms:play-services-auth:22.0.0` 的 `Identity.getAuthorizationClient(activity).authorize(AuthorizationRequest(drive.readonly))` 拿访问令牌；`MainActivity` 负责创建 / 释放并把 `onActivityResult` 转给它。
- **代码里没有 client ID**。Google 按「包名 `com.yinxia.app` + 签名证书 SHA-1」认 App，所以用之前要在放桌面客户端的那个 Google Cloud 项目里再建一个 **Android 类型的 OAuth 客户端**（包名 `com.yinxia.app`，证书指纹填签名证书的 SHA-1；同意屏幕照旧包含 `drive.readonly` 和测试用户）。SHA-1 用 `keytool -list -v -keystore <keystore> -alias <alias>` 取：debug 包是 `%ANDROID_USER_HOME%\debug.keystore`（别名 `androiddebugkey`，口令 `android`），release 包是 `android/key.properties` 或 `YINXIA_KEYSTORE*` 指的那把钥匙。没注册、或签名和登记的对不上时，原生侧报 `developer`，页面提示「此安装包的包名或签名没有在 Google Cloud 注册」。
- 通道契约：`available` → Boolean（有没有 Google Play 服务；没有的机型 Dart 侧不显示入口，版本太旧算有）；`authorize {clearToken?}` → `{accessToken}`，需要用户点同意时原生侧用 `startIntentSenderForResult`（请求码 `0x5903`）拉 Google 的界面，回来经 `MainActivity.onActivityResult` → `getAuthorizationResultFromIntent` 取结果；错误码 `cancelled` / `network` / `update` / `unavailable` / `developer` / `failed` / `busy`，Dart 侧映射成 `StorageException`（`network`→`offline`，`unavailable`→`unsupported`，其余→`authRequired`）。`revoke {account}` → null，失败也回 null。
- `AccountRepository` 构造多了 `googlePlay` 和 `driveEndpoint`（测试指到回环假服务）；`AccountRepository.production` 在 Android 上传 `GooglePlayAuth()`，`providers.dart` 和 `main.dart` 都用它。`connectGoogleOnDevice({reconnect})`：要令牌 → 用它调 Drive `about` 认账号 → `account.upsert`（和桌面一样按邮箱去重、`useForSync=false`）→ 凭证只写占位 `(username: 'google-play', password: '{}')`，令牌不落盘。`providerFor` 看到占位凭证就用 `_googlePlayProvider`；桌面仓库碰到占位凭证（库从手机搬到了电脑）提示「在另一台设备上授权的，请重新授权」。重新授权换了账号同样报「请选择原来的 Google 账号」；`remove` 先 `revokeAccess` 再删本地记录，免得下次「连接」不声不响回到同一个账号。
- 令牌缓存：`AuthorizationResult` 不带有效期，按 50 分钟算；到期前一分钟起再调 `authorize`（已授权过时不弹窗），并把旧令牌作为 `clearToken` 传下去先清 Google Play 服务的缓存；Drive 回 401 时 `forceRefresh: true` 走同一条路。同一时刻只发一次请求。
- `sources_page.dart` 的「连接 Google Drive」和账号行「重新授权」按 `googleDriveSupportedProvider` 显示：Windows 恒显示；Android 等 `available` 查完，有 Google Play 服务才显示。页面按 `repo.onDeviceGoogle` 分叉，Android 不选 JSON、不开浏览器，提示「请在弹出的 Google 窗口中完成授权」。
- 用例：`app/test/features/sources/google_play_auth_test.dart`（假通道：令牌 / 有效期、`clearToken`、错误码映射、通道缺失、`available`、`revoke`）和 `account_repository_google_play_test.dart`（真核心 + 假 `GoogleTokenSource` + 回环假 Drive：连接落账号与占位凭证、过期换令牌、401 强刷、换账号被拒、移除撤销、无 GMS、桌面仓库遇到占位凭证）。
- 刻意没做：账号预选（`AuthorizationRequest.setAccount`）——多账号设备上重新授权靠邮箱校验拦住换账号；应用内代理设置当时留后续（**2026-12-10 已落地**，§19.5.5；手机上读不到系统代理，要用代理选「手动填写」）；构建期密钥（`build_secrets.dart`）只给百度网盘用，Google 走用户现选的 OAuth JSON（阶段 5 落地注）。
- **待真机验收**（有 GMS 的设备，先按上面注册客户端）：首次授权弹账号选择与同意页；挂文件夹、扫描、播放；放一小时后再播（令牌过期自动续取，不弹窗）；「移除账号」后重新连接要再走一次同意页；重新授权时选另一个账号被拒；在系统设置的账号里撤销本应用访问后播放报待授权、「重新授权」能恢复；没有 GMS 的机型 / 模拟器不显示入口。

#### 阶段 4 代码完成（2026-12-04，六步全部落地，剩真机验收）

阶段 4 拆成几个提交，每一步先核心 + 用例：

1. **加密与逻辑时钟** ✅：`sync/crypto`、`sync/library`、`util/base64`、Mbed TLS 全平台编（§19.10.3 / §19.10.4），`sync/clock`（§19.10.9）。
2. **迁移 006 + 仅本机歌单** ✅：`local_only`、`detach`、`playlist.setLocalOnly`、`sync_peers` 与 `peerCursor`（§19.3 / §19.11）。
3. **投递箱核心** ✅：`sync/mailbox.{h,cpp}` 的分段 / 快照 / 合并、元信息文件、发布进度、对端台账、换设备 id，16 个 FFI 方法和 `sync.status` 的扩展（§19.10.5 / §19.10.6 / §19.10.8 / §19.12）。
4. **`roots` 实体与 `root:` 身份** ✅：§19.10.7（迁移 007、根的墓碑、id 冲突收敛）。别的设备能看到这台设备挂了哪些远程文件夹。
5. **Dart 常量 / 模型 / 配置 / 引擎与触发** ✅（两个提交）：`core_methods.dart` 常量、`core/models/sync.dart` 模型、配置键 `sync.mode` / `sync.shareHistory`（§19.12 落地注）；`mailbox_layout.dart`、`mailbox_engine.dart`、`mailbox_locations.dart`、`mailbox_files.dart`、`mailbox_setup.dart`、`sync_trigger.dart`，调度器按模式选引擎（§19.10.10 落地注）。用例 `mailbox_engine_test.dart` 等。
6. **界面** ✅：同步向导（`ui/settings/sync_wizard.dart`）、设置页同步卡改版（模式三选一、位置状态、设备列表、黄色状态）、音乐源页「用作同步位置」、歌单「仅本机」的入口和标识（§19.14 落地注）。

7. **Google Drive 当同步位置** ✅（2026-12-04 夜）：`gdrive_provider.dart` 加应用数据目录（`appDataFolder/…`）的列 / 建 / 写 / 删，桌面授权和 Android `AuthorizationRequest` 都加 `drive.appdata`，升级前连的账号提示重新授权（§19.5.2 落地注）。

代码侧到此全部落地：`ctest` 638 条、`flutter test` 659 条全过。**下面表里阶段 4 的完成标准（两台设备 + 两个同步位置那一串）还没有真机验过**，已列进 handoff.md「待人工验收」；在验过之前不要把阶段 4 标成「已验收」。Google Drive 当同步位置的代码已落地，但**没对真的 Google Drive 写过一个字节**（用例是回环假服务）——验收可以先用两个 WebDAV 位置，Drive 位置单独验一次。

#### 阶段 5 百度网盘（2026-12-04，代码完成；没有应用凭证，一行都没对真接口验过）

- 核心：`account.upsert` 认 `kind=baidu`（身份 = uk，`config` 只有 `appName`），`library.addRoot` 校验 `baidu://<uk>/<编码后的 locator>`，百度根优先级 40（`core/src/ffi/handlers_sources.cpp`，用例 `test_ffi_accounts.cpp`）。
- Dart：`features/sources/baidu_provider.dart`（列目录 / 递归枚举 / stat / dlink 区间读 / 建目录 / locateupload + 单步上传 / 删除、errno 归类、限流）、`baidu_auth.dart`（设备码：申请、轮询、取消、一次性 refresh_token）、`build_secrets.dart`（构建期 AppKey / SecretKey / 应用名）、`root_uri.dart` 的 `baiduRootUri`、`MailboxLayout.syncHome` 对 baidu 回 `yinxia-sync`。`AccountRepository` 加 `connectBaidu` / `_saveBaidu` / `_baiduProvider`（令牌缓存、单飞续期、新 refresh_token 先落盘），`providerFor` / `addFolder` 认 baidu，`baiduConfigured` 给 UI 判断入口。接口细节、和设计初稿的差别、没验证的事都在 **§19.5.3 落地注**。
- UI：音乐源页多一个「连接百度网盘」（`OutlinedButton`，没带应用配置的构建里禁用并显示「此构建未配置」）→ `_BaiduCodeDialog`：打开就申请设备码，大字显示用户码 + 「授权码 5 分钟内有效」，用原生 `DesktopHost.openUrl` 打开 `https://openapi.baidu.com/device`（打不开就提示手动打开），轮询到用户在网页上确认为止；关掉对话框 = 取消；出错留在对话框里给「重试」。账号行显示 `/apps/<应用名>`，菜单里有「重新授权」（换了账号会被拒）；「添加文件夹」对话框从应用根往下点，根那层的按钮叫「添加整个应用目录」，路径栏起点是「我的应用数据/<应用名>」。扫描完成且找到音频时多一句「百度网盘非会员下载限速，直接播放可能卡顿，建议先缓存到本机」。同步向导的位置列表认百度（图标 + 名字）。
- 原生：通道 `yinxia/desktop` 新增 `openUrl {url}`（Windows `desktop_host.cpp` / Android `MediaBridge.kt`），白名单只放 Google 授权页和百度设备页两个前缀（2026-12-08 起还放行发现页「查看来源」的两个曲源页面，见 §6.4 落地注）；`openGoogleAuthorization` 保留并共用这张白名单。
- 构建：`app/dart_defines.local.json`（gitignore）+ `dart_defines.example.json`（空模板）；两个本机构建脚本有这个文件才传 `--dart-define-from-file`；CI 从 secrets `YINXIA_BAIDU_APP_KEY / YINXIA_BAIDU_SECRET_KEY / YINXIA_BAIDU_APP_NAME` 生成。
- 用例：Dart 24 条新的（provider 10、auth 4、仓库 8 + 根路径 2）+ 音乐源页 2 条；核心 2 条。`ctest` 640、`flutter analyze` 干净。
- **用户要做**：pan.baidu.com/union 建应用（需实名认证；要当同步位置的话还得确认应用有上传权限），把 AppKey / SecretKey / 应用名填进 `app/dart_defines.local.json`，重新打包。然后按 handoff.md「待人工验收」的阶段 5 那一串验。

#### 阶段 6 收尾（2026-12-09，代码完成；只剩老配置升级的真机验收）

- **yinxiad 收进「高级」**（`ui/settings/sync_settings_card.dart`，§19.14 落地注「同步卡」）：卡顶上的选择从三档改成「关闭」/「网盘同步」两档，第三档「自建服务器」没有了。自建的 yinxiad 服务器只在「高级（自建 yinxiad 服务器）」里配对，配对成功就把 `sync.mode` 切成 yinxiad；这时两档都不选中，卡上那句说明写的是「正在经自建的 yinxiad 服务器同步。地址、配对和「立即同步」都在下面「高级」里。」。
- **改回去的入口**：以前靠第三档切回 yinxiad，现在配对还在、模式却是「关闭」或「网盘同步」时，「高级」里多一句「已经和这台服务器配对，但现在没有经它同步。」和按钮「改用这台服务器同步」（副标题也写成「已配对，当前没有经它同步 · …」）。「立即同步」不受模式影响，照旧能用。
- **老用户升级路径：不迁移，按配置推**。`sync.mode` 是多源音乐库才加的键，0.3.0 及更早的配置文件里没有；`AppConfig.syncMode` 的 getter 在没有这个键时看 `syncToken`——配对过就按 yinxiad 算，没配对过按「关闭」算。所以已配对 yinxiad 的老配置升级后不用做任何事：调度器照旧起来、自动同步的开关和间隔不变（服务器模式缺省 15 分钟、下限 5）、「立即同步」照旧。没有写回式的迁移步骤（没有「升级时把推导出来的值写进文件」这一步）：少一步可能失败的写盘，推导结果每次都一样；用户第一次在两档里做了选择，`sync.mode` 才落盘。这是 §13.1 的默认值。
- 用例：`app/test/config/app_config_test.dart` 里早就有「老配置按有没有配对过推」那条（getter）；`settings_page_test.dart` 的同步卡多 1 条，拿一份 0.3.0 样子的配置文件（有地址和 token、没有 `sync.mode`）走界面：两档都没选中、「高级」是「已配对」、调度器已经跑过启动那一轮 → 点「关闭」：`sync.mode` 落盘成 off、token 还在、调度器没了、出现「改用这台服务器同步」→ 点它：又是 yinxiad，调度器重新起来。原来断言「有第三档」的那句改成「没有第三档」。
- 文档：§19 开头、§19.14、§13.1、handoff.md。
- **没验证的**：两档都不选中时选择控件在真窗口里长什么样（空着的分段按钮是否让人困惑）没看过；「拿真的 0.3.0 配置覆盖升级」只在用例里用一份照着旧格式手写的文件试过，步骤在 handoff.md「待人工验收」第 34 条。

### 19.17 测试策略

- **C++（core/tests）**：
  - `test_sparse_stream.cpp`：用 `core/tests` 现有音频夹具，只给头尾 chunk → 标签与真实读取一致；故意少给 → 返回 need 区间；超上限 → fallback。
  - `test_scan_remote.cpp`：begin / diff / parse / finish 全流程；`complete=false` 不打墓碑；`locator`、`group_key` 落库。
  - `test_root_uri.cpp`、`test_group_key.cpp`（含全角、空白、时长分桶边界）、`test_dedupe_query.cpp`。
  - `test_sync_crypto.cpp`：往返；错密钥 / 改 AAD / 改一个字节都失败；PBKDF2-HMAC-SHA256 已知向量（RFC 7914 §11）。
  - `test_local_only.cpp`：仅本机歌单的写入不进 change_log；`detach` 后入站变更全 stale；仅本机 → 同步换新 id；备份带着走但不回声；`peerCursor` 只往前走、整批回滚时不动。
  - `test_sync_mailbox.cpp`：build → ingest 往返；重复 ingest 幂等；快照 + 后续分段等价于全量分段；`local_only` 不出现在 build；整份回滚；密钥与头校验；元信息文件；发布进度与换设备 id；FFI base64 往返（共 8 条，2026-12-04）。
  - `test_sync_roots.cpp`：handler 只在定义变了时发布远程根、不带凭证、本地根不发布、移除写 delete + 墓碑；apply 的 ready / needs_auth / LWW / 墓碑 / 三种删除；同一个文件夹两个 id 收敛到一个；`root:` 身份与收藏往返（4 条，2026-12-04，§19.10.7）。
  - `test_sync_clock.cpp`：floor 单调；远端超前 > 24h 被夹住。
- **Dart（app/test，镜像 lib/）**：
  - `test/features/sources/fake_storage_provider.dart` ✅：内存实现（两个集合：目录名、文件名 → 字节；路径是相对账号根的正斜杠）+ 故障注入（`offline` 全部报 offline、`failWrites` 写和删失败、`clockSec` 决定新文件的 mtime）；`writes` 记每笔写 / 删，`names(dir)` 列直接子文件。引擎用例都基于它。
  - WebDAV / Drive / 百度适配器：各起一个 `HttpServer` 假服务端（回环端口）按 §19.5 的报文对打，覆盖分页、Range、401 刷新、429 退避、原子写。
  - `media_proxy_test.dart`：Range / HEAD / 断开取消 / 上游 502。
  - `remote_scanner_test.dart`：真核心 + 假 provider（`tester.runAsync` 或纯 `test()`，见 AGENTS.md 的坑）。
  - `mailbox_engine_test.dart` ✅（引擎 7 条 + `mergePeerLocations` 的 2 条纯函数用例）：**两个真核心** + 共享的假 provider（`_Device.open()` 开一个 `CoreFixture`、放一首歌、扫完）：双机经同一个位置同步收藏 / 歌单、仅本机不出现、对端台账与 `cursors.yxs`；对端台账记下「在哪些位置上见过这台设备」——两个位置三台设备，连不上的位置上记录不动、位置上目录没了记录清空（2026-12-09，§19.14）；Google Drive 位置落在 `appDataFolder/yinxia-sync` 下（§19.5.2）；一个位置离线只记它头上、全部离线三轮 → 黄色、恢复后清掉；对端整理后的缺口用快照补齐；库还原 → 换设备 id（两条规则各验一次）；没加入抛 `MailboxNotSetUp`。提示本身（什么时候出、出哪一句）在 `mailbox_peer_hint_test.dart` 的 9 条纯函数用例里。**没盖的**：并发改同一歌单的合并（核心 `test_sync_mailbox.cpp` 盖了合并规则）、整理（`_compact`）的删旧文件——要凑 64 段或拨 30 天时钟，留给真机验收。
  - UI ✅（`fakePlayerOverrides()`，同步相关的 provider 全换假的不碰网 / 安全存储）：
    - `test/ui/sync_wizard_test.dart`（8 条）：`MailboxSetupApi` / `SyncLocationSource` / `syncLocationToggleProvider` 换成记一笔的假货——创建（口令两遍、至少 8 位、连不上的位置挡住、勾选写回账号）、加入（口令不对留在原地；回上一步看得到「已有同步库」）、本机已有库直接铺过去、两套别人的库挡住、别人的库 + 本机已有库 → 警告并可改为创建（要确认覆盖）、只读网盘不能选、一个账号都没有 → 「去连接存储账号」、重新创建不探测直接创建但要确认覆盖。
    - `test/ui/settings_page_test.dart` 同步卡那组：模式切换落盘、「网盘同步」未加入给「启用同步」/ 向导交回打开音乐源页、已加入的状态（上次同步、位置 ✓/✕、设备列表与隐藏、全部连不上变黄、设备只在别的同步位置上时的两句提醒、退出后「本机还留着同步数据」的提示、「退出同步」回关闭）；已配对 yinxiad 的老配置升级后照旧、关掉之后改回来（阶段 6，2026-12-09）——假引擎 `_FakeMailboxEngine` 继承 `MailboxEngine`，`syncOnce` 回一份两个位置的账并 `rounds.tick()`；mDNS 的两条用例先展开「高级」；配对 / 解除配对两条各多断一句 `syncMode`。
    - `test/ui/playlist_pages_test.dart`：同步关着时新建对话框没有「仅本机」、行菜单 / 详情页没有歌单菜单；同步开着时勾「仅本机」→ 侧栏与详情的小锁、「开始同步」换 id 后壳还停在这个歌单（`syncSchedulerProvider.overrideWithValue(null)`，不建调度器）。
    - **没盖的**：设置卡在真窗口里的样子（长列表滚动、向导对话框的尺寸）、SnackBar 的文案时序——都靠人工看。
- **人工验收**：每阶段的「完成标准」列进 handoff.md「待人工验收」。

### 19.18 风险与实现前必须核实的事项

| # | 事项 | 怎么核 | 不成立时的退路 |
|---|---|---|---|
| 1 | Google：`drive.readonly`（受限作用域）的应用「正式版、未验证」时能否长期用、refresh token 是否不再 7 天过期 | 2026-12-03：测试项目 `yinxia`、已获授权的测试用户 已完成 OAuth；读取用户给出的单文件元数据成功，Range 分段读取返回 HTTP 206 / 1024 字节，即时 token refresh 成功。项目仍处于 Testing；正式版未验证行为和 7 天后 refresh token 是否失效仍未验证 | 改用 `drive.file` + Google Picker 让用户逐个授权文件夹（体验差）；或只把 Drive 当同步位置（`drive.appdata`，非受限） |
| 2 | Android Google 授权及无 GMS 机型 | [Android 官方授权指南](https://developer.android.com/identity/authorization)推荐 `AuthorizationClient`，须在注册 Android OAuth 客户端后实测授权及令牌续取。[Google 回环迁移指南](https://developers.google.com/identity/protocols/oauth2/resources/loopback-migration)确认 Android 客户端已停用回环重定向。2026-12-04：代码已落地（§19.16「阶段 3 Android 授权」），**Android 客户端尚未注册、未上真机**。 | 无 GMS 机型不显示 Drive 入口，待有受支持的替代流程再实测。 |
| 3 | 百度：设备码授权、`listall` / `filemetas` / dlink 的 UA 要求、上传路径限制、频控数值 | 对照开放平台文档 + 实测。2026-12-04：按官方文档实现、回环假服务对打通过（§19.5.3 落地注）；**没有应用凭证，真接口一次都没打过**——设备码在真浏览器里能否走通、上传要不要额外权限（31024）、频控数值都待实测。 | 百度只做「缓存下载」不做直接播放；上传不通就先不当同步位置，只做音乐源 |
| 4 | vendored TagLib v2.3.2 的 `FileRef(IOStream*)` 读取稀疏探针 | 已查 `createFileFromStream` 的扩展名分派，并用 WAV 验证补齐探针缺口后能读到真实标签 | MP3 / FLAC / M4A 的真实库结果仍在阶段 1 验收 |
| 5 | libmpv 在 Android 上访问 `http://127.0.0.1` | 模拟器实测 | 加 `network_security_config` 放行 127.0.0.1 |
| 6 | DSM 6.2 的 WebDAV Server 套件与自签 HTTPS | DS712+ 上装一遍 | 用 HTTP + 「明文确认」，仅限局域网 / Tailscale |
| 7 | 坚果云 WebDAV 的频控数值 | 文档 + 实测 | 把 `requestsPerSec` 调低；合并 list 请求 |
| 8 | ~~vendored SQLite 支持窗口函数~~ 已确认：3.50.4（≥ 3.25） | — | — |
| 9 | 低端手机 PBKDF2 600k 的耗时 | 实测 | 降到 310 000（OWASP 2023 对 SHA-256 的下限），写进 `library.json` 的 `iterations`，向后兼容 |
| 10 | Mbed TLS 在 MinGW 与 MSVC 下全平台编 | CI | 只在核心里编 crypto 子集（aes / gcm / md / sha256 / pkcs5 / ctr_drbg / entropy） |

---

## 20. iOS 端（P1；2026-12-08 开工，阶段 0–2 的代码在 2026-12-09 全部完成，剩阶段 3 的真机验收）

第三个平台。需求依据是 requirements D1（iOS 放 P1）、D7（个人自用，iOS 原生端保留）、D14（没有 Mac、用免费 Apple ID）、FR-1.10（本地音乐导入）、FR-3.7 / FR-3.8（仅 Wi-Fi、导出到「文件」）。**这一节是 iOS 这条线的唯一入口**：规划在 §20.1，已经定了的做法在 §20.2，构建和链接在 §20.3；原生通道对照在 §20.4、Dart 侧的分支在 §20.5（这两节各带阶段 1、阶段 2 的落地注），风险在 §20.6，每一步的记录在 §20.7。换模型接着做，先读 §20.1 的表和 §20.7；**现在的状态是「代码写完了、真机上一项都没验」**，接下来做的是按用户在 iPhone 上报回的现象改，验收清单在 handoff.md「待人工验收」。

核心（C++）三个平台是同一份源码，业务代码里没有 iOS 专属分支（只有 HTTPS 根证书那一处，见 §20.3；`library.rebasePaths` 是给 iOS 用的新方法，哪个平台都能调）。要做的是两件事：**让它在 Apple 的工具链上编出来并链进 App**（阶段 0，已完成），以及**把 Android 那六个 Kotlin 桥接用 Swift 再写一遍**（阶段 1 做了播放控制和导入两个，阶段 2 做剩下的）。Dart 侧只有十来处「只在 Android 上做」的判断要跟着改（§20.5）。

### 20.1 规划与进度

| 阶段 | 做什么 | 做完的标准 | 预计 | 状态 |
|---|---|---|---|---|
| 0 打通编译 | iOS 工程骨架；核心交叉编成静态库；libmpv 的 iOS 版；CI 在 GitHub 的 macOS 机器上出未签名的 IPA、在模拟器里冒烟 | CI 三档全绿：IPA 能下载；模拟器里 App 启动 30 秒后进程还在、停在界面上；核心单测在模拟器里全过（含一次真的 HTTPS 握手） | 3–5 个工作日 | **已完成**（2026-12-08，第十轮 CI 三档全绿，`a7d486c`；过程见 §20.7） |
| 1 能播本地音乐 | Swift 写系统播放控制（锁屏 / 控制中心 / 耳机线控 / 来电暂停 / 拔耳机暂停 / 后台播放）；「添加音乐文件夹」改成从「文件」App 导入；Dart 侧的 Android 分支按能力改写 | 手机上能把一首本地歌从头放到尾；锁屏上有封面和按键，按暂停真的暂停；锁屏或切到别的 App 时继续播 | 6–10 个工作日 | **代码已完成**（2026-12-09，`3b395b6`、`6f9ab8a`、`9fe6ea2`、`c80ae36`；落地注在 §20.4 / §20.5，CI 的结果见 §20.7）。**真机上的那一半没验**——做完的标准要用户在 iPhone 上验（handoff.md 待人工验收） |
| 2 补齐联网功能 | 钥匙串存密码和令牌（WebDAV / 百度 / 同步口令都靠它）；导出日志走系统分享面板；仅 Wi-Fi 下载；Google Drive 登录放最后（复用桌面那套流程，不用另外注册客户端，§13.1） | WebDAV 能加、能扫、能播；同步口令重启后还在 | 5–8 个工作日 | **代码已完成**（2026-12-09：钥匙串 `639379e`、系统分享面板和计费网络 `d77bc5a`、Google Drive 登录 `ca80377`；落地注在 §20.4 / §20.5，CI 的结果见 §20.7）。**做完的标准要用户在 iPhone 上验**——handoff.md 待人工验收 |
| 3 真机验收和修问题 | 用户按 handoff.md 的清单在 iPhone / iPad 上验，有问题回来修 | 清单打勾 | 3–5 个工作日 | 未开始（代码已齐，等用户装机） |

合计 17–28 个工作日；只要「能听本地歌」的话是阶段 0 + 1，9–15 个工作日。开发者这边没有 Mac、也没有设备：每个阶段的代码只能靠 CI 验证「编得过、在模拟器里起得来」，**真机上的每一步都由用户来做**。

**iPad 不单独开发。** 工程缺省就是 iPhone + iPad 通用（`TARGETED_DEVICE_FAMILY = "1,2"`）。布局断点（§7.3：600 / 720 / 900 / 1100）在 iPad 上对应的是「竖屏没有侧边栏（744–834，大号 1024）、横屏有侧边栏（1084–1366）」，分屏时宽度落在 320–678，走手机那套布局。要做的只是验收时在这几种宽度下各看一眼；带侧边栏的那套桌面布局此前只在鼠标下验过，在触屏上好不好用是这一项唯一的不确定点。

### 20.2 已定的做法（没有新指示时照此做）

| 事项 | 做法 | 依据 |
|---|---|---|
| 在哪编译、在哪验 | 全部在 GitHub Actions 的 macOS 机器上（`.github/workflows/ios.yml`，`macos-15-intel`；不用 arm64 的 `macos-15`，那批机器容量紧张，排队久的作业会被平台取消）。开发机是 Windows，编不了 iOS | 用户 2026-12-08：暂时没有 Mac（D14）。一轮 CI 要十几到二十分钟，所以改动要攒着推、一次多改几处 |
| 签名和安装 | CI 只出**未签名**的 IPA（放 Actions 的产物里，不进 GitHub Release）；用户在 Windows 上用 Sideloadly 或 AltStore 拿免费 Apple ID 重签后安装，每 7 天重装一次 | 用户 2026-12-08：使用免费 Apple ID（D14）；requirements §9.1 |
| Bundle ID | `com.yinxia.app`（和 Android 相同） | requirements §12 |
| 屏幕方向 | iPhone 只留竖屏；iPad 四个方向都留 | iPhone 横屏（Pro Max 是 932 宽）会切到带侧边栏的桌面布局，那套在触屏上没验过 |
| 核心怎么进 App | 静态库，`-force_load` 进可执行文件 | §20.3 |
| HTTPS 根证书 | 编译期把 Mozilla 的根证书包（`core/third_party/cacert/cacert.pem`）嵌进核心，运行时经 `CURLOPT_CAINFO_BLOB` 交给 curl 的 Mbed TLS 后端。iOS 没有公开接口能读系统信任库，所以不走系统 | §20.3 |
| 本地音乐怎么进来 | 从「文件」App 选文件夹，把里面的音频文件**复制**进 App 沙盒的 `Documents/Music/<文件夹名>/`，再登记成音乐目录；**`MPMediaLibrary` 默认不做** | FR-1.10 两样都提了。`MPMediaLibrary` 要多弹一次授权，只看得到用电脑同步进手机的歌曲；「文件」App 导入对个人自用更直接。这是默认值（§13.1），用户要再补。复制而不是原地读：iOS 对沙盒外的文件夹只在用户选完的那一刻有读权限，后台扫描和 libmpv 都读不到 |
| 下载目录和导出 | 下载落 `Documents/Music/Yinxia`，`Info.plist` 开启 `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`（阶段 1 已加），「文件」App 里直接看得到，导出就是在「文件」里拖走 | requirements §10 的路径表、FR-3.8 |
| 离线缓存 | `Library/Caches/Yinxia/Cache`（系统在空间紧张时可能清理），缓存上限缺省和 Android 一样 2 GB | iOS 的惯例：能重建的东西放 `Caches` |
| 系统播放控制 | `AVAudioSession`（`playback` 类别）+ `MPNowPlayingInfoCenter`（锁屏上的封面、标题、进度）+ `MPRemoteCommandCenter`（播放 / 暂停 / 上下首 / 拖进度）；来电和拔耳机靠 `AVAudioSession` 的中断 / 设备变化通知暂停；`Info.plist` 加 `UIBackgroundModes: audio` 才能后台播 | iOS 没有前台服务，后台播放只有「后台音频」这一条路 |
| 转码、标签写回文件 | 不提供（和 Android 一样） | iOS 不允许 App 启动子进程，`yinxia-convert` 跑不了；Dart 侧已经把 `isIOS` 和 `isAndroid` 归在一起（`transcodeAvailable`、`writeFile`） |
| 发现页「查看来源」 | `UIApplication.open`，白名单和 Android 相同（Jamendo / Internet Archive 的页面） | §6.4 落地注「查看来源」 |

### 20.3 构建与链接（阶段 0 的落地注，2026-12-08）

**涉及文件**：`app/ios/`（`flutter create --platforms=ios` 的骨架，改动点见下）、`tools/build-ios-core.sh`、`.github/workflows/ios.yml`、`core/CMakeLists.txt`（curl 的 TLS 分支、根证书包的嵌入）、`core/src/download/ca_bundle.{h,cpp}`、`core/src/download/ca_bundle_pem.h.in`、`core/third_party/cacert/`、`core/tests/CMakeLists.txt`。

**核心编成一份静态库**

- `tools/build-ios-core.sh` 只能在 macOS 上跑（要 Xcode 的命令行工具）；平时由 CI 跑它。它把 `core/` 交叉编两份：真机（`iphoneos`，arm64）和模拟器（`iphonesimulator`，arm64 + x86_64）。CMake 参数是 `CMAKE_SYSTEM_NAME=iOS` + `CMAKE_OSX_SYSROOT` + 部署目标 15.0 + Release，`YINXIA_BUILD_TESTS / CLI / SERVER` 都是 `OFF`（带 `--tests` 时单测也编）。
- 产物是 `app/ios/Frameworks/YinxiaCore/<平台名>/libyinxia_core.a`（不进仓库）。这个 `.a` 是**合并过的**：CMake 的 `yinxia_core_static.a` 只含核心自己的目标文件，静态库不会把它依赖的静态库（curl、Mbed TLS、TagLib、SQLite、stb、spdlog）收进来，所以脚本用 `libtool -static` 把构建目录里的全部档案合成一份，Runner 那边只需要认一个文件。
- curl 的 TLS：`core/CMakeLists.txt` 里 `ANDROID OR IOS` 共用 Mbed TLS 后端。iOS 上没有可读的 CA 目录，这份 curl 也没有可用的内置证书包，**也没有公开接口能读系统信任库**——一开始写的是运行时用 `SecTrustCopyAnchorCertificates` 把系统信任库导出成 PEM，CI 第二轮编不过：这个函数标着 `API_UNAVAILABLE(ios)`，只有 macOS 有（Apple 开发者论坛也确认 iOS 没有公开办法枚举系统信任的根证书）。现在的做法是把 **Mozilla 的根证书包**在配置期嵌进核心：`core/third_party/cacert/cacert.pem`（curl.se 用 Mozilla 的 `certdata.txt` 抽出来的 PEM 版，113 张，MPL 2.0；来源、快照日期和升级方法在同目录的 `CACERT_VERSION.txt`）→ `core/CMakeLists.txt` 用 `file(READ)` + `configure_file` 生成 `generated/download/ca_bundle_pem.h`（一个原始字符串字面量，做法同 `db/migrations`）→ `download/ca_bundle.cpp` 的 `bundledCaBundlePem()` 把它包成 `std::string` → `http_client.cpp` 经 `CURLOPT_CAINFO_BLOB` 交给 curl。生成和用例在所有平台都有（Windows 的 ctest 能验「嵌入」这一步），运行时只有 iOS 读它；Windows 的 curl 走 Schannel、Android 读系统目录，都不变。不需要再链 `Security` / `CoreFoundation` 框架。
- 用例：`core/tests/test_http_client.cpp` 里 `[ca-bundle]` 那条在哪个平台都跑，验嵌进来的 PEM 在形状上正确（每段都能 base64 解回一张 DER 证书、至少 50 张）；`[ios][live]` 那条只在 iOS 的构建里存在，发一次真的 HTTPS 请求（要设 `YINXIA_LIVE_HTTPS=1` 才跑）。CI 的 `core-tests` 一档在模拟器里跑全部核心单测。
- 单测可执行文件是 iOS 模拟器的程序，不能拿到 macOS 主机上直接跑。`core/tests/CMakeLists.txt` 因此在 `IOS` 下把 Catch2 的用例枚举从「编完就跑一次」（`POST_BUILD`）挪到 ctest 运行期（`PRE_TEST`）；iOS 上不走 ctest，CI 用 `xcrun simctl spawn` 直接运行整个程序。
- 在模拟器里跑单测有三个只在那里才碰到的规矩（都是 2026-12-08 的 CI 一轮一轮试出来的）：① CMake 在 iOS 上缺省把可执行文件包成 `.app`，单测程序的真实路径是 `core/tests/yinxia_core_tests.app/yinxia_core_tests`（假的 ffmpeg / ffprobe 例外，`core/tests/CMakeLists.txt` 给它们关了 `MACOSX_BUNDLE`，否则 `ffprobeFor()` 按「同目录下的同名兄弟」找到的是 `ffmpeg.app/ffprobe`，探测结果整段为空）；② `simctl spawn` 只认**绝对**路径，给相对路径报 `No such file or directory`；③ 环境变量不会自动传进模拟器，要带 `SIMCTL_CHILD_` 前缀（`SIMCTL_CHILD_YINXIA_LIVE_HTTPS=1 xcrun simctl spawn …`），写在命令前面的那份只有 `simctl` 自己看得到。替身 ffmpeg 能在模拟器里被 `fork` + `execv` 起来（第六轮里不依赖探测结果的用例都过了）。

**链进 App**（`app/ios/Runner.xcodeproj/project.pbxproj`，Runner 的 Debug / Release / Profile 三个配置都改了）

- `OTHER_LDFLAGS`：`$(inherited)`、`-lc++`、`-force_load "$(SRCROOT)/Frameworks/YinxiaCore/$(PLATFORM_NAME)/libyinxia_core.a"`。`$(PLATFORM_NAME)` 就是上面两个目录名，真机和模拟器各取各的。
- `DEAD_CODE_STRIPPING = NO`。
- 为什么要 `-force_load`：Dart 侧在 iOS 上用 `DynamicLibrary.process()` 按名字找 `yx_abi_version / yx_init / yx_shutdown / yx_call / yx_string_free`（`core/ffi/library_loader.dart`），链接器看不到这种运行期的引用，普通的静态链接会把整份核心当成没人用的代码丢掉，启动时报「找不到符号」。CI 的 `ipa` 一档编完会用 `nm -g` 核对这五个符号都在可执行文件里。

**插件**：Flutter 3.50 缺省用 Swift Package Manager 接插件，只有不带 `Package.swift` 的插件才走 CocoaPods。现在只有 `media_kit_libs_ios_audio`（libmpv，`pubspec.yaml` 里新增的依赖）是这样，所以 `app/ios/Podfile` 基本就是 Flutter 自带的模板。它的 podspec 在 `pod install` 时会联网下载预编译的 `Mpv.xcframework`（带校验），CocoaPods 负责把它嵌进 App；`media_kit` 在 iOS 上打开的是 `Mpv.framework/Mpv`。核心不走路由这条：Xcode 目标的链接选项里直接写死了路径，不依赖构建顺序（`app/ios/Podfile` 的文件头写了原因）。

**其他改动**：`Info.plist` 里 `CFBundleDisplayName` 是「音匣」、iPhone 只留竖屏（§20.2）；`app/ios/.gitignore` 挡掉 `Frameworks/YinxiaCore/`；`app/analysis_options.yaml` 把 `ios/**` 排除出分析。

**CI**（`.github/workflows/ios.yml`；只在动到 `app/ios`、`app/lib`、`app/pubspec.*`、`core`、`tools/build-ios-core.sh` 或它自己的时候触发）

| 一档 | 做什么 | 产物 |
|---|---|---|
| `ipa` | 编核心（真机 + 模拟器两个切片）→ `flutter build ios --release --no-codesign` → 核对五个符号 → 把 `Runner.app` 打包 | `yinxia-<版本>-ios-unsigned-ipa` |
| `core-tests` | 只编模拟器切片和单测（脚本带 `--tests --simulator-only`；编单测时 `-k 0`，一轮把编不过的文件都列出来）→ 起一台 iPhone 模拟器 → `simctl spawn` 跑全部核心单测，开真握手用例 | `yinxia-ios-core-tests`（单测日志） |
| `simulator` | 先跑 Swift 桥接逻辑单测 + 类型检查（阶段 1 加的：`swiftc` 把 `Runner/MediaState.swift`、`MusicImport.swift`、`CredentialStore.swift`、`StorageState.swift`、`WebAuthState.swift` 和 `bridge_tests/` 编成命令行程序跑用例，再拿 Flutter 框架把 Runner 的全部 Swift 文件类型检查一遍，三五分钟出结果）→ 只编模拟器切片 → `flutter build ios --simulator` 装进一台 iPhone 模拟器并启动 → 等 30 秒，核对进程还在 → 截图、收集日志并扫「核心初始化失败 / 找不到符号 / 崩溃」几种关键字 | `yinxia-ios-simulator`（截图 + App 日志） |

三档各跑各的：单测编不过的时候，App 起不起得来照样有结论。Dart 用例在 Windows 那份 workflow 里跑，这里不重复。macOS 机器偶尔会出和代码无关的故障（2026-12-08 第五轮 `ipa` 在克隆 nlohmann/json 时连不上 github.com；第六、八轮有作业排队十五分钟左右被平台取消——arm64 机器容量紧张，所以换成了 `macos-15-intel`）：重跑一次失败的作业即可。机器特别慢的时候（2026-12-09 有过一次：「启动一台 iPhone 模拟器」花了 5 分钟）`core-tests` 里等子进程的用例也可能超时——先看同一轮别的步骤耗时，是机器慢就重跑；`test_ffi_transcode.cpp` 里的等待上限已经放到 60 秒（`a14d55d`，见 §20.7）。

**Swift 这一侧怎么验**（阶段 1 起）：`Runner/` 里的 Swift 只有 Foundation 能编的那部分（`MediaState.swift`、`MusicImport.swift`、`CredentialStore.swift`、`StorageState.swift`、`WebAuthState.swift`）和 `bridge_tests/` 一起用 `swiftc` 编成命令行程序，在 macOS 主机上跑（不用 XCTest：`xcodebuild test` 要等核心交叉编译完才能跑）。`CredentialStore.swift` 还依赖 Security 框架——macOS 上也有，所以用例能在主机上用**真的钥匙串**存取删一遍（没有可用钥匙串的机器上那一条会跳过，并在日志里说明）。碰 UIKit 的那几个（`MediaBridge.swift`、`StorageBridge.swift`、`CredentialBridge.swift`、`WebAuthBridge.swift`）只能靠类型检查和最后的 `flutter build`——**授权窗口（`ASWebAuthenticationSession`）的全部运行时行为都在这一类里**，主机用例只验得到参数和回话的归类（§20.6 #16）。**新增 Swift 文件要登记两处**：`project.pbxproj` 的四段（PBXBuildFile、PBXFileReference、Runner 的 PBXGroup、PBXSourcesBuildPhase）和 `ios.yml` 里 `swiftc` 那一行（只依赖 Foundation 的才加）。类型检查是 `swiftc -typecheck` 加模拟器 SDK：`-F` 要指到**装着 `Flutter.framework` 的那一层目录**（`bin/cache/artifacts/engine/ios/Flutter.xcframework/ios-x86_64-simulator`），指到框架自己会报 `'Flutter/Flutter.h' file not found`；`ios-profile` 下的 `extension_safe` 是给 App 扩展用的精简版，不要拿来做主程序的类型检查。类型检查只是提前，最后以 `flutter build ios` 为准。作业失败后要等整个作业结束才看得到日志，所以「收集 App 日志」在模拟器没启动过时直接跳过（阶段 1 第一轮它挂了十几分钟）。

**装到手机上（免费 Apple ID）**：到仓库的 Actions 页面打开一次成功的 iOS 运行，下载 `yinxia-<版本>-ios-unsigned-ipa`，解压出 `yinxia-ios-unsigned.ipa`；用 Sideloadly（Windows 上可装）或 AltStore 连上 iPhone，填 Apple ID 重签安装。Apple ID 和密码只输进那个工具，不进仓库、不进聊天。7 天后 App 打不开，重装一次即可；重装前先把手机上「设置 → 隐私与安全性 → 开发者模式」打开（iOS 16 起才有这一项）。重签时 Bundle ID 不变，App 沙盒里的数据应当保留——**这一点还没有在真机上确认**（§20.6）。

**有 Mac 的人本地跑**：`bash tools/build-ios-core.sh && cd app && flutter run`。单测：`bash tools/build-ios-core.sh --tests`，再照脚本末尾打印的那一行在已启动的模拟器里运行（可执行文件在 `.app` 里面，见上面第 ① 条；路径必须是绝对路径）。

### 20.4 原生端：Android 的 Kotlin 桥接在 iOS 上的对应物（阶段 1–2 做的时候照这张表）

Dart 侧的通道协议照用（通道名、方法名、参数都不变），所以 Dart 代码只在「某个能力在 iOS 上有没有」的地方改（§20.5）。Kotlin 一侧在 `app/android/app/src/main/kotlin/com/yinxia/yinxia/`，Swift 一侧放 `app/ios/Runner/`。

| Android（行数） | 通道和方法 | iOS 上要写的 | 阶段 |
|---|---|---|---|
| `MediaBridge.kt`（387）+ `PlaybackService.kt`（115） | `yinxia/desktop`：`media`（播放 / 暂停 / 上一首 / 下一首 / 停止，来自通知栏和耳机键）、`moveTaskToBack`（返回键退到后台）、`openUrl` | `AVAudioSession` + `MPRemoteCommandCenter` + `MPNowPlayingInfoCenter`，按键回调照样调 Dart 的同一个入口；来电（`AVAudioSessionInterruptionNotification`）和拔耳机（`RouteChangeNotification`，原因 `oldDeviceUnavailable`）也交回 Dart 暂停；`openUrl` 用 `UIApplication.open(url)`，白名单同 Android；`moveTaskToBack` 在 iOS 上没有等价物，回空（Dart 侧只在 Android 上调它） | 1 |
| `StorageBridge.kt`（308） | `yinxia/storage`：`pickMusicFolder`、`requestAudioPermission`、`requestExportPermission`、`exportToMusic`、`shareFiles`、`isMeteredNetwork` | `pickMusicFolder` 用 `UIDocumentPickerViewController` 选文件夹，逐个文件复制进 `Documents/Music/<文件夹名>/`，再登记成音乐目录（§20.2）；两个权限方法在 iOS 上直接回 `true`（读沙盒里的文件不需要授权）；`exportToMusic` 回 `unsupported`（下载目录本来就在「文件」里看得到，Dart 侧在 iOS 上不调它）；`shareFiles` 用 `UIActivityViewController`；`isMeteredNetwork` 用 `NWPathMonitor` 的 `isExpensive`（或 `isConstrained`） | 1（导入）/ 2（分享、计费网络） |
| `CredentialBridge.kt`（86） | `yinxia/credentials`：`read` / `write` / `delete` | 钥匙串（通用密码项；`kSecAttrAccessibleAfterFirstUnlock`，后台播放时同步也要读得到）。**这一项不做，iOS 上就存不住任何密码**——Windows 上这一条通道也是由原生侧实现的（`windows/runner`），Dart 侧 `SecureCredentialStore` 在所有平台都走它 | 2（最早做） |
| `GoogleAuthBridge.kt`（209） | `yinxia/google_auth`：`available` / `authorize` / `revoke` | **iOS 不用这条通道**（没有 Google Play 服务）。Google Drive 登录改走桌面那条流程（回环地址 + PKCE + refresh token，`GoogleDesktopAuth.authorizeWith`），授权页由 `ASWebAuthenticationSession` 弹出来——新通道 `yinxia/web_auth`（`present` / `dismiss`）。用的还是「桌面应用」那份 OAuth JSON，**不用**在 Google Cloud 另外注册 iOS 客户端（做法 2026-12-09 改过，见下面的落地注「Google 登录」和 §20.6 #16） | 2（最后做）✅ |
| `MainActivity.kt`（59） | 注册上面各通道、权限回调 | `AppDelegate.swift` / `SceneDelegate.swift`（模板已经生成）里注册 | 随上面各项 |

**阶段 1 的落地注（2026-12-09，`3b395b6`）——前两行的 iOS 一半已经写好**

**文件**：`app/ios/Runner/` 下四个新文件，按「碰不碰 UIKit」分开：

| 文件 | 管什么 | import |
|---|---|---|
| `MediaState.swift` | 把 Dart 推过来的 `media` 参数解成值类型（`MediaState`）、锁屏进度条要的数（`playbackRate` / `elapsedSeconds`）、合一键和来电打断之后该发哪个按钮（`InterruptionPolicy`）、`openUrl` 的白名单（`OpenUrlPolicy`） | 只有 Foundation |
| `MediaBridge.swift` | 通道 `yinxia/desktop` 的 iOS 一半：`AVAudioSession`、`MPNowPlayingInfoCenter`、`MPRemoteCommandCenter`、打断和设备变化的通知、`openUrl` | AVFoundation、MediaPlayer、Flutter、UIKit |
| `MusicImport.swift` | 「复制进 App」的纯逻辑：哪个文件拷不拷（`ImportDecision`）、目标文件夹叫什么、真的拷过去（`MusicImport.importFolder`） | 只有 Foundation |
| `StorageBridge.swift` | 通道 `yinxia/storage` 的 iOS 一半：弹「文件」App 的文件夹选择器、起后台任务、把进度发回 Dart | Flutter、UIKit、UniformTypeIdentifiers |

只有 Foundation 的两个文件能在 macOS 上用 `swiftc` 单独编出来跑用例——用例在 `app/ios/bridge_tests/`（`main.swift` 是自己数通过和失败的小 runner，不用 XCTest：XCTest 要等核心交叉编译完才能跑，晚十几分钟）。`AppDelegate.swift` 在 `didInitializeImplicitFlutterEngine` 里注册两个桥，并且**用属性拿着它们**：通道的回调里只留弱引用，没人拿着的话发完第一个调用就被回收了。`project.pbxproj` 里加了这四个文件；`Info.plist` 加了三项：`UIBackgroundModes = audio`（后台出声）、`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`（「文件」App 的「我的 iPhone → 音匣」里看得到 `Documents`）。Dart 侧只改了一处：`DesktopHost` 的 `mediaSupported` 在 iOS 上为真（`platform/desktop_host.dart`）。

**系统播放控制**（`MediaBridge.swift`）

- **音频会话**：启动时就 `setCategory(.playback)`——静音键不再压掉音乐，配合 `UIBackgroundModes` 才能后台出声（media_kit 自己不配音频会话，不配的话切到后台声音就停）。**激活**留到真正开始播放的时候（`isPlaying && !wasPlaying`）：没在播就占着会话的话，别的 App 的歌停了却轮不到我们出声。收到 `closed` 时把锁屏卡片撤掉（`nowPlayingInfo = nil`、`playbackState = .stopped`）并用 `.notifyOthersOnDeactivation` 把会话还回去。
- **锁屏 / 控制中心的信息**：`MPNowPlayingInfoCenter.default().nowPlayingInfo` 里放标题、歌手、专辑、时长、已播时间、速率。**暂停时速率必须是 0**（`MediaState.playbackRate`），否则系统按「已播时间 + 速率 × 流逝时间」自己走的那条进度条会接着往前走。封面按路径缓存（Dart 每次状态变化都推一遍，不能每回都解码）：后台线程解码 → 主线程做成 `MPMediaItemArtwork` 再推一次。
- **按键 → Dart**：`play` / `pause` / `next` / `previous` 四个命令直接发同名的 `mediaButton`；`togglePlayPauseCommand`（锁屏、控制中心、耳机线控上那一个合一键）系统不替我们按「正在播」拆成两个，按上次推过来的状态自己拆（`MediaState.toggleButton`）；`changePlaybackPositionCommand`（拖锁屏进度条）发 `mediaSeek`，单位是毫秒。上一首 / 下一首两个命令的 `isEnabled` 跟着 `canPrevious` / `canNext`，没有的时候系统把按钮画灰。Dart 那边 `MediaControlsController._onButton` 还会再判一次「要的状态和现在不同才动」，所以连按不抖。
- **来电 / Siri / 别的 App 抢声音**（`AVAudioSessionInterruptionNotification`）：开始时**总是发「暂停」**——mpv 不知道自己被打断了，不暂停的话歌会继续默默往前走；结束（`ended`）时系统说可以接着播（`.shouldResume`）、而且打断之前正在播，才发「播放」（`InterruptionPolicy`，和 Android 的 `resumeOnFocusGain` 同一条规矩）。
- **拔耳机 / 断蓝牙**（`AVAudioSessionRouteChangeNotification`，原因 `.oldDeviceUnavailable`）：**只在正在播的时候**发 `audioDeviceChanged`，停不停由 Dart 那边「拔耳机时暂停」的设置定（`MediaControlsController`，和 Windows 走同一条路）。Android 那边是固定发「暂停」，不看设置——两端略有不同，以 iOS 跟随设置为准（§13.1）。
- **`openUrl`**：`UIApplication.open`，白名单（`OpenUrlPolicy`）和 Android 的 `MediaBridge.kt` 同一张。参数的形状是 `{url: …}`、不是裸字符串（`OpenUrlPolicy.allowedUrl`；第一版把整个参数当字符串读，永远回 `invalid_url`——类型检查查不出这种错，所以解析挪进了有用例的那一半）。`moveTaskToBack` 在 iOS 上没有等价物，回空（Dart 侧只在 Android 上调它）。
- 线程：通知和按键不一定从主线程来，`MediaBridge` 里的状态只在主线程上改（`onMain`）。

**从「文件」导入**（`StorageBridge.swift` + `MusicImport.swift`）

- Dart 那边的调用不变（`AndroidStorage.pickMusicFolder`），只是多了两个参数：`extensions`（核心认的音频扩展名 `library.scan.extensions`——**iOS 上一定要传**，不传的话原生只会拷歌词和封面）和进度回调。`requestAudioPermission` / `requestExportPermission` 在 iOS 上恒回 `true`（读沙盒里的文件不需要授权）。
- 流程：`UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)` 选一个文件夹 → `startAccessingSecurityScopedResource()`（选择器给的读取权只在这一回有效，复制完之前不能松）→ 申请一段后台时间（`beginBackgroundTask`，用户中途切走也尽量拷完）→ 后台线程 `MusicImport.importFolder` → 回 `{uri, path, copied, skipped, failed, encrypted, total}`。每拷完一个文件经 `importProgress` 事件发一次 `{done, total}`。同时只允许开一个选择器（第二个调用回 `busy`）。
- **拷什么**（`MusicImport.decision`）：音频（按扩展名）、`.lrc`、许可 sidecar（`<完整文件名>.license.json`）、文件夹封面（`cover` / `folder` / `album` + `jpg/jpeg/png/webp`，和 `core/src/scan/walker` 同一张名单）。加密文件（`.ncm`、`.qmc*`、`.mflac*`、`.mgg*`，和核心的 `scan::isEncryptedExtension` 同一张名单）只数不拷。隐藏文件和 `__MACOSX` 不拷，符号链接不跟（文件提供器给的链接可能指到外面）。保留子目录结构。
- **拷到哪**：`Documents/Music/<源文件夹的名字>/`（不能当目录名的字符换成 `-`；空名字叫「音乐」；和下载目录重名的 `Yinxia` 加后缀「（导入）」——两个合成一个的话，下载的歌会被当成这个文件夹里的）。**同名同大小的文件已经在 App 里就不重拷**（重复导入同一个文件夹不会多出副本）；同名不同大小的换成新的。先拷到 `.<名字>.part` 再改名，拷一半被打断不会留下「看着完整」的坏文件（下次导入也不会因为同大小把它当成已经导入）。
- 源文件夹里**一首歌都没有**（只有封面之类）时，把刚建出来的空目录收掉，回 `total = 0`——Dart 那边据此当成「导入失败」并说明原因。读不到最外层的源文件夹时整个失败（`import_failed`）；里层的子目录读不到当空目录；单个文件拷失败只记账（`failed`）。
- **阶段 2 补上的**（落地注在下面）：`shareFiles`（系统分享面板）、`isMeteredNetwork`（`NWPathMonitor`）、`yinxia/credentials`（钥匙串）。`exportToMusic` 在 iOS 上回 `unsupported`（下载目录本来就在「文件」里看得到，Dart 侧在 iOS 上不调它——真调到了说明哪边漏改了）。`yinxia/google_auth`（Android 的 Google Play 服务授权）在 iOS 上**没有对应物、也不需要有**：Google Drive 登录走的是桌面的流程加新通道 `yinxia/web_auth`（见下面「Google 登录」）。

**阶段 2 的落地注（2026-12-09，`639379e` 钥匙串、`d77bc5a` 分享面板和计费网络、`ca80377` Google 登录及两处修补 `ae9449f` / `be4a2b2`）——上面这张表里的行都做完了**

**文件**：

| 文件 | 管什么 | import |
|---|---|---|
| `CredentialStore.swift` | 通道 `yinxia/credentials` 的全部逻辑：id 的校验、钥匙串的读 / 写 / 删（`KeychainCredentialVault`）、把 Security 框架的状态码归成 Dart 认的错误码（`CredentialChannel.reply`）。`CredentialVault` 是协议，用例换成内存实现 | Foundation、Security |
| `CredentialBridge.swift` | 接通道：把 `CredentialReply` 翻译成 `FlutterResult` | Flutter、Foundation |
| `StorageState.swift` | `ShareRequest.parse`（分享面板收哪些文件）和 `MeteredNetworkState`（计费网络怎么判） | 只有 Foundation |
| `StorageBridge.swift`（改） | 多了 `shareFiles`（`UIActivityViewController`）和 `isMeteredNetwork`（常驻的 `NWPathMonitor`） | Flutter、UIKit、Network、UniformTypeIdentifiers |
| `WebAuthState.swift` | 授权窗口收什么参数（`WebAuthRequest.parse`：第一页必须是 https、回调 scheme 的合法性）和窗口怎么结束的归类（`WebAuthReply.finish`） | 只有 Foundation |
| `WebAuthBridge.swift` | 通道 `yinxia/web_auth`：`ASWebAuthenticationSession` 的开、等回话、关（`present` / `dismiss`） | Flutter、UIKit、AuthenticationServices |

`AppDelegate.swift` 注册并拿着后两个桥（`CredentialBridge`、`WebAuthBridge`）。用例在 `bridge_tests/CredentialStoreTests.swift`、`StorageStateTests.swift`、`WebAuthStateTests.swift`。

**钥匙串**（`CredentialStore.swift`）

- **Dart 侧一行没改**：`SecureCredentialStore`（`lib/features/sources/credential_store.dart`）在所有平台上都走通道 `yinxia/credentials`——`read {id}` 回 JSON 文本或 null、`write {id, value}`、`delete {id}`。WebDAV 的用户名密码、投递箱同步的密钥、以后的百度和 Google 令牌都经它。
- 钥匙串项是**通用密码**：`service = yinxia.credentials`、`account = id`、值是 UTF-8 的 JSON 文本。写是「先 `SecItemUpdate`，回 `errSecItemNotFound` 再 `SecItemAdd`」，同一个 id 不会出现两份；删的时候本来就没有也算成功（和另外两端一致）。
- **可取性 `kSecAttrAccessibleAfterFirstUnlock`**：手机第一次解锁之后，锁屏着也读得到——后台同步、后台播放时的远程请求都要密码。缺省的 `WhenUnlocked` 在锁屏时读不了。
- **id 的校验和另外两端一样**：36 位、只许十六进制和连字符（账号 id 是 UUID），不然回 `invalid_arg`。三端的这条校验是 2026-12-03 加的（`69f4531`），而投递箱同步的密钥一直拿 `sync-mailbox-key` 当 id（`1b5dfaa`）——三个原生端都回 `invalid_arg`，**Windows / Android 上「创建 / 加入同步库」在存密钥那一步其实一直是失败的**，用例里换成内存实现所以没发现。2026-12-09 把 id 改成 `00000000-0000-4000-8000-000000000001`（`3e234fb`；`mailbox_key_store_test.dart` 把形状钉住）。改 Dart 的常量而不是放宽三端的校验：一处改动、不用重编三个原生端。
- 钥匙串打不开（状态码既不是成功也不是「没有这一条」）回 `credential_error`，提示里带 OSStatus。
- **限制**：钥匙串按 App 的签名隔离。用另一个 Apple ID 重签安装之后，以前存的条目就看不到了——`read` 回 null，Dart 当作「没存过」，用户重新输一次 WebDAV 密码 / 同步口令即可（账号、曲库这些数据都还在，只是要重新登录）；同一个 Apple ID 重签不受影响。重签工具给的权限（entitlements）不完整的话，读写钥匙串可能报 `-34018`（`errSecMissingEntitlement`），表现为存不上密码、提示「iOS 无法访问钥匙串（OSStatus -34018）」，不会闪退。

**系统分享面板**（`StorageBridge.swift` 的 `shareFiles`、`StorageState.swift` 的 `ShareRequest`）

- Dart 传 `{paths: [String], title: String}`。原生只交出 **App 的 `Documents` 目录和临时目录下的普通文件**：路径先还原成真实位置（去掉 `..`、解开符号链接——iOS 上 `/var` 实际是 `/private/var`）再比，有一个不合格就整个拒绝。曲库数据库、配置不会因为传错一个路径被带出去。错误码和 Android 相同：`bad_args`（一个文件都没给）、`bad_path`。
- 弹的是 `UIActivityViewController`。iPad 上它是 popover，必须给锚点（锚在当前窗口正中），不然一弹就崩。
- **面板关掉之后才回话**（Android 是弹出来就回）：Dart 那边等这一句再出提示，提示不会被面板盖住。`present` 没成功（正有别的控制器在出场）时系统只打一行日志，所以下一轮检查面板有没有真的挂上去，没有就回 `unavailable`，不让 Dart 那边干等。
- 没做「同时只开一个」的闸：闸要是在 `present` 失败时没人清，之后永远回 busy。

**计费网络**（`StorageBridge.swift` 的 `isMeteredNetwork`、`StorageState.swift` 的 `MeteredNetworkState`）

- `NWPathMonitor` 常驻（`StorageBridge` 建出来就启动），在它自己的队列 `yinxia.network` 上记最近一次的两个标志；来问的时候主线程 `queue.sync` 过去取，立刻有结果。
- `isExpensive`（移动数据、个人热点）或 `isConstrained`（**低数据模式**）都算计费，后者比 Android 的 `isActiveNetworkMetered` 多算了「Wi-Fi + 低数据模式」这一种（§13.1）。还没收到过更新时当不计费：拦错了比漏拦更烦人，真在计费网络上的话下一个下载动作就被拦了。不需要 `Info.plist` 里的任何权限。

**Google 登录**（`WebAuthBridge.swift` + `WebAuthState.swift`，通道 `yinxia/web_auth`）

- **iOS 不走 `yinxia/google_auth`**：那是 Google Play 服务的 `AuthorizationClient`，iOS 上没有。改成走桌面那条流程（`GoogleDesktopAuth`：回环地址 `http://127.0.0.1:<随机端口>/callback` + PKCE + `prompt=consent`，换到 refresh token），所以 **OAuth 客户端 JSON 和桌面是同一份**（Google Cloud 的「桌面应用」类型），用户在 iOS 上也要先选这个文件——从「文件」App 里选，所以要先把 JSON 放进「文件」（iCloud Drive 或「我的 iPhone」都行）。**不用**另外注册 iOS 类型的客户端，`Info.plist` 不加 `CFBundleURLTypes`，也没有构建期变量（§13.1）。
- **通道契约**：`present {url: String, scheme: String}` → String（窗口截下来的回调地址）或 `FlutterError`；`dismiss {}` → nil（没窗口开着就什么都不做）。错误码四个：`bad_args`（`url` 不是 https、没有主机，或 `scheme` 不是 RFC 3986 的样子——`WebAuthRequest.parse`，用例里钉住了「回环的 http 地址不能当第一页」）、`busy`（已经开着一个窗口）、`cancelled`（用户点了取消，或者窗口关掉了没跳回来）、`unavailable`（`start()` 回 false，或窗口带着「不是用户取消」的错误结束——Apple 文档里叫 `presentationInvalid`）。后一种在代码里写成「错误是 `ASWebAuthenticationSessionError` 且 `code != .canceledLogin`」：CI 的 SDK 里 `ASWebAuthenticationSessionError.Code` **没有 `presentationInvalid` 这个成员**，按名字写编不过（`ca80377` 的 CI 类型检查挂在这里，`ae9449f` 改掉）。
- **授权窗口**：`ASWebAuthenticationSession(url:callbackURLScheme:)`。`presentationContextProvider` 给当前的 key window（工程用的是 scene，从 `UIWindowScene.windows` 里找）。`prefersEphemeralWebBrowserSession = false`：授权窗口记住在里面登录过的 Google 账号，重新授权时少打一次密码（它和 Safari 不共享登录态）。同时只开一个（第二次 `present` 回 `busy`）；`session` 和等着回话的 `pending` 都由桥拿着——不拿着的话发完第一个调用它就被回收了。
- **回调从哪里来——按「窗口截不住」设计**（§20.6 #16）：Apple 的文档写的是 `callbackURLScheme` 给 `http` / `https` 时，窗口只把「和初始地址同 scheme、同主机」的跳转当成回调。第一页是 `https://accounts.google.com`，Google 授权完跳的是 `http://127.0.0.1:端口/callback`，多半不算。所以设计上假定**窗口不截这一跳、照常加载**：网页连的是 Dart 那边一直开着的回环端口（`GoogleDesktopAuth.authorizeWith`）。端口收到回调 → 验 `state`、换令牌 → 调 `request.notifyFinished()` → `SystemAuthorization` 调 `dismiss` → 原生 `session.cancel()` 把窗口关掉（不用用户看着「Return to Yinxia」那一页自己点取消）。`cancel()` 会让窗口的 completion 报「取消」，`present` 随之抛 `cancelled`——**这时回调已经到手，不算失败**（`authorizeWith` 只在回调还没到的时候把授权页那一侧的错误当失败）。万一窗口真把这一跳截下来了：回调地址交给原生，原生原样交回 Dart，`SystemAuthorization` 交给 `request.intercepted`，同样走得通；这种情况窗口自己就关了，`dismiss` 是空操作。反过来，**没等到回调就收场**（三分钟超时、换令牌失败）时 `authorizeWith` 在 `finally` 里调 `request.notifyEnded()`，`SystemAuthorization` 给它登记的也是 `dismiss`：回环端口已经关了，窗口再开着也没有用——用户过一会儿才在窗口里登录的话，跳回来的地址已经没人收；而且不关的话下一次点「连接」原生会回 `busy`（`be4a2b2`）。桌面不登记这两样，不受影响。
- **中途放弃的一版**：让窗口先打开回环端口上的一个入口页（`http://127.0.0.1:端口/start`，302 到 Google），主机就和回调地址相同、窗口一定会截。删掉的原因：入口页自己的地址也满足「同 scheme 同主机」，而 `callbackURLScheme` 只能给 scheme，窗口可能在入口页刚打开时就把「回调」交回来，Dart 拿到一个没有 `code` 的地址，当成「授权未完成」。真机上要是「不截」的假定不成立（用户授权完窗口停在一页上不走，回调却到了），再回头做这一版，并把回调的识别加严（Dart 那边只认带 `code` 的回调路径）。
- **Dart 一侧**：`GoogleDesktopAuth.authorizeWith(prompt)` 把「授权页怎么给用户看」抽成参数——桌面照旧开浏览器（`authorize`），iOS 传 `SystemAuthorization().present`。`AccountRepository` 的构造函数多了 `authorizationPrompt` 和 `googleTokenEndpoint`，`AccountRepository.production` 只在 iOS 上注入前者（`inAppGoogle`）。`connectGoogle` 和 `reconnectGoogle`（「重新授权」）在 iOS 上都走授权窗口，`login_hint` 带原账号。Google Drive 的入口在 iOS 上显示（`googleDriveSupportedProvider`、设置页的 `_googleSupported`），提示是「请在弹出的 Google 窗口中完成授权」。
- **选 OAuth JSON 的坑**：`file_selector_ios` 0.5.3 遇到只有 `extensions` 的 `XTypeGroup` 会**直接抛 `ArgumentError`**（它不拿扩展名去猜 UTI），类型检查和 Windows 上的用例都发现不了。现在的类型组是 `google_auth.dart` 里的 `googleOAuthJsonType`（`extensions: ['json']` + `uniformTypeIdentifiers: ['public.json']`）。
- **顺手改的**：`connectGoogle` 里连完账号的那次 Drive 探测和 `_googleProvider` 现在也走仓库的 `driveEndpoint`（和 Android 那条路一样），用例换成回环假服务后不会连到真 Google；凭证存不进去的提示不再写死「Windows 凭证管理器」。
- **怎么验的 / 没怎么验的**：`bridge_tests/WebAuthStateTests.swift` 验参数校验和结局归类；`app/test/features/sources/system_authorization_test.dart` 对着假的通道验传给原生的参数、`dismiss` 的时机、错误码到 `StorageException` 的映射、通道不在时的兜底；`gdrive_provider_test.dart` 的「系统授权窗口」一组验两条路（窗口截住了 / 窗口没截住、回环端口收到）都换得到令牌、回调到手之后的「取消」不算失败、`state` 不对的不收、换令牌失败之后也叫一声 `whenEnded`（超时走的是同一个 `finally`，三分钟等不起，用例里用后者代替）；`account_repository_google_play_test.dart` 里带授权窗口的仓库不开浏览器、凭证和桌面一个样。**运行时一行没验**（§20.6 #16）。

**怎么验的 / 没怎么验的**：`bridge_tests` 里验的是纯逻辑——参数和错误码的每条分支（内存实现）、真的钥匙串在 macOS 上存取删一遍、路径白名单、判定的真值表；碰 UIKit 的几处（面板、`NWPathMonitor`、授权窗口）只有类型检查。**运行时的行为都没验**（§20.6 第 13、14、16 条）。

### 20.5 Dart 侧要跟着改的分支

下面这些地方原来只判断 `Platform.isAndroid`，iOS 的原生实现到位后要一起放行（或者换成「问原生有没有这个能力」）。带 ✅ 的是已经改完的（括号里是哪个阶段；落地注在表后面）：

| 位置 | 现在 Android 上做什么 | iOS 上 |
|---|---|---|
| `platform/desktop_host.dart`（`DesktopHost` 构造时的 `mediaSupported`：决定收不收系统媒体控制的回调、放不放行 `openUrl`） | Windows / Android 为真 | ✅ 阶段 1：`isIOS` 加进去了 |
| `ui/common/actions.dart`（「添加音乐文件夹」） | 走 `yinxia/storage` 的 `pickMusicFolder`，登记选到的路径 | ✅ 阶段 1：同一个调用，原生把歌复制进 App；多了进度框和「导入了多少首」的提示 |
| `ui/common/actions.dart`（「分享诊断」） | 走 `shareFiles` 弹系统分享面板 | ✅ 阶段 2：拷进 `Documents/Logs` 之后接着弹系统分享面板 |
| `ui/app_shell.dart`（返回键） | 调 `moveTaskToBack` | 不用改：那段只在 Android 上跑。**屏幕左边缘右滑返回**（2026-12-10 `146c8f9` 起）：手机布局的内容区有自己的 Navigator，推上去的二级页是 Material 的页面路由，在 iOS 上带 Cupertino 转场的右滑返回——按框架的行为，右滑退的是内容区上的二级页，没有二级页时不响应。真机没验（handoff「待人工验收」第 43 条） |
| `features/downloads/album_export.dart`、`ui/downloads/downloads_page.dart`、`ui/playback/player_page.dart`（提示文字和导出按钮） | 经 MediaStore 导出到公共音乐目录 | ✅ 阶段 1：下载目录本来就在「文件」App 里看得到，导出按钮不显示，提示改成位置 |
| `features/downloads/providers.dart`、`ui/discover/discover_page.dart`、`features/sources/providers.dart`、`features/sync/providers.dart`（仅 Wi-Fi；四处都经 `meteredNetworkProvider` 问 `isMeteredNetwork`） | `isMeteredNetwork` | ✅ 阶段 2：`NWPathMonitor`。阶段 1 的时候 `meteredNetworkProvider` 在 iOS 上恒回「不计费」（不拦），现在和 Android 一样会拦 |
| `features/sources/google_auth.dart`、`account_repository.dart`、`features/sources/providers.dart`、`ui/settings/sources_page.dart`（Google Drive） | 用 Google Play 服务授权 | ✅ 阶段 2：走桌面那条流程（回环地址 + PKCE + refresh token，同一份「桌面应用」OAuth JSON），授权页由系统的授权窗口弹出（`ASWebAuthenticationSession`）；不用另外注册 iOS 客户端。入口在 iOS 上显示 |
| 新增：`main.dart` 启动时、`core/paths.dart`、`config/ios_rebase.dart`（容器搬家） | — | ✅ 阶段 1：iOS 特有，见下面的落地注 |

已经把 `isIOS` 和 `isAndroid` 归在一起、不用再动的：转码入口（`transcodeAvailable`）、标签写回文件（`writeFile`）、歌词「保存到歌曲旁边」、监视文件夹缺省关、缓存上限缺省 2 GiB（`cacheMaxBytes`，2026-12-08 改）、设置页的桌面 / 手机分组、`library_loader.dart`（iOS 用 `DynamicLibrary.process()`）。

**阶段 1 的落地注（2026-12-09，`9fe6ea2`、`c80ae36`）**

**iOS 重装之后把绝对路径搬到新容器下**（`core/paths.dart`、`config/ios_rebase.dart`、`main.dart` 的 `_rebaseIosPaths`、核心的 `library.rebasePaths`）

- **问题**：App 容器是 `/var/mobile/Containers/Data/Application/<UUID>`，**每次重装都换一个 UUID**（免费 Apple ID 每 7 天重签一次，每次都是重装），数据目录 `Library/Application Support` 跟着搬家。库里存着的绝对路径有三处会变成死路径：核心的根（`roots.path`，本地根是绝对路径）、核心的下载任务（`downloads.file_path`）、Dart 的账本 `saved-downloads.json` 里的 `path`，外加配置里的 `download.dir` / `cache.dir`。（`tracks.path` 是相对所属根的，封面缓存是相对数据目录的，这两样不受影响。）
- **怎么认出容器**：容器 = `Documents` 目录的上一层，而且数据目录必须在它里面；两条有一条不成立（不是 iOS 的布局）就什么都不做（`iosContainerHome`）。
- **什么时候搬**：启动时比对这次的容器和配置里记着的上一次（配置键 `ios.containerHome`）。**第一次启动只记不搬**；没变就什么都不做、也不写盘；变了依次搬核心（`library.rebasePaths`）、账本（`SavedDownloadStore.rebasePaths`）、配置（`AppConfig.rebaseAbsolutePaths`），三步都过了才记下新容器并保存。**中途失败不挡启动**，只记一行日志，配置里留着旧值，下次启动整件事再来一遍（核心那一步可以重复调用：搬过之后旧前缀下已经没有东西，再搬一次两边都是 0）。
- **排在哪**：必须在 `download.configure` **之前**——那一步会把下载目录登记成音乐库根，先登记的话搬过来的那个根就和它撞上了（`roots.path` 带 UNIQUE；核心在撞上时留新登记的那个、删掉搬过来的旧根，歌不丢，但白折腾一趟）。
- **前缀怎么比**：按整个路径段比，`/a/bc` 不算在 `/a/b` 之下；`/` 和 `\` 都认。核心的 `db::rebasePaths`（`core/src/db/repo_roots.cpp`，只动 `kind = local` 的根和下载文件路径，远程根的 path 是 URI、不碰）和 Dart 的 `rebaseAbsolutePath` 是同一条规则，两边的用例各写了一遍边界。用例：`core/tests/test_repo_roots.cpp`（`[rebase]` 四条）、`test_ffi_library.cpp`、`app/test/core/paths_test.dart`、`app/test/config/ios_rebase_test.dart`、`saved_downloads_test.dart` 里的一条。
- **怎么测的 / 没怎么测的**：全部是 Windows 上的纯逻辑用例（`Platform.isIOS` 在主机用例里翻不过来，所以逻辑都写成可以注入参数的函数，`main.dart` 里只留接线的几行）。**真机上「重签安装一次之后歌还在、能播」没验**（§20.6 第 4 条）。

**从「文件」导入音乐的 Dart 一侧**（`platform/android_storage.dart`、`ui/common/actions.dart`）

- `AndroidStorage.pickMusicFolder` 多了 `extensions` 和 `onProgress` 两个参数（Android 用不到，传了也没关系）。返回值 `FolderPicked` 带 `imported / skipped / failed / encrypted` 四个可空的数（iOS 的复制导入才有，Android 的选择器都是 null），`isImport` 据此区分两种结局。源文件夹里一首歌都没有（原生回 `total = 0`）算 `FolderPickRejected`，加密文件单独说一句。
- `addMusicFolder` 在两个手机平台上都走 `addMobileMusicFolder`：iOS 上先把核心的扩展名名单取出来交给原生。**进度框第一次收到进度才弹**（Android 的选择器不发进度，也就不弹）；没有关闭按钮（导入只有一次机会拿到读取权，中途关掉的话已经拷了一半）；原生回话之后收走。导完报账（`importSummaryMessage`）：「已导入 3 首（另有 1 首之前已经在音匣里），正在扫描。」「这 2 首之前已经在音匣里了，没有新导入的歌。」没拷成功的和加密文件各带一句。复制到一半失败说「导入不了：…」（`import_failed`），选择器本身打不开是另一句；加根失败说「加不进来：…」。
- 等「系统对话框 / 复制」的这一阵里发起导入的页面可能已经不在了，所以 `navigator` / `messenger` 都在 `await` 之前同步取好（`use_build_context_synchronously`），之后不再隔着 `await` 用 `context`；页面没了的话提示从根 messenger 照样出得来，进度框用 `navigator.removeRoute` 收走、不会卡在屏幕上。
- 按钮文字在 iOS 上是「从『文件』导入音乐」（`addMusicFolderLabel`），「歌曲」页和设置页的空状态也照这个说法。设置页「音乐目录」的每一行只写 `Documents` 以下的那一段（`Music/<文件夹>`，和「文件」App 里看到的层级对得上——完整路径又长、每次重装还变），副标题多一句「导入的副本 · 在「文件」App → 我的 iPhone → 音匣 → Music 里」；「移除音乐目录」的对话框说明「导入时复制进来的文件不会被删除，不需要的话可以在「文件」App 里删掉」（§13.1）。
- 用例：`app/test/platform/android_storage_test.dart`（iOS 导入一组：进度、账、空文件夹、原生失败）、`app/test/ui/common/actions_import_test.dart`（进度框先弹后收、各种结局的提示语）。**原生那一半（选择器、复制）在模拟器里没法自动验**，只有 `bridge_tests` 里的纯逻辑和 CI 的类型检查。

**导出和日志**

- iOS 的下载目录是 `Documents/Music/Yinxia`（`main.dart` 的 `defaultDownloadDir`），「文件」App 里直接看得到。所以 `albumExportTargetProvider` 在 iOS 上回一个抛 `ExportTargetUnavailable` 的实现，消息里写明位置（`platform/ios_files.dart` 的 `iosMusicInFiles`：「文件」App → 我的 iPhone → 音匣 → Music）；下载页顶上写「下载到：…」，页面上几个导出按钮在 iOS 上不显示，唱盘页下载成功的提示改成「已下载：…（在…里）」。
- **`file_selector` 在 iOS 上没有目录选择器**（`getDirectoryPath` 用不了；`file_selector_ios` 0.5.3 只实现了选文件）。所以凡是 iOS 上点得到的 `getDirectoryPath` 都改了分支：导出日志拷进 `Documents/Logs`（`exportDiagnosticsToFiles`，覆盖同名文件、不清目录——用户可能还没来得及把上一份发走），提示语带位置（`iosLogsInFiles`）；缓存 / 下载目录的选择器本来就只在桌面上有；转码和 MFLAC 导入在 iOS 上不提供。系统分享面板是阶段 2 补上的（见下面）。
- `openUrl` 的放行跟着 `mediaSupported` 走，所以发现页「查看来源」在 iOS 上也通了（原生白名单和 Android 同一张）。

**阶段 2 的落地注（2026-12-09，`d77bc5a` 分享面板和仅 Wi-Fi，`ca80377` Google Drive）**

- **导出日志**（`ui/common/actions.dart` 的 `exportDiagnosticsToFiles`）：先拷进 `Documents/Logs`，再把拷出来的文件交给 `shareFiles`（标题「音匣日志」）。**面板打不开（`PlatformException`）不算失败**——文件已经在「文件」App 里，提示是「分享不出去，日志已经存在…」；分享过是「日志也存了一份在…」；没有日志是「还没有可导出的日志文件。」，这时也不弹面板。提示等原生回话（面板关掉）之后才出。`share` 是参数（线上传 `AndroidStorage().shareFiles`，用例传假的），所以拷文件和提示的逻辑能在 Windows 上测：逻辑用普通 `test()`，提示用 `testWidgets` + `runAsync`（真异步 IO，§15.7）。
- **仅 Wi-Fi 下载**：`meteredNetworkProvider` 在 iOS 上也去问原生（原来只有 Android 问），`features/downloads/providers.dart` 的 `wifiOnlyBlocked` 去掉了 `Platform.isAndroid &&`。用到它的四处（在线曲源下载、发现页、离线缓存、同步）自动跟着生效；设置页的开关本来就不分平台。`Platform.isIOS` 在主机用例里翻不过来，所以只钉住了「不是手机的平台上不问原生」这一条。
- **凭证**：iOS 上不需要任何 Dart 改动（`SecureCredentialStore` 不看平台）。
- **Google Drive**（`ca80377`）：`GoogleDesktopAuth` 多了 `authorizeWith(prompt)`，「授权页怎么给用户看」是参数（桌面开浏览器，iOS 交 `SystemAuthorization`），回环端口、PKCE、换令牌那段两边共用。`AccountRepository` 的构造函数多了 `authorizationPrompt`（iOS 上是 `SystemAuthorization().present`）和 `googleTokenEndpoint`（给用例换假服务），`AccountRepository.production` 只在 iOS 上注入前者；`connectGoogle` 和 `reconnectGoogle` 据此选走哪条。授权窗口的开关靠 `GoogleAuthorizationRequest` 上的两个钩子：`whenFinished`（回调从回环端口收到了）和 `whenEnded`（这一轮授权收场，不论是成、超时还是换令牌失败——`be4a2b2`），`SystemAuthorization` 给两个都登记 `dismiss`。`googleDriveSupportedProvider` 和设置页的 `_googleSupported` 在 iOS 上回「支持」。选 OAuth JSON 的类型组带上了 `uniformTypeIdentifiers`（iOS 的文件选择器只认它，否则抛 `ArgumentError`）。原生的那一半和设计取舍在 §20.4 的落地注「Google 登录」，没核实的地方在 §20.6 #16。
- 用例：`app/test/ui/common/actions_import_test.dart` 的 `exportDiagnosticsToFiles` 一组、`app/test/platform/android_storage_test.dart` 的 `meteredNetworkProvider`；Google Drive 的在 `app/test/features/sources/system_authorization_test.dart`（新）、`gdrive_provider_test.dart` 的「系统授权窗口」一组、`account_repository_google_play_test.dart` 的「带授权窗口的仓库」。`Platform.isIOS` 在主机用例里翻不过来，所以「iOS 上走授权窗口」是靠把 `authorizationPrompt` 传进仓库来验的，`AccountRepository.production` 里那一句 `Platform.isIOS ? … : null` 没有用例。

### 20.6 风险与待核实

| # | 事项 | 怎么核 | 不成立时 |
|---|---|---|---|
| 1 | ~~核心（curl、TagLib、Mbed TLS、SQLite 等）在 Apple 的工具链上编得过~~ **已核实（2026-12-08 第三轮 CI 起）** | CI 的 `simulator` / `ipa` 两档 | 逐个看报错改；依赖都是自己 vendor 的，可以改它们的 CMake |
| 2 | ~~嵌入的根证书包 + Mbed TLS 能过公网证书~~ **已核实（2026-12-08 第九轮 CI）**：`[ios][live]` 用例在模拟器里通过 | `[ios][live]` 用例（CI 模拟器里跑） | 看 curl 的错误码：缺某个根就更新 `cacert.pem`（`CACERT_VERSION.txt` 有命令）；Mbed TLS 本身的问题再看 |
| 3 | libmpv 的 iOS 版在 iOS 17 / 18 的模拟器和真机上能出声 | 模拟器截图只能看出「界面起来了、没崩」，**出不出声要真机听** | 换 `media_kit_libs_ios_video` 或自己编 libmpv |
| 4 | 免费重签后 App 的数据（曲库、设置）还在，**而且启动时的「容器搬家」能把绝对路径都对上**（§20.5 落地注）。重装后容器目录名会变，数据跟着走；搬家的逻辑只用 Windows 上的用例验过 | 用户重装一次后看：歌还在、点开能播，下载过的歌在下载页里还在 | 按实际现象补：搬家没覆盖到的绝对路径（照 `grep` `file_path` / `path` 的办法再查一遍）；最坏情况把数据目录也放进 `Documents`（备份时能带走） |
| 5 | 后台播放、来电暂停、拔耳机暂停在真机上的行为 | 用户真机验 | 按实际现象补 Swift 侧的处理 |
| 6 | 带侧边栏的桌面布局在 iPad 触屏上好不好用 | 用户在 iPad 上看 | iPad 也只用手机布局（把断点调大） |
| 7 | 用户自己装的证书（企业网络、自签的 WebDAV）不在 Mozilla 的根证书包里 | 有这种需求再说 | 和 Android 一样不认；需要时在设置里加「信任这张证书」，或者改成用 `SecTrust` 逐条校验服务端的证书链（要改 vendored curl 的 Mbed TLS 后端，让它把校验交出来） |
| 8 | ~~模拟器里跑核心单测时，临时目录和假的 ffmpeg 能不能正常用~~ **已核实（2026-12-08 第九轮 CI）**：都能用；替身要关掉 `.app` 包装，见 §20.3 | CI 的单测日志 | 给测试加 iOS 分支 |
| 9 | 根证书包会过时：Mozilla 每两个月左右增删一批根证书，包里的快照不会自己更新 | 升级时对比 `CACERT_VERSION.txt` 里的日期 | 不升级也能用，只是新加的根要等升级后才有、已被移除的根还会继续被信任；隔一阵子按 `CACERT_VERSION.txt` 里的命令换一次 |
| 10 | GitHub 的 macOS 机器不稳：arm64 机器容量紧张会取消排队久的作业，新启动的机器头几秒 DNS 不通 | 看作业的注释和日志 | 已换成 Intel 机器、配置加了重试（§20.3）；再遇到就重跑失败的作业 |
| 11 | 从「文件」导入时选的是 iCloud 云盘 / 别的 App 的文件夹（不在本机）：`NSFileCoordinator` 要先把文件下载下来，几百首无损可能很久、流量也不小；选「我的 iPhone」下的文件夹则都是本地的 | 用户试一次云盘上的文件夹 | 进度框里加上「正在从 iCloud 下载」的说法；或者只认本地的文件夹，云盘上的提示用户先下载 |
| 12 | 阶段 1 的 Swift 代码只在 CI 上编过（`ipa` 一档的真编、`bridge_tests` 里不碰 UIKit 的那部分逻辑），**运行时的行为一行都没验**（锁屏卡片、耳机线控、后台播放、来电暂停、拔耳机、导入时的文件夹选择器——模拟器里验不了这些） | 用户在 iPhone 上按 handoff.md 的清单验 | 按实际现象改 `MediaBridge.swift` / `StorageBridge.swift`；每一处的改法都写在对应函数的注释里 |
| 13 | **钥匙串在重签安装的 App 上能用**：重签工具给的权限里带着 `keychain-access-groups`；重签之后以前存的条目还读得到（§20.4 的阶段 2 落地注）。换一个 Apple ID 重签会读不到，那是系统的隔离，不是 bug | 用户：添加一个 WebDAV 账号 → 重启 App → 账号还能用；创建或加入同步库 → 重启 → 同步口令还在；重签安装一次之后再试一遍 | 存不上（提示里带 OSStatus -34018）：工程里现在没有 entitlements 文件，加一个、写上 `keychain-access-groups`（`$(AppIdentifierPrefix)com.yinxia.app`），在 `project.pbxproj` 里登记到 Runner 目标（`CODE_SIGN_ENTITLEMENTS`）；换了 Apple ID 之后要重新登录，提示里说明 |
| 14 | 阶段 2 的 Swift 代码只在 CI 上编过：系统分享面板（iPhone 上弹不弹、iPad 上 popover 的位置）、`NWPathMonitor` 的判定（蜂窝、个人热点、低数据模式）在运行时都没验过。（那条「真的钥匙串存取删」的用例 2026-12-09 在 CI 的 macOS 主机上真的跑过、过了，见 §20.7——它验的是 macOS 的钥匙串，iOS 上的看第 13 条） | 用户按 handoff.md 的清单验 | 按实际现象改 `StorageBridge.swift` / `StorageState.swift` |
| 15 | 同步密钥的 id 修正（`3e234fb`）只在本机的 Dart 用例里验过：Windows / Android / iOS 上「创建或加入同步库 → 重启 → 口令还在」都没有真的走过 | 三个平台各做一遍 | 看设置页同步卡的报错（`invalid_arg` / `credential_error`），对一遍三端的 id 校验 |
| 16 | **iOS 上 Google Drive 登录的三处假定**（`ca80377`，落地注在 §20.4「Google 登录」）。① 系统的授权窗口不把 Google 跳回 `127.0.0.1` 的那一下截下来、而是照常加载，页面连得上 App 开着的回环端口（回调由它收到）；② 收到回调后 `dismiss` 能把窗口关掉；③ Google 认这个授权窗口（`ASWebAuthenticationSession` 出面的系统浏览器进程，不是嵌在 App 里的 WKWebView）。`WebAuthBridge.swift` 只做过类型检查，运行时一行没验 | 用户：把桌面那份 OAuth JSON 放进「文件」App → 设置 → 曲源 → 连接 Google Drive → 选它 → 授权窗口里登录并同意。顺利的话窗口自己关掉、提示「Google Drive 已连接」；窗口如果停在「Return to Yinxia」那一页，点「取消」，**连接照样算成功**。再添加一个 Drive 文件夹，看能不能扫出歌、能不能播 | ① 不成立（授权完窗口报错、回调没到）：改成在 Google Cloud 注册 **iOS 类型**的 OAuth 客户端，回调 scheme 用反写的 Bundle ID（`com.yinxia.app`），`Info.plist` 加 `CFBundleURLTypes`，Dart 那边 `redirect` 换成这个自定义 scheme（`GoogleDesktopAuth` 的令牌请求跟着改）；客户端 JSON 也要换成 iOS 类型的，或者把这个 client id 做成构建期变量（`build_secrets.dart`）。② 不成立只是体验问题（用户手动点取消），不挡功能。③ 不成立（Google 的页面拒绝在这个窗口里登录）同 ① 的改法不一定能解决，先看窗口里显示的具体文案 |

### 20.7 进度与落地注

- **2026-12-08 阶段 0 第一步**（`d2166fd`、`3cb63e8`、`2f55d4d`）：iOS 工程骨架（`app/ios/`，Bundle ID 改成 `com.yinxia.app`，iPhone 只留竖屏）、`tools/build-ios-core.sh`、`.github/workflows/ios.yml`（两档）、核心的 iOS 根证书（`ca_bundle.{h,cpp}`，起初是运行时从系统信任库导出）、`pubspec.yaml` 加 `media_kit_libs_ios_audio`、`core/tests/CMakeLists.txt` 在 iOS 下不编完就枚举用例。
- **2026-12-08 根证书改成嵌入的**（`aef2f46`）：CI 第二轮在 `ca_bundle.cpp` 上编不过（`SecTrustCopyAnchorCertificates` 在 iOS 上不可用），改成配置期嵌入 Mozilla 的根证书包，见 §20.3；Runner 和单测都不再链 `Security` / `CoreFoundation`。
- **2026-12-08 CI 第三轮**（`aef2f46`）：`ipa` 一档**第一次全绿**——核心两份静态库都编过了（真机 13 MB、模拟器 26 MB，各由 7 个档案合并；Apple 的 clang 只报了 `sqlite3.c` 的一句 `gethostuuid` 提示和 `remote_scan.cpp` 里 `fs::u8path` 的弃用警告），`flutter build ios --release --no-codesign` 用了约 129 秒，`Runner.app` 33.9 MB，五个导出符号都在，未签名的 IPA 约 14 MB。`simulator` 一档在编单测时挂了：`test_cover_cache.cpp` 把 `std::filesystem::file_time_type` 直接放进 `CHECK`，libc++ 里它的计数类型是 `__int128`，Catch2 没法打印——改成先比成 bool 再断言（`tests/ffi_test_util.h` 的 `yxtest::sameFileTime`）。同一轮还发现产物名里的版本号是空的（macOS 的 BSD sed 不认 `\s`），已改。这两处的结果看下一轮。
- **2026-12-08 CI 第四轮**（`a5c5c08`）：`ipa` 绿；`simulator` 编单测挂在 `test_sparse_stream.cpp`：`size - span`（无符号）进了带符号的 `TagLib::offset_t` 的列表初始化，Apple 的 clang 按 `-Wc++11-narrowing` 当错误（GCC 只给警告）。改法是先在带符号一侧算（`3f3c11f`）。本机另把全部 60 个单测文件用 `-fsyntax-only -Werror=narrowing` 过了一遍，同类问题只有这一处。
- **2026-12-08 拆档**（`f9eef53`）：`simulator` 一档拆成 `core-tests` 和 `simulator` 两档并行，脚本加 `--simulator-only`、编单测带 `-k 0`（一轮把编不过的文件都列出来）。
- **2026-12-08 第五轮**：`simulator` 一档**第一次全绿**——iPhone 16 Pro 模拟器，`flutter build ios --simulator` 约 90 秒，启动 30 秒后进程还在，截图是手机布局的音乐库空状态页（底部导航 + 迷你播放栏），App 日志里没有崩溃关键字。`core-tests` 里单测全部编过、也链出来了，但 `simctl spawn` 拿相对路径报 `No such file or directory`（`3857836` 改成 `.app` 里的绝对路径）。`ipa` 是 GitHub 那台机器自己的网络问题（见下）。
- **2026-12-08 第六轮**（`3857836`）：单测第一次在 iOS 模拟器里跑起来——627 条里 623 条通过、3 条失败、1 条跳过。失败的三条都是转码的端到端用例，原因相同：CMake 在 iOS 上把假的 ffmpeg 包成 `.app`，`ffprobeFor()` 按「同目录下的同名兄弟」找到的是 `ffmpeg.app/ffprobe`，探测结果整段为空（`6e5d566` 给替身关掉 `MACOSX_BUNDLE`）。跳过的那条是真握手用例：写在命令前面的环境变量只有 `simctl` 自己看得到（`170af0c` 改用 `SIMCTL_CHILD_` 前缀）。
- **2026-12-08 第七轮**：整个测试程序消失，`simctl` 报「Child process terminated with signal 13: Broken pipe」。`test_http_client.cpp` 的本地服务器在客户端 abort 之后还会往那条连接里写：Windows 上只是 `send` 返回错误，POSIX 上是 SIGPIPE，缺省直接结束进程（要不要触发看对方的 RST 到没到，所以第六轮没撞上）。两处修：`yx_init` 在非 Windows 平台上把 SIGPIPE 设成忽略（`6122b54`——App 里 libcurl + Mbed TLS 往已断开的连接里写同样会遇到，Mbed TLS 发送用的是 `write()`，带不了 `MSG_NOSIGNAL`），这个测试文件自己也忽略（`07d6fa4`，它不经过 `yx_init`）。
- **2026-12-08 第八轮**：`core-tests` 和 `simulator` 排队十五分钟被平台取消（arm64 的 macOS 机器容量紧张，注释是「The job was not acquired by Runner … Due to capacity constraints」），换成 `macos-15-intel`（`727c8ab`）。
- **2026-12-08 第九轮**（`727c8ab`，Intel 机器，三档都不用排队）：`core-tests` **全绿**——627 条用例、194685 条断言全过，含一次真的 HTTPS 握手：嵌入的 Mozilla 根证书包 + Mbed TLS 在 iOS 上能过公网证书（§20.6 的第 2 条），临时目录和替身 ffmpeg 在模拟器里也都能用（第 8 条）。`simulator` **全绿**（x86_64 的模拟器里是同一张画面）。`ipa` 挂在配置时克隆 nlohmann/json 上：刚启动的机器 DNS 还没通（第五轮也是这个位置，那次是连接超时），脚本给配置这一步加了重试（`a7d486c`）。
- **2026-12-08 第十轮**（`a7d486c`）：**三档第一次全绿**（`ipa`、`core-tests`、`simulator`，Intel 机器，一轮约 17 分钟，不用排队）。产物：`yinxia-0.3.0-ios-unsigned-ipa`（约 14 MB）、`yinxia-ios-simulator`（截图 + App 日志）、`yinxia-ios-core-tests`（单测日志，627 条全过）。阶段 0 到此完成；真机上的安装和启动由用户来做（handoff.md 待人工验收第 22 条）。
- **刻意没做**：任何 Swift 代码（阶段 1 才开始写）；`MPMediaLibrary`（§20.2 的默认值）；签名（CI 只出未签名的包）。
- **2026-12-09 阶段 1「能播本地音乐」的代码**（`3b395b6` 原生桥接、`6f9ab8a` 核心的 `library.rebasePaths`、`9fe6ea2` Dart 的容器搬家、`c80ae36` 导入和导出的界面；落地注在 §20.4 / §20.5）。本机：Dart 731 条通过（另 1 条原生 mpv 回归缺省跳过），核心 `ctest` 657 条全过。iOS 的 CI 跑了两轮，第二轮（`6ff5a0a`）**三档全绿**：
  - **第一轮**（`c80ae36`）：`ipa` 绿——Swift 桥接第一次真编过（`Runner.app` 34.1 MB，未签名的 IPA 约 14 MB）；`core-tests` 绿（632 条用例、201149 条断言，含 `library.rebasePaths` 的 5 条新用例）；`simulator` 挂在这一档新加的「Swift 桥接逻辑单测 + 类型检查」上：单测 100 条断言全过，类型检查报 `'Flutter/Flutter.h' file not found`——`swiftc` 的 `-F` 指到了 `Flutter.framework` 自己，应该指它所在的目录（`6ff5a0a`，见 §20.3「Swift 这一侧怎么验」）。回看这一轮的代码还查出一个类型检查查不出的错：`openUrl` 的参数是 `{url: …}`，第一版当成裸字符串读，永远回 `invalid_url`（`b1545c9`，解析挪进有用例的 `OpenUrlPolicy.allowedUrl`）。
  - **第二轮**（`6ff5a0a`）：三档全绿（这次四个平台的 workflow 同时跑，`core-tests` 排在最后，整轮约 29 分钟）。`simulator`：Swift 桥接逻辑单测 103 条断言全过、Runner 的 Swift 文件类型检查通过，App 装进 iPhone 16 Pro 模拟器启动 30 秒后进程还在，App 日志里没有崩溃关键字；`core-tests`：632 条用例、216596 条断言全过；`ipa`：照常出包。
  - **没验的**：真机上的一切（§20.6 第 12 条）——导入、出声、锁屏、后台、来电、拔耳机、重装后数据还在，都要用户按 handoff.md「待人工验收」第 23–27 条来验。
- **阶段 1 刻意没做**（留给阶段 2）：钥匙串（`yinxia/credentials`）、系统分享面板（`shareFiles`）、计费网络（`isMeteredNetwork`）、Google Drive 登录（`yinxia/google_auth`）、`MPMediaLibrary`。
- **2026-12-09 阶段 2 第一批**（`3e234fb` 同步密钥的 id、`639379e` 钥匙串、`d77bc5a` 系统分享面板和计费网络；落地注在 §20.4 / §20.5）。做钥匙串的时候对着三端的 id 校验查出：投递箱同步的密钥一直拿不合形的 id 去存，三个原生端都回 `invalid_arg`——Windows 和 Android 上「创建 / 加入同步库」其实也一直是失败的（用例里换成了内存实现，没发现）；改法是把 Dart 的常量换成 UUID 的形状。本机：Dart 738 条通过（另 1 条原生 mpv 回归缺省跳过）。iOS 的 CI（`d77bc5a`，Intel 机器，`simulator` 一档约 23 分钟）**三档全绿**：`simulator`——Swift 桥接逻辑单测 14 条用例、152 条断言全过（**其中「凭证：真的钥匙串存取删」在 macOS 主机上真的跑了**，没有跳过），Runner 的 Swift 文件类型检查通过，App 装进 iPhone 16 Pro 模拟器启动 30 秒后进程还在，App 日志里没有崩溃关键字；`core-tests`——632 条用例、187382 条断言在模拟器里全过；`ipa`——照常出包。同一次推送的 Windows、Android、yinxiad 三条 workflow 也都绿。
- **2026-12-09 阶段 2 第二批：Google Drive 登录**（`ca80377` 主体，两处修补 `ae9449f`、`be4a2b2`；落地注在 §20.4「Google 登录」和 §20.5）。iOS 没有 Google Play 服务，改走桌面那条流程（回环端口 + PKCE + refresh token，同一份「桌面应用」OAuth JSON），授权页由系统的授权窗口弹出来（`ASWebAuthenticationSession`，通道 `yinxia/web_auth`），不用另外在 Google Cloud 注册 iOS 客户端。本机：Dart 753 条通过（另 1 条原生 mpv 回归缺省跳过），`flutter analyze` 零 issue；核心没改（`ctest` 657 条是上一批的数字）。iOS 的 CI 跑了四轮：
  - **第一轮**（`ca80377`）：`simulator` 挂在这一档的类型检查上——`ASWebAuthenticationSessionError.Code` 在 CI 的 SDK 里没有 `presentationInvalid` 这个成员（Apple 文档列了它），Swift 编不过；桥接逻辑单测本身 176 条断言全过。改法是只认 `canceledLogin`，其余都当「窗口没弹出来」（`ae9449f`，见 §20.4「Google 登录」）。同一轮的其余两档被下一次推送取消。
  - **第二轮**（`ae9449f`）：Swift 桥接逻辑单测和类型检查通过，yinxiad、Android 两条 workflow 绿；Windows 和 iOS 被下一次推送取消（连续推送时 CI 会取消同分支上还在跑的旧检查）。
  - **第三轮**（`be4a2b2`）：`ipa` 绿（照常出包）；`simulator` 绿——Swift 桥接逻辑单测 176 条断言全过、Runner 的 Swift 文件类型检查通过、App 装进 iPhone 16 Pro 模拟器启动 30 秒后进程还在、App 日志里没有崩溃关键字；`core-tests` 挂了一条：`transcode cancel stops a running job midway` 等第一个文件转完的 20 秒上限被耗光。**不是回归**（核心代码没动，上一批 `d77bc5a` 同一份核心代码是全绿的）：那一轮的 macOS 机器特别慢——同一台机器上 `simulator` 一档同时在装 App，「启动一台 iPhone 模拟器」两档各花了 5 分钟，测试程序从 `simctl spawn` 到打出第一行用了 43 秒。Windows、Android、yinxiad 三条 workflow 绿。
  - **第四轮**（`a14d55d`，只改用例）：`test_ffi_transcode.cpp` 里等子进程的两处上限（`waitForJob` 的缺省值、「取消正在跑的任务」那一处）从 20 秒放宽到 60 秒——平时几百毫秒就到，上限只在机器卡住或真有 bug 时起作用。iOS 的 CI **三档全绿**（这一轮机器也不快，「启动一台 iPhone 模拟器」又花了五六分钟，没再超时）：`core-tests`——632 条用例、223305 条断言在模拟器里全过；`simulator`——Swift 桥接逻辑单测 176 条断言全过、Runner 的 Swift 文件类型检查通过、App 装进 iPhone 16 Pro 模拟器启动 30 秒后进程还在、App 日志里没有崩溃关键字；`ipa`——照常出包（`Runner.app` 34.2 MB，未签名的 IPA 约 14 MB）。Windows、Android、yinxiad 三条 workflow 也都绿。
  - **没验的**：真机上的一切——从「文件」里选 JSON、授权窗口、回环回调、换令牌、列目录、播放（§20.6 第 16 条；handoff.md「待人工验收」第 31 条）。
- **阶段 2 的代码到此做完**。`MPMediaLibrary` 不做（§20.2）。阶段 3 是真机验收，由用户来做（handoff.md「待人工验收」第 22–31 条）；在用户报回真机上的表现之前，iOS 这一侧没有排定要写的代码。
- **2026-12-10**（`ea7fb4b`，手机端布局按网易云手机端重排，§7.1 落地注「手机端重排」）：没动 iOS 的原生代码，但「我的」页和迷你播放栏是三个平台共用的一份，所以照旧看了一眼 iOS 的 CI——**三档全绿**（`core-tests`、`simulator`、`ipa` 三个作业都成功：核心单测在模拟器里全过，App 装进 iPhone 模拟器启动后进程还在，`ipa` 照常出包）。模拟器冒烟只证明「启动后不崩」，新的手机布局在 iPhone 上的样子没有人看过（handoff.md「待人工验收」第 37 条是按 Android 写的，iPhone 上可以照着走一遍）。
- **2026-12-10**（`78e82d4`，手机底部并成三个 Tab，§7.1 落地注「手机端重排」）：同样没动 iOS 的原生代码，照旧看了一眼 iOS 的 CI——**三档全绿**（`core-tests`、`simulator`、`ipa` 三个作业都成功，这轮没有重跑）。三个 Tab 的底栏在 iPhone 上的样子没有人看过。
- **2026-12-10（续）**（`fb4f270` 交叉淡化、`ba57368` 下载器改用 Windows Terminal、`9e20bdc` 写盘改名被占用时重试、`df2de9b` 应用内代理、`0e5643c` 代理地址里的用户名密码 + 用例加固）：这几轮都没有动 iOS 的原生代码（改的是三个平台共用的 Dart 代码和 Windows 的启动代码），每一轮的 iOS 检查都是三档全绿（`ba57368` 那一轮 `simulator` 一档 36 分钟；`0e5643c` 那一轮只跑完了 iOS——Windows 和 Android 被两分钟后的下一次推送取消，那一次推送的三条都绿）。交叉淡化在 iOS 上用的是同一套「两个解码器轮换」的代码，iPhone 上有没有真的叠上没有人听过；应用内代理在 iOS 上同样是只支持 HTTP 代理，「跟随系统」同样等于直连（§19.5.5），没有验过。

- **2026-12-10（手机端重排第二批）**（`1961251` 曲目行 / 列表页头 / 音乐库、`146c8f9` 二级页只盖住内容区；落地注在 §7.1 / §7.3）：这两个提交和文档提交 `37b470f` 是一次推上去的，iOS 的 CI 跑在 `37b470f` 上——**三档全绿**（`core-tests`、`simulator`、`ipa`，一次通过，没有重跑）。`ios.yml` 按一次推送里改动的路径过滤：这次推送里有改到 `app/lib/**` 的提交，所以头上的纯文档提交也跟着跑了一轮（单独推一个纯文档提交是不跑的，`51381f9` 就没有）。二级页只盖住内容区、底部三个 Tab、窄屏的两行式曲目行在 iPhone 上的样子没有人看过，iPhone 上的左边缘右滑返回也没验（handoff.md「待人工验收」第 43 条）。

- **2026-12-10（桌面曲目表的键盘和多选）**（§7.2 落地注「键盘和多选」）：没有动 iOS 的原生代码。多选只认鼠标，触屏上点一下照旧直接播放，所以 iPhone / iPad 上的操作没有变；这一轮的 iOS 检查三档全绿（一次通过，没有重跑）。
- **2026-12-10（在 App 里改歌词、均衡器）**（`5c8bafb`、`1d8776b`；落地注在 §6.2「改歌词」和 §6.3「均衡器」）：都没有动 iOS 的原生代码，两次推送的 iOS 检查都是**三档全绿**（各一次通过，没有重跑）。改歌词在 iPhone / iPad 上走的是「存进音匣的数据目录」那一条（往歌曲旁边写只在桌面上有），编辑页在 iPhone 上的样子、软键盘弹出来之后的布局没有人看过；均衡器在 iOS 上是同一条滤镜链，**出不出声、有没有效果没有人听过**（§6.3 落地注末尾「没验证的」；handoff.md「待人工验收」第 45、46 条）。
- **2026-12-11 跨设备播放接力**（§21）：没有动 iOS 的原生代码（改的是三个平台共用的 Dart 代码和核心），这一轮的 iOS 检查**三档全绿**（`core-tests`、`simulator`、`ipa`，一次通过，没有重跑）——核心新加的 `db/repo_now_playing.{h,cpp}`、`ffi/handlers_relay.{h,cpp}` 和迁移 009 第一次经 Apple clang 编译并跑过核心单测（在模拟器里）。退出前「把本机没在播了推出去」的那一步只有桌面有（§21.5），iPhone 上一律没有；两台设备之间的接力没有人在真设备上试过（handoff.md「待人工验收」第 47 条）。
- **2026-12-14 网页端的编译试验和 CI**（`013d14e` 核心编成 WASM 的试验（§22）和 `1cd2cb9` `wasm.yml` 是一次推上去的，iOS 的 CI 跑在 `1cd2cb9` 上）：没有动 iOS 的原生代码；核心里只多了 `core/wasm/` 和 `core/CMakeLists.txt` 开头**只在 Emscripten 下生效**的编译选项，Apple clang 编的时候和原来一样。这一轮的 iOS 检查**三档全绿**（一次通过，没有重跑；`core-tests` 30 分钟、`ipa` 17 分钟、`simulator` 44 分钟——到这时为止最长的一轮，机器偏慢，没有超时）。

---

## 21. 跨设备播放接力（FR-8.8）

同一份同步库里的几台设备互相看得到「那台此刻在听什么」；在本机播放栏里点一下，那首歌就在**这台**设备上从对方此刻的位置接着放。它只建在 §19 的投递箱同步上，没有新协议、没有新文件：每台设备「此刻在播什么」塞在它本来就每轮发布的**设备卡片**（`device.yxs`，§19.10.5 发布 / §19.10.6 拉取）里，读到卡片的那台把它落进自己库里的一张表。

和需求里写的「Spotify Connect 式」有四处不同，都是 §13.1 的默认值：**接力不会让对方停下**（两台可以同时放）、**不是实时的**（随每轮同步走）、**不自动接力**（只提示，由用户点）、**只在网盘投递箱模式下有**（自建服务器 `yinxiad` 那条路上没有放它的地方）。

2026-12-11 代码和用例做完（§21.7）。**两台真设备之间没有验过**（§21.6；handoff.md「待人工验收」第 47 条）。

### 21.1 用户看到什么

- **播放栏里的「接力」按钮**：有别的设备可以接力时才出现（没有就完全不占位）。图标是「设备」，有设备正在播放时亮成主色、右上角带一个小圆点，提示文字是「别的设备正在播放，可以接力」；只有暂停着的设备时是次要色，提示「接力」。
- **面板**（点按钮弹出）：每台设备一行——设备名，「正在播放」或「N 分钟前播放到 mm:ss」，曲目。最上面一句「点一台设备，它正在听的歌就在这台设备上接着放；对面不会停。」
- **提示**：本机没在播的时候，别的设备开始播了，屏幕下方提一句「「手机」正在播放 歌——可以在播放栏里点接力，在这台设备上继续」，右边带「接力」按钮。
- **接力之后**：本机从对方此刻的位置开始放那一首，队列换成对方的（从那一首起）；对方照常放它的。倍速还是本机的。

「可以接力」= 那台设备 7 天内上报过、那一首在本机库里有（按 §5.1 的跨设备身份对上，不是按曲目 id——同一首歌在两台设备上 id 不同）、而且没有在设置页的设备列表里隐藏它。本机自己的那一行不算。

### 21.2 数据：`now_playing` 表（迁移 009）

```sql
CREATE TABLE now_playing (
  device_id     TEXT PRIMARY KEY,
  name          TEXT NOT NULL DEFAULT '',
  track_ref     TEXT NOT NULL DEFAULT '',
  track_hint    TEXT NOT NULL,
  position_ms   INTEGER NOT NULL DEFAULT 0,
  playing       INTEGER NOT NULL DEFAULT 0,
  rate_permille INTEGER NOT NULL DEFAULT 1000,
  duration_ms   INTEGER NOT NULL DEFAULT 0,
  captured_at   INTEGER NOT NULL DEFAULT 0,
  queue         TEXT NOT NULL DEFAULT '[]'
);
```

- **每个设备一行**，`device_id` 是它在同步库里的设备 id。本机那一行由 `nowplaying.set` 写（Dart 的 `RelayPublisher`），别的设备的行由 `nowplaying.merge` 写（`MailboxEngine` 读到它们的卡片时）。
- `track_hint` 是当前曲的身份提示（§5.1：`{contentId, sourceId, remoteId, title, artist, album, albumArtist, durationMs}`），`track_ref` 是同一件事的字符串写法，只给人和日志看。`queue` 是队列里（从当前曲起、最多 20 个）的身份提示，JSON 数组。
- `captured_at` 是这一行在**作者那台设备**上写入的时刻，取同步时钟（`sync::nowMs`，§19.10.9）。接收方拿它判断新不新鲜（比已有的行旧就不采纳）、算「多久以前」、把播放位置往前推算。
- `rate_permille` 是倍速的千倍（库里不用浮点列）；只用来外推进度，接力时不带到本机。

**这张表不写 `change_log`，也不进分段 / 快照 / 备份。** 三个原因：

1. 它是「此刻」的状态，不是一条资料：播放时每 5 秒变一次，进变更流就是往同步目录里不停地写马上作废的行。
2. **已经发出去的 v0.3.0 不能遇到它**：v0.3.0 应用别人的分段时要求整份应用成功，读到不认识的实体会把整份判成失败、一直卡在那个作者上。设备卡片是另一条路——老版本只读卡片里它认识的几个键，多出来的 `nowPlaying` 不看。
3. 设备卡片本来就每轮重写、永远只有最新的一份，正好是「原地更新」的语义。

**行什么时候没了**：换同步库（`sync.key.set` 带了不同的 `libraryId`）时整表清空——旧库里别的设备的播放状态没有意义；库从备份还原后换设备 id（`rotateDeviceId`）时删掉旧身份那一行，否则它会被当成「另一台设备」；对方的卡片里不再带 `nowPlaying`（它升级了、或者打开了「播放记录不上传」）时删掉它那一行。

**落地注（2026-12-11，迁移 009）**

- 文件 `core/src/db/migrations/009_now_playing.sql`，`kLatestVersion = 9`；只新建这一张表，旧表不动（`test_migrations.cpp` 有一条 v8 → v9 的用例）。0.3.0 及更早的版本打不开 schema 9 的库（它只认到 7），和 008 一样。
- 仓库层 `core/src/db/repo_now_playing.{h,cpp}`：`getNowPlaying` / `listNowPlaying`（按 `device_id` 升序）/ `upsertNowPlaying` / `deleteNowPlaying` / `clearNowPlaying`，线格式 `nowPlayingToJson` / `nowPlayingFromJson(record, queueMax)`，上限 `kNowPlayingQueueMax = 20`。读的时候不认识的东西一律兜底：不是对象、或者没有当前曲的提示 → 当作「没有记录」；缺的字段取默认值；倍速夹在 100–10000；队列里只收对象，超过上限的丢掉。
- 清理的两处：`handleSyncKeySet`（`ffi/handlers_mailbox.cpp`）和 `rotateDeviceId`（`sync/mailbox.cpp`）。

### 21.3 怎么传：设备卡片 + `nowplaying.*`

**卡片里的样子**。`device.yxs` 原来是 `{name, platform, lastSeenAt, app}`，现在多一个键：

```json
{
  "name": "电脑", "platform": "windows", "lastSeenAt": 1734000000000, "app": "0.3.1",
  "nowPlaying": {
    "track": {"contentId": null, "sourceId": null, "remoteId": null,
              "title": "歌", "artist": "手", "album": "专辑",
              "albumArtist": "手", "durationMs": 200000},
    "trackRef": "fp:手|专辑|歌|200",
    "positionMs": 30000, "playing": true, "ratePermille": 1000,
    "durationMs": 200000, "capturedAt": 1734000000000,
    "queue": [{"…当前曲…": "同上面的 track"}, {"…下一首…": "同样的形状"}]
  }
}
```

设备 id 和设备名不在记录里（卡片外层的 `name` 就是设备名）。

- **发布**（`MailboxEngine` 每轮发布的最后一步，写 `device.yxs` 之前）：「播放记录不上传」关着才调 `nowplaying.own` 把本机那一行放进卡片；开着就不带这个键。不管带不带，都记下 `relayPublishedAt`（这一轮封卡片的时刻，墙上时钟），退出收尾拿它判断有没有没发出去的状态（§21.4）。
- **拉取**（`_readPeerMeta` 读到某台设备的 `device.yxs` 时）：调 `nowplaying.merge`，把 `nowPlaying` 原样交给核心。**没有这个键就是「它不再上报了」**，核心删掉它那一行——所以打开了「播放记录不上传」的设备会从别人的接力名单里消失，而不是留着一条越来越旧的记录。
- **新旧版本混用**：v0.3.0 读到多出来的 `nowPlaying` 键不看，照常工作；新版本读到 v0.3.0 写的卡片（没有这个键）就是「那台设备不上报」。

**五个 FFI 方法**（`core/src/ffi/handlers_relay.cpp`；参数和返回见 §4.2 的表；**都不发事件**）。几条容易写错的规矩：

- `nowplaying.set`：`playing` 必给。**给了 `trackId`**：曲目在本机库里找不到（已经删了）时返回 `{ok:false, applied:false}`，**行不动**——别的设备看到的还是上一次上报的那一首，而不是突然变成「没在播」。`positionMs` 缺省 0；`ratePermille` 缺省沿用上一行的（没有就是 1000），夹在 100–10000；`durationMs` 缺省沿用上一行的；`queueIds` **给了才重建队列**（本机没有的曲目不进，最多 20 个），没给沿用上一行的。**没给 `trackId`**（试听在线曲、队列清空）：`playing` 必须是 false，否则 `invalid_arg`；原来有行就复制一份、只把 `playing` 置 false（曲目 / 进度 / 队列留着，别的设备看到的是「上次播放到」）；原来没有行就什么都不写，返回 `{ok:true, applied:false}`。Dart 的 `MailboxRepository.setNowPlaying` 只在 `ok` 且 `applied` 都成立时返回 true。
- `nowplaying.merge`：只处理别的设备（`deviceId` 等于本机的不动）。记录读不出来（不是对象 / 没有当前曲）→ 删那一行，`applied` = 确实删掉了一行；`capturedAt` 不比已有的行旧才采纳；`name` 没给就用已有的那一行里的名字。
- `nowplaying.list`：跳过已退役的设备 id（`sync_retired_devices`）；`hidden` 读的是设备台账 `sync_peers.hidden`；`trackId` 是用 `db::resolveTrack` 把 `track_hint` 对到**本机库**的结果。`now` 是同步时钟的「现在」——`sync::peekNowMs(db)`，和 `nowMs` 的区别只是不写 floor（只读的方法不该产生写入）。
- `nowplaying.resolve`：那一行的当前曲和队列对到本机库的曲目 id；当前曲排在队首，队列里对不上的丢掉。

### 21.4 Dart 与界面

| 文件 | 管什么 |
|---|---|
| `core/models/now_playing.dart` | `NowPlaying`：`nowplaying.list` 每一项（设备、`mine` / `hidden`、名字、`trackId`（本机库里的，可空）、曲目资料、位置、`playing`、倍速、时长、`capturedAt`）和它的 `fromJson` |
| `features/relay/data/relay_store.dart` | `RelayStore` 接口：`setNowPlaying` / `ownNowPlaying` / `mergeNowPlaying` / `listNowPlaying` / `resolveNowPlaying`。接力的代码只认这个接口，用例里换成假实现（`test/features/relay/relay_fakes.dart`） |
| `features/relay/relay_rules.dart` | 不碰 IO 的那一半：常量、`relayFreshWindow`、`relayOffers`、`relayStartPositionMs`、`relayTakeoverTarget`、界面上的几句文案 |
| `features/relay/relay_publisher.dart` | `RelayPublisher`：听播放器，按节奏写本机那一行 |
| `features/relay/relay_controller.dart` | `RelayController`（`ChangeNotifier`）：读各设备的行、算出可以接力的那些、发提示、执行接力、退出收尾 |
| `features/relay/providers.dart` | `relayControllerProvider`：只在 `syncMode == mailbox` 时建控制器 |
| `features/sync/data/mailbox_repository.dart` | `implements RelayStore`，五个方法原样转发给核心 |
| `features/sync/mailbox_engine.dart` | 发布时把本机那一行放进设备卡片、记 `relayPublishedAt`；拉取时合并别台的记录 |
| `ui/playback/relay_button.dart` | `RelayButton`（播放栏里的按钮）和 `RelaySheet`（设备列表） |
| `ui/playback/player_bar.dart` | 三档播放栏里给按钮留位置 |
| `ui/app_shell.dart` | 订阅控制器的提示并弹 SnackBar；退出收尾里夹进接力（见下面「退出」） |

**本机那一行怎么写**（`RelayPublisher`）。`PlayerService` 每个进度 tick、淡入淡出的每一格都会通知监听者，所以分两种节奏：

- **换曲、播放 / 暂停翻转**：立刻写一次，并调 `syncSoon()`（就是 `SyncTrigger.bump()`，改动后约 10 秒那一轮同步）——这两件事别的设备最该早点知道。启动时恢复上次会话的那一次通知不算（`restored`）：只写行、不安排同步，调度器启动后本来就有一轮。
- **播放当中**：每 5 秒写一次进度（和 `PlayerService` 落断点是同一个节奏）。
- **暂停的时候**不写，除非在暂停状态下拖了进度条、位置变了 5 秒以上（`seekThresholdMs`）。
- **`loading` 状态的通知不写**（换曲中间的一瞬，后面紧跟着 `playing` / `paused` / `error` 的通知），换一次曲只写一行。
- **「播放记录不上传」开着**（`sharing()` 为 false）：什么都不写，也不安排同步——写了也没有人会读。
- 写入排成一队（`_chain`），计时器和换曲前后脚到时后面的等前面的完。写失败只记一行日志（下一个 tick 会再写），不影响播放；没写进去就不更新 `lastWrittenAt`。
- 队列每次都上报：`relayQueueFrom` 从当前这首起按队列顺序绕一圈，最多 20 首——对方接力过来时「下一首」和这边看到的一致。

**什么时候算「正在播放」**。记录是轮询来的，设备被系统杀掉时来不及报「停了」，所以给「正在播放」一个时间窗：`relayFreshWindow(autoSyncMinutes)` = **同步间隔 + 10 分钟，夹在 10–70 分钟**（缺省 5 分钟同步一次 → 15 分钟）。上报时在播、而且记录还在窗口之内，才算「此刻在播」（`relayIsActive`）；过了窗口，同一行显示成「N 分钟前播放到 mm:ss」。

- 同步的间隙里表不会变，所以 `RelayController` 每分钟（`recheck`）拿缓存着的行重算一遍「还在不在播」，不重新读库。
- **「多久以前」一律按同步时钟算**：`nowplaying.list` 带回来的 `now` 是核心的同步时钟，控制器记下它和本机墙上时钟的差（`_clockOffset`，只会 ≥ 0），之后的时间比较都加上这个差。记录里的 `capturedAt` 是对方设备的同步时钟打的，两台设备的钟差几分钟是常事；拿本机的钟去比会把「正在播放」的窗口算长、把接力的起点少外推一段。
- **可以接力的设备**（`relayOffers`）：不是本机的、没被隐藏的、那一首在本机库里有（`trackId != null`）、7 天内上报过（`kRelayOfferAge`）。正在播放的排前面，其余按上报时刻新的在前。界面只在这份名单非空的时候才出按钮。

**接力怎么做**（`RelayController.takeover`）：

1. `nowplaying.resolve` 把那台设备的当前曲和队列对到本机的曲目 id。当前曲对不上（列出来之后本机把这首删了）→ 提示「…上播放的曲目本机已经没有了，接力不了」，不带「接力」按钮。
2. 起点是对方此刻的位置：还在播的按倍速外推到「现在」，不超过时长；没在播的停在上报的位置（`relayStartPositionMs`）。
3. 离结尾不到 2 秒（`kRelayNearEndMs`，算上外推）就从队列里的下一首开头播，没有下一首就这一首从头（`relayTakeoverTarget`）。
4. `PlayerService.restoreSession(曲目, 位置, 队列)` + `toggle()`：`restoreSession` 停在断点上、不自动播（§8.2），接力要的是接着放。
5. 接过来之后本机照常上报自己那一行，对方照常放它的——两边会同时出声，这是有意的（§13.1）。

**提示**。只在每轮同步之后读到新记录的时候判断（`refresh`），而且**本机没在播才提**；同一台设备的同一段播放只提一次（它停下来、或者过了时间窗之后清掉，下次再播再提）。`RelayController` 在整个 App 的生命周期里活着、不挂在某页上，所以由壳（`app_shell.dart`）订阅它的 `notices` 并弹 SnackBar；控制器会跟着同步模式 / 引擎重建，壳用的是 `ref.listenManual`，换了一个控制器订阅跟着换过去。

**界面怎么摆**。按钮在三档播放栏里都有（档位按窗口宽度分，§7.1）：

- 宽屏（≥ 1100）：在中段「播放模式 ⏮ ▶ ⏭ 歌词」的后面。右段（倍速 / 音量 / 队列）在这一档已经排满，再放会溢出；中段是对称居中的，所以有按钮时在 `PlayerModeButton` 前面补一块等宽的 48 像素空白，播放键不挪位。
- 中间档（600–1100）：倍速按钮和队列按钮之间。播放栏 699 宽（窗口 900）时正好排满，所以有按钮时把音量控件前面的 8 像素间距收掉。
- 手机竖屏（< 600）：队列按钮前面。

**退出**（只在桌面上有，`app_shell.dart` 的 `_shutdown`；手机 / 平板上 App 被系统结束之前没有收尾）。顺序是：

1. `relay.prepareQuit()`：停掉计时器、不再听同步；本机还在播的话把「本机没在播了」写进本机那一行。**要在播放器关掉之前**——关掉之后就问不到「刚才在不在播」了。暂停着的行本来就是「没在播」，不重写（那样每次退出都要多推一轮）。正在换曲（`loading`）时那一行还是上一首的「在播」，用「不给曲目」的形式把它标成没在播。
2. `player.shutdown()`。
3. `relay.syncOnQuit()`：退出前本机在播、或者 `publisher.lastWrittenAt` 晚于引擎的 `relayPublishedAt`（还有写下来没发出去的状态），才推一轮（`engine.syncOnce()`），**最多等 5 秒**（`kRelayQuitSyncTimeout`），等不到也照常退出。先关播放器再推，是为了网速慢的时候不用多听几秒歌。
4. 关核心。

每一步各自兜异常，前一步失败不挡后面的。

**接线上的两个坑**（都是写用例时撞到的）：

- `relayControllerProvider` 是 `ChangeNotifierProvider`，它在自己被丢弃（换同步模式、换引擎）时会调控制器的 `dispose()`。**不要再写 `ref.onDispose(controller.dispose)`**，会 dispose 两次、撞断言。
- 壳级 widget 用例里反复 `pumpWidget` 时不要给 `ProviderScope` 换 `UniqueKey`：那会把整棵树连同一个 `FakePlayer` / 控制器一起丢掉重建，而控制器还监听着已经关掉的播放器。要更新就按同样的结构再 pump 一次。

### 21.5 刻意没做 / 已知局限

- **自建服务器（`yinxiad`）模式下没有接力**：那条路上没有设备卡片，要做得另加一个接口，没人提就不做。
- **不是实时的**：对方换曲 / 播放暂停之后，本机要等一轮同步才看得到（联网时约 10 秒那一轮；之后的进度靠外推）。本机自己每分钟只重算时间窗，不重新读库。
- **接力不会让对方停下，也不自动接力**：两台会同时出声。要「把播放挪过来」得有一个让对方停的通道，那是另一个功能。
- **手机 / 平板上没有退出收尾**：App 在播放中被系统收回时，那一行停在「正在播放」，别的设备要等时间窗（缺省 15 分钟）过了才把它降成「上次播放到」。
- **「播放记录不上传」从开切回关、而本机正暂停着**：那一行要等播放器的下一次通知才更新，之前发出去的是开关打开以前留下的那一行——别的设备可能把这一台显示成「正在播放」，最长一个时间窗（§13.1 的默认值是不补写）。
- **时钟**：`capturedAt` 是对方设备的同步时钟打的、比较用的是本机的同步时钟，两台钟差只让接力的起点偏几秒。同步时钟只挡得住 24 小时以内的超前（§19.10.9），一台钟快了好几个小时的设备会让它的记录在本机多算「正在播放」那么久。
- **倍速不带过来**；队列最多 20 首，队列里本机没有的曲目接力后不在队列里。
- **提示只是 App 里的 SnackBar**，不发系统通知；App 不在前台时看不到，回来之后按钮还在。
- `now_playing` 不进备份：换设备 / 从备份还原之后，要等各台设备的下一轮同步才重新出现。

### 21.6 真机上没验的

下面每一条都要**两台设备加一个真的同步位置**（网盘或 WebDAV 的投递箱），本机只有用例（两个真核心共用一个内存网盘）。清单在 handoff.md「待人工验收」第 47 条。

| # | 没验的是什么 | 怎么验 | 不成立时先看哪里 |
|---|---|---|---|
| 1 | 两台设备互相看得到对方的播放状态 | A、B 加入同一个同步库；A 放一首歌；B 的播放栏出现「接力」按钮，并提示「「A」正在播放 …」 | 设置页同步卡的「上次同步时间」有没有前进；B 读 A 的卡片时有没有调 `nowplaying.merge`（`_readPeerMeta`） |
| 2 | 「正在播放」降成「上次播放到」 | A 暂停：B 同步之后按钮变暗，面板里 A 那一行是「N 分钟前播放到 mm:ss」 | A 的那一行有没有写（`RelayPublisher`）、最后一轮有没有发出去（`relayPublishedAt` / `syncOnQuit`） |
| 3 | 接力的起点 | B 点接力：放的是 A 正在放的那一首，进度和 A 此刻相差几秒以内（一轮同步之内的进度靠外推） | `relayStartPositionMs`；两台设备的时钟差 |
| 4 | Windows 退出之后另一台上很快显示「没在播」 | A 在播的时候关窗 / Ctrl+Q；B 同步之后看到 A 是「N 分钟前播放到」；A 这边退出没有明显变慢 | `app_shell.dart` 的 `_shutdown`（`prepareQuit` 在 `player.shutdown` 之前）；网速慢时退出最多多等 5 秒 |
| 5 | 手机上 App 被系统收回 | 手机上放着歌，从最近任务里划掉；另一台设备一个时间窗（缺省 15 分钟）之后把它降成「上次播放到」 | `relayFreshWindow`、`RelayController` 的每分钟重算 |
| 6 | 「播放记录不上传」 | 打开它：另一台设备的接力名单里这一台消失，这一台仍能接力别人；关掉之后重新出现 | `MailboxEngine` 发布那一步（不带 `nowPlaying` 键） |
| 7 | 按钮和面板在真窗口里的样子 | 窗口从最窄拉到最宽：三档播放栏里按钮都不挤、不溢出，宽屏的播放键始终居中；面板里中文设备名、长歌名不溢出 | `player_bar.dart`（三档的留白）、`relay_button.dart` |

### 21.7 用例与进度

- **核心**（`core/tests/test_now_playing.cpp`，6 条，标签 `[relay]`）：`set` 改写本机那一行、队列给了才重建；曲目没了 / 参数不对时行不动；`merge` 落别台的记录、旧的不要、没记录就删行、不碰本机那一行；`list` 标出隐藏的、跳过退役的设备 id；`resolve` 对到本机的曲目 id；两台设备经 `device.yxs` 往返 + 换同步库清空。另有 `test_migrations.cpp` 的 v8 → v9。
- **Dart**：`test/features/relay/relay_rules_test.dart`（7 条：时间窗、队列、谁能接力、起点、放到结尾、文案、`fromJson`）、`relay_publisher_test.dart`（8 条：换曲 / 播放暂停立刻写 + 定时写、暂停时拖进度、下一首和试听在线曲、启动时恢复会话、退出收尾的两种状态、开关开着不写、写失败不抛）、`relay_controller_test.dart`（9 条：列出设备 + 提示只提一次、每轮同步之后重读、本机在播不提示、接力、按同步时钟算、放到结尾、本机没有那一首、退出前推不推、开关）、`test/ui/relay_button_test.dart`（3 条：按钮出没出现、面板和点一台设备、三档播放栏放得下）；`test/features/sync/mailbox_repository_test.dart` 多一条（五个方法对着真核心）、`mailbox_engine_test.dart` 多一条（卡片带记录 / 开关开着不带 / 读到对端卡片落进行）。
- **数字**（2026-12-11，本机）：`flutter analyze` 零 issue；Dart **1006 条通过**（另 2 条原生 mpv 回归缺省跳过）；核心 `ctest` **666 条全过**。
- **没验的**：§21.6 的全部。

---

## 22. 核心编进浏览器：WASM 编译试验（2026-12-14）

用户 2026-12-14 问「当时选这个架构的时候，说好适合转成网页的，现在不知道哪里出错了」，并把网页端的范围定成「浏览 + 播放」（requirements D15）。这一节记的是**试验的结论**，不是网页端的正式设计：核心能不能编进浏览器、跑起来要什么条件、在浏览器里做不了什么，以及由此定下的网页端路线（§22.5、§13.1）。网页服务本身（电脑当服务器的那一半）和界面怎么改成网页上也能编，另起 §23（正式设计，2026-12-14 写定）。

结论先说：

- **核心一直都能编进 WASM，源码一行不用改。** 出错的不是核心，是两件事——① 从 2026-11-24 选型之后没有人按 WASM 编过它，也没有任何检查盯着，所以没有人知道它行不行（这一节之后由 CI 盯着，§22.6）；② 界面这一半从来没有按「网页也要能编」约束过，`flutter build web --wasm` 现在编不过（§22.5）。
- **但「核心编进浏览器」不是网页端该走的路。** 浏览器里的核心读不到电脑上的曲库；NAS / 网盘上的音乐是靠电脑那边的挂载和凭据才读得到的。总得有一个程序替浏览器读文件，核心放在那个程序里就够了，浏览器里只放界面（§22.5）。

### 22.1 怎么编的

- **工具链**：Emscripten（emsdk）7.0.5。开发机装在 `D:\yx-wasm\emsdk`（2.7 GB，不在仓库里；C 盘紧张，AGENTS.md 硬约束 5）。它自带配套的 node（24.19.0）；系统里的 node 24.12.0 跑冒烟程序结果一样。emsdk 的安装工具本身是用 Python 写的，这里只通过 `emsdk` 的包装脚本调用。
- **仓库里的落点**（核心源码没动，只加了构建文件）：
  - 根 `CMakeLists.txt`：开关 `YINXIA_BUILD_WASM_SMOKE`（缺省 OFF），ON 时进 `core/wasm/`。
  - `core/CMakeLists.txt` 开头：`if(EMSCRIPTEN) add_compile_options(-pthread -fexceptions)`——核心在 Emscripten 下必须带线程和异常编（§22.3 规矩一、三）。写在目录这一层，之后建的 target（含 TagLib、tests/）都带上；别的平台上 `EMSCRIPTEN` 没有定义，等于没有这几行（改完之后普通的 MinGW 构建重新配置、`ninja: no work to do`，`ctest` 666 条全过）。
  - `core/wasm/CMakeLists.txt`：把 `yinxia_core_static` 和 `smoke.cpp` 链成 Emscripten 可执行文件 `yx_wasm_smoke`；不是 Emscripten 工具链时直接报错。这个目标是根 CMakeLists 里 `add_subdirectory` 进来的，**不在 `core/` 的目录作用域里**，上面那句 `add_compile_options` 管不到它：`-pthread -fexceptions` 它编译时要自己带一份，链接那一次也要再给——少了 `-pthread`，链接器直接报 `-sPROXY_TO_PTHREAD requires -pthread to work!`（第一次按 CI 的方式从头编就是红在这里）。
  - `core/wasm/smoke.cpp`：冒烟程序（§22.2）。
- **命令**（开发机，在仓库根目录；`build-wasm/` 被 `.gitignore` 里锚在根上的 `/build-*/` 盖住）：

```bash
source /d/yx-wasm/emsdk/emsdk_env.sh
cmake -S . -B build-wasm -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE=D:/yx-wasm/emsdk/upstream/emscripten/cmake/Modules/Platform/Emscripten.cmake \
  -DCMAKE_BUILD_TYPE=Release \
  -DYINXIA_BUILD_TESTS=OFF -DYINXIA_BUILD_CLI=OFF -DYINXIA_BUILD_SERVER=OFF \
  -DYINXIA_WITH_CURL=OFF -DYINXIA_BUILD_WASM_SMOKE=ON
cmake --build build-wasm --target yx_wasm_smoke
node build-wasm/core/wasm/yx_wasm_smoke.js
```

  - curl 关掉（`YINXIA_WITH_CURL=OFF`）：核心走 `YINXIA_NO_CURL` 的降级分支，下载和在线曲源在 WASM 里不可用；vendored 的 curl 没有在 Emscripten 下试过（§22.4）。
  - 链接参数（`core/wasm/CMakeLists.txt`）：`-pthread -fexceptions -s EXIT_RUNTIME=1 -s STACK_SIZE=1048576 -s PTHREAD_POOL_SIZE=8 -s ALLOW_MEMORY_GROWTH=1 -s PROXY_TO_PTHREAD=1`，每一条的理由写在那个文件的注释里，来由见 §22.3。
  - 数字（开发机）：配置约 107 秒（Emscripten 的工具链文件要探测很多编译器特性），全量编译 344 步、0 个错误；唯一的警告是 `scan/remote_scan.cpp` 里 5 处 `u8path` 的弃用提示（和 WASM 无关）。
- 试验过程中另外建的两个构建（不带线程的、带线程但不带异常的）和复现死锁用的小程序都在开发机的 `D:\yx-wasm\smoke\`，不入库；结论都记在 §22.3。

### 22.2 冒烟程序跑了什么

`smoke.cpp` 经 C ABI（`core/include/yx/ffi.h`，和 App 的 `dart:ffi` 走的是同一组函数）走一遍最小的一条日常路径。曲目不靠 `--preload-file`：用 `core/tests/audio_fixture.h` 的 `writeWav` 现写两个 1 秒的 8 kHz 单声道 WAV 进 Emscripten 的内存文件系统（MEMFS），一个叫 `Track One.wav`，一个叫 `中文 歌名.wav`（顺带验 UTF-8 文件名）。

1. `yx_abi_version` 和头文件里的 `YX_ABI_VERSION` 一致；`yx_init` 建库（数据目录 `/yx-data`）。
2. `library.addRoot` + `library.scan.start`，按状态轮询到扫描结束；检查状态是 `done`、扫进来 2 首。
3. `library.tracks.query`：共 2 首；中文标题原样入库；TagLib 在 WASM 里读到了时长 / 采样率 / 声道（1000 ms、8000 Hz、1 声道）。
4. `favorite.set / list`（1 首）；全文搜索（SQLite 的 FTS5）命中 1 首；`playlist.create / addItems / items`（1 首）；`library.stats` 是 2 首、总大小 32088 字节（两个 WAV 的字节数）。
5. **错误路径**：参数 JSON 坏了、方法名不存在、参数类型不对，三次调用都必须拿到 `{"ok":false,…}` 的信封，而不是让实例死掉；`yx_init` 收到坏的 JSON 时返回空并给出原因。
6. `yx_shutdown` 之后检查收到过 `library.changed`、`scan.progress`、`scan.done` 三种事件各至少一次。

结果（开发机，系统的 node 24.12.0 和 emsdk 自带的 24.19.0 各跑一次）：**33 项检查全过**，退出码 0；扫两个文件 58–180 毫秒，整个程序半秒跑完。产物大小（Release，开发机）：`yx_wasm_smoke.wasm` 约 4.3 MB（4,305,143 字节，gzip 后 1,518,734），`yx_wasm_smoke.js` 118,679 字节。

### 22.3 三条硬规矩（以后真要把核心编进浏览器时照着做）

**规矩一：必须 `-pthread`。** 不带线程的构建编得过，但 `yx_init` 直接 abort：`CoreContext::openDatabase()`（`ffi/context.cpp`）会建 `DownloadManager`，它的构造函数里就起工作线程（`download_manager.cpp` 的 `startWorkers()`）；没有线程时 `std::thread` 抛 `system_error`（「thread constructor failed」），缺省构建里又没有异常处理，于是整个实例 abort。核心里起线程的地方还有扫描（`scanner.cpp`）、标签解析池（`parse_pool.cpp`）和转码（`transcode/job_manager.cpp`、`transcode/process.cpp`）。多线程的 WASM 在浏览器里要求页面带 **COOP / COEP 两个响应头**（跨源隔离），否则线程起不来——这一条**只在 node 里验过，真浏览器里没试**。

**规矩二：界面线程（主线程）不能阻塞等核心。** Emscripten 的 pthread 跑在 Web Worker 上，worker 线程上的文件读写要由主线程的事件循环代为完成，worker 停在那里等结果。主线程要是正阻塞着等这个 worker（join、忙等），就没有人替它做文件 IO，两边互相等——死锁。最早那版冒烟程序就是这样卡住的：`main()` 占着主线程等扫描结束，扫描线程卡在写库的 COMMIT 里。试验里另外用一个单独的小程序确认过原因不在核心：worker 线程拿着一把锁做文件 IO、主线程等这把锁（模仿 `yx_call` 里等 `dbMutex`）就永远卡住；同一个 worker 只做计算、不碰文件时，主线程等它不会卡。冒烟程序的做法是 `PROXY_TO_PTHREAD`：把 `main()` 挪到一条 pthread 上，把主线程的事件循环空出来。**放到浏览器里就是：核心跑在 Web Worker 上，界面线程对它的每一次调用都是异步的（`postMessage` 往、`onmessage` 回），任何时候都不许同步等。**

**规矩三：必须 `-fexceptions`，编译和链接都要。** Emscripten 缺省不给 C++ 异常生成处理代码，`throw` 直接 abort。核心的 `yx_call`（`ffi/ffi_api.cpp`）靠 `catch (const std::exception&)` 把「参数 JSON 坏了」「方法不存在」「类型不对」「IO 失败」变成 `{"ok":false,"error":{…}}` 的信封，Dart 侧的 `CoreClient.call` 再把它变成 `CoreException`。不带异常的那次试验里，第一个坏调用就让整个实例 `Aborted(undefined)`；加上 `-fexceptions` 之后三种坏调用都正常返回信封（§22.2 第 5 条盯着）。代价是 wasm 大约 0.94 MB：同一份源码，不带异常 3,369,225 字节（gzip 1,311,299），带异常 4,295,803 字节（gzip 1,515,851），gzip 之后多约 0.2 MB。**没核实的**：这个版本的 Emscripten 把 `-fexceptions` 降成哪一种（在 JS 里模拟，还是 WebAssembly 的异常处理提案），以及各浏览器对后一种支持到哪一步——动手时先查，再决定要不要换成 `-fjs-exceptions`（没试过），或者让核心的错误路径不靠异常（改动大，不划算）。

另有一条链接器的提示：`-pthread` 加 `ALLOW_MEMORY_GROWTH` 时它建议改用 `-sGROWABLE_ARRAYBUFFERS=2`（内存增长之后，非 wasm 的代码会慢）。没试——冒烟程序的数据量太小，看不出差别。

### 22.4 在浏览器里做不了 / 没做的

- **起不了子进程**：转码（`yinxia-convert`）、内置下载器的 Node、`ffmpeg` 在浏览器里都不存在。D15 已经把下载、转码排除在网页端之外，这一条不挡路。
- **没有网络**：curl 没编进去（`YINXIA_WITH_CURL=OFF`）。核心里用 libcurl 的只有下载和在线曲源那一部分，走 `YINXIA_NO_CURL` 的降级分支；把 vendored 的 curl 编进 Emscripten 没有试过。
- **文件系统是内存里的**：MEMFS 刷新页面就没了。冒烟程序的数据目录和曲目都是现写进内存的；要留住数据得接 IDBFS / OPFS（Emscripten 支持，没做）。曲库和音乐文件从哪来是更根本的问题（§22.5）。
- **事件从 worker 线程里发出来**：`on_event` 是在发它的那条线程上直接调进来的（扫描线程，或者调 `yx_call` 的那一条），浏览器里要经 `postMessage` 送到界面线程。
- **大曲库没试过**：只扫过 2 个文件。几千首的库在 WASM 里扫描多慢、内存够不够（`ALLOW_MEMORY_GROWTH` 能不能长上去），都没有数。
- **真浏览器里一次都没跑过**：COOP / COEP、各浏览器对多线程 WASM 和异常的支持、Safari，全都没验。这一节里所有「跑起来了」都是**在 node 里**跑起来的。

### 22.5 这对网页端意味着什么

**「哪里出错了」**（用户 2026-12-14 的问题）。2026-11-24 选型时说的是「界面用 Flutter Web、核心可以编成 WASM」，这句话本身没有错——核心确实能编（这一节）。错在两处：

1. **没有检查。** 那次讨论之后没有人按 WASM 编过核心，也没有任何东西盯着它；文档里 WASM 只留在 handoff.md 的「候选做法」里，§6.8 的服务模式写进去的是另一种形态。偏没偏、偏了多少，没有人知道。现在有了（§22.6）。
2. **界面这一半从来没有按网页约束过。** `flutter build web --wasm` 现在编不过：编译器先撞在 `dart:ffi` 上（`lib/core/ffi/` 的三个文件和 `lib/platform/system_proxy.dart`），它还没走到的地方还有 56 个文件 import 了 `dart:io`（文件、`HttpClient`、`Platform`、`Process`、`ServerSocket`），以及 `lib/main.dart` 和 `lib/playback/audio_backend.dart` import 的 `media_kit`（它不支持网页）。这不是哪一步改坏的——界面从一开始就只按 Windows / Android / iOS 写，每个新功能都在往上加。补回来的做法写在 §23；在那之前先加一道「只减不增」的用例，防止继续偏（已经加了，§23.9）。

**但核心不该编进浏览器。** 技术上编得过、跑得起来，可网页端要的是「看电脑上那份曲库，放电脑上——和它挂着的 NAS / 网盘上——的歌」。浏览器读不到电脑上的文件；NAS 上的音乐是电脑用挂载好的目录 / WebDAV 读到的，Google Drive 和百度网盘是电脑用存在系统凭证存储里的令牌读到的——浏览器哪一样都没有，也不该把那些凭据放进网页。所以**必须有一个程序替浏览器读文件，这个程序就是服务器；核心放在它里面就够了**，浏览器里只放界面。核心编进浏览器之后得到的只是一份「浏览器自己的、空的、刷新就没的曲库」，和用户要的不是一回事。

**所以网页端的路线是**（§13.1 的默认值；用户 2026-12-14 同意按这个顺序往下做，但没有逐条确认过）：

1. **先做「电脑上开着的音匣当服务器」**：Windows 版里内置一个网页服务（配对、把界面要的数据交给浏览器、按需传送音频和封面），同一套 Flutter 界面编成 WASM 在浏览器里跑。浏览器看到的就是电脑上那份曲库，用户也不用维护 NAS。代价是电脑得开着。
2. **再把同一个网页服务做成无界面的 Linux 程序**，放到用户的 Linux 服务器上（用户 2026-12-14 提到有）。它能不能读到 NAS 上的音乐，取决于那台服务器和 NAS 在不在同一个网络里、音乐怎么挂上去——**动手之前先问用户**。
3. **核心编进浏览器（纯 WASM、不要服务器）不做**，理由如上。§22.1–§22.3 留着：哪天要做「不连服务器、只在浏览器里放本地文件夹」的版本时，从那里开始。

**网页服务不扩展 `yinxiad`。** `yinxiad` 是核心的 C++ 二进制（§6.8、§17.5），只会把调用转给核心；而曲源、歌词、同步这些逻辑在 Dart 侧（`app/lib/features/`），网页端的「浏览」要用其中不碰本地文件的那一部分（歌词、远程曲目的信息）。用 App 已有的 Dart 代码写网页服务才复用得上：桌面版里它只是多开一个监听端口，用的就是进程里那个核心。Linux 那一档的默认做法（没动手）：服务用 `dart compile exe` 编成可执行文件，核心在 Linux 上另编成 `libyinxia_core.so`、同样经 `dart:ffi` 加载（CI 的 `server.yml` 已经在 Ubuntu 上编核心）；Dart 代码里依赖 Flutter 插件的部分（凭证存储、目录位置）要能换成不靠插件的实现。正式设计在 §23。

### 22.6 CI 检查（`.github/workflows/wasm.yml`）

- 名字「WASM（核心）」。只在推送到 `main`（或 PR）**改动了** `core/**`、根 `CMakeLists.txt` 或这个 workflow 文件时跑，也可以手动触发（`workflow_dispatch`）。同一分支连推几次只跑最后一次。
- 步骤：装 Emscripten 7.0.5（按版本号缓存 emsdk，首轮要下 600 多 MB 的 LLVM）→ 按 §22.1 的命令配置、只编 `yx_wasm_smoke` → 用 emsdk 自带的 node 跑冒烟程序，退出码不是 0 就红。
- 它证明的是「核心还能编进浏览器、最小的一条路还能走通、错误的调用不会让实例死掉」。它**不**证明：真浏览器里能跑（COOP / COEP、线程、异常）、大曲库、界面能编成 WASM。界面那一半能编了之后在这里加一步 `flutter build web --wasm`。
- 加了新的第三方依赖、改了 `core/CMakeLists.txt`，或者在 `yx_init` 的路径上加了新的系统调用之后，看一眼这一条的结果。开发机上重跑用 §22.1 的命令。
- 升级 Emscripten 时两处一起换：workflow 里的 `EMSCRIPTEN_VERSION` 和 §22.1。
- 界面那一半的编译检查（`flutter build web --wasm`）不放在这一条里：它要的是 Flutter 而不是 Emscripten，加在 `windows.yml` 里（§23.5）。

---

## 23. 网页端：界面编成 WASM，网页服务放在电脑上（2026-12-14 定设计，动手中）

范围是 requirements D15（浏览 + 播放），路线是 §22.5 和 §13.1 定的那一条：**浏览器里只放界面，核心留在电脑上**。这一节是正式设计：网页服务的接口（§23.2）、配对与安全（§23.3）、界面怎么改成在浏览器里编得过（§23.4）、怎么装进 Windows 版（§23.5）、Linux 那一档（§23.6）、没验的和刻意不做的（§23.7）、动手的顺序（§23.8）；做到哪一步记在 §23.9 和 handoff.md。

**2026-12-14 的状态**：设计写定，加了一道「只减不增」的用例（§23.9）；`CoreClient` 抽成了接口、网页服务的骨架和 `WebCoreClient` 带着用例（第 2 步）；**第 6 步做完——网页那一支填满了**：传输层（`fetch` + `EventSource`）、配对页、`<audio>` 播放后端、浏览器里的配置、封面和音频的地址、小设置页、歌词（§23.9「把网页那一支填满」）。**第 7 步做完——网页服务接进了 Windows 版**：设置卡「网页访问」、启动 / 退出时的开和关、网页文件进安装包（§23.9「Windows 版接上网页服务」）。**第 8 步做完——在真的浏览器里走通了**：一条用例用无头 Chrome 对着真的网页服务和真核心走「配对 → 曲库 → 播放」，桌面宽度和手机宽度两个场景，CI 每次都跑（§23.9「在真的浏览器里走一遍」）。配置里 `web.enabled` 缺省是关的，现有的用户升级之后行为不变。用户的要求是**不影响现有功能**——每一步做完，桌面 / Android / iOS 的行为都不变，`flutter test` 和 `ctest` 照旧全绿。

### 23.1 三块东西

```
浏览器                                      电脑上的音匣（Windows 版）
┌──────────────────────────────────┐        ┌─────────────────────────────────────┐
│ 网页界面                          │        │ 网页服务  features/webservice/        │
│   app/lib 里桌面那一套界面          │  HTTP  │   配对、/api/call、事件、音频、封面     │
│   编成 WASM，入口 lib/web_main.dart │ ◀────▶ │   （和界面在同一个进程里）             │
│   WebCoreClient：HTTP + SSE        │        │             │ 直接调用               │
│   播放：浏览器的 <audio>            │        │             ▼                        │
└──────────────────────────────────┘        │   核心 libyinxia_core.dll（不变）       │
                                            │   曲库、歌单、收藏；NAS / 网盘的凭据      │
                                            └─────────────────────────────────────┘
```

- **界面**：和桌面 / 手机是同一套代码（`app/lib/`），壳和页面都是原来的那一些；和平台有关的地方收进「每个平台各一份」的小文件里（§23.4），仓库层（`features/*/data/`）、页面、播放的状态机共用。
- **网页服务**：用 Dart 写的 `dart:io` `HttpServer`，放在 `features/webservice/`，**跑在 App 的主 isolate 里，用的就是进程里那一个核心**。不另开 isolate、不另开一个核心实例：`yx_init` 每个实例都会起下载队列和扫描的线程，开两个就是两份队列、两份库文件。它不挡界面——`CoreClient.call` 本来就是异步的，音频是「文件读一段、套接字写一段」的流式转发（§19.8.1 的本机媒体代理就是这个做法）。这一层只依赖 `dart:io` 和纯 Dart 的模型，不 import Flutter 和 Riverpod，所以同一个库以后能原样放进无界面的 Linux 程序（§23.6）。
- **核心**：不改。
- **不扩展 `yinxiad`**（§22.5）：歌词、曲目归属这些逻辑在 Dart 侧，网页服务要用；`yinxiad` 只是核心的 C++ 外壳，用不上它们。

### 23.2 网页服务的接口

都在同一个端口上（缺省 8730，§23.3）。除了健康检查、配对和网页文件本身，都要先配对（§23.3）。

| 方法与路径 | 干什么 | 要点 |
|---|---|---|
| `GET /`、`GET /<文件>` | 网页文件（`flutter build web` 的产物） | 没配对也照发——没配对时网页自己显示配对页 |
| `GET /api/health` | 活着没有 | 公开。`{"status":"ok","name":"音匣","version":"…"}`，不带任何曲库信息 |
| `POST /api/pair` | 用配对码换会话 | 公开。请求体 `{"code":"123456","name":"Chrome · Windows"}`；对了发会话 cookie、回 `{"ok":true,"name":"…"}`（服务端记下的名字，没给名字时是「浏览器」），错了 403。**配对码只能从电脑上的设置卡里出**（进程内调用，没有任何 HTTP 接口能要配对码），所以拿不到电脑的人配不了 |
| `GET /api/session` | 会话还有没有 | `{"ok":true,"name":…}`；没有或已解除 401 |
| `POST /api/unpair` | 解除这一台浏览器 | 清 cookie，把这条令牌从名单里删掉 |
| `POST /api/call` | 调一个核心方法 | 请求体 `{"method":"library.tracks.query","args":{…}}`，回核心的信封原样（`{"ok":true,"data":…}` 或 `{"ok":false,"error":{…}}`）。方法不在白名单里：403 + 信封 `method_not_allowed` |
| `GET /api/events` | 核心的事件 | 服务器推送（SSE）。每条的 `data:` 是 `{"type":"library.changed","payload":{…}}`，和 `CoreEvent` 同一个形状 |
| `GET` / `HEAD /api/audio/{曲目 id}` | 取音频 | 支持 `Range`（206、`Content-Range`、`Accept-Ranges`），浏览器拖进度条靠它。字节原样转发，不转码 |
| `GET /api/cover?trackId=…&px=160`（或 `coverId=…`） | 封面图 | 相当于核心的 `cover.get`，回图片文件；`Cache-Control: private, max-age=86400` |
| `GET /api/lyrics/{曲目 id}` | 歌词 | 服务端按和桌面一样的顺序找（§23.4 的表里「歌词」那一行），回解析好的歌词 JSON |

**白名单**（`features/webservice/web_method_policy.dart`，纯 Dart 的一张表；默认是「不给」）：

| 类别 | 方法 |
|---|---|
| 放行（读） | `app.info`（只回 `name` / `version`）、`library.roots`（去掉每个目录的 `path`）、`library.stats`、`library.tracks.query` / `get` / `getMany` / `alternates`、`library.albums.query`、`library.artists.query`、`library.scan.status`、`cover.get`、`lyrics.get`、`lyrics.parse`、`playlist.list` / `playlist.items`、`favorite.list`、`history.list`、`playstate.get` |
| 放行（写） | `playlist.create` / `rename` / `delete` / `addItems` / `removeItems` / `moveItem` / `setLocalOnly`、`favorite.set`、`history.record` / `history.clear`、`playstate.set` |
| 不给 | 其余全部：`account.*`（曲源账号和凭据）、`library.addRoot` / `removeRoot` / `updateRoot` / `rebasePaths`、`library.scan.*`（扫描只由电脑上的 App 发起）、`library.scan.remote.*`、`library.folders.query`、`library.tracks.updateTags`（改标签）、`cache.*`、`download.*`、`transcode.*`、`sync.*`（含同步密钥）、`backup.*`、`nowplaying.*`（接力第一版不上网页） |

- 有一条用例盯着这张表：核心方法总表（`CoreMethods`）里的每一个方法都必须出现在「放行」或「不给」里——**新加的核心方法没人归类时用例就红**（没归类的一律不给）。
- 服务对三个方法的返回值动手脚，网页那一端（`WebCoreClient` 和各个仓库）就不用知道自己是网页：`app.info` 只留 `name` / `version`；`library.roots` 去掉 `path`；`cover.get` 里的 `data.path` 换成 `/api/cover?…` 的**完整地址**（按请求的 `Host` 头拼）。于是封面在网页上就是一个网址，`LibraryRepository.coverPath` 一行不用改。
- 网页上的播放照常走 `history.record` / `playstate.set`：**在网页上听过的歌、听到哪里，记在电脑上那份库里**，和桌面是同一份历史、同一份进度。**写方法成了之后服务调一声 `onWrite(method)`**（构造参数里的回调，第 6 步）：App 侧拿它去戳电脑上的同步触发器（§19.2 #12）——在网页上收藏、建歌单，和电脑上改的一样要安排一轮同步；读方法、白名单外的、核心报错的不调。

**音频怎么取**（`features/webservice/web_audio.dart`）：

1. 按曲目 id 找出文件在哪，顺序和桌面的 `TrackResolver`（§19.8.2）一样：离线缓存里有就用缓存；否则看它所属的音乐目录——本机目录就是磁盘上的文件，远程音乐源（NAS / 网盘）走 §19.8.1 的本机媒体代理（Range 和鉴权它已经处理了）。这一步要用到曲源账号和缓存，所以由 App 侧用一个回调交给服务（`WebService` 的 `audio` 参数，`Future<String?> Function(String trackId)`，回本地路径或回环地址，`null` = 没有），服务自己不认识 Riverpod。歌词同理（`lyrics` 参数），回调说没有再问核心的 `lyrics.get`。
2. 请求带了 `Range` 就只发那一段（206），范围越界回 416，没带就发整个文件（200）。远程那一路把上游的状态码、`Content-Range`、`Content-Type`、`Content-Length` 原样转过去。
3. `Content-Type` 按扩展名给：`mp3` → `audio/mpeg`、`flac` → `audio/flac`、`m4a` / `mp4` → `audio/mp4`、`ogg` → `audio/ogg`、`opus` → `audio/opus`、`wav` → `audio/wav`、`aac` → `audio/aac`，别的给 `application/octet-stream`。
4. 找不到曲目 404、文件已经不在了 410、上游（NAS / 网盘）读不到 502；这几种的响应体都是信封 `{"ok":false,"error":{…}}`。
5. 不转码。浏览器解不了的格式见 §23.4。

**事件怎么到网页**：`GET /api/events` 是一条不结束的响应，每来一个核心事件写一行（`data: {"type":"…","payload":{…}}`，一个空行结尾）；连上先发一行注释 `: connected`（浏览器那边的 `onopen` 来得早，用例也靠它知道服务端已经订上了），之后每 30 秒一行 `: keepalive`。浏览器那端用 `EventSource`（它自己会断线重连）；**重连之后 `WebCoreClient` 补发一条 `library.changed` 和一条 `scan.done`**，让各个列表重查一遍、扫描进度重读一次——断线期间漏掉的事件靠这一下追平，服务端不用缓存历史。服务端怎么察觉浏览器断开、怎么收摊见 §23.9 落地注「事件流」那一则。

**`WebCoreClient`**（`lib/core/web/web_core_client.dart`，实现 §23.4 里的 `CoreClient` 接口）：`call` 就是 `POST /api/call`；HTTP 状态不是 2xx 而响应体是信封的，按信封里的 `error` 抛 `CoreException`（和桌面同一种异常，页面里的错误处理不用分平台）；不是 2xx 又没有信封（502、服务没开）记成 `network`；401 抛 `WebSessionException`，界面回到配对页。`events` 就是 SSE 那条流。**它自己不碰平台**：发请求、开事件流都经一个 `WebTransport` 接口，网页上用 `package:web` 实现一份（`fetch` + `EventSource`，§23.8 第 6 步），原生端的用例里用 dart:io 实现一份（`test/features/webservice/io_web_transport.dart`）；所以这个文件是纯 Dart，不进棘轮用例的基线。网页上那一份传输层是 `core/web/browser_transport.dart`（`package:web` 的 `fetch` + `EventSource`，第 6 步）；**用不着 `package:http`**。接口上另有一个 `lyrics(trackId)`：`GET /api/lyrics/{id}`，网页那一支的 `lyricsProvider` 用它（桌面那一边直接问核心，所以不在 `CoreClient` 接口上）。**每一次 `call` 都是一次 HTTP 往返**：桌面上「每行查一次」的地方（比如播放队列按 id 取曲目）在网页上就是一串小请求，局域网里可以接受，先不合并（§23.7）。

### 23.3 配对与安全

默认值（同时记在 §13.1，用户可以随时否决）：

- **缺省不开**。设置页「网页访问」卡里有开关；配置里是 `web.enabled`（缺省 `false`）和 `web.port`（缺省 **8730**；`yinxiad` 用的是 8720，两个互不相干）。开着时监听所有网卡（`0.0.0.0`），卡片上列出可以用的地址（`http://<局域网 ip>:8730`）。
- **配对码**：6 位数字，**5 分钟内有效，同一时间只有一个**，猜错 10 次就作废；同一个地址连错 5 次之后一分钟内不再受理（429）。做法和 `yinxiad` 的配对一致（§17.5），只是码从设置卡上出、不从终端出。
- **会话**：配对成功发 cookie `yx_session=<令牌>`（`HttpOnly; SameSite=Strict; Path=/`；局域网里是 http，所以**不加 `Secure`**）。令牌是 32 字节的随机数（写成十六进制），连同浏览器自报的名字、配对时间、最近一次使用时间记在 `<数据目录>/web-clients.json`（临时文件 + 改名落盘，§8.2）；设置卡上列出来，每一条可以「解除」。`/api/*` 也认 `Authorization: Bearer <令牌>`，方便用 curl 排查。
- **改东西的请求必须同源**：`/api/*` 里 GET / HEAD 之外的请求（`/api/pair` 也算）带了 `Origin` 头就要和服务自己的地址（`http://<Host 头>`）一致，对不上 403（防别的网页借着用户的 cookie 发请求；`SameSite=Strict` 是第二道）。**不带 `Origin` 的不拦**：浏览器发跨站的 POST 一定带 `Origin`，不带的只有 curl 这类工具，它们不会被别的网页借用。
- **请求体上限**：`/api/call`、`/api/pair` 的请求体超过 1 MB 回 413（信封 `too_large`）。网页上最大的请求是歌单里一串曲目 id，用不到这么多。
- **响应头**：`Referrer-Policy: no-referrer`、`X-Content-Type-Options: nosniff`；网页文件那一路另加 `Cross-Origin-Opener-Policy: same-origin` 和 `Cross-Origin-Embedder-Policy: require-corp`（§23.4「渲染器」）。静态文件按扩展名给 `Content-Type`，不提供目录列表，路径里的 `..` 不认。
- **没有 HTTPS**。它只打算在家庭局域网里用；**不要把这个端口映射到公网**（设置卡上写这一句）。想在外面用，走用户自己的 VPN。
- 浏览器和电脑**可以同时出声**，不做「只让一处播」。

没核实、动手时看：第一次监听局域网地址时 Windows 防火墙会不会弹窗（安装包有没有给 `yinxia.exe` 加放行规则——现在只有回环上的本机媒体代理）。IPv6 那条已经有答案（2026-12-14）：服务缺省只绑 IPv4（`anyIPv4`），`http://[::1]:8730` 连不上，设置卡上列的地址都是 IPv4 的。

### 23.4 界面怎么改成在浏览器里编得过

**先知道浏览器里有什么。** Flutter 编成 WASM（`flutter build web --wasm`）时，条件 import 里 `dart.library.*` 的真假如下（2026-12-14 在这台机器上用 `dart compile wasm` / `js` / `exe` 加 node 逐个试的）：

| `dart.library.…` | 编成 WASM | 编成 JS（`flutter build web`） | 原生 |
|---|---|---|---|
| `core`、`async`、`developer`、`js_interop`、`js_interop_unsafe` | 真 | 真 | 前三个真，后两个假 |
| `collection`、`convert`、`math`、`typed_data` | 真（Dart 自带、各平台都有的库，没有单独试） | 真 | 真 |
| `html`、`js`、`html_common`、`indexed_db`、`web_audio`、`svg`、`web_gl` | **假** | 真 | 假 |
| `io`、`ffi`、`isolate` | 假 | 假 | 真 |
| 不认识的名字，以及 `wasm`、`mirrors`、`interop` | 假 | 假 | 假 |

（`ui`、`ui_web` 只有 Flutter 自己的编译才提供，单独用 `dart compile` 试不出来。）

所以有两条规矩：**判断「是不是网页」用 `dart.library.js_interop`**——两种网页编译都为真、原生都为假；**不要用 `dart.library.html` 或 `dart.library.js`**，编成 WASM 时它们是假的，条件 import 会选错那一边。

**现状**（`app/test/web_compat_test.dart` 数出来的，§23.9）：**第 6 步做完之后（2026-12-14）从 `lib/web_main.dart` 出发走得到 118 个文件，挡路的一个都没有**（下面那张表每一行都开完了，网页那一支也填满了；网页入口的基线是空的。第 5 步做完时是 105 个）。从 `lib/main.dart` 出发走得到 **158** 个文件，其中 **22 个**还挡路——**全在 `main.dart` 自己的启动代码那一路上**（它直接 import 的下载、曲源账号、诊断导出，和 `dart:ffi` 那几个文件），界面这一边已经一个都不挡；这 22 个不用再动（网页入口走不到它们），但留在基线里，免得哪天又被共用的代码 import 回来。此前：第 3 步做完是 170 / 48，第 3 步之前是 160 / 59（`dart:io` 55 个（文件、`HttpClient`、`Platform`、`Process`、`ServerSocket`）、`dart:ffi` 4 个、`package:ffi` 2 个、`media_kit` 2 个，有的一份数）。

**三种手法**，按代价从小到大：

1. **`kIsWeb`**：只差「做不做」的，用 `package:flutter/foundation.dart` 的 `kIsWeb` 把入口藏掉，页面照样编。
2. **按平台各写一份**：`Platform.isWindows`、`File`、`Image.file`、`media_kit` 这类网页上不存在的东西，挪进一个很小的文件，原来的文件名留作「开关文件」，只有两三行：
   ```dart
   // platform/desktop_host.dart —— 开关：原生用原来那一份，网页用空的
   export 'desktop_host_stub.dart' if (dart.library.io) 'desktop_host_io.dart';
   ```
   原来那一份改名叫 `_io` 的那个文件，**内容不动、行为不变**；要三份（原生、网页有真的实现、都没有）时写成 `export 'x_stub.dart' if (dart.library.js_interop) 'x_web.dart' if (dart.library.io) 'x_io.dart';`。import 它的文件一行不用改。
   **网页和原生都有真的实现时 stub 就删掉，网页那一支写在最前面、不带条件**：`export 'x_web.dart' if (dart.library.io) 'x_io.dart';`——条件按顺序判，`io` 只在原生为真，网页自然落到第一支。这么写还有一个用处：`flutter analyze` 按写在最前面的那一支检查共用的代码（下面「分析器的五条」），写 web 在前，分析器检查的就是网页那一支的签名（它得和 io 那一支一致）。第 6 步的四个开关（配置、播放后端、封面、播放地址）都是这个写法。
3. **拆出接口**：一个文件里既有纯逻辑、又有碰文件 / 碰系统的部分时，把纯逻辑留在原处（或挪进纯文件），其余的按第 2 条处理。`CoreClient`、`AppConfig`、`AudioBackend` 属于这一种。

**要开的口子**（每一行都是「原生那一支 = 现在的代码原样」；开完一个就把棘轮用例基线里对应的行删掉，§23.9）：

| 现在的东西 | 改成 | 网页那一支 |
|---|---|---|
| `core/ffi/core_client.dart` 里的 `CoreClient` 类（**已开**，2026-12-14，`f0038df`） | 抽成纯接口 `core/core_client.dart`（`CoreClient`、`CoreEvent`、`CoreException`、`CoreErrorCodes`；成员只有 `events` / `call` / `dispose`，签名不变）。FFI 那份改名 `FfiCoreClient`，留在原处；`main.dart` 和 `test/core_test_util.dart` 改用新名字。`core_envelope.dart` 变成纯文件。各个 `*_repository.dart` 只是把 import 换成纯接口那一个 | `core/web/web_core_client.dart` 的 `WebCoreClient`（§23.2）；`WebTransport` 的网页实现是 `core/web/browser_transport.dart`（第 6 步，`4da8ef5`） |
| `config/app_config.dart`（读 `dart:io`、写文件、里面三处 `Platform`）（**已开**，2026-12-14，`6bb35b4`） | 现在是纯模型：`AppConfig.fromJson(json, {persist})` 收一份「把整份 JSON 写出去」的回调，`save()` 调它（不给回调时是空操作，`forTesting()` 就是这种）。读、写 `<数据目录>/config.json` 的在 `config/app_config_file.dart`（`loadAppConfig(dataDir)`，顶替原来的 `AppConfig.load`），经开关文件 `config/app_config_store.dart` 拿——`dart.library.io` 时指到它，否则指到只抛 `UnsupportedError` 的 stub。平台判断换成下面那行的 `YxPlatform` | **已开**（第 6 步，`16708cd`）：`config/app_config_text_store.dart` 的 `loadAppConfigFromStore(store)`——`ConfigTextStore` 只有读、写两个方法，逻辑是纯的（坏 JSON 给默认值，`persist` 把整份 JSON 写回去），用例对着一个假的 store 跑；网页那一支 `app_config_web.dart` 把 `window.localStorage` 包成这个接口（键 `yinxia.config`），读不出来（浏览器不让用）就用内存里的一份、写不进去（配额满了）就丢掉，都不报错。开关文件 `app_config_store.dart` 现在是 `export 'app_config_web.dart' if (dart.library.io) 'app_config_file.dart';`。主题、音量、播放模式留在浏览器里，不跟电脑走 |
| `core/net/proxy.dart` 里的 `ProxyMode` / `ProxySettings`（**已开**，`50151d5`） | 类型挪到纯文件 `core/net/proxy_settings.dart`；读系统代理、建连接的留在 `proxy.dart`（它把 `proxy_settings.dart` 转出去，原来 import 它的文件不用改） | 不需要（网页没有出 App 的连接） |
| 代码里的 `Platform.isWindows` / `isAndroid` / `isIOS`（**已开**，`fb088e3`） | `platform/yx_platform.dart` 开关：`YxPlatform.isWindows` 等。`lib/` 里的 `Platform.` 全部换掉了——现在只有 `platform/yx_platform_io.dart` 写 `Platform.`（`test/platform/yx_platform_test.dart` 扫着整个 `lib/`） | `platform/yx_platform_stub.dart`：布尔全是假，`pathSeparator` 是 `/`，`environment` 是空的，`resolvedExecutable` 抛 |
| `playback/audio_backend.dart`（抽象类和 `media_kit` 的实现写在同一个文件里）（**已开**，`031bbb4`） | 抽象类和 `kEqBandCount` / `kEqGainLimit` 留在原处（纯文件）；`MediaKitAudioBackend` 原样挪到 `playback/media_kit_backend.dart`；`player_providers.dart` 经开关文件 `playback/audio_backend_factory.dart` 的 `createAudioBackend()` 拿后端（现在只有 stub 和 io 两支） | `playback/html_audio_backend.dart`（下面；**已开**，第 6 步 `8ce126d`）。开关文件 `audio_backend_factory.dart` = `export 'audio_backend_factory_web.dart' if (dart.library.io) 'audio_backend_factory_io.dart';`，stub 删了 |
| `Image.file(File(path))`（`track_cover.dart`、`playlist_cover.dart`、`albums_page.dart`、`album_detail_page.dart`、`player_page.dart`）（**已开**，2026-12-14，`4bea552`） | 共用一个函数：开关文件 `ui/common/cover_image.dart` 的 `coverImage(path, {width, height, cacheWidth, errorBuilder})`，原生那一支 `cover_image_io.dart` 里是 `Image.file`。那五个文件改经开关拿，不再 import `dart:io` | **已开**（第 6 步，`7625d52`）：`cover_image_web.dart` 里是 `Image.network`——`path` 在网页上就是 `/api/cover?…` 的完整地址（§23.2，服务端按请求的 Host 拼的），浏览器带着会话 cookie 自己去取 |
| `features/lyrics/providers.dart`（在线歌词：缓存目录、HTTP）和 `player_providers.dart` 里找歌词的那条链（`lyricsProvider`）（**已开**，2026-12-14，`97f0b70`、`d16b83b`） | 两个开关文件。①`playback/lyrics_provider.dart`：原生的 `lyricsProvider`（改过的 → 本地 → 在线）整段搬到 `lyrics_provider_io.dart`；`player_providers.dart` 把它转出去，import 它的页面不用改。②`ui/playback/lyrics_native.dart`：转出在线歌词的开关和服务、`canSaveLyricsBeside`、`showLyricsEditor`，另加 `lyricsEditorSupported` 和 `saveLyricsBeside`（「保存到歌曲旁边」里碰文件的那一段）；`lyrics_view.dart` / `player_page.dart` 据它们不出「编辑歌词」「添加歌词」和那两句提示。`SourceHttpClient` 接口**早已拆出来**（`eae456b`）：接口在 `discover/data/source_http.dart`（纯文件），原生的实现在 `source_http_io.dart`、叫 `IoSourceHttpClient` | `lyrics_provider_stub.dart`：只要核心给的那一份（同名 `.lrc` / 内嵌，经 `WebCoreClient` 问电脑上的核心），没有改过的、没有在线搜索。`lyrics_native_stub.dart`：开关关着、`lyricsEditorSupported` 为假，几个函数调到才抛；它**自己带一个同名的 `OnlineLyricsService` 替身**（不 import 真的那一个——那个为了磁盘缓存走到 `dart:io`）。`lyrics_provider_stub.dart` **第 6 步改成向 `GET /api/lyrics/{id}` 要**（`WebCoreClient.lyrics`，`f7ae060`）：服务端跑同一条链（电脑上改过的 → 核心 → 远程曲目旁边的 `.lrc` → 在线搜索），所以网页上的歌词和电脑上是同一份；那条链里 App 侧的回调第 7 步接，没接时服务只问核心。「换一条」「保存到歌曲旁边」「编辑歌词」网页上没有。`createSourceHttpClient` 的网页那一支**用不着**（浏览器不找歌词、不缓存），stub 留着 |
| `features/sources/providers.dart` 里的 `trackResolverProvider`、`cachedTrackIdsProvider`、`offlineCacheProvider`、`offlineCacheStatsProvider`（**已开**，2026-12-14，`e52256a`） | 四个开关文件：`playback/track_path_resolver.dart`（「曲目 id → 播放地址」，原生 = `TrackResolver`；`player_providers.dart` 经它拿，从此播放那一圈碰不到曲源、账号、缓存那些文件）、`features/sources/cached_ids.dart`（「已缓存」的名单）、`ui/common/track_cache_actions.dart`（`track_cells.dart` 的 `_cacheTracks` 原样搬过来，另给 `trackCacheSupported`）、`ui/playlist/carry_button.dart`（歌单详情的 `_CarryButton` 原样搬过来）。`offlineCacheProvider` / `offlineCacheStatsProvider` 没有单独开口子：用它们的下载页、设置页网页上没有，缓存动作和「随身携带」是在各自的 `_io` 那一支里直接 import `sources/providers.dart` 的 | 播放地址 = `<网页的来源>/api/audio/{id}`（**已开**，第 6 步 `7625d52`：`track_path_resolver_web.dart`）；「已缓存」永远为空集；缓存菜单项和「随身携带」按钮不出现 |
| `ui/app_shell.dart` 里桌面上才有的那些 import（托盘、系统媒体控制、悬浮歌词、接力、同步调度、崩溃日志、下载 / 发现 / 设置 / 文件夹这几个页面、`actions.dart`）（**已开**，2026-12-14，`16cc10d`、`1456355`、`af48709`） | 三个开关文件。①`ui/shell/pages.dart`：原生那一支转出 `DiscoverPage` / `DownloadsPage` / `FoldersPage` / `SettingsPage`，`kHiddenSections` 为空；网页那一支 `kHiddenSections` 列着这四个分区，另给四个同名的空壳页面顶位（壳里的 switch 是穷尽的）。侧栏、窄屏的底部 Tab、「我的」页的入口、宽屏「音乐库」的页内标签、顶栏的设置按钮都按 `kHiddenSections` 决定出不出现。②`ui/shell/shell_native.dart`：`maybeShowCrashPrompt`（崩溃提示，从 `app_shell.dart` 原样搬过来）、`exitProcess`、`kAppCanQuit`。③`features/sync/sync_trigger_provider.dart`、`sync_scheduler_provider.dart`、`features/relay/relay_controller_provider.dart`：壳、播放栏、歌单仓库、播放记录经它们拿触发器 / 调度器 / 接力控制器，不再 import `sync/providers.dart`、`relay/providers.dart`。托盘、系统媒体控制、悬浮歌词的控制器**没有动**：它们本身是纯文件（碰系统的那一段在 `DesktopHost` 的开关后面），没有原生端时自己退化成空操作，壳照常建它们不碍事 | 发现 / 文件夹 / 下载三个分区不出（窄屏底部只剩「音乐库」「我的」）；**设置页网页上有一份小的**（第 6 步 `7bb4009`：`ui/settings/web_settings_page.dart`，外观、解除配对、关于；`pages_stub.dart` 转出它，`kHiddenSections` 里没有 settings，侧栏 / 顶栏 / 「我的」的设置入口照常出）；崩溃提示是空操作，退进程抛错，`kAppCanQuit` 为假（Ctrl+Q 不绑）；同步触发器给一个没人接的 `SyncTrigger`（浏览器这边 `bump` 空转——真正要动的是电脑那边：网页上的写操作到了服务，服务调 `onWrite`，第 7 步接进 App 时拿它戳电脑上的触发器，§23.2）；调度器和接力控制器恒为空（播放栏不出「接力」） |
| `ui/common/actions.dart`（添加音乐目录、导出日志）（**已开**，2026-12-14，`1456355`） | 开关文件 `ui/common/add_music_folder.dart`：原生那一支转出 `actions.dart` 的 `addMusicFolder` / `addMusicFolderLabel`；`actions.dart` 本身还在（导出日志等只有原生才用的东西留在里面） | `musicFolderAddingSupported` 为假：歌库空状态不出「添加音乐文件夹」，壳的 Ctrl+O 不绑；函数本身调到才抛 |
| `features/library/providers.dart` 里的 `folderWatcherProvider`（`Directory.watch`）（**已开**，2026-12-14，`00fb5ff`） | 挪到开关文件 `features/library/folder_watch.dart`；`library/providers.dart` 把它转出去，壳、设置页、用例里的 `fake_player.dart` 的用法不变 | 占位（值恒为空）——曲库在电脑上，由那边的音匣监视，浏览器只收 `/api/events` |
| `features/settings/diagnostics.dart` 里的 `CrashLog`（**已开**，2026-12-14，`1456355`） | `CrashLog` 留在原处；壳里读崩溃记录、弹提示、导出日志的那一段挪进 `shell_native_io.dart`（`diagnostics.dart` 现在只有 `main.dart` 和设置页走得到） | 不装、不弹（没有文件可写） |
| `main.dart` 里的 `YinxiaApp`（`MaterialApp` 和它外面那两层）（**已开**，`eabc7fc`） | 挪到 `ui/app.dart`（原样搬的，只 import 纯文件）；`main.dart` 只剩桌面 / 手机 / iOS 的启动代码 | 网页入口用同一个 `YinxiaApp`（外面套 `ProviderScope`，换掉几样东西，下面「网页入口怎么起来」）；没配对 / 连不上时根上不是 `YinxiaApp`，是一个只有那一页的 `MaterialApp`（第 6 步 `37d3200`） |
| `player_page.dart`、`lyrics_view.dart` 里桌面上才有的动作（编辑歌词、悬浮歌词、导出已下载的曲目、打开歌词文件所在的目录）（**已开**，2026-12-14，`e6e654d`、`29fdf3b`；编辑歌词在歌词那一行） | 两个开关文件。①`ui/common/track_file_actions.dart`：原生那一支转出 `showTagEditDialog` / `showTranscodeDialog` / `transcodeAvailable`，另给 `tagEditSupported`；曲目行的两个菜单、专辑页的操作排据此不出「编辑标签…」「转换格式…」。②`ui/playback/player_download_button.dart`：播放页「把远程音乐源上的歌下载到本机」的按钮（`PlayerDownloadButton`，连「下载中」的小圈和下载后的提示一起从 `player_page.dart` 搬过来）。悬浮歌词的按钮没有动：它们看的是 `DesktopHost.supported`，网页上没有原生端、不出（播放栏的「词」退回成「进播放页看歌词」，和手机上一样） | `tagEditSupported` / `transcodeAvailable` 为假，两个函数调到才抛；`PlayerDownloadButton` 是不占地方的空部件 |

**网页上有什么、没有什么。** 有的就是 App 的壳减掉几项：侧栏的最近播放、我喜欢的、歌曲（含搜索）、专辑、艺术家、歌单，播放栏，播放页（封面、歌词、进度、队列、播放模式、音量）；窄屏时底部是「音乐库」「我的」两个 Tab（手机上多一个「发现」，网页上没有）。**设置页只有三块**：外观（主题）、网页访问（解除配对）、关于——和桌面那一页不是一个文件（`ui/settings/web_settings_page.dart`）。**没有的**：发现、下载、音乐目录（文件夹）页、设置页的其余部分（音乐目录、曲源、下载、转码、同步、备份、日志、歌词设置、播放设置）、托盘、系统媒体控制、悬浮歌词、编辑标签、转换格式、编辑歌词、缓存到本机、随身携带、接力、MFLAC 导入、备份。

**播放后端**（`playback/html_audio_backend.dart`，实现 `AudioBackend`；第 6 步 `8ce126d`）：一个 `<audio>` 元素。`open` = 换 `src`（`load()`），`play` / `pause` / `seek` / `setRate`（`playbackRate`）/ `setVolume` 直接对应元素上的属性；`seek` 在元数据还没到时最多等 5 秒（`readyState` 到 `HAVE_METADATA` 才能设 `currentTime`），期间又 `open` / `play` / `pause` 过的那一次作废；位置每 100 毫秒读一次 `currentTime`（浏览器自己的 `timeupdate` 事件大约 250 毫秒才来一次，歌词跟着走会一卡一卡的）；`ended` → `completed`。音量按**三次方**映射（mpv 的音量曲线大致如此，网页上和桌面拧到同一格一样响）。放不了的时候走 `errors` 流，`PlayerService` 照旧「提示 + 下一首」；文案（`html_media_errors.dart`，纯文件）按 `MediaError.code` 分：浏览器没有这种格式的解码器（4）说「浏览器放不了这首歌：多半是它不支持这个格式，在电脑上的音匣里能放」，解码出错（3）、取文件时连接断了（2）各一句，用户自己中断的（1）不算错；`play()` 被浏览器拒绝（`NotAllowedError`，页面还没被点过）也走 `errors`——`open(autoPlay: true)` 之后没有 `play` 事件，`PlayerService` 会一直停在「加载中」，所以宁可报错跳下一首（队列里全放不了时和桌面一样只走一圈）。**浏览器放得了的**：MP3、AAC（m4a）、FLAC、Ogg Vorbis / Opus、WAV；**放不了的**：APE、WavPack、DSD、WMA——不做实时转码（D15）。**在网页上不做的**：无缝播放（`setGapless` 返回假）、均衡器（`setEqualizer` 返回假，`equalizerSupported` 发假）、交叉淡化（`player_providers.dart` 里备用的那一个后端在网页上不给）——设置项在网页上不显示，所以也没有「设了不生效」的地方。音量在 iPhone / iPad 上不归网页管（系统规定 `<audio>` 的音量永远是 1），算已知局限。浏览器要求用户点过页面才让出声，而网页上的第一次播放一定是用户点的（配对那一下就算），所以 `NotAllowedError` 实际上碰不到，留着只是兜底。

**渲染器**：`flutter build web --wasm` 用 skwasm + CanvasKit。缺省它们从 Google 的 CDN 取——**改成从音匣自己这台电脑取**（构建时加 `--no-web-resources-cdn`，产物一起放进 `web/` 目录），不然没有外网的局域网里打不开。多线程的渲染要页面带 COOP / COEP 两个响应头（§23.3），不带你也能用、只是渲染是单线程的。**已经核实的**（2026-12-14，本机 `flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn` 编过一次，§23.9）：参数名就是 `--no-web-resources-cdn`；第一次（入口还是占位页时）75 秒、产物 42 MB，接上整个主界面之后（2026-12-14，§23.9）增量构建 44 秒、约 44 MB（大部分是渲染器，在 `canvaskit/` 下随产物走，`skwasm*.wasm`、`wimp.wasm` 都在）；文件名不带内容哈希（第 6 步做完、网页那一支全接上之后增量构建 49–87 秒，`main.dart.wasm` 2.7 MB、`main.dart.js` 3.2 MB、`main.dart.mjs` 34 KB；占位页时是 1.4 MB / 1.8 MB / 28 KB）；`--wasm` **会**顺带出一份 JS 版本，`flutter_bootstrap.js` 按浏览器挑——Chrome / Edge 缺省走 WASM，**Firefox 和 Safari 缺省走 JS 那一份**（`wasmAllowList` 缺省只给 blink 开；要它们也走 WASM 得自己写 `app/web/flutter_bootstrap.js` 配上，默认不改——JS 那一份一样能用）。缺省还会注册 Flutter 的 service worker（把产物整个缓存到浏览器里，42 MB）。真跑起来的样子**第 8 步在无头 Chrome 里看过了**（2026-12-14，§23.9「在真的浏览器里走一遍」）；各浏览器的最低版本还没核实（大致是 Chrome 119、Firefox 129、Safari 18.2 以后）。**中文字体**（第 8 步查清了）：产物里只带图标字体，界面上的中文靠渲染器在运行时找系统字体，缺字时 Flutter 网页会去 `fonts.gstatic.com` 取 Noto Sans SC 的分片——`--no-web-resources-cdn` **管不到这一条**。实测：能上网的机器上中文正常；把这个地址掐掉之后界面照常能用、中文全是方框，数字和英文不受影响。所以没有外网的局域网里网页能用、但中文看不清；手机连着家里的 Wi-Fi 时取不取得到，看手机自己有没有外网。要解决有两条路：把一份开源的中文字体（Noto Sans SC，OFL）打进产物（`pubspec.yaml` 的 `fonts:`）——每个打开网页的浏览器都要先把它下下来，产物大十来 MB；或者自己放一份分片、由网页服务按需发给浏览器（引擎本来就是按需取分片，只是缺省去 Google 取）。**第一版两样都不做**，等用户在真手机上看过再定（§13.1）。

**网页入口怎么起来**（`lib/web_main.dart`，第 6 步 `37d3200` 按这个写的）：

```dart
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 网页是从哪台电脑的哪个端口打开的，接口、事件流、音频、封面就都在这个地址下。
  final base = Uri.base;
  final config = await loadAppConfig(''); // localStorage（§23.4 表里「配置」那一行）
  runApp(_gateway(page: const _ConnectingPage(), mode: config.theme)); // 先画「连接中」再去问
  final transport = BrowserWebTransport(); // package:web：fetch + EventSource
  final start = await checkSession(transport, base) // GET /api/session，最多等 10 秒
      .timeout(kStartTimeout, onTimeout: () => WebStart.unreachable);
  switch (start) {
    case WebStart.paired:
      transport.onUnauthorized = reloadPage; // 之后任何请求 401 → 整页重新进来
      runApp(ProviderScope(
        overrides: [
          coreClientProvider.overrideWith((ref) => WebCoreClient(base: base, transport: transport)),
          appConfigProvider.overrideWithValue(config),
          themeModeProvider.overrideWith((_) => config.theme),
          unpairProvider.overrideWithValue(() async { await unpairBrowser(transport, base); reloadPage(); }),
        ],
        child: const YinxiaApp(),
      ));
    case WebStart.unpaired: // 401：配对页（ui/web/startup_pages.dart）。配好了 reloadPage()
    case WebStart.unreachable: // 没回应 / 别的状态：连不上页。「重试」也是 reloadPage()
  }
}
```

要点：**配好了、解除了配对、会话没了、重试，都是整页重新进来**（`window.location.reload()`），不在原地换一份 `ProviderScope`——缓存着的 provider 全得清掉重来，整页重来最省事，也不会留半截状态。配对页、连不上页只管界面，做什么由交进来的回调决定（`onSubmit` / `reload` / `onRetry`），协议在 `core/web/web_session.dart`（`checkSession` / `pairWithCode` / `unpairBrowser`，纯 Dart，用例对着真服务跑）。桌面入口 `main.dart` 里那一大段启动代码（核心、下载配置、扫描、同步）网页上都不要。播放地址、歌词、封面、播放后端这些不用 override：它们各自走 §23.4 表里的开关文件，网页那一支已经填好了。**仓库里 import 了 `package:web` 的只有四个文件**：这个文件（只用 `window.location.reload()`）、`core/web/browser_transport.dart`（`fetch` + `EventSource`）、`config/app_config_web.dart`（`localStorage`）、`playback/html_audio_backend.dart`（`<audio>`）——都只在网页那一档才被 import 到。那个包在 Dart VM 上编不过，而 `flutter test` 跑在 VM 上，所以凡是要在原生端写用例的逻辑都放在单独的纯文件里（`web_session.dart`、`web_error_codes.dart`、`app_config_text_store.dart`、`html_media_errors.dart`），上面这四个文件只做薄薄一层转接、自己没有用例。

**新写代码时守四条**（前三条不然棘轮用例会红，第四条不然 `flutter analyze` 会给出错的主意）：碰文件、系统、子进程的代码放在名字带 `_io` / `_native` 的文件里，共用的文件经开关文件拿它（`lib/` 里只有开关文件可以直接 import `_io` 那一支；`tool/` 和用例不在 `main.dart` 的来路上，可以直接 import）；`Platform.` 只出现在 `platform/yx_platform_io.dart` 里（`test/platform/yx_platform_test.dart` 扫着整个 `lib/`），别处写 `YxPlatform.`；加第三方依赖之前先确认它在网页上能用，并把它归进 `web_compat_test.dart` 的那两张表；**写 stub 时记住 `flutter analyze` 不看条件里的 `dart.library.*`**（下面）。

**`flutter analyze` 把每一条条件 import / export 都按写在最前面的那一支算**（2026-12-14 查的：analyzer 14.7.0 的 `file_state.dart`，只有 `-D` 声明过的变量才算数）。也就是说分析器永远对着**写在最前面的那一支**检查 import 开关文件的那些代码（三支的写法里是 stub；`x_web` 在前、`x_io` 在后的两支写法里是网页那一支），编译器和运行时才按条件选边。由此有五条：

1. 写在最前面的那一支里，名字、签名要和 call site 用到的一致（这是 stub 的本分；两支的写法里就是网页那一支要和 io 那一支签名一致）；io 那一支自己是单另检查的，它在原生上对不对，靠 `flutter test` 把它编一遍和 CI 的三个构建。
2. 只为「让某个 provider 活着、别报找不到」而存在的开关，stub 别写 `Provider<void>`，写 `Provider<Object?>((ref) => null)`——用例按原生那一支的类型去 `overrideWith` 它时要对得上（样板 `features/library/folder_watch.dart`，`syncSchedulerProvider` 同理）。
3. 用例里要 io 那一支的真类型（比如 `FolderWatcher`）时，直接 import 定义它的文件或 `*_io.dart`：和开关文件转出来的是同一个 provider，override 得上。
4. 共用代码里有 `Text(x)` 这种分析器会要求 `const` 的地方，stub 里的 `x` 别写成 `const`：分析器会提示 `prefer_const_constructors`，照它改了，io 那一支（`x` 在那边是 getter）就编不过。两边都写成 getter（样板 `ui/common/add_music_folder.dart` 的 `addMusicFolderLabel`）。
5. **stub 不要为了拿一个类型去 import 看着很纯、其实走到 `dart:io` 的文件**：棘轮用例顺着 stub 的 import 走，会把它算成挡路。给 stub 一个同名的替身类（样板 `ui/playback/lyrics_native_stub.dart` 里的 `OnlineLyricsService`）。

### 23.5 Windows 版怎么带上它

- **配置**：`web.enabled`（缺省关）、`web.port`（缺省 8730）两个键（§8.2）。
- **设置卡**「网页访问」（`ui/settings/web_access_card.dart`，设置页里排在「桌面」卡的后面，只在 Windows 上摆出来）：开关；端口；「配对新设备」——点一下出一个 6 位配对码和倒计时（5 分钟）；「已配对的浏览器」列表（名字、配对时间、「解除」）；端口被占用、安装包里没有网页文件这类错误写在这张卡上，不影响 App 的其余部分；底部一行「只在家庭局域网里使用，不要把这个端口开放到互联网」。第一次监听局域网地址时 Windows 防火墙会问一次（没核实，见 §23.3）。
- **什么时候开**：`web.enabled` 为真时，App 启动、壳建起来之后就监听（配置里是关的时什么都不做）；退出路径（`app_shell.dart` 的 `_shutdown`，关播放器之后、`exit(0)` 之前）关掉。设置卡上改开关、改端口时现开现关。网页服务那一层不 import Flutter；它要的「歌词怎么找、音频在哪」两个回调和「写操作之后戳同步触发器」的 `onWrite`（`() => ref.read(syncTriggerProvider).bump()`）由 App 这边接好。
- **网页文件**：`flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn` 的产物放在安装目录的 `web/` 下（和 `yinxia.exe` 并排），服务从这个目录发（缺省位置是「程序旁边的 `web\`」）。`tools/build-windows.ps1` 多这一步（交付目录是 `G:\YinXia\PC\web`，`-SkipWeb` 跳过）；CI 在 `flutter build windows` 之后把产物放进 Release 包的 `web\`，安装包（`yinxia.iss` 的规则本来就把 `BundleDir` 下的一切装进安装目录）和 zip 跟着带上。这条命令不需要另装 Emscripten。
- **CI**：`windows.yml` 在 `flutter test` 之后有一步 `flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn`（2026-12-14 加的）——这才是「界面还编不编得过」的真检查（棘轮用例只是它的静态版，快、而且一次列出全部）。紧接着一步「网页端冒烟（无头浏览器）」：用刚编出来的产物和 Debug 核心库跑 `web_browser_smoke_test.dart`（§23.9「在真的浏览器里走一遍」），测试机上找不到 Chrome / Edge 就报错，不让它悄悄跳过。安装包冒烟多查一项 `web\index.html`。

### 23.6 Linux 服务器那一档（没动手）

目标：用户那台 Linux 服务器上跑一个无界面的程序，同一个 `features/webservice/`，浏览器打开它的地址。动手之前**先问用户**：服务器在家里（和 NAS 同一个局域网）还是在云上——决定它读得到读不到 NAS 上的音乐（§13.1）。

默认做法：

- **入口**：纯 Dart 的 `app/bin/yinxia_web.dart`（不 import 任何 Flutter 的东西），`dart compile exe` 编成一个可执行文件；核心在 Linux 上编成 `libyinxia_core.so`，照样经 `dart:ffi` 加载（CI 的 `server.yml` 已经在 Ubuntu 上编核心）。要核实：`dart compile exe` 在一个依赖了 Flutter 的包里，只要走不到 Flutter 的代码就能编。
- **参数**：`--data <目录>`（它自己的数据目录：曲库、配对名单）、`--music <目录>`（可以给多个，只读）、`--port 8730`、`--web <网页文件的目录>`、`--pair`（在终端里打出一个配对码，和 `yinxiad` 一样）。
- **只读那台机器上够得着的目录**：NAS 用系统自己的方式挂上来（SMB / NFS），或者就放在本机。曲源账号（Google Drive、百度网盘、带凭据的 WebDAV）**不搬过去**——那要再做一套不靠 Flutter 插件的凭证存储；在线歌词是纯 Dart 的，照常有。
- 它的曲库、收藏、歌单、历史是**单独一份**，不和电脑上那份互通（要互通得接同步，没做）。
- 配 systemd 服务、开自启的说明到时写进 `tools/README.md`。

### 23.7 没验的 / 刻意不做的

**没验的**（这台机器上查不了，动手时核实）：真手机上的浏览器（iPhone 的 Safari、Android 的 Chrome 和微信里自带的那个）和「手机 → 电脑」隔着 Windows 防火墙的那一跳——都交给用户（handoff.md「待人工验收」第 48 条）；给不支持 WasmGC 的浏览器的那份 `main.dart.js` 没有在任何浏览器里跑过（无头 Chrome 走的是 WASM；Firefox / Safari 拿到的就是这一份）；`play()` 被拒绝时的表现（配对那一下点击就是用户手势，还没碰到过拒绝）；音量曲线的听感；**中文字体**：已经查清一半——引擎启动后按需从 `fonts.gstatic.com` 取 Noto Sans SC 的分片，取不到时界面照常能用、中文是方框（用例里把字体源掐掉、两个场景都走过）；手机经电脑的网页服务打开时取不取得到，取决于**手机自己**有没有外网，没在真机上看过（默认做法见 §13.1）；`dart compile exe` 编 Linux 那一档（§23.6）；Windows 防火墙的提示（§23.3）；本机的 `build-windows.ps1` 没有重跑（用户正开着音匣），安装包里的 `web\` 是在 CI 上验的。

**已经在真的浏览器里核实的**（第 8 步，2026-12-14；无头 Chrome，对着真的网页服务和真核心，都在回环地址上）：WASM 产物起得来；没配对时出配对页，在框里打字、按回车之后 `POST /api/pair` 200、整页重新进来、`GET /api/session` 200；进主界面之后的十来个 `/api/call` 都是 200（`fetch` 带着 HttpOnly 的会话 cookie）；`EventSource` 连上分块传输的事件流之后一直开着，没有因为第一行的注释出错重连（整个场景里只连了一次）；`<audio>` 对 `/api/audio/{id}` 发区间请求、拿到 206；桌面宽度下鼠标双击一行开始播、手机宽度下触摸点一下开始播，播放栏上的进度往前走；两种宽度下底部 Tab 和播放栏是各自己那一套布局。更早核实的（第 6 步）：`package:web` 1.1.2 在 dart2wasm 下编得过（`fetch`、`EventSource`、`localStorage`、`HTMLAudioElement`、`location.reload` 都用上了），`package:http` 用不着。已知局限：浏览器对同一个地址同时只开 6 条连接（HTTP/1.1），事件流和音频各长期占一条，封面多的时候图片会排队（封面带了缓存头，第二次看是秒出）；每一次 `call` 是一次往返（§23.2）；iPhone / iPad 上网页不管音量（§23.4）。

**刻意不做的（第一版）**：下载、转码（D15）；核心编进浏览器（§22.5）；给浏览器解不了的格式做实时转码；网页上的设置页的其余部分（只留外观、解除配对、关于）、接力、缓存到本机、随身携带、编辑歌词、编辑标签、备份、「换一条」在线歌词；HTTPS 和公网访问；几个标签页之间「谁在播」的协调（各自各放）；锁屏 / 系统媒体控制里显示封面（浏览器的 Media Session 接口）；合并 `call` 请求；Linux 那一档（§23.6，排在最后）。

### 23.8 动手的顺序

每一步一个提交，做完桌面 / Android / iOS 的行为都不变，`flutter analyze`、`flutter test`、`ctest` 全绿：

1. ~~棘轮用例 + 这一节的设计~~（2026-12-14，§23.9）。
2. ~~**把 `CoreClient` 抽成接口**（`FfiCoreClient` / `WebCoreClient`），写出 `features/webservice/` 的骨架~~（2026-12-14，`f0038df`、`4b7274f`、`69e6f3c`，§23.9）：白名单、配对码、会话名单、`/api/call`、`/api/events`、`/api/audio`、`/api/cover`、`/api/lyrics` 都有了，用例用真核心加回环地址上的临时端口，从 `HttpClient` 那一头打。桌面上只是换了个类名；**服务还没有接到 App 里**（没有设置卡、`web.enabled` 也没读），那是第 7 步。
3. ~~**纯文件的搬家**：`AppConfig`、`ProxySettings`、`YxPlatform`、`AudioBackend`、`YinxiaApp`、`SourceHttpClient`——行为不变，棘轮用例的基线开始变短。~~（2026-12-14，`fb088e3`、`50151d5`、`031bbb4`、`eae456b`、`6bb35b4`、`eabc7fc`，§23.9：基线 59 → 48。）
4. ~~**网页入口** `lib/web_main.dart`（先只是一个写着「网页端」的空壳），登记进棘轮用例（基线是空的）；`app/web/` 进仓库（`.gitignore` 里 `app/web/` 那一行删掉）；CI `windows.yml` 加 `flutter build web --wasm` 一步。~~（2026-12-14，`127f79c`，§23.9。）
5. ~~**开剩下的口子**（§23.4 表里壳、封面、歌词、曲源状态、页面动作那几行），直到从 `web_main.dart` 出发一个挡路的文件都没有。~~（2026-12-14，`4bea552` 封面、`97f0b70` + `d16b83b` 歌词、`00fb5ff` 监视文件夹、`af48709` 同步 / 接力、`e52256a` 播放地址 / 已缓存 / 缓存动作 / 随身携带、`e6e654d` 改标签 / 转换格式、`16cc10d` 壳的四页、`1456355` 退进程 / 崩溃提示 / 添加音乐目录、`29fdf3b` 播放页的下载按钮、`ab14636` 网页入口接上主界面，§23.9：从网页入口出发 105 个文件、0 个挡路。）
6. ~~**把网页那一支填满**：配对页、`WebCoreClient` 接线、`<audio>` 后端、封面和音频的地址、浏览器里的配置、网页文件从自己的电脑取。~~（2026-12-14，`4da8ef5` 传输层 + 配对协议、`16708cd` 浏览器里的配置、`8ce126d` `<audio>` 后端、`7625d52` 封面 + 音频地址、`37d3200` 网页入口的配对这一层、`7bb4009` 网页上的设置页、`f7ae060` 歌词 + `onWrite`，§23.9。「网页文件从自己的电脑取」是构建参数 `--no-web-resources-cdn`，第 4 步起就在用；把它们装进安装包是第 7 步。）
7. ~~**Windows 版**：设置卡、服务的开和关、发网页文件、打包脚本和安装包（§23.5）。`WebService` 这一组文件都 import 了 `dart:io`，要经条件 import 的口子接进 App（§23.4）——被 `main.dart` 直接 import 到，它就进了棘轮用例的名单。~~（2026-12-14，`f4a3a2d` 配置键 + 控制器、`96298c4` 接进 App + 设置卡、`4bf8502` 打包，§23.9「Windows 版接上网页服务」。）
8. ~~**验收**：用无界面的 Chrome 打开一次冒烟（能打开、能配对、能列出曲目、能取到音频的头几个字节）；真的操作（配对、点歌、拖进度、歌词、手机浏览器）交给用户，列进 handoff.md 的「待人工验收」。~~（2026-12-14，`884c2e6`，§23.9「在真的浏览器里走一遍」：走的是真实输入——真的打字、按回车、鼠标双击、触摸点一下——比这里写的多，配对、列曲目、播放、进度往前走都验了，桌面和手机两个宽度各一条，CI 每次都跑。拖进度、歌词滚动、真手机和防火墙交给用户，handoff.md「待人工验收」第 48 条。）
9. **Linux 无界面版**（§23.6）——先问用户。

### 23.9 落地注

**「只减不增」的用例**（2026-12-14，`app/test/web_compat_test.dart`，8 条）

- 做什么：从每个入口（`_baselines` 的键）出发，顺着 import / export / part 走一遍——条件 import 按「编成 WASM」那一档选边——把**无条件 import 了网页上没有的库**的文件列出来，和这个入口的基线比：基线之外不许有新的（新挡路的会带着「从入口是怎么走到它的」一起打出来），基线里的文件修好了要删掉（基线只许变短）。另有两条：读不出地址的指令、没归类的第三方包都要报出来。
- 第一次跑出来的数字：从 `lib/main.dart` 出发走得到 **159** 个文件（`lib/` 下全部），其中 **59** 个挡路——这就是基线。基线里的文件按类分：整份都是桌面 / 手机才有的（下载、转码、曲源账号、同步、设置页、发现页、`dart:ffi` 那几个……）和「纯逻辑顺手 import 了网页上没有的东西」的（`app_config.dart`、`desktop_host.dart`、`audio_backend.dart`、`track_cover.dart`……）；后者是 §23.4 要开的那一圈口子。
- 怎么用：`flutter test test/web_compat_test.dart`；想看整份名单和每个文件的来路：`YINXIA_WEB_COMPAT_ALL=1 flutter test test/web_compat_test.dart`。**不要往基线里加**——新代码挡了路就改成条件 import 或者挪进 `_io` 文件。`lib/web_main.dart` 建出来时在 `_baselines` 里登记一项，基线留空。
- 它只认 import 这一层。像 `Platform.isWindows` 这种「库在、成员在网页上没有」的要等编译器来报，所以它代替不了 `flutter build web --wasm`（§23.5 的那一步）。
- 第三方包的归类写死在用例里：`crypto`、`file_selector`、`flutter`、`flutter_riverpod`、`material_ui`、`path_provider`、`xml` 编得过（其中 `path_provider` 没有网页实现，在网页上调用会抛 `MissingPluginException`，网页那一档的代码不要去调它）；`ffi`、`media_kit` 和它的三个 `*_libs_*` 编不过。新加依赖时先归类。
- 同一天为了让 `flutter build web` 认得这个工程，跑了 `flutter create . --platforms web`：`app/web/`（脚手架，缺省的 `index.html` 等）先不进仓库（`.gitignore` 里本来就有 `app/web/`），`app/.metadata` 和 `app/analysis_options.yaml` 的改动已经提交。`pubspec.lock` 被它顺手升级过，已经还原。
- 重跑的数字：Dart `flutter test` 1014 条通过（另 2 条原生 mpv 回归缺省跳过；新增 8 条）；`flutter analyze` 零 issue；核心没改，`ctest` 没重跑。

**`CoreClient` 接口**（2026-12-14，§23.8 第 2 步的前一半，`f0038df`）

- `lib/core/core_client.dart` 现在是纯接口：`abstract class CoreClient`（`events`、`call(method, [args])`、`dispose({scanDrainTimeout})`）加上 `CoreException` / `CoreErrorCodes` / `CoreEvent`，不再 import `dart:ffi`。原来那个类留在 `lib/core/ffi/core_client.dart`，改名 `FfiCoreClient implements CoreClient`，`static init(...)` 和串行队列都还在它那里；`core_envelope.dart` 的 `unwrapEnvelope` 只依赖接口文件。
- 桌面上只改了类型名：`library/providers.dart` 里 `coreClientProvider` 的类型是 `CoreClient`，仓库层（`LibraryRepository(core)` 等）本来就只用到接口上的三样东西，一行没改。`app/lib/core/` 下除了 `ffi/` 的三个文件，其余都不再碰 `dart:ffi`。
- 刻意没做：没有给接口加别的方法（比如批量调用）；`FfiCoreClient` 的构造和初始化方式没变。

**网页服务的骨架**（2026-12-14，§23.8 第 2 步的后一半）

`app/lib/features/webservice/`，八个文件，**纯 Dart + `dart:io`，不 import Flutter 和 Riverpod**；需要 App 侧东西的两处（按曲目找音频、找歌词）都是构造参数里的回调（`audio`、`lyrics`）。

| 文件 | 管什么 |
|---|---|
| `web_method_policy.dart` | 白名单：`WebMethodPolicy.table` 把每个核心方法归成 `read` / `write` / `denied`，表外一律 `denied` |
| `web_sanitizers.dart` | `sanitizeCoreResult`：`app.info` 只留 `name` / `version`，`library.roots` 去掉 `path`，`cover.get` 的 `path` 换成 `/api/cover?…` 的完整地址 |
| `pairing_code.dart` | `PairingCodes`：出码、验码、过期、连错计数（码 10 次、地址 5 次 / 分钟）。随机数和时间可以注入，所以是纯逻辑 |
| `web_clients.dart` | `WebClientStore`：`<数据目录>/web-clients.json` 的读写（临时文件 + `renameOver`，§8.2）；`touch` 一分钟内不重复落盘；`newSessionToken()` 出 64 位十六进制的令牌 |
| `web_envelope.dart` | 信封的写法（`sendEnvelopeError` / `sendEnvelopeData`）和服务自己的错误码 `WebErrorCodes` |
| `web_audio.dart` | `parseRange`（只认单区间）、`serveAudio`：本地文件直接读，`http://127.0.0.1/…` 转给本机媒体代理；404 / 410 / 502 的响应体是信封 |
| `web_static.dart` | `WebStatic`：网页文件。按扩展名给 `Content-Type`（`.wasm` 是 `application/wasm`），`ETag` + `If-None-Match` → 304，`Cache-Control: no-cache`，COOP / COEP 两个头，`..` 和目录不认，没有扩展名的路径回落到 `index.html`（网页上有自己的路由时用），不是 GET / HEAD 回 405 |
| `web_service.dart` | `WebService`：路由、配对、会话、`/api/call`、事件流、封面、歌词、请求体上限 |

- `WebService` 怎么用（第 7 步把它接进 `YinxiaApp` 时照这个来）：`WebService(core:, dataDir:, appVersion:, webRoot:, audio:, lyrics:)` → `await start(host: '0.0.0.0', port: 8730)`（回实际端口；`127.0.0.1` 只绑回环，用例用 `port: 0` 让系统挑）→ `issuePairingCode()` 出配对码（`pairingCodeExpiresAt` 是它的有效期）、`clients` 列配过对的浏览器、`revokeClient(token)` 解除 → `stop()`（之后还能再 `start`）。`openEventStreams` 是开着的事件流条数。同一个 `WebService` 不能 `start` 两遍（抛 `StateError`）。
- 接口上表里没写、代码里定了的：方法不对回 405（带 `Allow`）；不认识的 `/api/*` 回 404 + 信封；核心报错是 HTTP 200 + 核心的信封（和 `yx_call` 一样）；服务自己的错误码在 `WebErrorCodes`（`bad_request`、`unauthorized`、`forbidden`、`pairing_rejected`、`too_many_requests`、`too_large`、`gone`、`bad_gateway`、`internal`），找不到曲目和方法不放行两个沿用核心的 `not_found`、`method_not_allowed`；`/api/call` 成功时 `data` 先过 `sanitizeCoreResult`；`/api/lyrics/{id}` 先问 `lyrics` 回调，回调回 `null` 再问核心的 `lyrics.get`（没有歌词的曲目回 `{source: null, synced: false, lines: []}`，不是错误）。
- **事件流怎么察觉浏览器断开**（踩过的坑，以后写 dart:io 的流式响应都用这个办法）：`dart:io` 的 `HttpServer` 在一条响应进行期间**察觉不到对端断开**——读的那一边被暂停着，往一个对端已经关掉的套接字上写也一直「成功」，`response.done` 不触发。照寻常的写法（`response.write` + 定时写一行探活）每关一次页面就漏一条核心事件的订阅。所以 `/api/events` 用 `response.detachSocket(writeHeaders: true)` 把套接字接过来自己管：响应头还是 dart:io 写（`Transfer-Encoding: chunked`），帧由自己套分块的壳写进去；**读的那一边留着一个监听**，对端一关（关页面、断网）就是 `onDone` / `onError`，据此退订核心事件、销毁套接字。拔网线那种对端一声不响的情况读的那一边不会知道，所以还是每 30 秒写一行 `: keepalive`，写不出去（`onError`）就收摊。这些套接字 `HttpServer` 不再管，`stop()` 时自己逐个销毁。用例「浏览器断开事件流之后服务端退订」盯着这一条。
- **请求体超过 1 MB**：回 413 之前把剩下的请求体读完（最多再读 16 MB，`kMaxDrainBytes`）。不读完就关连接，对面看到的常常是「连接被重置」而不是 413（浏览器和 dart:io 的 `HttpClient` 都是这样）。
- 刻意没做：网页上的 `WebTransport`（`package:web`；第 6 步写了，`4da8ef5`）；接进 `YinxiaApp`、读 `web.enabled`、设置卡（第 7 步；接的时候走条件 import 的口子，理由见 §23.8）；HTTPS；事件流的历史缓存（重连时由 `WebCoreClient` 补发两条，§23.2）；几个标签页之间「谁在播」的协调（§23.7）。
- **没验的**：真浏览器一次都没连过（只从 `HttpClient` 那一头打过）；`EventSource` 对分块传输 + 第一行注释的反应、`<audio>` 对 `/api/audio` 的 Range 请求都要到第 8 步才看得到。IPv6：`start()` 的缺省地址是 `anyIPv4`，`http://[::1]:8730` **连不上**（§23.3 那条「没核实」的答案；要 IPv6 时给 `start(host: '::')`，没试过）。
- 用例：`app/test/features/webservice/`，六个文件 43 条，都从 `HttpClient` 那一头打绑在 `127.0.0.1` 临时端口上的真服务，服务背后是真核心（`test/core_test_util.dart` 的 `CoreFixture`；没有核心库时这两组跳过，其余 23 条照跑）：白名单 5（其中一条盯着「`CoreMethods` 里的每个方法都归了类」）、动手脚 4、配对码 6、会话名单 4、服务 19、`WebCoreClient` 5（4 条对着假传输层验协议，1 条对着真服务走一遍仓库层）；第 6 步起服务 20 条、`WebCoreClient` 6 条。`io_web_transport.dart` 是用例里的 `WebTransport`（dart:io 实现，手动带 cookie、手动解 SSE）。

**`WebCoreClient`**（2026-12-14，`lib/core/web/web_core_client.dart`，纯 Dart）

- 实现 `CoreClient`：`call` = `POST /api/call`，`events` = SSE 那条流经 `WebTransport` 交上来。`WebTransport` 只有两个方法（`request`、`events`），网页上那一份是第 6 步写的（`core/web/browser_transport.dart`，`4da8ef5`，见下面「把网页那一支填满」）。地址只用 `base` 的协议、主机、端口，路径一律从根开始（用户在地址栏里多敲了路径或参数也不碍事）。
- 重连：事件流断了（传输层的流结束或抛错）等 `reconnectDelay`（缺省 2 秒）再连；**第二次起每次连上补发一条 `library.changed`（`scope` 留空 = 全部）和一条 `scan.done`（`synthetic: true`）**。一条事件坏了（不是 JSON）跳过，不掐流。`dispose` 之后不再重连。
- 用例里的坑：`IoWebTransport.request` 把响应体按 UTF-8 解码，取不了图片这类二进制（要取就用普通的 `HttpClient`）；用 `IoWebTransport.connected`（每连上一次事件流发一个 null）等「服务端已经订上核心的事件」再去做想被看见的事。

- 这一轮的数字：Dart `flutter test` 1057 条通过（另 2 条跳过；比上一轮多 43 条）；`flutter analyze` 零 issue；棘轮用例的基线没变（挡路的仍是 59 个；走得到的文件 159 → 160，多出来的是新的纯接口 `core/core_client.dart`——webservice 的文件从 `lib/main.dart` 走不到，`web_core_client.dart` 是纯 Dart）；核心没改，`ctest` 没重跑。

**纯文件的搬家**（2026-12-14，§23.8 第 3 步；`fb088e3`、`50151d5`、`031bbb4`、`eae456b`、`6bb35b4`、`eabc7fc`）

六个提交，每个只搬一类东西，**桌面 / Android / iOS 的行为不变**（全量 `flutter test` 通过；两条原生 mpv 回归在搬完播放后端之后单独跑过，都过）。做完之后从 `lib/main.dart` 出发走得到 170 个文件，其中 48 个还挡路（第 3 步之前 160 / 59）。

| 提交 | 搬了什么 |
|---|---|
| `fb088e3` `YxPlatform` | `platform/yx_platform.dart` 是开关文件：`dart.library.io` 成立时指到 `yx_platform_io.dart`（每个成员都转给 `dart:io` 的 `Platform`），否则指到 `yx_platform_stub.dart`（假值）。`lib/` 下 32 个文件的 `Platform.` 换成 `YxPlatform.`，包括只有 io 那一档才走的文件（为的是「只有 `yx_platform_io.dart` 写 `Platform.`」能用一条用例盯住整个 `lib/`）。8 个文件因此不再挡路 |
| `50151d5` 代理的两个类型 | `ProxyMode` / `ProxySettings` 挪到纯文件 `core/net/proxy_settings.dart`；`proxy.dart` 把它转出去，原来 import `proxy.dart` 的文件不用改。`proxy.dart` 自己还挡路（读系统代理、`HttpClient`），到第 5 步随曲源那一圈处理 |
| `031bbb4` `AudioBackend` | 抽象类和 `kEqBandCount` / `kEqGainLimit` 留在 `playback/audio_backend.dart`（现在是纯文件）；`MediaKitAudioBackend` 原样搬到 `playback/media_kit_backend.dart`；开关 `playback/audio_backend_factory.dart`（`createAudioBackend()`） |
| `eae456b` `SourceHttpClient` | 接口留在 `discover/data/source_http.dart`（现在是纯文件）；原生的实现搬到 `source_http_io.dart`、改名 `IoSourceHttpClient`（多了 `close()`）；开关 `source_http_factory.dart`（`createSourceHttpClient({timeout})` / `closeSourceHttpClient`）。`main.dart` 里在线歌词用的那一个连接池、`discover/providers.dart` 里的 `_ioHttpProvider` 都改走开关文件 |
| `6bb35b4` `AppConfig` | 纯模型 + `config/app_config_file.dart` + 开关 `config/app_config_store.dart`（§23.4 表里那一行） |
| `eabc7fc` `YinxiaApp` | 挪到 `ui/app.dart`；`main.dart` 只剩启动代码 |

- **开关文件的写法**（以后新开的口子照这个来）：`export 'x_stub.dart' if (dart.library.io) 'x_io.dart';`。要三支时写成 `export 'x_stub.dart' if (dart.library.js_interop) 'x_web.dart' if (dart.library.io) 'x_io.dart';`——条件按顺序判，`js_interop` 在网页上为真、`io` 只在原生为真。**网页那一支也有真的实现时 stub 删掉，写成 `export 'x_web.dart' if (dart.library.io) 'x_io.dart';`**（第 6 步定的，理由见 §23.4「三种手法」第 2 条）。import 开关文件的代码一行不用改，也**不要**绕过开关文件直接 import `_io` 那一支：棘轮用例顺着 import 走，走得到的纯文件直接 import 到 `_io` 文件就挡路。
- **stub 现在只会抛**：`createAudioBackend()`、`createSourceHttpClient()`、`loadAppConfig()` 在网页那一档都抛 `UnsupportedError`，文案里写着「design.md §23.8 第 6 步」——第 6 步填网页那一支时换掉（`createAudioBackend` 和 `loadAppConfig` 已经换了，见下面「把网页那一支填满」；`createSourceHttpClient` 网页上用不着，stub 留着）。`YxPlatform` 的 stub 不抛，给的是假值（布尔全假、`pathSeparator` 是 `/`、`environment` 是空的、`resolvedExecutable` 抛）。
- `closeSourceHttpClient` 单独成一个函数：`SourceHttpClient` 接口上没有 `close`（十几份用例里的假实现只写了 `get`），所以关连接池这件事放在开关文件的另一个函数里，对着不是 `IoSourceHttpClient` 的对象是空操作。顺带查清一件事：dart:io 的 `HttpClient` 关掉之后再 `getUrl`，抛的是 `StateError: Client is closed`，不是 `IOException`——用例里别指望它是后者。
- `AppConfig` 的变化：`AppConfig.load(dataDir)` 没有了，换成 `loadAppConfig(dataDir)`（在 `app_config_file.dart`）；`AppConfig.fromJson(json, {persist})` 多了一个可选的 `persist` 回调，`save()` 把整份 JSON 交给它；不给回调（`forTesting()`）时 `save()` 照旧是空操作。网页那一档从 localStorage 读出来交给 `fromJson`，`persist` 写成写回 localStorage（第 6 步做了：`config/app_config_web.dart`，`16708cd`）。
- 刻意没做：表里其余几行（壳、封面、歌词那条链、曲源状态、页面动作）留到第 5 步。`YxPlatform` 那一步让 `features/lyrics/providers.dart`、`features/sources/providers.dart` 自己不再挡路，但它们还是经 `lyrics_cache.dart`、`offline_cache.dart` 这些文件走得到 `dart:io`——表里那两行并没有做完。
- 用例：新增 `test/platform/yx_platform_test.dart`（3 条，其中一条扫 `lib/`）、`test/features/discover/source_http_factory_test.dart`（2 条，对着回环地址上的临时 `HttpServer`）、`app_config_test.dart` 里「纯模型」一组 2 条；`widget_test.dart` 改成 import `ui/app.dart`。
- 这一轮的数字：Dart `flutter test` 1064 条通过（另 2 条跳过；比上一轮多 7 条）；`flutter analyze` 零 issue；棘轮基线 59 → 48；核心没改，`ctest` 没重跑。

**网页入口的空壳**（2026-12-14，§23.8 第 4 步，`127f79c`）

- `lib/web_main.dart`：一页写着「网页端」的占位（`MaterialApp` + 深浅两套主题，只 import `material_ui` 和 `ui/theme/theme.dart`），**不 import `YinxiaApp`**——那要到第 5 步把壳这一路的口子开完才接得进来。网页入口真正的启动代码（`/api/session`、配对页、`WebCoreClient`、浏览器里的配置）是第 6 步的（`37d3200` 接上了）。
- 棘轮用例 `_baselines` 里多了 `'lib/web_main.dart': {}`：从它出发走得到的文件里，挡路的一个都不许有。往网页入口里接代码时它只会红、不会要人往基线里加——红的那个文件按 §23.4 的办法开口子。
- `app/web/`（`flutter create . --platforms web` 留下的脚手架）进仓库，`.gitignore` 里 `app/web/` 那一行删了。改过的只有标题、描述、`manifest.json` 的名字（「音匣」）、颜色（浅色主题的底色 `#F7F9FC`）和方向（不限）；图标还是 Flutter 的缺省图标，`index.html` 里 `viewport-fit=cover` 那一行还注释着——两样都在第 7 步打包时定了（见下面「Windows 版接上网页服务」）。
- CI `windows.yml` 在 `flutter test` 之后多一步 `flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn`（这一步时产物还不进安装包，第 7 步接上了）。
- 本机第一次 `flutter build web --wasm`：75 秒，产物 42 MB（`canvaskit/` 占大头，随产物走），没有往 `C:\flutter\bin\cache` 里再下东西（渲染器本来就在 `flutter_web_sdk` 里）。产物长什么样、`flutter_bootstrap.js` 怎么按浏览器挑 WASM / JS 见 §23.4「渲染器」。
- **第 7 步要定的两件事（默认值）**：①Flutter 的 service worker 缺省会注册（把产物整个缓存进浏览器，42 MB）——默认**去掉**：网页服务只在自己的电脑上发文件、每次都重新校验（`WebStatic` 对静态文件给 `Cache-Control: no-cache` + `ETag`），用不着它，还省掉「换了新版本要刷两次」的麻烦；做法是自己写一份 `app/web/flutter_bootstrap.js`（照构建出来的那份，去掉 `serviceWorkerSettings`）。②`wasmAllowList` 默认不改（Firefox / Safari 走 JS 那一份）。
- 用例：`web_compat_test.dart` 多了网页入口这一组（4 条，和桌面入口那组一一对应；带 `YINXIA_WEB_COMPAT_ALL=1` 跑时每个入口再多一条「列出全部」——第 5 步起一个都不挡路时它也照跑，那一行「走得到多少个、挡路 0 个」本身就是进度）。
- 这一轮的数字：Dart `flutter test` 1068 条通过（另 2 条原生 mpv 回归缺省跳过；比上一轮多 4 条）；`flutter analyze` 零 issue；核心没改，`ctest` 没重跑。

**开剩下的口子**（2026-12-14，§23.8 第 5 步，`4bea552`、`97f0b70`、`d16b83b`、`00fb5ff`、`af48709`、`e52256a`、`e6e654d`、`16cc10d`、`1456355`、`29fdf3b`、`ab14636`）

十一个提交，每个开一处或一族口子，**桌面 / Android / iOS 的行为不变**：原生那一支都是原来的代码原样搬过去（或原样转出来）的，每一步都跑了和它相关的用例，最后跑了一遍全量。做完之后从 `lib/web_main.dart` 出发走得到 105 个文件、**0 个挡路**；从 `lib/main.dart` 出发 152 个 / 22 个（第 3 步之后是 170 / 48），剩下的全在 `main.dart` 自己的启动代码那一路上。每一处改成了什么见 §23.4 的表（每行都标了提交号和真实的文件名）。

| 提交 | 开了什么（都是「开关文件 + `_io` + `_stub`」三个文件，除非另说） |
|---|---|
| `4bea552` 封面 | `ui/common/cover_image.dart`，给的是一个函数 `coverImage(path, {width, height, cacheWidth, errorBuilder})`（不是小部件）；列表小封面、歌单拼图、专辑网格 / 详情、播放页的唱片都经它拿。stub 只会抛（第 6 步换 `Image.network`） |
| `97f0b70`、`d16b83b` 歌词 | `playback/lyrics_provider.dart`（`lyricsProvider`）和 `ui/playback/lyrics_native.dart`（在线歌词的开关和服务、`canSaveLyricsBeside`、`lyricsEditorSupported`、`showLyricsEditor`、`saveLyricsBeside`）。`d16b83b` 是当天的修补：stub 为了 `OnlineLyricsService` 的类型 import 了 `lyrics_service.dart`，那一个为了磁盘缓存走到 `lyrics_cache.dart`，棘轮用例因此还把它算成挡路——改成 stub 自带一个同名的替身类（§23.4 末尾第 5 条） |
| `00fb5ff` 监视文件夹 | `features/library/folder_watch.dart`；`library/providers.dart` 把它转出去。stub 的类型是 `Provider<Object?>`，不是 `Provider<void>`（§23.4 末尾第 2 条，就是这一步踩出来的） |
| `af48709` 同步 / 接力 | `features/sync/sync_trigger_provider.dart`、`features/sync/sync_scheduler_provider.dart`、`features/relay/relay_controller_provider.dart`。壳、播放栏、歌单仓库、播放记录仓库经它们拿，不再 import `sync/providers.dart`、`relay/providers.dart` |
| `e52256a` 播放地址、已缓存、缓存、随身携带 | `playback/track_path_resolver.dart`、`features/sources/cached_ids.dart`、`ui/common/track_cache_actions.dart`、`ui/playlist/carry_button.dart`。这一刀最要紧：`player_providers.dart` 从此不 import `sources/providers.dart`，播放那一圈在网页上碰不到曲源、账号、缓存 |
| `e6e654d` 改标签 / 转换格式 | `ui/common/track_file_actions.dart`（`tagEditSupported`、`transcodeAvailable`、`showTagEditDialog`、`showTranscodeDialog`） |
| `16cc10d` 壳的四页 | `ui/shell/pages.dart`：`kHiddenSections` + 四个页面的名字。`YxTopBar.onSettings` 改成可空（为空不出设置按钮） |
| `1456355` 退进程 / 崩溃提示 / 添加音乐目录 | `ui/shell/shell_native.dart`（`maybeShowCrashPrompt`、`exitProcess`、`kAppCanQuit`）和 `ui/common/add_music_folder.dart`（`addMusicFolder`、`addMusicFolderLabel`、`musicFolderAddingSupported`）；`app_shell.dart` 自己不再 import `dart:io` |
| `29fdf3b` 播放页的下载按钮 | `ui/playback/player_download_button.dart`（`PlayerDownloadButton`） |
| `ab14636` 网页入口 | `lib/web_main.dart` 从占位页换成 `runApp(const ProviderScope(child: YinxiaApp()))` |

- **网页上按这些开关会是的样子**（照 §23.4「网页上有什么、没有什么」）：窄屏底部只有「音乐库」「我的」两个 Tab；侧栏没有发现、下载、文件夹，有设置（点了开网页自己的那一页，第 6 步给的，三块：外观、解除配对、关于）；Ctrl+O、Ctrl+Q 不绑；曲目行的菜单没有「缓存到本机」「编辑标签…」「转换格式…」；歌单详情没有「随身携带」；播放页没有「编辑歌词」「添加歌词」和「下载」；播放栏没有「接力」。这一步交出去时页面还打不开（壳一建就要播放后端，网页那一支的 `createAudioBackend()` 抛「还没有接」），第 6 步补齐了。
- **原生上唯一的行为上的小差别**：播放页「下载中」的小圈原先是播放页自己的状态，现在归 `PlayerDownloadButton`——窗口拖过 720 宽的宽窄分界时按钮在树里的位置变了，小圈会收回一下；下载照常跑完，下载完的提示照出。
- 留给第 6 步的小尾巴（都做了，见下面「把网页那一支填满」）：歌库空状态的提示文案在网页上还是「把装音乐的文件夹加进来…」（按钮已经不出）；`coverImage` 的 stub 换成真的；`WebCoreClient` 写操作之后要让电脑上的同步触发器动一下（网页那一支现在是个没人接的 `SyncTrigger`，§23.4 表里壳那一行）。
- **分析器的五条**（§23.4 末尾）都是这一步踩出来的，下次开新口子之前先看一遍。
- 本机 `flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn`：接上主界面之后编得过，增量 44 秒；`main.dart.wasm` 2.4 MB、`main.dart.mjs` 30 KB，另有一份给不支持 WasmGC 的浏览器的 `main.dart.js` 3.1 MB；整个 `app/build/web` 约 44 MB。
- 这一轮的数字：Dart `flutter test` 1070 条通过（另 2 条原生 mpv 回归缺省跳过；比上一轮多 2 条，是封面的用例）；`flutter analyze` 零 issue；核心没改，`ctest` 没重跑。**没验的**：网页还是一次都没在浏览器里打开过（这一步只证明编得过）。

**把网页那一支填满**（2026-12-14，§23.8 第 6 步；`4da8ef5`、`16708cd`、`8ce126d`、`7625d52`、`37d3200`、`7bb4009`、`f7ae060`）

七个提交，每个只填一处。**原生那一侧行为不变**：这一步碰 `lib/main.dart` 来路上的只有几处注释，加两处只在网页上才走到的文案分支（`songs_page.dart` 空状态的提示、`mine_page.dart` 的入口注释）。做完之后从 `lib/web_main.dart` 出发走得到 118 个文件，挡路的 0 个（第 5 步交出去时 105 个）；`lib/main.dart` 那一侧 158 个文件、22 个挡路（基线没动）。

| 提交 | 填了什么 |
|---|---|
| `4da8ef5` 传输层 + 配对三步 | `core/web/browser_transport.dart`（`BrowserWebTransport`：`fetch` 发请求、`EventSource` 收事件流）、`core/web/web_session.dart`（`checkSession` / `pairWithCode` / `unpairBrowser`，纯 Dart）、`features/webservice/web_error_codes.dart`（`WebErrorCodes` 从 `web_envelope.dart` 搬出来成纯文件——网页那一端也要认这些码，而 `web_envelope.dart` import 着 `dart:io`）。`pubspec.yaml` 里 `web: ^1.1.2` 从传递依赖改成直接依赖（版本没变） |
| `16708cd` 浏览器里的配置 | `config/app_config_web.dart`（localStorage）+ `config/app_config_text_store.dart`（JSON 文本 ↔ `AppConfig` 的纯逻辑，第 3 步留的 `persist` 回调在这里接上）；开关 `app_config_store.dart` 改成两支 |
| `8ce126d` `<audio>` 后端 | `playback/html_audio_backend.dart`、`playback/html_media_errors.dart`（`MediaError.code` → 文案，纯 Dart）；开关 `audio_backend_factory.dart` 改成两支 |
| `7625d52` 封面 + 播放地址 | `ui/common/cover_image_web.dart`（`Image.network`，地址是 `/api/cover`）、`playback/track_path_resolver_web.dart`（`/api/audio/{id}`）；两个开关改成两支 |
| `37d3200` 网页入口 | `lib/web_main.dart` 的启动流程（§23.4「网页入口怎么起来」）、`ui/web/startup_pages.dart`（配对页、连不上页） |
| `7bb4009` 设置页 | `ui/settings/web_settings_page.dart`；`ui/shell/pages_stub.dart` 导出它、`kHiddenSections` 少了「设置」多了「文件夹」；歌库空状态的提示在网页上换一句 |
| `f7ae060` 歌词 + 写操作通知 | `WebCoreClient.lyrics(trackId)`；网页那一支的 `lyricsProvider` 走 `GET /api/lyrics/{id}`；`WebService` 多一个 `onWrite` 回调 |

- **状态变了就整页重新进来**（配好了、解除了配对、启动之后任何请求回 401、连不上页点「重试」）：都是 `window.location.reload()`，不在原地换一份 `ProviderScope` 的 overrides——Riverpod 不支持在运行中换（§15.7 陷阱 6、7 就是这一类），而且 `WebCoreClient` 的事件流订阅已经建在旧状态上。代价是重新走一遍启动（静态文件有 `ETag`，第二次多半是 304）。默认值记在 §13.1。
- **启动时等多久**：`checkSession(...).timeout(10 秒)`，超时按「连不上」处理，不停在转圈上。`transport.onUnauthorized` 是问完「配对过没有」之后才接上的——启动时那一下 401 是正常的「没配对」，不该当成会话失效。
- **配对页只管界面**：`PairingPage` 收 `onSubmit(code, name)` / `reload` 两个回调，连不上页收 `onRetry`；协议全在 `web_session.dart`，用例对着真服务跑（`test/core/web/web_session_test.dart`）。配对码的输入框同时挂 `digitsOnly` 和 `LengthLimitingTextInputFormatter(6)`，**前者先跑**——「12ab456789」进去剩「124567」，不是「123456」。设备名留空按「浏览器」记（服务端名单里的名字）。配对那一下点击就是浏览器要的用户手势，之后 `play()` 不会被 `NotAllowedError` 拒绝。
- **import `package:web` 的只有四个文件**（`web_main.dart`、`browser_transport.dart`、`app_config_web.dart`、`html_audio_backend.dart`），都只在网页那一档才被 import 到。那个包在 Dart VM 上编不过，而 `flutter test` 跑在 VM 上：要验的逻辑一律放进纯文件（`web_session.dart`、`web_error_codes.dart`、`app_config_text_store.dart`、`html_media_errors.dart`），这四个文件只做转接、自己没有用例——它们的保证来自三处：`flutter analyze`（分析器按第一支算，§23.4）、棘轮用例（从 `web_main.dart` 出发一个都不挡路）、CI 里 `windows.yml` 的 `flutter build web --wasm`。
- **名字撞车**：`package:web` 里也有一个 `WebTransport`（浏览器的 HTTP/3 传输接口），和 §23.2 定的接口同名；`browser_transport.dart` 里 `import 'package:web/web.dart' hide WebTransport;`。以后往网页那支加文件时留意。
- **`EventSource` 的重连交给 `WebCoreClient`**：浏览器的 `EventSource` 断了会自己重连，重连上了不告诉调用方；传输层一出错就把它关掉、结束这条流，重连和「重连之后补发两条」都是 `WebCoreClient` 的事（§23.9「`WebCoreClient`」）。
- **浏览器里的配置**：整份 JSON 存在 localStorage 的 `yinxia.config` 里，主题、音量、播放模式、上次听到的位置留在「这台设备上的这个浏览器」里；读不出来（不是 JSON）就当空的从默认值起，浏览器不让用 localStorage（禁了站点数据）时退回内存里的一份，写不进去（配额满）时这一次不落盘——都不报错、不影响打开页面。
- **`<audio>` 后端的几处取舍**（`html_audio_backend.dart`）：音量按 `volumeControlToAmplitude`（`v^1.5`，和 PC 端 `media_kit_backend.dart` 一致，50% 时 -9 dB 清晰可闻；iPhone / iPad 上浏览器不归网页管音量，设了不生效）；播放中的位置每 100 毫秒读一次 `currentTime`（`timeupdate` 约 250 毫秒才来一次，歌词会卡），暂停时拖进度靠 `seeked`；刚换了 `src` 时 `seek` 先等元数据（`readyState` 到 `HAVE_METADATA`，最多 5 秒），等的这会儿换了曲就不跳；`play()` 不等它落定（它要到真的开始出声才落定，这期间的暂停 / 换曲不该排在它后面），落定了没成的走 `errors`（「浏览器不让出声：在页面上点一下再按播放」）；无缝播放、均衡器都回「不支持」。交叉淡化在网页上走不到：它要两个后端同时出声，`player_providers.dart` 没有为网页另写一份，设置项在网页上不显示。
- **两支的开关**：`config/app_config_store.dart`、`playback/audio_backend_factory.dart`、`ui/common/cover_image.dart`、`playback/track_path_resolver.dart` 现在是 `export 'x_web.dart' if (dart.library.io) 'x_io.dart';`，stub 删了。`createSourceHttpClient` 的 stub 留着（网页上走不到曲源那一圈，文案还是「还没有接（第 6 步）」，下次有人从网页上接到它时再改）。
- **网页上的设置页只有三块**（外观、解除配对、关于）：桌面上其余的卡管的都是这台电脑，网页上没有意义。外观和桌面共用 `applyThemeMode`（`ui/shell/section.dart`）；关于那块的 `app.info` 经 `/api/call` 读；解除配对先弹确认框，要做的事交 `unpairProvider`——**缺省的实现抛 `StateError`**，由 `web_main.dart` 换成真的（`unpairBrowser` + `reload`）。接漏了用例会红，不是静默什么都不做。
- **歌词不进白名单的理由变了**：在线搜索和改歌词的方法在网页上不放行（`WebMethodPolicy`），所以歌词由服务端给——`/api/lyrics/{id}` 按和桌面一样的顺序找。第 7 步接进 App 时把 `lyrics` 回调接上（在线搜索那一段），浏览器这边不找歌词、不缓存。
- **写操作之后让电脑那边知道**：`/api/call` 里放行的写方法（`WebMethodPolicy.accessOf(method)` 是 `write` 的）成了，服务调 `onWrite(method)`；读方法、白名单外的、核心报错的不调。第 7 步接 `() => ref.read(syncTriggerProvider).bump()`。
- 用例（多 24 条）：`test/core/web/web_session_test.dart` 6 条（5 条对着想回什么就回什么的传输层验分支，1 条用 dart:io 的传输层对着真服务 + 真核心走一遍：没配对 → 输错一次 → 配对 → 认得出配对过 → 解除）、`test/config/app_config_text_store_test.dart` 4 条、`test/playback/html_media_errors_test.dart` 3 条、`test/ui/web/startup_pages_test.dart` 4 条、`test/ui/settings/web_settings_page_test.dart` 5 条；`web_core_client_test.dart` 和 `web_service_test.dart` 各多 1 条（歌词协议 / `onWrite`）。
- 本机 `flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn`：49–87 秒；`main.dart.wasm` 2.7 MB、`main.dart.js` 3.2 MB、`main.dart.mjs` 34 KB。
- 这一轮的数字：Dart `flutter test` 1094 条通过（另 2 条原生 mpv 回归缺省跳过；比第 5 步多 24 条）；`flutter analyze` 零 issue；棘轮从网页入口出发 118 个文件、0 个挡路；核心没改，`ctest` 没重跑。
- **没验的**：真浏览器一次都没打开过。这一步证明的是：分析器零 issue、从网页入口出发没有挡路的文件、能编出 WASM、协议逻辑在 VM 上有用例。要到了浏览器里才看得到的：`EventSource` 对分块传输 + 第一行注释的反应、`<audio>` 对 `/api/audio` 的 Range 请求、`fetch` 带 HttpOnly cookie、`play()` 被拒绝时走哪条路、音量曲线听着对不对、**中文字体**（§23.4「渲染器」：没网的内网里可能全是方块）。都是第 8 步的（第 7 步已经把服务接进了 App，见下一节；本机用无头 Chrome 打开过一次，只看了启动脚本）。

**Windows 版接上网页服务**（2026-12-14，§23.8 第 7 步；`f4a3a2d`、`96298c4`、`4bf8502`）

三个提交：配置键和控制器、接进 App（壳的两个钩子 + 设置卡）、打包。**配置里 `web.enabled` 缺省是关的，启动钩子在关着时直接返回**——现有的用户升级之后，桌面 / Android / iOS 的行为一点不变（Android / iOS 上开关文件给的是空实现，连控制器都不会建）。

| 提交 | 做了什么 |
|---|---|
| `f4a3a2d` 配置键 + 控制器 | `AppConfig` 的 `web.enabled` / `web.port`（§8.2）；`features/webservice/web_access_controller.dart`（`WebAccessController`）；`WebService` / `WebClientStore` 多一个 `onClientsChanged`；`Lyrics.toJson()` |
| `96298c4` 接进 App | 开关 `features/webservice/web_access.dart`（`webAccessControllerProvider`、`startWebAccessOnLaunch`、`stopWebAccessOnQuit`、`webAccessSupported`）和 `ui/settings/web_access_card.dart`（设置卡）；`app_shell.dart` 调两个钩子；`settings_page.dart` 摆进这张卡 |
| `4bf8502` 打包 | `app/web/flutter_bootstrap.js`、`app/web/index.html`、网页图标和 favicon、`tool/gen_icon.dart` 多出这几张；`tools/build-windows.ps1` 多一步；CI `windows.yml` 把网页产物放进 Release 包，安装包冒烟多查一项 |

- **控制器不 import Riverpod**（`web_access_controller.dart` 只依赖 `dart:io`、`ChangeNotifier` 和纯 Dart 的模型）：它要的「核心在哪（`CoreClient Function()`，开服务的时候才去拿）、数据目录（`Future<String?> Function()`）、歌词、音频、写操作之后戳谁」都是回调，由 `web_access_io.dart` 用 Riverpod 的 `container` 接上。这样它能对着真的 `WebService` 在回环地址上测，也不会把 `coreClientProvider` 拖进设置页的用例里（那批用例没有注入核心，provider 一被读到就抛）。
- **接 autoDispose 的 provider 的办法**（`web_access_io.dart` 的 `_appInfo` / `_lyricsOf`）：数据目录在 `appInfoProvider`（autoDispose）里、歌词在 `lyricsProvider(id)`（autoDispose）里；服务端是「没人盯着」的时候来要的，`ref.read(x).valueOrNull` 读到的是「还没有」。所以先用 `container.listen(x, (_, __) {})` 按住它，`await container.read(x.future)` 拿到值，`whenComplete` 里把监听关掉（§15.7 陷阱 16）。
- **壳的两个钩子**：`startWebAccessOnLaunch(ref)` 在 `AppShell.initState` 里、建完 `AppLifecycleListener` 之后调；配置里没开就直接返回，开了是 `unawaited(controller.start())`（出错只 `debugPrint`，不挡着启动——原因会写在设置卡上）。`stopWebAccessOnQuit(ref)` 在 `_shutdown` 里、同步触发器收完之后、核心释放之前 `await`，夹在 `try` 里。
- **设置卡**：`SwitchListTile`「网页访问」；开着时下面是状态行（正在启动 / 出错的原因 +「换一个端口，或者把开关关掉再打开。」/「已启动（端口 N）。在手机浏览器里打开：」+ 所有局域网 IPv4 地址，`SelectableText`，一条一个）、端口输入框（只收数字，按回车才生效，`ValueKey(port)` 让夹过范围的值回显）、「配对新设备」（「出配对码」→ 6 位数字按「xxx xxx」显示，每秒重画的倒计时，「换一个」；到期自动回到按钮）、已配对的浏览器（名字、配对时间、「解除」）、底部一行「只在家庭局域网里使用…」。服务没在跑时「出配对码」是灰的。
- **端口被占有两种说法**：别的程序占着时系统报 10048（Windows）/ 98（Linux），卡片上写「端口 N 已被别的程序占用，换一个端口再试」；同一个进程里自己占着时 Dart 在 `bind` 之前就拦下（`osError` 是空的），写「端口 N 没法监听（…）」。用例里两种都算「被占」。
- **配对码的有效期归控制器算**：`pairingCode` 按注入的 `now` 判断过没过期（用例里能拨钟）；`WebService` 自己的那一份只管服务端认不认。停服务、再出一个，旧的都作废。
- **启动脚本**（`app/web/flutter_bootstrap.js`）：`{{flutter_js}}` + `{{flutter_build_config}}` 两个占位符由 `flutter build web` 换成引擎的加载器和构建配置，之后 `_flutter.loader.load({ onEntrypointLoaded })`——不传 `serviceWorkerSettings`（§13.1 的默认值）；`runApp()` 回来之后把 `index.html` 里的 `#yx-loading`（「正在加载音匣…」）删掉，启动失败（抛出来的、或者加载器拒绝的）把原因写在这一行里。产物里的 `flutter_service_worker.js` 还在（Flutter 自己出的、内容是「把旧的 service worker 注销掉」，没人去注册它）。
- **`flutter build web --wasm` 出两份产物**：`main.dart.wasm` + `main.dart.mjs`，和一份给不支持 WasmGC 的浏览器用的 `main.dart.js`（dart2js）。加载器按浏览器挑：Chrome / Edge 走 WASM，Firefox / Safari 走 JS（`wasmAllowList` 没改，§13.1）。**这条命令不需要 Emscripten**（Flutter 3.50.1 上试过，PATH 里没有 `emcc` 照样编得过）——§22 里装的那套 emsdk 只给「核心编进浏览器」的试验用。
- **图标**：`dart run tool/gen_icon.dart` 现在多出 `web/icons/Icon-192.png`、`Icon-512.png`（圆角版，和 Windows 图标同一个造型）、`Icon-maskable-192.png`、`Icon-maskable-512.png`（满铺的直角方块，竖条缩到 0.78 倍留在中间的安全区里）和 `web/favicon.png`（32px）。exe 和 Android 的图标字节没变。`index.html` 里加到桌面的图标（`apple-touch-icon`）换成 maskable 那一张——iOS 自己裁圆角、透明的地方补黑。
- **`viewport-fit=cover` 没开**（§13.1 的默认值）：`index.html` 里那一行还注释着。引擎启动时自己写一条 viewport（`width=device-width, initial-scale=1.0, maximum-scale=5.0`），页面里已有的 `viewport-fit` 它会沿用。
- **打包**：CI 在 `flutter build windows --release` 之后把 `app\build\web` 复制进 `Release\web`，Release 包（artifact）、安装包（`yinxia.iss` 的 `BundleDir\*` 规则本来就带子目录）和 zip 都从这一个目录出；安装包冒烟多查 `web\index.html`。本机 `build-windows.ps1` 同理（`-SkipWeb` 跳过），交付目录是 `G:\YinXia\PC\web`，只往里加不删旧的（和 exe 那一份一样用 `/E`）。
- 用例（多 19 条）：`test/config/app_config_test.dart` 多 1 条、`test/core/models/lyrics_test.dart` 多 2 条（`toJson`）、`test/features/webservice/web_access_controller_test.dart` 9 条（不需要核心库：开 / 关、没有网页文件、数据目录没准备好、端口被占、开关和端口落盘、换端口重开、配对码过期、名单变化的通知、局域网地址）、`test/features/webservice/web_access_io_test.dart` 1 条（要核心库：数据目录和歌词经 provider 接出来）、`test/ui/settings/web_access_card_test.dart` 5 条（卡片对着真的控制器画、壳的两个钩子）。
- 这一轮的数字：Dart `flutter test` 1113 条通过（另 2 条原生 mpv 回归缺省跳过；比第 6 步多 19 条）；`flutter analyze` 零 issue；棘轮从网页入口出发 120 个文件、0 个挡路，`lib/main.dart` 160 个 / 22 个（基线没动：`web_access.dart`、`web_access_card.dart` 两个开关文件在网页那一档指向空实现，不算挡路；`_io` 那两支只有原生才走得到）；核心没改，`ctest` 没重跑。本机 `flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn`：52–56 秒，`app/build/web` 约 45 MB。
- **验过的**：无界面的 Chrome（`--headless=new`，桌面和 390×844 两种窗口）打开过一次——网页文件摆在临时的静态服务器上（不是音匣自己发的），`/api/health` 回 404 时页面画出「连不上电脑上的音匣」那一页（中文正常显示；这台机器有外网，**没网时的字体还没验**），启动脚本把「正在加载音匣…」删掉了。**没验的**：对着真的服务走一遍（配对、列曲目、播放——第 8 步做的，见下一节）；设置卡在真窗口里的样子（交给用户，handoff.md「待人工验收」）；Windows 防火墙的提示；`build-windows.ps1` 的网页那一步（只做了语法检查，用户正开着音匣，脚本会去关它）。CI 上安装包里的 `web\` 验过了：`8afe954` 那一轮的 Windows 作业通过，网页产物进了 Release 包，安装包冒烟找到了 `web\index.html`。

**在真的浏览器里走一遍**（2026-12-14，§23.8 第 8 步；`884c2e6`，用例加固 `6cf778e`）

两个提交：用例 `app/test/features/webservice/web_browser_smoke_test.dart`（两条）加 CI `windows.yml` 的一步；之后 `6cf778e` 修了这条用例自己的一个假设（下面「踩出来的三件事」的 ③）。**产品代码一行没改**——这一步验的是第 6、7 步写的东西到了浏览器里到底成不成，答案是成（§23.7「已经在真的浏览器里核实的」）。

- **用例做什么**：起一个真的核心（临时曲库，两首 8 秒的 WAV）和真的 `WebService`（`webRoot` 指向 `build/web`，只听 `127.0.0.1`、端口随机），再用自己的无头 Chrome 打开它。两个场景：桌面宽度（1280×800，鼠标双击一行播放）和手机宽度（390×844，触摸点一下播放）；**开无障碍树的时机两个场景各固定一种**（桌面是「界面先要输入焦点」，手机是「无障碍树先开」，见下面 ③）——不固定的话走哪一种看机器快慢，另一种就没人盯着。每一条都是「打开页面 → 配对页 → 在配对码框里打字、按回车 → 页面自己重新进来 → 等曲库里的歌出现 → 把歌点起来 → 等播放栏上的进度往前走」。断言的是浏览器**实际发出和收到的**请求：`GET /api/session` 401 → `POST /api/pair` 200 → `GET /api/session` 200 → 十来个 `POST /api/call` 200 → `GET /api/events` 200（`text/event-stream`，**一直不结束**）→ `GET /api/lyrics/{id}` 200 → `GET /api/audio/{id}` 206，外加服务端确实开着一条事件流。本机桌面那条约 12 秒、手机那条约 17 秒。
- **怎么驱动浏览器**（不用 Selenium / Playwright，就是 `dart:io` 的 `WebSocket` 跟 Chrome 说 DevTools 协议）：Chrome 用 `--headless=new --mute-audio --remote-debugging-port=0 --user-data-dir=<临时目录>` 起一个自己的实例（不碰用户的浏览器配置，桌面上没有窗口，不出声）。调试端口写在 `<临时目录>/DevToolsActivePort` 的第一行——这个文件先出现、内容后写进去，要读到「第一行能解析成整数」为止；再从 `http://127.0.0.1:<端口>/json/list` 拿 WebSocket 的地址。打开的域：`Page`、`Runtime`、`Network`、`Media`（收 `Media.playerErrorsRaised`，浏览器放不了就是从这里知道的）；另外 `Page.bringToFront` 加 `Emulation.setFocusEmulationEnabled`——无头窗口没有焦点，不仿真焦点的话文本框里打不进字。鼠标是 `Input.dispatchMouseEvent`（双击 = 连发两组按下 / 抬起，`clickCount` 先 1 后 2），触摸是 `Emulation.setDeviceMetricsOverride` + `setTouchEmulationEnabled` 之后的 `Input.dispatchTouchEvent`，键盘是 `Input.insertText`（整段文字）和 `Input.dispatchKeyEvent`（回车）。
- **点哪儿：从无障碍树里按文字找**。Flutter 网页的无障碍树要有人来要才建——引擎在 `body` 里放了一个 `flt-semantics-placeholder`，点它一下就开（读屏软件就是这样进来的），之后页面上是带 `role` / `aria-label` 的 `flt-semantics` 节点。用例先用 `Runtime.evaluate` 把「文字里含 X 的节点的中心」问出来，再往那个坐标发鼠标 / 触摸事件；页面重新加载之后要重新点一次占位元素。曲库里的歌在无障碍树里是 `group`，`aria-label` 是多行的（第一行序号、第二行标题、第三行「WAV · 0:08」；正在播的那一行没有开头那行序号）——按「包含」找，不按「等于」。
- **怎么知道「在播」**：网页播放后端的 `<audio>` 是 `HTMLAudioElement()` 直接 new 出来的，**不挂在 DOM 里**，`document.querySelector('audio')` 是空的，`currentTime` 读不到。所以从界面上看：桌面播放栏的时间是 `mm:ss`（列表里的时长是 `m:ss`，两者不会混），手机迷你栏没有时间、它的 `progressbar` 节点的 label 是「<标题> <百分比>」。「在播」= 进度比上一次取到的大，而且播放栏的标题是点的那一首；浏览器报了媒体错误直接算失败。
- **踩出来的三件事**：①`Page.navigate` 的响应回来时新文档还不存在，紧接着的 `Runtime.evaluate` 落在上一份文档（`about:blank`）上——那儿什么都没有，「等某样东西出现」就一直等到超时。要先等 `Page.loadEventFired` 再去页面里求值。②JS 片段里有正则时用原始字符串 `r'''…'''`：普通字符串里 `\s` 不是 Dart 的转义，反斜杠会被吃掉、正则变成匹配字母 `s`（分析器报 `unnecessary_string_escapes` 就是在说这个）。③**在输入框里打字，引擎有两种做法，按「界面先要输入焦点」还是「先开无障碍树」定**（`6cf778e`）。顺序是「先焦点、后无障碍」时（机器快的时候），引擎在文字编辑宿主（`flt-text-editing-host`）里放一个带提示文字的 `<input class="flt-text-editing">`，无障碍树开了之后每个输入框的节点里另有一个透明的 `<input data-semantics-role="text-field">`；顺序反过来时（机器慢的时候，用例点占位元素的点击赶在界面自己要焦点之前），宿主里只剩表单和提交按钮，**打字直接用无障碍节点里的那个 `<input>`**。用例第一版是在宿主里按提示文字找输入框，所以 `8231c28` 那一轮的 CI 和本机都过，只改文档的 `3cb17ba` 那一轮的 CI 上两个场景都卡在「等输入框」上（30 秒超时）——不是产品的问题，是用例的假设只在一种顺序下成立。现在的做法：找输入框一律在无障碍节点里找（`flt-semantics input[data-semantics-role="text-field"][aria-label="…"]`，两种做法里都有；框里有了字之后 `aria-label` 就没了，所以只拿它来找、点进去）；手机场景用 `Page.addScriptToEvaluateOnNewDocument` 在每份页面一建出来就点占位元素，固定走「先开无障碍树」。点进输入框时用例输出里有一行 `打字走的做法：…`，日志里两种各一行才算两种都验过；没走通时把页面上所有输入框（在哪、多大、提示文字）和焦点在谁身上各打一行。
- **中文字体**（§23.7 那条「没验的」查清了一半）：Flutter 的网页产物里没有中文字体，引擎启动后按需从 `fonts.gstatic.com` 取 Noto Sans SC 的分片（woff2），**不等它**——取不到时界面照常能用，只是中文全是方框（☒），数字和英文照常。用例里设 `YINXIA_WEB_SMOKE_BLOCK_FONTS=1` 会让 Chrome 把这个域名解析成「不存在」（`--host-resolver-rules`），两个场景照样走通，截图里就是方框。所以：**没外网的局域网里网页能用，但中文看不清**；手机连着家里的 Wi-Fi 时取不取得到字体，取决于手机自己的网络，没在真机上看过。要把字体随包带上，做法是在 `app/web/` 里自己放一份分片、由网页服务发给浏览器，再在启动脚本的加载配置里补一项字体回退的地址（引擎有这一项，`fontFallbackBaseUrl`，没试过）——第一版不带，见 §13.1。
- **怎么跑**：缺省跳过（没设 `YINXIA_WEB_SMOKE_CHROME`，或 `app/build/web` 里没有编好的产物）。本机：先在 `app/` 下 `flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn`，再设 `YINXIA_WEB_SMOKE_CHROME` 指到 Chrome / Edge 的 exe，单跑 `flutter test test/features/webservice/web_browser_smoke_test.dart`（要 `YINXIA_CORE_LIB`，和其余用真核心的用例一样）。`YINXIA_WEB_SMOKE_SHOTS=<目录>` 把每一步的截图存进去（给人看的，用例不断言图片）：`01-pairing`、`02-pairing-semantics`、`03-pairing-typed`、`04-library`、`05-playing`；失败时多一张 `99-failure`，并把请求清单、媒体错误、页面状态和无障碍树的摘要打进用例输出。CI：`windows.yml` 在 `flutter build web` 之后跑这一条，浏览器按「Chrome → Edge」的顺序在测试机上找，找不到直接报错。`8231c28` 那一轮是它第一次在 CI 上跑：GitHub 的 Windows 测试机上有 Chrome，两个场景一次通过，整步约 20 秒，走出来的请求和本机一样；下一个推送 `3cb17ba`（只改文档）这一步红了，是用例自己的假设不稳（上面 ③），`6cf778e` 修掉之后每一轮的结果记在 handoff.md 的 CI 那一条里。
- 这一轮的数字：Dart `flutter test` 1113 条通过（另 4 条缺省跳过：2 条原生 mpv 回归和这两条）；`flutter analyze` 零 issue；棘轮的数字没变；核心没改，`ctest` 没重跑。

---

## 24. 静态网页端：GitHub Pages + Google Drive 无后端播放与同步（2026-12-15 已落地并真机跑通播放）

> 对应 requirements.md **D16**。目标是让用户在**电脑关机、不维护任何服务器**的情况下，直接打开托管在 `github.io` 上的静态页面，登录自己的 Google 账号并输入同步口令，即可浏览、播放 Google Drive 里的音乐，并将收藏、歌单、播放历史与进度双向同步回 Windows / Android / iOS。
>
> **和 §23（电脑网页服务）的关系**：共用同一份 Flutter 网页产物（入口 `app/lib/web_main.dart`）。打开在电脑的局域网服务（`GET /api/session` 回 200 / 401）时走 §23 的本地配对模式，行为一点不变；打开在 `github.io` 等静态托管（`*.github.io`、`?mode=drive`、或 `/api/session` 回 404）时进入本节的**云端直连模式**。

### 24.1 为什么不把 C++ 核心塞进 `github.io`

§22 已验证核心编译到 WASM 必须开 `-pthread`（§22.3 规矩一），浏览器跑多线程 WASM 强制要求 `COOP / COEP` 响应头，但 **GitHub Pages 不支持自定义 HTTP 响应头**；靠 `coi-serviceworker` 强刷绕路在 Safari 上坑多且会与音频代理冲突。因此本节采用**纯 Dart 轻客户端 + 浏览器原生 Web Crypto + 原生端同步导出加密曲库清单 `catalog.yxs`** 的方案（方案 A）：

- 不编 C++ 核心进浏览器，不引入 Cloudflare Worker（暂不做；将来如需 1 小时以上静默续期或 QQ 音乐在线歌词再作为可选扩展）；
- 原生端（Windows / Android / iOS）平时扫描 Google Drive 并跑投递箱同步时，顺手将 Drive 根下的曲目清单加密写为 `devices/<deviceId>/catalog.yxs`；
- 浏览器用 Web Crypto API（PBKDF2-HMAC-SHA256 + AES-256-GCM，与 `core/src/sync/crypto.cpp` 字节级兼容）解开 `catalog.yxs` 和投递箱里的 `snap-*.yxs` / `seg-*.yxs`，在内存中构建与 `CoreClient` 兼容的曲库状态机；
- 音频流式播放通过同源的极薄 Service Worker（`app/web/drive_audio_sw.js`）给 Drive `?alt=media` 补上 `Authorization: Bearer` 与 `Range` 请求头，支持大文件边下边播与拖进度（SW 不可用时自动退化为 `fetch` + `Blob URL`）。

### 24.2 目录扩展：`catalog.yxs`

复用 §19.10 的 `sealMeta` / `openMeta` 封装（格式与 `device.yxs`、`cursors.yxs` 完全一致，AAD = `libraryId + "\n" + author + "\n" + "catalog.yxs"`），存放在 `lib-<libraryId>/devices/<deviceId>/catalog.yxs`：

- `core/src/sync/mailbox.cpp` 的 `metaKind()` 放行 `"catalog.yxs"` → `"catalog"`，**无需新增 FFI 方法、无需数据库迁移**；老版本设备（v0.3.0 及更早）列目录时本就忽略不认识的文件名，完全向后兼容。
- 明文第二行 JSON：

```json
{
  "version": 1,
  "updatedAt": 1734200000000,
  "roots": [
    {"id": "<rootId>", "kind": "gdrive", "path": "gdrive://folder/<folderId>", "displayName": "音乐", "locator": "<folderId>"}
  ],
  "tracks": [
    {
      "id": "<trackId>", "rootId": "<rootId>", "path": "Artist/Album/01.flac", "locator": "<fileId>",
      "title": "...", "artist": "...", "album": "...", "albumArtist": "...",
      "trackNo": 1, "discNo": 1, "year": 2024, "genre": "...",
      "durationMs": 240000, "bitrate": 900, "sampleRate": 44100, "channels": 2,
      "format": "flac", "size": 25000000, "mtime": 1734000000,
      "coverId": null, "contentId": null, "sourceId": null, "remoteId": null,
      "addedAt": 1734000000, "groupKey": "fp:..."
    }
  ]
}
```

- `MailboxEngine` 仅在向 Google Drive 同步位置发布时构造该账号下 `kind == 'gdrive'` 根的 `catalog.yxs`，并按内容哈希去重（曲库未变化时不重复上传）。
- 浏览器读取时收集所有设备目录中最新的 `catalog.yxs`（按 `(rootId, path)` 或 `locator` 合并去重，优先保留 `updatedAt` 更新的一份）。

### 24.3 浏览器端模块划分（`app/lib/core/cloud/`）

遵守 §23.4 棘轮规则：**所有协议、加解密编解码、LRC 解析、内存曲库与同步状态机放进纯 Dart 文件**（`flutter test` 在 Dart VM 上可直接全量测）；只把真正碰 `package:web` / `dart:js_interop` 的浏览器胶水放进 3 个薄文件，由 `web_main.dart` 导入。

| 文件 | 平台 | 职责 |
|---|---|---|
| `core/cloud/yxs_codec.dart` | 纯 Dart | `.yxs` 字节布局（`YXS1` + flags + 12B nonce + 密文 + 16B tag）、`fileAad`、`library.json` 解析、`CloudCrypto` 抽象接口 |
| `core/cloud/lrc_parser.dart` | 纯 Dart | 纯 Dart LRC 解析器（时间戳、`[offset:]`、`<mm:ss.xx>` 逐字、同时间戳译文行） |
| `core/cloud/drive_web_api.dart` | 纯 Dart | Google Drive v3 API 客户端（只依赖 `CloudHttpClient` 接口）：`appDataFolder` 列表/读/写、按 `fileId` 读字节、按目录查同名 `.lrc` |
| `core/cloud/cloud_library_store.dart` | 纯 Dart | 内存曲库 + LWW 投递箱合并引擎（`favorites` / `playlists` / `playlist_items` / `history` / `playstate` / `roots` + `detach` + 分数索引 + 查询/搜索/专辑/艺术家） |
| `core/cloud/drive_web_core_client.dart` | 纯 Dart | 实现 `CoreClient` 接口（覆盖 `WebMethodPolicy` 全部读/写方法），支持写操作防抖发布 `seg-*.yxs` + `device.yxs`，提供 `lyrics(trackId)`（Drive 同目录 `.lrc` → LRCLIB）与 `fileIdOf(trackId)` |
| `core/cloud/browser_cloud_http.dart` | Web (`package:web`) | `window.fetch` 实现 `CloudHttpClient`（支持文本与二进制 `Uint8List`） |
| `core/cloud/browser_cloud_crypto.dart` | Web (`package:web`) | `window.crypto.subtle` 实现 `CloudCrypto`（PBKDF2-SHA256 + AES-256-GCM + `getRandomValues`） |
| `core/cloud/browser_google_auth.dart` | Web (`package:web`) | Google Identity Services（`google.accounts.oauth2.initTokenClient`）授权、访问令牌续期、以及 `drive_audio_sw.js` 注册与令牌同步 |
| `ui/web/cloud_setup_page.dart` | 纯 Flutter | 云端模式引导页：Google Web Client ID 配置 / Google 登录 / 同步口令解锁（支持保存派生密钥到 `localStorage` 下次免输） |

### 24.4 音频流式代理 Service Worker（`app/web/drive_audio_sw.js`）

- 仅在云端模式启动时由 `browser_google_auth.dart` 主动注册（本地电脑网页服务模式**不注册**，保持 §23.5 的行为不变）。
- 主页面拿到 Google `access_token`（或续期）后，经 `navigator.serviceWorker.controller.postMessage({type: 'setToken', token})` 同步给 SW。
- `trackPathResolverProvider` 在云端模式被 `web_main.dart` 覆盖：
  - 若 SW 已接管页面：返回相对路径 `drive-audio/<fileId>`（兼容 GitHub Pages 子路径 `--base-href /<repo>/`）；SW 拦截 `fetch`，把 `Range` 头连同 `Authorization: Bearer <token>` 转发到 `https://www.googleapis.com/drive/v3/files/<fileId>?alt=media`，原样返回流式响应。
  - 若浏览器不支持 SW 或尚未激活：自动退化为 `fetch` 拿 `Blob` 后 `URL.createObjectURL`（释放上一首的 ObjectURL 避免泄漏）。

### 24.5 模式切换与 Google OAuth 配置

- **模式选择**（`web_main.dart`）：
  1. 若 URL 含 `?mode=drive`，或主机名以 `.github.io` 结尾，或编译期传了 `--dart-define=YINXIA_WEB_CLOUD_DEFAULT=true`：直接进入**云端模式**；
  2. 否则按 §23 走 `checkSession`：200 → 本地已配对，401 → 本地配对页；连不上页（`UnreachablePage`）底部提供「改用 Google Drive 曲库」次要入口，方便自托管任意静态站点时切换。
- **Google Web Client ID**：
  - 优先读编译期常量 `String.fromEnvironment('YINXIA_GOOGLE_WEB_CLIENT_ID')`（GitHub Actions secret 注入，不进仓库）；
  - 未在编译期注入时，引导页允许用户在页面上填写并保存在本机浏览器的 `localStorage` 里。
- **GitHub Pages 部署**（`.github/workflows/pages.yml`）：
  - 手动触发（`workflow_dispatch`）或推送到 `main` 时构建 `flutter build web --wasm --release -t lib/web_main.dart --base-href "/${{ github.event.repository.name }}/"` 并经官方 `actions/deploy-pages` 发布（需要仓库 Settings → Pages 选「GitHub Actions」）。

### 24.6 已知限制（第一版接受）

1. Google 纯前端 GIS 令牌 1 小时过期：到期自动尝试静默续期；若浏览器拦截第三方 Cookie 导致静默续期失败，提示用户点一下重新授权。
2. 浏览器原生 `<audio>` 不支持 APE / WMA；Safari 对部分 OGG 有限制。
3. 网页端不直接扫描 Google Drive 音频标签，依赖原生端同步生成的 `catalog.yxs`；封面暂用占位图标（后续可增量补充 `lib-<id>/covers/<coverId>.yxs`）。
4. 国内访问 `github.io` 与 `googleapis.com` 仍需代理。

### 24.7 落地注（2026-12-15，D16 第一版）

- **C++ 核心**：`core/src/sync/mailbox.{h,cpp}` 的 `metaKind()` 放行 `"catalog.yxs"` → `"catalog"`，无新增 FFI、无数据库迁移；`core/tests/test_sync_mailbox.cpp` 补 `catalog.yxs` 往返校验。
- **原生端导出清单**：`features/sync/mailbox_catalog.dart`（`buildDriveCatalog` / `encodeDriveCatalog`），`MailboxEngine._publish` 在向 `gdrive` 位置发布时按内容指纹（不含 `updatedAt`）去重，变动时经现有 `sealMeta('catalog.yxs', ...)` 加密上传到 `devices/<me>/catalog.yxs`。
- **浏览器纯 Dart 云端引擎**：`core/cloud/{yxs_codec,lrc_parser,drive_web_api,cloud_library_store,drive_web_core_client,cloud_mode}.dart`（全纯 Dart，可在 VM 上单测，不进棘轮挡路名单），`WebLyricsClient` 抽进 `core/web/web_core_client.dart` 供本地与云端网页共用。
- **浏览器胶水与音频代理**：`core/cloud/{browser_cloud_http,browser_cloud_crypto,browser_google_auth}.dart`（仅 `web_main.dart` 导入，使用 `window.crypto.subtle` 原生 Web Crypto + Google Identity Services），`app/web/drive_audio_sw.js`（仅云端模式注册，拦截 `./drive-audio/<fileId>` 补 Bearer + Range 流式透传，不支持或未接管时自动退化为 `fetch` + `Blob URL`），`app/web/index.html` 加 `async defer` 的 GIS 脚本。
- **引导页与设置页**：`ui/web/cloud_setup_page.dart`（填写/记住 Web Client ID、Google 登录、同步口令解锁与记住密钥）；`ui/settings/web_settings_page.dart` 增加可选 `webCloudSyncNowProvider`（云端模式下显示「立即同步」与「退出 Google Drive…」）；`ui/web/startup_pages.dart` 的 `UnreachablePage` 增加可选「直连 Google Drive 曲库」切换入口。
- **自动部署**：`.github/workflows/pages.yml`（构建 `flutter build web --wasm --release -t lib/web_main.dart --base-href /<repo>/ --dart-define=YINXIA_WEB_CLOUD_DEFAULT=true` 并经官方 `actions/deploy-pages` 发布，可选注入 `YINXIA_GOOGLE_WEB_CLIENT_ID` secret）。
- **2026-12-15 真浏览器联调修复（`09885c3`、`ec49ecc`）**：
  - `playback/html_audio_backend.dart`：把 5 参的 `_element.onerror` 改为 1 参 `addEventListener('error', (Event _) { ... }.toJS)`（`dart2wasm` 下参数签名不匹配会直接抛 `WebAssembly.Exception` 并吞掉真实错误）；
  - `web/drive_audio_sw.js` + `core/cloud/browser_google_auth.dart`：
    1. `setToken` 改用 `MessageChannel` 等 SW 回 `{ok: true}`、首次注册等 `controllerchange`、用 `registration.scope` 拼绝对路径、请求加 `supportsAllDrives=true` 并补标准 MIME（`audio/flac` 等），注册时加 `updateViaCache: 'none'`；
    2. **CORS `Content-Range` 补全**：Google Drive 跨域响应不暴露 `Content-Range`（不在 CORS 安全响应头白名单），透传 `206` 缺 `Content-Range` 会导致 Chrome `<audio>` 拒播。现经 `?size=<bytes>` 传入 `catalog.yxs` 记录的文件总字节数，由 SW 按 `Range` 请求头还原标准 `Content-Range` / `Content-Length`（缺大小时退回 `200`）；
  - `playback/player_service.dart`：新增 `_openInFlightToken` 区分「`open()` 仍在执行」与「`open()` 已返回但异步到达的加载错误（如浏览器 `<audio>`）」，避免异步报错后播放栏永远卡在 `loading 00:00`（补 `player_service_test.dart` 单测）；
  - `core/cloud/browser_cloud_crypto.dart`：修复 `dart2wasm` 下 `Uint8List.toJS` 会拷贝数组导致 `getRandomValues(out.toJS)` 丢弃随机数、返回全零 nonce 的问题（改为先 `.toJS` 再 `.toDart`）；
  - `web_main.dart`：接入 `FlutterError.onError` 与 `PlatformDispatcher.instance.onError` 以及 `[Yinxia Cloud]` / `[Yinxia SW]` / `[Yinxia Audio]` 日志，避免 `dart2wasm` release 控制台只吐无栈 `Uncaught WebAssembly.Exception`。
- **已验证**：
  - 自动化：C++ `ctest` 666/666 全通过；`flutter analyze` 零 issue；Dart `flutter test`（含新增的异步 `<audio>` 加载报错单测、云端协议与 catalog 单测、棘轮用例）全过；`flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn` 通过；无头 Chrome 冒烟（`web_browser_smoke_test.dart`）桌面与手机两场景均通过；
  - 用户真机 / 真实账号已验收：GitHub Pages（`https://theflavoroflife.github.io/yinxia/`）HTTPS 部署、真实 Google Cloud「Web 应用」OAuth 登录、桌面新版重编后上传 `catalog.yxs`、浏览器 `window.crypto.subtle` 解密 C++ 核心 Mbed TLS 加密的 `library.json` / `catalog.yxs` / 投递箱分段（完整加载 477 首 Google Drive 曲目与歌单）、桌面 Chrome 经 `drive_audio_sw.js` 真实播放 Google Drive 音频（含 FLAC）。
- **尚未人工验收（见 handoff.md「待人工验收」第 49 条）**：
  - 网页端收藏 / 改歌单后回推 Google Drive 并在电脑 / 手机端同步回来、记住密钥重开免输口令、1 小时后 GIS 静默续期、拖进度条与歌词展示、手机浏览器 / Safari 兼容性。

### 24.8 免重复登录：本地令牌缓存 + 可选 Cloudflare Worker（2026-12-15 落地）

为了解决「刷新页面或超过 1 小时后需要重新登录」的痛点，分两层落地：

1. **零配置第一层（不部署 Worker 也生效）**：
   - `BrowserCloudStorage`（`core/cloud/browser_google_auth.dart`）将当前 `access_token` 与过期时间缓存到 `localStorage`；
   - `web_main.dart` 启动时若发现有效缓存令牌 + 已记住的同步派生密钥，直接跳进主界面（1 小时内任意刷新页面都免重登、免输口令）。
2. **长期自动续期第二层（可选 Cloudflare Worker，`worker/`）**：
   - 单文件零依赖 ES Module（`worker/src/index.js` + `worker/wrangler.toml` + `worker/README.md` + `worker/test.mjs`），既支持 `wrangler deploy`，也可直接复制粘贴进 Cloudflare Dashboard 网页编辑器；
   - **规避第三方 Cookie 限制**（Safari ITP / Brave 会拦 `github.io → workers.dev` 的跨站 Cookie）：Worker 拿到 Google `refresh_token` 后，用 `SESSION_SECRET` 经 **AES-256-GCM** 封成不透明票据 `ticket`（`v1.<iv>.<cipher>`）经 URL `#yinxia_auth=...`（不进服务端日志，前端启动立刻 `history.replaceState` 抹掉）返回给前端存 `localStorage`；浏览器无法解出 `refresh_token` 或 `client_secret`；
   - 接口：`GET /health`、`GET /oauth/login`（校验 `return_to` 在 `ALLOWED_ORIGIN` 白名单内并 HMAC 签名 `state`）、`GET /oauth/callback`（授权码换令牌并封装 `ticket`）、`POST /oauth/refresh`（校验 `Origin`、解封 `ticket` 静默换新 `access_token`）、`POST /oauth/revoke`（退出时吊销）；音频流依然由浏览器 SW 直连 Google Drive，不经过 Worker 流量；
   - 配置方式：支持在 `CloudSetupPage` 的「Cloudflare Worker 地址」输入框填写（填了就不需要再填 Client ID），或写进 GitHub Actions Secret `YINXIA_AUTH_WORKER_URL`（`.github/workflows/pages.yml` 自动注入编译期常量 `kAuthWorkerUrl`）；
   - **已验证（自动化）**：`node worker/test.mjs`（7 条全过：白名单拦截、授权码换令牌、AES-GCM 票据、篡改 401、refresh/revoke）、`flutter test` 新增 `cloud_mode_test.dart`、`cloud_setup_page_test.dart` 与 `drive_web_core_client_test.dart`（34/34 通过）、`flutter build web --wasm --release` 通过、无头 Chrome 冒烟 2/2 通过；**待人工验收**：在真实 Cloudflare 账号部署 Worker 并用真实 Google 账号验刷新与跨小时静默续期。
3. **启动速度与缓存稳定性加固（`0f395de`、`7c39013` 及本地曲库快照缓存）**：
   - `app/web/flutter_bootstrap.js` + `.github/workflows/pages.yml`：同一次构建的 `main.dart.wasm` / `main.dart.mjs` / `main.dart.js` 共用 `wasmHashes['main.dart.wasm']` 短哈希查询串，`index.html` 的 `flutter_bootstrap.js` 挂提交短哈希，杜绝 GitHub Pages `max-age=600` 导致的 `.mjs`/`.wasm` 槽位错配；
   - `drive_web_core_client.dart`：列设备目录、下载 `catalog.yxs` 和投递箱文件改 6 并发，优先走最新 `snap-*.yxs`；`playstate.set` 刷盘放宽到 60s 避免每 5 秒建新分段；本浏览器目录积累 ≥ 6 个旧分段时后台自动压缩成单个 `snap-*.yxs` 并清理旧文件；
   - `browser_google_auth.dart` + `web_main.dart`：在 `localStorage` 缓存不可变的 `library.json`、`appDataFolder` 目录 id 及已解密的轻量曲库快照（`exportLocalCache` / `loadLocalCache`）；命中本地快照时零等待秒进主界面，随后后台静默增量同步（未修改的 `catalog.yxs` 和已读分段直接跳过）。


### 24.9 免登录直进主界面 + 本机浏览器本地播放 + 按需云端登录（2026-12-15 落地）

GitHub Pages 静态网页模式取消启动登录墙，改成「先直接进主界面，需要播/同步云端歌再登录；不登录也能直接播本机本地音乐」：

1. **启动直进主界面（`app/lib/web_main.dart`）**：
   - 静态网页模式打开即构造可未绑定云端密钥的 `DriveWebCoreClient` 并 `runApp(_cloudApp)`，不再阻塞在 `_ConnectingPage` / `CloudSetupPage`；
   - 若 `localStorage` 里存有上次的云端曲库快照（`savedStoreCache`），未登录也通过 `loadLocalCache(..., allowAnyLibrary: true)` 0ms 预览上次的云端曲库、歌单、收藏和每日随机；
   - 若刚从 Worker OAuth 回调回来或本地令牌/续期票据有效，后台静默恢复会话并同步，状态经 `webCloudSessionProvider`（`features/webcloud/web_cloud_session.dart`）驱动界面更新。
2. **本机浏览器免登录播歌**：
   - `core/cloud/local_audio_metadata.dart`（纯 Dart，VM 可单测）：文件名拆解（音轨号 / `艺术家 - 标题` / 父目录作专辑）+ 轻量文件头解析 **ID3v2（v2.3/v2.4，含 UTF-8/UTF-16 与 APIC 封面）**、**FLAC（STREAMINFO 精确时长 + VORBIS_COMMENT + PICTURE 封面）**、**MP4/M4A（mvhd 精确时长 + ilst + covr 封面）**，并探测大内嵌封面所需头部切片大小（上限 4 MB）；
   - `core/cloud/browser_local_files.dart`（仅 `web_main.dart` 导入）：`showDirectoryPicker` 递归选文件夹（不支持的浏览器自动退回 `<input type="file" webkitdirectory multiple>`）与多选音频文件，自动配对同目录同名 `.lrc` 歌词，为音频和封面生成 `ObjectURL`，后台 2 路并发 `<audio preload="metadata">` 异步补齐无头时长格式（MP3/OGG/WAV 等）的真实时长；
   - `core/cloud/cloud_library_store.dart` + `drive_web_core_client.dart`：本地曲目放进 `browser-local-root`（`kind: 'browser_local'`，`syncEnabled: false`），`cover.get` 返回内嵌封面 `blob:` URL，`lyrics()` 优先返回同目录 `.lrc` 再兜底 LRCLIB；本地曲目的收藏、歌单项、历史与进度**不写入同步 `outbox`**，不污染 Google Drive 多端投递箱；退出 Google Drive（`detachCloudLibrary`）只清云端数据、保留本地曲目；清空本地曲目时统一 `URL.revokeObjectURL` 释放内存。
3. **按需云端登录与不连跳保护**：
   - `trackPathResolverProvider` 优先返回本地曲目的 `blob:` URL；遇到 Google Drive 曲目且未登录/令牌过期时，先走已有 Client ID + 记住密钥的一步直弹 GIS 授权，否则经 `YinxiaApp(navigatorKey: ...)` 弹出 `ui/web/cloud_sign_in_dialog.dart`；
   - `playback/player_service.dart` 新增 `PlaybackAuthRequiredException`：用户取消登录或认证未就绪时停在 `PlayerStatus.idle` 并弹提示，**绝不进入 `_reportFailure` 自动跳下一首**（避免对整队云端歌连续弹窗）。
4. **界面入口（仅静态云端模式可见，`webCloudActionsProvider != null`）**：
   - 宽屏顶栏（`ui/shell/top_bar.dart`）与窄屏音乐库标题栏（`ui/app_shell.dart`）嵌入 `ui/web/web_cloud_controls.dart`：「本地音乐」菜单（打开文件夹 / 选择音频文件 / 清空）+「登录云盘 / Google Drive」状态胶囊；
   - 歌曲页空状态（`ui/library/songs_page.dart`）提供「登录 Google Drive」「打开本地文件夹」「选择音频文件」三入口；
   - 网页设置页（`ui/settings/web_settings_page.dart`）拆为「本机音乐（免登录）」与「Google Drive 云端曲库」两张卡；电脑网页服务模式与原生端保持原样。
5. **刻意没做的**：
   - 浏览器安全模型限制页面刷新后 `ObjectURL` 失效，未做 `IndexedDB` 持久化本机 `FileSystemDirectoryHandle`（刷新后本地曲目自动清空，需重新选择）。


### 24.10 浏览器本地音频持久缓存（Cache Storage + LRU，2026-12-15 落地）

静态网页版播放 Google Drive 云端歌曲时，自动将完整音频缓存到浏览器的 **Cache Storage**（`yinxia-drive-audio-v1`），实现再次播放 0 流量秒开、未登录也可直接播放已缓存歌曲：

1. **纯 Dart LRU 索引、设备识别与配额护栏（`app/lib/core/cloud/web_audio_cache_index.dart`）**：
   - 档位：`关闭（0）` / `500 MB` / `1 GB` / `2 GB` / `4 GB` / `8 GB` / `10 GB` / `16 GB`；
   - 按浏览器设备形态（`isMobileWebClient`，结合 `userAgentData.mobile`、`userAgent`、iPadOS 桌面 UA + 多点触控与屏幕短边）区分默认值：**手机 / 平板浏览器默认 2 GB，PC 桌面浏览器默认 10 GB**；同时同步设备名自动区分为「iPhone 网页 / iPad 网页 / Android 网页 / Windows 网页 / macOS 网页 / 桌面网页」；
   - 有效上限 = `min(用户设定上限, 浏览器总可用配额 * 80%)`，超出时按最久未播放（LRU）自动淘汰旧歌，并保护当前刚写入的曲目；
   - 索引持久化到 `localStorage['yinxia.cloud.audioCacheIndex']`，启动时与真实 Cache Storage 键集合对齐（自动剔除已被浏览器清理的条目）。
2. **Service Worker 缓存直出与后台写入（`app/web/drive_audio_sw.js`）**：
   - 拦截 `/drive-audio/<fileId>` 时**先查 Cache Storage，再校验 Google 令牌**：命中缓存直接按请求 `Range` 切片返回 `206 Partial Content`（带 `Content-Range` / `X-Yinxia-Cache: HIT`），未登录或断网也能正常播歌和拖进度；
   - 未命中缓存时照常流式透传 Google Drive 秒播，同时若上游本次覆盖整首文件则直接 `upstream.clone()` 后台落缓存（1 倍流量），局部 Range 则去重后台拉整首；写缓存前严格校验 `blob.size === expectedSize`，绝不写入切歌截断的半截损坏文件；写完通过 `clients.matchAll` 通知主页面更新 LRU 并淘汰超限旧歌。
3. **浏览器缓存管理器与免登录直播（`core/cloud/browser_audio_cache.dart` + `web_main.dart`）**：
   - `trackPathResolverProvider` 对 Google Drive 曲目先查 `audioCache.hasCachedFile(fileId)`，命中直接免登录播放（优先走 SW 206 流，无 SW 时直接读 Blob URL）；未命中再按需登录并顺手缓存；
   - 首次写入时温柔请求 `navigator.storage.persist()` 提升抗系统清理优先级；退出 Google Drive 时一并清空本地音频缓存保护隐私；
   - 网页设置页（`ui/settings/web_settings_page.dart`）新增「音频本地缓存」卡，实时展示已缓存首数、占用空间、浏览器可用配额、档位切换与「清空音频缓存」按钮。
- **2026-12-16 iPhone Safari / Chrome 网页播歌修复**：真机反馈在 iPhone Safari 与 Chrome（均为 WebKit / `AppleCoreMedia`）播 Google Drive FLAC 报 `MEDIA_ERR_SRC_NOT_SUPPORTED (code=4)`，同步修复五处 WebKit 兼容点：
  1. SW 代理路径由 `/drive-audio/<fileId>` 改为 `/drive-audio/<fileId>.<ext>`（如 `.flac` / `.mp3`），满足 iOS `AVPlayer` 对音频容器后缀的嗅探要求；
  2. `drive_audio_sw.js` 将 Google `access_token` 持久化进 `Cache Storage`（`yinxia-sw-meta-v1`），避免 iOS 回收 SW 进程导致全局变量清零回 `401`（退出登录时清除）；
  3. 对小区间 Range（≤ 512 KB，含 Safari 探测 `Range: bytes=0-1`）先实体化为 `ArrayBuffer` 再返回精确 `206 Partial Content`，并在 2 字节探测包阶段不抢跑整首后台缓存；
  4. `<audio>` 补 `crossOrigin = 'anonymous'` 与 `playsinline`，同时跳过重复 `pushToken` / 未命中缓存的异步查盘，保留 iOS 用户手势激活窗口；
  5. `HtmlAudioBackend` 增加 `fallbackUriResolver`：若 SW 代理首播即失败（如 iOS WKWebView 媒体进程绕过 SW），原地无缝降级为本地缓存或 `fetch` `Blob URL` 重试并记住本会话优先走 Blob；最终仍失败时把原生 `error.message` 一并透出到提示里便于真机定位。
- **2026-12-16 高精度重采样、WASAPI 独占直通与调校均衡器预设**：
  - `MediaKitAudioBackend` 启动初始化时默认启用高精度线性相位 sinc 重采样（`audio-resample-filter-size=32`、`audio-resample-phase-shift=10`、`audio-resample-cutoff=0.97`、`audio-resample-linear=yes`、`replaygain=no`），在随包 `libmpv-2.dll` 上实测生效且零额外滤镜依赖；
  - 新增 Windows「WASAPI 独占直通」（`config.playbackAudioExclusive` → `audio-exclusive=yes/no`），允许绕过系统混音器与 48 kHz 强制重采样；
  - 均衡器滑块精度提升至 0.5 dB 步进，并新增三组低削波风险的调校预设：**「通透增强」**（`[+2.5, +1.5, -0.5, +0.5, +1.5, +2.5, +2.0]`，贴近 Windows 媒体播放器 + 系统音频增强的通透饱满听感）、**「Hi-Fi 平衡」**（哈曼参考曲线）与**「现场氛围」**，同步补齐 14 种语言词条。
- **2026-12-16 网页端 Web Audio API 7 段均衡器**：
  - `HtmlAudioBackend`（`playback/html_audio_backend.dart`）接入浏览器原生 Web Audio API：`AudioContext` + `MediaElementAudioSourceNode` + 7 级串联 peaking `BiquadFilterNode`（频点 `kEqBands` 与 `Q=1.0` 对齐 `libmpv`），切预设与开关采用 15 ms `setTargetAtTime` 平滑过渡防爆音；
  - `AudioContext` 保持惰性创建：未开均衡器时不接管 `<audio>` 原生输出；启动恢复已开状态时延迟到 `play()` 用户手势内建图并 `resume()`，兼容 Chrome / Safari 自动播放策略；若浏览器初始化 Web Audio 失败则通过 `equalizerSupported` 降级，不影响正常出声；
  - 从 `playback_settings_card.dart` 抽出共用 `EqualizerControls` 并挂入 `web_settings_page.dart` 的「播放」分区，GitHub Pages 云端版与电脑本地网页访问均可用同一套 11 组预设与 0.5 dB 滑块（配置存 `localStorage`）。
- **2026-12-17 Android Google Drive 切换为桌面 OAuth JSON + 系统浏览器授权（摆脱 GMS 与 SHA-1 限制）**：
  - `AccountRepository.production` 移除 Android 默认的 `GooglePlayAuth()` 绑定，改为和 Windows / iOS 一致走 `GoogleDesktopAuth`（选桌面 OAuth JSON + 系统浏览器 + `127.0.0.1` 回环 PKCE + `refresh_token`），`googleDriveSupportedProvider` 对 Android 恒返回 `true`（无 GMS 国产机与老版本安卓均可用）；
  - `sources_page.dart` 在 Android 上走 `desktopHostProvider.openUrl` 拉起系统浏览器（`MediaBridge.kt` 同时兼容 `openUrl` / `openGoogleAuthorization`），并将 Android 选 JSON 文件时的 MIME 放宽为 `*/*`（同时为 `googleOAuthJsonType` 补齐 `application/json`、`text/plain`、`application/octet-stream`），避免 Android 9 及以下旧系统把 `.json` 置灰无法点选；新增 `AccountRepository.hasDesktopGoogleClient` 使旧 GMS 迁移账号点「重新授权」时可直接选 JSON 升级；
  - 顺带修复 `GoogleAuthBridge.kt` `onActivityResult` 在 `resultCode != RESULT_OK` 时未先解析 `data` 就吞掉 `ApiException`（一律误报为「已取消 Google 授权」）的问题；同步补齐 14 语言词条。
- **2026-12-17 构建期可选内置 Google 桌面 OAuth 客户端（一键授权）与粘贴 JSON 兜底**：
  - `build_secrets.dart` 新增 `builtInGoogleDesktopClient`（读 `YINXIA_GOOGLE_CLIENT_ID` / `YINXIA_GOOGLE_CLIENT_SECRET`，不进仓库）；`AccountRepository` 透出 `builtInGoogleClient`，`android.yml` / `windows.yml` / `ios.yml` 均支持从同名 GitHub Secrets 注入；
  - `sources_page.dart` 点「连接 Google Drive」时若构建期已内置客户端，全端直接一步拉起 Google 登录页（零选文件步骤）；未内置时改为弹出 `_GoogleOAuthClientDialog`，清晰提供「选择 JSON 文件」与「直接粘贴 OAuth JSON 内容」两种方式，补齐 14 语言词条与用例。
- **2026-12-17 网盘投递箱同步死循环/超时修复、首次快照加速与 `sync.log` 诊断落盘**：
  - 修复 `MailboxEngine._publish` 多分段发布循环中未递增 `cur.seq` 导致的死循环（变更数达到 `kSegmentRows` 时会无限重发同一段）；修复 `GoogleDriveProvider._send` / `_json` 未捕获 `TimeoutException` 导致超时直接透传为未归类异常；`storageHttpClient` 设 `idleTimeout = 15s` 避免老版本 Android VPN 复用已失效半开长连接挂死；
  - 优化新设备首次拉取（`last == 0`）：对端存在快照时直接消费最新快照，跳过历史旧分段逐个下载；
  - `MailboxEngine` 新增实时阶段 `progress`（`ValueNotifier<String?>`）并在 `SyncSettingsCard` 绑定展示（切页回来仍可看到当前阶段与转圈状态）；新增 `onLog` 回调并在 `mailboxEngineProvider` 中接入 `diagnostics.dart` 的 `appendSyncLog` 写入 `<dataDir>/logs/sync.log`（自动滚动截断至 128–256 KB），`exportLogs` 放宽 `_logName` 使其一并导出，补齐 14 语言词条与单测。
- **2026-12-17 网盘投递箱并发拉取提速、分段进度与旧设备云端目录清理**：
  - `MailboxEngine` 新增 `kPullConcurrency = 4`：多台对端设备并发预列目录、`device.yxs` / `cursors.yxs` 并发下载、多分段按 `caps.maxConcurrent`（最多 4 路）分批并发下载并严格按段序合并进核心（不破坏单段回滚语义且内存有界），并在多段拉取时细化进度提示为「正在拉取对端数据（{done}/{total} · 第 {segDone}/{segTotal} 段）…」；
  - `MailboxCleanupApi` 新增 `removePeer(peerDeviceId)`，在 `SyncSettingsCard` 的「其他设备」列表每行提供「清理云端同步目录」入口（带确认框），可一键删除不再使用的旧测试设备在同步位置上的目录并在本机隐藏，减轻新设备首次同步的往返负担；同步补齐 14 语言词条与单测。
- **2026-12-17 修复网页端缓存命中后不触发后台压缩导致分段堆积 & 空快照反复下载**：
  - `DriveWebCoreClient._ingestAllPeers` 此前仅在 `plan.initialCursor == 0` 时调用 `_compactOwnMailbox`，导致浏览器命中本地缓存后永远不再压缩零散分段（长期使用会堆积数百个 `seg-*.yxs`，拖慢其他设备同步）。现解除该门控：零游标且全部拉取成功走零额外读取的 `_compactOwnMailbox`，命中缓存时走新增的 `_compactOwnMailboxFromDrive`（并发补齐最新快照及其后的分片，任一文件读/解失败则中止且不删旧文件，全部校验通过后写出单个 `snap-<upTo>.yxs` 再删旧分片与旧快照）；
  - `MailboxEngine._pullPeer` 选用快照时新增 `upTo > 0` 与 `s.upTo > last` 校验，跳过 `snap-000000000000.yxs` 空快照，避免每轮同步重复下载。
- **2026-12-17 远程扫描全链路并发提速、实时进度展示与跨设备 `catalog.yxs` 自动导入免全量重扫**：
  - `StorageProvider.walk` 改为按 `caps.maxConcurrent` 并发列子目录；`GoogleDriveProvider` 并发与限速提升至 `8 并发 / 20 req/s`（保留 429 指数退避重试）；`RemoteScanner` 改为滑动窗口并发池、单曲 head/tail 及多段 range 并发读取、文件夹封面并发下载，新增 `RemoteScanProgress` 回调并在 `sources_page.dart` 实时显示目录与解析进度（补齐 14 语言）；Web 端 `DriveWebCoreClient.scanDriveFolders` 并发同步提至 8；
  - C++ 核心新增 `library.remote.importCatalog`（`repo_tracks::upsertFromCatalog` + `handlers_sources.cpp`），按 `(root_id, path)` 幂等导入 Google Drive 远程目录与曲目元数据（含 `group_key`、`locator`、`size`、`mtime`，不回声进 `change_log`、保留本机已有 `cover_id`）；`MailboxEngine` 同步 Google Drive 位置时自动消费对端 `catalog.yxs` 并按 `(mtime, size, etag)` 去重，随后 `retryPending` 立刻挂回收藏与歌单，新设备连上同步即可秒出全量云端曲库。
- **2026-12-17 Google Drive 远程文件夹选择器支持「Computers / 电脑同步」目录自动发现、全局搜索与快捷方式解析**：
  - `GoogleDriveProvider.list` 新增文件夹快捷方式（`application/vnd.google-apps.shortcut`）解析；新增 `listOtherRootFolders()`（对照 `files/root` 真实 ID 与可见文件夹父链，自动发现不在 `My Drive` 下的 `Computers` 电脑同步顶层目录与共享顶层目录）及 `searchFolders(query)`（跨全盘按名搜索文件夹）；
  - `GoogleAuth._exchange` 校验 Google 细粒度权限页返回的 `scope`，漏勾 `drive.readonly` 时即时报错提示；`_FolderDialog` 新增顶部搜索框、「电脑同步 / 共享文件夹」分区与空状态引导，彻底摆脱手工复制粘贴链接（补齐 14 语言与单测）。
- **2026-12-17 在线歌词匹配增强（无括号版本后缀剥离、回退搜索与网页端 QQ/LRCLIB 搜索补强）**：
  - `lyric_match.dart` 新增 `stripTitleVersionSuffix`（除括号外亦剥离空格/短横分隔的 `MTV版`/`现场版`/`Live`/`粤语版`/`Remastered` 等常见末尾后缀，且避免剥空歌名本体）与 `LyricsQuery.cleanTitle/cleanKeyword`；MV/MTV/Live 类曲目时长容差放宽至 35 秒（普通曲目维持 15 秒）；
  - `QqLyricsSource` 与 `LrclibSource` 首搜无命中时自动用 `cleanTitle`/`cleanKeyword` 二次检索并去重合并；
  - 网页端 `DriveWebCoreClient.lyrics` 新增 LRCLIB `/api/search` 模糊打分兜底，并在配置了 Cloudflare Worker 时优先调用新增的 `GET /lyrics/qq` 代理接口补齐中文词库（`worker/src/index.js` + `worker/test.mjs`）。
- **2026-12-17 网盘投递箱自动同步默认改为「每天一次」且按距上次同步满一周期再触发**：
  - `AppConfig.syncAutoSyncMinutes` 在 `SyncMode.mailbox` 下缺省由 `5` 调整为 `1440`（每天一次）；`SyncSettingsCard` 下拉档位新增 `1440`（`每天一次`）与小时文案格式化（`每 {hours} 小时`），补齐 14 语言；
  - `SyncScheduler.start` 支持传入 `lastSyncAtMs`：距上次同步未满一个周期时跳过启动立即同步，改为在剩余时间到期时触发；`app_shell.dart` 回前台 `onResume` 在投递箱模式下同样按周期节流，超过一天再打开或切回前台时自动同步一轮。
- **2026-12-17 修复多设备同步同一 Google Drive 文件夹时网页端歌曲数量翻倍**：
  - PC 与 Android 等设备各自添加或导入同一个 Google Drive 目录后会生成不同的本地 `rootId` 并分别发布 `devices/<id>/catalog.yxs`；此前 `CloudLibraryStore.loadCatalog` 仅按 `rootId` 建索引，导致两台设备的清单叠加使曲库翻倍。现改为按 Google Drive 文件夹 `locator` / `path` 归并主 `rootId`，并叠加 `fileId`（`_byDriveFileId`）二次去重且复用已有 `trackId` 保持收藏/歌单引用稳定；`localStorage` 缓存重放也一并自动去重。
- **2026-12-18 手机播放页网易云风格沉浸式视觉升级、居中对齐与切歌防 UUID 闪现**：
  - `theme.dart` 新增 `YxPlayerAtmosphere` 令牌与 `YxVinyl` 光环/白色唱臂令牌；`VinylDeck` 将黑胶本体与外圈光环改为绝对水平居中（消除此前 `left: 3.2%` 导致的整体偏左）、唱臂移至顶部正中并改用带柔和投影的珍珠白唱臂，封面直径比提升至 `0.62`；
  - `PlayerPage` 窄屏（`<720px`）改为沉浸式深酒红渐变背景 + 透明顶栏 + 左对齐曲名与红心收藏行 + 2.5px 纤细进度条与居中音质徽章 + 5 键严格水平居中对称的主控栏（模式 · 上一首 · 圆环播放/暂停 · 下一首 · 队列）+ 底排轻量化工具栏（歌词/下载/编辑歌词）；
  - 修复点击「下一首」时因 `nowPlayingProvider` 异步查库 1–2 帧导致 `track == null`、标题短暂闪现原始曲目 UUID 的缺陷：在 `_PlayerPageState` 缓存 `_lastTrack` 过渡并改由 `_DiscLabel` 内部 `AnimatedSwitcher` 淡入淡出封面（不再重建 `VinylDeck`）。
- **2026-12-18 播放进度条与音量条精细视觉升级（`YxProgressSlider`）**：
  - 新增 `app/lib/ui/playback/progress_slider.dart`（`YxProgressSlider` / `YxPillSliderTrackShape` / `YxGlowThumbShape` / `formatTrackTime`），取代 Material 默认粗糙的 `Slider`（去除左右 24px 多余留白与「已播比未播高 2px」台阶），内部仍包裹 `IsolatedSemantics` 保持 Windows 无障碍树与现有测试兼容；
  - 移动沉浸式播放页（`YxProgressStyle.atmosphere`）：与下方时间戳严格像素级左右齐平，静息为 2.5px 柔白渐变胶囊轨 + 4.5px 纯白小圆点，拖动时平滑加粗至 4.5px 并带轨道柔光、手柄放大泛光、上方浮现单行磨砂时间气泡且左侧时间同步 60fps 实时预览，松手后再向播放器提交一次 `seek`（避免云端流媒体拖动抖动）；
  - 桌面播放栏与宽屏播放页（`YxProgressStyle.brand`）：等高品牌红渐变胶囊轨，底栏静息隐藏手柄、悬停/拖动平滑浮现白芯红环柔光手柄；音量条同步改用同款等高胶囊轨与白芯红环手柄，手机迷你播放栏顶部进度条加圆角末梢与柔和底轨。
  - 新增 `app/test/ui/progress_slider_test.dart` 覆盖齐平几何、实时预览气泡、松手单次提交与禁用态。
- **2026-12-18 修复对端过时 `catalog.yxs` 复活已删歌曲 & 同步最新清单删除**：
  - `mailbox_catalog.dart`：`encodeDriveCatalog` 在每个根对象里携带真实扫描时间 `lastScanAt`（取自 `root.lastScanAt`，未扫过时回退 `updatedAtMs`），顶层 `updatedAt` 取各根最大 `lastScanAt`，避免未重扫的旧设备用当前墙钟冒充最新清单；`CloudLibraryStore.loadCatalog` 同步改为按根优先比较 `lastScanAt`。
  - C++ 核心 `handleRemoteImportCatalog`（`core/src/ffi/handlers_sources.cpp`）与 `repo_tracks::{upsertFromCatalog,softDeleteMissing}`：对端根的扫描时间 `< existing.lastScanAt`（或本机已扫过而对端无时间戳）时整根跳过、绝不复活已删曲目；严格更新（`>`）时除导入新歌外，调用 `softDeleteMissing(..., writeChangelog=false)` 同步移除已删曲目（无回声）；同时间戳（`==`）禁止复活墓碑（`allowRevive=false`）。
  - 补齐 `core/tests/test_ffi_accounts.cpp` 与 `app/test/features/sync/mailbox_catalog_test.dart` 回归用例。
- **2026-12-18 播放队列自动清理已删曲目（PC / Android / iOS / Web 全端）**：
  - `PlaybackQueue` 新增 `retainWhere` / `removeCurrent`，`PlayerService` 新增 `pruneMissingTracks`；`playerServiceProvider` 在恢复上次会话后及每次收到 `library.changed`（扫描/同步删歌）时自动批量剔除队列里已删除的曲目 ID 并立刻写回持久化（曲库尚未加载为空时保护不误清）；
  - `_openUriResolved` 遇到 `uri == null` 且 `_resolveTitle(id) == null`（曲目已彻底从曲库移除）时就地从队列摘除、写回持久化并静默跳到下一首，不再弹出带内部 UUID 的「无法播放」报错。
- **2026-12-18 LRCLIB 港台/华语歌跨语种歌手别名与回退搜索**：
  - `lyric_match.dart` 内置高频华语/港台/日系歌手中英简繁别名组（如 `王菲 ↔ Faye Wong`、`周杰伦 ↔ Jay Chou`、`陈奕迅 ↔ Eason Chan` 等），拆分括号内别名并兼容「姓, 名」倒装，导出 `artistSearchAliases` 与 `needsCrossLanguageArtistFallback`；
  - `DriveWebCoreClient._fetchLrclibLyrics` 与 `LrclibSource.candidates` 在中文/非 ASCII 歌手首搜无果时自动回退「仅主干歌名 + 英文别名」搜索，并经标题 + 歌手别名 + 时长三重打分严格排除同名翻唱（如《笑忘书》命中王菲 269.88s、淘汰张敬轩 273.3s）。
- **2026-12-18 全端中文拼音搜索（全拼 / 首字母简拼 / 混拼前缀 / 繁体 / 多音字 / 跨字段多词）**：
  - 从 CC0 权威码表 `mozillazg/pinyin-data v0.16.2` 同源生成零依赖紧凑静态表：`core/src/util/pinyin_table.h` + `pinyin.{h,cpp}`（覆盖 `U+4E00..U+9FA5` 全部 20,892 个简繁汉字与 6,502 条多音字及 `v↔u` 兼容）和纯 Dart `app/lib/core/pinyin_table.dart` + `pinyin.dart`（Base64 紧凑编码，兼容 WASM）；
  - C++ 核心在 `Database::open` 注册确定性 SQLite 函数 `yx_match(query, field1, ...)`，接入 `repo_tracks::queryPage`（歌名/歌手/专辑）、`repo_library::queryAlbums`（专辑/专辑艺术家）与 `repo_library::queryArtists`（艺术家）；Web 云端模式 `CloudLibraryStore` 同步接入同一套算法，支持如 `xws`、`xiaowangshu`、`wf xws`、`zjl qt`、`lvse/luse`、`feyt` 等查询，补齐 `core/tests/test_pinyin.cpp` 与 `app/test/core/pinyin_test.dart`。
- **2026-12-18 全端定时关闭面板与 PC/Web 默认 2 小时无操作自动暂停**：
  - 纯 Dart 控制器 `app/lib/playback/sleep_timer.dart`（`SleepTimerController` / `sleepTimerProvider`）管理两套协同保护，并通过 `PlayerService` 新增的 `setSleepFadeFactor`、`pauseByTimer`、`stopAfterCurrentTrack` 与 `userInteractionTick` 联动（PC / Android / iOS / Web 共用）：
    1. **定时关闭**：支持 `10 / 20 / 30 / 45 / 60 / 90` 分钟快捷档与 `1–480` 分钟自定义、最后 10 秒平滑渐弱淡出并自动恢复音量倍率、**智能防打断**（剩余 `≤ 5` 分钟内检测到主动切歌/拖进度/调音量等操作自动顺延 `+10` 分钟，60 秒冷却防连按叠加）、**播完整首歌再停止播放**（到点后放行当前曲自然播完即停，单曲循环也不重播且关闭交叉淡化预载）；
    2. **无操作自动暂停**（防 PC/网页摘下耳机忘关）：`AppConfig.playbackIdlePauseMinutes` 在 PC 桌面与 Web 默认 `120` 分钟（2 小时），Android / iOS 默认 `0`（关闭），支持 `0 / 30 / 60 / 120 / 180 / 240` 分钟切换；仅在播放中计时，任何手动播放操作立即清零重置，到期同样平滑淡出 10 秒后暂停并弹 SnackBar 提醒。
  - UI 新增网易云风格卡片面板 `app/lib/ui/playback/sleep_timer_sheet.dart`（宽屏弹窗、窄屏底部抽屉）与 `SleepTimerButton`（桌面播放栏右侧、宽屏/窄屏播放页底部工具栏均可直达，激活后高亮显示实时倒计时），原生与网页设置页播放卡均同步提供「无操作自动暂停」开关，补齐 `app/test/playback/sleep_timer_test.dart`。
- **2026-12-18 云端省流副本（方案 1）与单连接边播边缓存复用（方案 2）**：
  - **配置与纯规则**：`AppConfig` 新增 `playback.streamQuality`（`StreamQualityMode`：`auto` / `saver` / `original`，默认 `auto`）；新增纯 Dart [stream_variant.dart](file:///G:/EvolMusic/app/lib/features/sources/stream_variant.dart) 定义 Google Drive `appDataFolder/yinxia-stream/v1/<sourceDriveFileId>.m4a` 目录约定、无损/高码率筛选（`needsStreamVariant`）、音质决策（`shouldUseStreamVariant`）与单账号 10 分钟 TTL 内存索引（`StreamVariantCatalog`）；
  - **单连接边播边缓存（方案 2）**：改造 [media_proxy.dart](file:///G:/EvolMusic/app/lib/features/sources/media_proxy.dart)、[offline_cache.dart](file:///G:/EvolMusic/app/lib/features/sources/offline_cache.dart) 与 [track_resolver.dart](file:///G:/EvolMusic/app/lib/features/sources/track_resolver.dart)，移除此前「拉流同时另起后台 `cache.download`」导致的双倍流量，改为同一条完整顺序流通过 `MediaStreamTee` 边播边落盘（`.stream.part` 原子更名并登记 SQLite 缓存，中途断开自动清理）；
  - **PC 端增量生成与 Google Drive 大文件续传（方案 1）**：[gdrive_provider.dart](file:///G:/EvolMusic/app/lib/features/sources/gdrive_provider.dart) 对超过 4 MB 的上传自动切换 Drive v3 `uploadType=resumable`（突破 `multipart` 5 MB 上限）并将上传超时放宽至 120s；新增 [stream_variant_builder_io.dart](file:///G:/EvolMusic/app/lib/features/sources/stream_variant_builder_io.dart) 调用核心 `TranscodeRepository`（AAC 192k `.m4a`）增量生成并上传省流副本（本机有原文件或无损缓存时零下载直转），在 [settings_page.dart](file:///G:/EvolMusic/app/lib/ui/settings/settings_page.dart) 提供进度展示、取消与一键清理；
  - **全端音质切换**：原生端（[playback_settings_card.dart](file:///G:/EvolMusic/app/lib/ui/settings/playback_settings_card.dart)、`TrackResolver`、`OfflineCache`）与静态网页端（[drive_web_core_client.dart](file:///G:/EvolMusic/app/lib/core/cloud/drive_web_core_client.dart)、[web_main.dart](file:///G:/EvolMusic/app/lib/web_main.dart)、[web_settings_page.dart](file:///G:/EvolMusic/app/lib/ui/settings/web_settings_page.dart)）均支持按 `auto`（Wi-Fi/桌面原无损，移动流量/手机网页自动走省流 `.m4a`）/ `saver` / `original` 切换，未生成省流副本时静默回退原文件；
  - 新增 [stream_variant_test.dart](file:///G:/EvolMusic/app/test/features/sources/stream_variant_test.dart) 覆盖纯规则、方案 2 单连接边播边缓存、方案 1 增量生成/网络自动切换/清理全流程。
  - **失效副本自动清理与扫描后自动同步**：`StreamVariantStats` 增加 `orphanCount` / `orphanBytes` 统计，`StreamVariantCatalog.pruneOrphans`（带空库安全保护防误删）清理原曲已从 Google Drive 删除的孤立 `.m4a`；`buildForAccount(pruneOrphans: true)` 增量生成时自动顺手清理，设置页亦提供一键「清理失效副本」按钮与可选开关 `cache.autoBuildStreamVariants`（默认关；PC 端打开后，启动或手动扫描 Google Drive 结束经 [stream_variant_auto.dart](file:///G:/EvolMusic/app/lib/features/sources/stream_variant_auto.dart) 在后台自动增量转码并清理失效副本）。
  - **PC 随包 + 在线下载 FFmpeg，手机端零增重原生系统转码**：
    - PC 打包新增 [prepare-ffmpeg.ps1](file:///G:/EvolMusic/tools/prepare-ffmpeg.ps1)（拉取固定版本官方静态 FFmpeg 9.1 并校验 SHA-256），接入 [build-windows.ps1](file:///G:/EvolMusic/tools/build-windows.ps1) 与 [.github/workflows/windows.yml](file:///G:/EvolMusic/.github/workflows/windows.yml) 随安装包直接附带 `ffmpeg.exe` + `ffprobe.exe`；同时在 [ffmpeg_downloader_io.dart](file:///G:/EvolMusic/app/lib/features/transcode/ffmpeg_downloader_io.dart) 与设置页提供按需「一键在线下载 FFmpeg」兜底（走代理、校验哈希、优先存便携目录 `tools/ffmpeg/` 不占 C 盘、自动写入配置无需重启）；
    - 手机端零增重原生转码：Android 新增 [AudioTranscoder.kt](file:///G:/EvolMusic/app/android/app/src/main/kotlin/com/yinxia/yinxia/AudioTranscoder.kt)（`MediaExtractor` + `MediaCodec` + `MediaMuxer`），iOS 在 [StorageBridge.swift](file:///G:/EvolMusic/app/ios/Runner/StorageBridge.swift) 新增 `AVFoundation`（`AVAssetReader` + `AVAssetWriter`），经共用通道 `yinxia/storage` 的 `transcodeToAac` 转成 192k AAC `.m4a`（96/192 kHz Hi-Res 自动降采样至 48/44.1 kHz）；手机设置页开放一键增量生成/清理并默认开启「仅 Wi-Fi」保护。
- **2026-12-17 曲目列表滚动位置持久化（刷新网页/重启回到上次浏览位置）**：
  - `AppConfig` 新增 `scrollOffsetFor` / `setScrollOffset`（存入 `ui.scrollOffsets`，LRU 最多保留 24 个键），自动随网页 `localStorage` 与原生 `config.json` 持久化；
  - 新增共用 [persistent_scroll.dart](file:///G:/EvolMusic/app/lib/ui/common/persistent_scroll.dart)（`ScrollPositionKeeper` + `PersistentScrollView`），接入歌曲页、我喜欢的、歌单详情页与最近播放页：滚动停止/点击播放立刻落盘、重载后自动跳回上次位置（歌曲页若目标在 200 首之后会自动 `loadMore` 补页到位）；无滚动记录时自动定位到上次播放曲目附近；用户主动滚动立即取消待恢复任务，切换排序时自动回顶。
- **2026-12-17 网页端 Cloudflare Worker 续期稳定性增强（防刷新超时锁死与同步/扫描跳过续期）**：
  - `cloud_mode.dart` 新增 `isWorkerProbeCacheValid`（成功常驻缓存、失败仅冷却 60 秒而非整页锁死）与 `computeProactiveRefreshDelayMs`（到期前 5 分钟预续期）；
  - `BrowserGoogleAuth` 将 `/health` 探活超时放宽至 4.5 秒、`/oauth/refresh` 放宽至 10 秒，新增后台定时预续期与 `visibilitychange` 切回标签页自动检查/重推令牌至 Service Worker；
  - 修复 `web_main.dart` 中「立即同步」与「扫描新歌」在 token 过期时传 `interactive: true` 导致跳过 Worker 静默续期的缺陷，改为优先 `tryRestoreSession(forceProbe: true)` 无感续期。
- **2026-12-16 Cloudflare Worker 快速探活与受限网络自动降级 GIS**：
  - `cloud_mode.dart` 新增 `buildWorkerHealthUri` 与 `isWorkerHealthResponseOk`；`BrowserGoogleAuth` 新增 `probeWorkerReachable()`（`GET /health`，2.2 秒 `AbortController` 超时，本会话缓存结果）与 `canUseWorker`；
  - `_startCloudMode` 启动时若配了 Worker 即在后台预探活，同时 `_refreshViaWorker` 缩短至 5 秒超时并在网络异常时标记本会话降级；
  - 在公司等拦截 `*.workers.dev` 的网络下，点击「登录 Google Drive」或按需点播未缓存曲目时 `onSignInWithWorker` 返回 `false`，弹窗与点播逻辑 0 延迟自动回退到纯前端 GIS（且不抹掉本地保存的 Worker 地址，切回手机/家里网络后继续自动续期）。
- **2026-12-16 登录失效时队列静默只播已缓存/可播曲目（方案 A）**：
  - `PlayerService` 新增可选 `resolvePathInteractive(id, {required interactive})` 与 `playQueue(..., skipUnavailable: bool)`；`trackPathResolverProvider` 扩展为 `(trackId, {bool interactive = true})`；
  - 连播自动切歌、点「下一首 / 上一首」、点击「播放全部」（`PlayAllButton` 传入 `skipUnavailable: true`）、启动恢复与交叉淡化预载均以 `interactive: false` 解析：登录失效/未登录时不弹登录框，静默沿队列跳过未缓存云端曲目，直接播放下一首已缓存或本机音频；整队都无歌可播时按队列长度封顶防循环模式死循环，停在 `idle` 并仅弹出一次总提示；
  - 用户主动点播某首未缓存云端单曲时仍走 `interactive: true` 按需弹出登录窗；原生端 `TrackResolver` 遇到 `state == 'reauth'` 的未缓存远程曲目同步抛出 `PlaybackAuthRequiredException`，全端行为一致。


### 24.11 Web 端直扫 Google Drive 音乐文件夹（2026-12-16 落地）

消除此前「往 Google Drive 上传新歌后必须先开 PC 版扫描并同步一次，Web 端才能看到新歌」的中转依赖：

1. **Drive 增量遍历与头部范围读取（`drive_web_api.dart` + `drive_web_core_client.dart`）**：
   - `DriveWebApi` 新增 `listDriveDir(folderId)` 与 `downloadFileRange(fileId, start, end)`；
   - `DriveWebCoreClient.scanDriveFolders()` 广度优先（6 路并发）遍历已关联的 `kind == 'gdrive'` 音乐目录，路径编码与重名消歧对齐原生 `GDriveProvider._segment`，时间按秒对齐原生 `RemoteScanner`（`mtime ~/ 1000`），按 `(path, fileId, size, mtimeSec)` 与现有曲库增量比对——**未变更曲目零下载**，仅对新增或变动的音频（4 路并发）用 `Range` 拉取前 256 KB 文件头，经 `parseLocalAudioMeta` 提取 ID3v2 / FLAC / MP4 标签与时长（或文件名拆解兜底），同时清理已在 Drive 删除的旧曲目。
2. **自动回推 `catalog.yxs` 与防删歌复活（`cloud_library_store.dart`）**：
   - 发现增删改时，Web 端用 `encodeDriveCatalog` + `sealMetaYxs` 将最新完整清单加密发布到自己的 `devices/<webDeviceId>/catalog.yxs` 并刷新本地快照缓存，其他网页端无需开电脑也能直接共享；
   - `CloudLibraryStore.loadCatalog` 按每个 `rootId` 记录最新 `catalogUpdatedAt`，收到更新时间戳的完整清单时同步剔除旧快照中已删曲目，防止其他设备的旧清单将已删歌曲复活。
3. **入口（`web_cloud_controls.dart` + `web_settings_page.dart` + `web_main.dart`）**：
   - 顶栏 Google Drive 菜单与设置页卡片新增「扫描 Drive 新歌」；点「立即同步曲库」时同步完投递箱也会顺手做一次快速增量扫描。


### 24.12 手机适配下载页 `download.html`（2026-12-16 落地）

GitHub 原生 `/releases` 页面在手机浏览器上排版拥挤、长文件名难以点击，在静态网页目录新增独立的响应式下载页 `app/web/download.html`（部署到 `https://<owner>.github.io/yinxia/download.html`）：

- **双源加载防限流**：`.github/workflows/pages.yml` 新增 `release` 触发并在构建时用 `GITHUB_TOKEN` 生成精简静态快照 `releases.json`（与 `download.html` 同目录）；页面先秒开本地 `releases.json`（绕开匿名 IP 60 次/小时的 GitHub API 限流），同时后台拉取实时 API 无感刷新最新下载数与版本。
- **设备识别与分组卡片**：自动识别 Android / iPhone·iPad / Windows / Linux，将最适合当前设备的安装包（如 Android `arm64-v8a` APK、iOS 未签名 IPA、Windows `.exe`）置顶为大按钮推荐卡，并附带简明安装提示与「直接打开网页播放器」入口；支持浅/深色系统主题与历史版本切换。


## 25. 全端多语言支持（PC / Android / iOS / Web，2026-12-16 落地）

全端共用一套纯 Dart / Flutter 多语言框架，支持 **跟随系统 + 14 种主流语言** 实时无重启切换：
`简体中文 (zh-Hans)`、`繁體中文 (zh-Hant)`、`English (en)`、`日本語 (ja)`、`한국어 (ko)`、`Español (es)`、`Français (fr)`、`Deutsch (de)`、`Português (pt)`、`Русский (ru)`、`Italiano (it)`、`Tiếng Việt (vi)`、`ภาษาไทย (th)`、`Bahasa Indonesia (id)`。

1. **配置持久化与测试兼容（`config/app_config.dart` + `config/providers.dart`）**：
   - `AppConfig.locale`（`AppLocaleMode`）以稳定码值落盘进 `config.json`（原生端）或 `localStorage`（网页端），兼容解析带地区后缀的常见别名（如 `zh_CN`/`zh_TW`/`pt-BR`/`in-ID`）；
   - 真实新用户默认 `system`（未内建的系统语言自动回落 English）；`AppConfig.forTesting()` 与未覆盖的 `localeModeProvider` 默认锁定 `zhHans`，避免 CI 英文环境破坏既有中文断言用例。
2. **多语言引擎与 13 套目标词典（`lib/l10n/`）**：
   - `yx_l10n.dart` 提供同步 `LocalizationsDelegate<YxL10n>`、`BuildContext.tr(zh, [params])`（原地热刷新且不丢滚动/播放状态）以及非 Widget 层用的 `yxTr(...)`（托盘、错误提示、服务回调等）；
   - `MaterialApp`（`ui/app.dart` 与 `web_main.dart` 的 `_gateway`）统一注册 `YxL10n.delegate` 与 `...GlobalMaterialLocalizations.delegates`（同时覆盖全部 14 语的 Material / Widgets / Cupertino 系统组件本地化）；
   - 13 份纯 Dart 静态词典（`strings_*.dart`）完整覆盖全仓全部 **1,256 条**文案模板，无代码生成依赖、100% 兼容 `flutter build web --wasm` 且不增加 `web_compat_test.dart` 基线。
3. **切换入口**：
   - **设置 → 外观**（`ui/settings/settings_page.dart` 与 `ui/settings/web_settings_page.dart`）内置语言下拉选择器，覆盖 Windows / Android / iOS / Web 全部形态；
   - **宽屏顶栏**（`ui/shell/top_bar.dart`）在主题图标旁新增快捷地球图标菜单（`_LanguageMenu`，已包 `ExcludeFromCaption`）；
   - 具体语言选项始终用母语显示，避免误切后找不到切换入口；
   - 手机适配下载页 `app/web/download.html` 同步支持全部 14 语自动识别与顶栏下拉切换（持久化至 `localStorage['yinxia.download.lang']`）。
4. **自动化守门（`test/l10n/l10n_test.dart`）**：
   - 静态扫描 `lib/` 下全部 `.tr(...)` / `yxTr(...)` 调用，断言 0 动态键、13 套词典 100% 键覆盖且所有 `{placeholder}` 占位符与中文模板一一匹配；
   - Widget 用例验证在设置页实时切换多种语言并写回 `AppConfig`。
