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
3. 支持 MP3 / FLAC / WAV / M4A / AAC / OGG / Opus / WMA / APE / AIFF。
4. 在线发现与下载：断点续传、失败重试、许可信息展示、下载即入库。
5. PC 端提供 `yinxia-convert` 转码（FLAC / MP3 / AAC），App 内一键调用。
6. 单机离线可用；数据模型为 NAS 中心同步（P1）预留。

**非目标**

- 任何流媒体平台抓取、加密容器解析、DRM 绕过（`.mflac` / `.mgg` / `.qmc*` 一律跳过）。
- 在线曲库版权内容的分发、二次上传、公开分享。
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
| 转码 | `yinxia-convert` 独立进程 | 与核心共享转码实现库，NDJSON 回传进度 |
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
  yinxia-convert  ← 本地转码（NDJSON 进度）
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
   Dart 侧必须用 NativeCallable.listener，不能直接操作 UI。 */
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
- `ffigen` 由该头文件生成 `lib/core/ffi/bindings.dart`，手写一层 `CoreClient` 提供类型安全的 Dart API。

### 4.2 方法表

参数与返回值均为 JSON 对象；下表只列关键字段。

| 方法 | 参数 | 返回 | 阶段 |
|---|---|---|---|
| `app.info` | — | `{name,version,abi,dataDir,os}` | M1 |
| `library.addRoot` | `{path}` | `{rootId}` | M2 |
| `library.removeRoot` | `{rootId, deleteTracks:bool}` | `{ok}` | M2 |
| `library.roots` | — | `{items:[{id,path,enabled,count}]}` | M2 |
| `library.scan.start` | `{rootIds?:[]}` | `{scanId}` | M2 |
| `library.scan.cancel` | `{scanId}` | `{ok}` | M2 |
| `library.scan.status` | — | `{running,total,scanned,currentFile}` | M2 |
| `library.stats` | — | `{tracks,albums,artists,durationMs,sizeBytes}` | M2 |
| `library.tracks.query` | `{filter?,sort?,offset,limit}` | `{total,items:[Track]}` | M2 |
| `library.tracks.get` | `{id}` | `{track}` | M2 |
| `library.albums.query` | `{filter?,offset,limit}` | `{total,items:[Album]}` | M2 |
| `library.artists.query` | `{filter?,offset,limit}` | `{total,items:[Artist]}` | M2 |
| `library.folders.query` | `{rootId}` | `{tree}` | M2 |
| `cover.get` | `{trackId,px:160\|320\|0}` | `{path}` | M2 |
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
| `history.record` | `{trackId,playedAt,positionMs}` | `{ok}` | M3 |
| `history.list` | `{offset,limit}` | `{items:[TrackRef]}` | M3 |
| `playstate.get` | `{trackId}` | `{positionMs,updatedAt}` | M3 |
| `playstate.set` | `{trackId,positionMs}` | `{ok}` | M3 |
| `download.enqueue` | `{sourceId,remoteId,url,format,quality,meta}` | `{id}` | M5 |
| `download.pause` / `resume` / `cancel` / `remove` | `{id}` | `{ok}` | M5 |
| `download.list` | — | `{items:[Download]}` | M5 |
| `transcode.start` | `{inputs:[],format,quality,preset,outDir}` | `{jobId}` | M6 |
| `transcode.cancel` | `{jobId}` | `{ok}` | M6 |
| `transcode.list` | — | `{items:[TranscodeJob]}` | M6 |
| `sync.status` | — | `{enabled,server,cursor,lastPullAt}` | P1 |
| `sync.pull` / `sync.push` | `{cursor?,changes?}` | `{changes,cursor}` | P1 |
| `sync.pair` | `{code,server,deviceName}` | `{token,fingerprint}` | P1 |

### 4.3 事件

回调参数是一条 JSON（不保证换行，Dart 侧按完整字符串解析）：

```json
{"type":"scan.progress","scanId":"...","scanned":1200,"total":5000,"file":"Artist/Album/01.flac"}
{"type":"scan.done","scanId":"...","added":12,"updated":3,"removed":1,"skipped":0,"elapsedMs":8421}
{"type":"library.changed","scope":"tracks"}
{"type":"download.progress","id":"...","bytes":1048576,"total":9437184,"bps":524288}
{"type":"download.done","id":"...","trackId":"...","path":"..."}
{"type":"download.error","id":"...","code":"network","message":"..."}
{"type":"transcode.progress","jobId":"...","done":3,"total":10,"file":"01.flac"}
{"type":"transcode.done","jobId":"...","summary":{"done":9,"skipped":1,"failed":0}}
{"type":"sync.status","state":"idle|catching-up|offline","cursor":42}
```

事件发送规则：

- 同类进度事件 **节流到 250ms 一次**，避免高频 JSON 解析拖慢 Dart 侧。
- `scan.done` / `download.done` / `transcode.done` 必发且只发一次。
- 事件顺序仅在单任务内保证；跨任务不保证。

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

Dart 侧统一映射为 `CoreException(code, message)`；UI 只处理 `no_space` / `network` / `unsupported` 三类可见提示，其余上报日志。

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
  download ×3       ← 默认并发 3，可配置
  transcode ×1      ← 进程监管，实际并行由 CLI `-j` 控制
  sync ×1           ← P1
```

规则：

- `CoreClient` 内所有调用串行化；需要并发的（如查询 + 扫描）由核心内部线程池处理，FFI 调用本身很快返回。
- 大结果集（≥500 条）由核心分页写入临时文件，返回文件路径，Dart 侧 `File.readAsString` 后解析——避免单次 JSON 过大。默认页大小 200，通常不触发。
- 关闭顺序：`scan.cancel` → 等待任务 → `download.pause all` → `yx_shutdown`。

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

**跨端身份**：`tracks.id` 是本机 UUID，换设备后不同。同步用户数据（收藏 / 歌单）时按以下优先级匹配曲目：

1. `content_id`（文件 SHA-256）——最可靠，惰性计算；
2. 指纹 `album_artist + album + title + round(duration)`（时长容差 ±2s）；
3. 都不匹配 → 显示为「不可用条目」，保留位置，用户可手动重新关联。

下载的在线曲目天然带 `source_id + remote_id`，跨端匹配最稳定。

### 5.2 SQLite Schema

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

- 扩展名白名单：`.mp3 .flac .wav .m4a .aac .ogg .opus .wma .ape .aiff .aif .wv .tta`。
- 加密容器：`.mflac .mgg .qmc* .ncm` 命中即计入 `skipped_encrypted`，扫描结束提示一次，不读取文件内容。
- 标题兜底顺序：`TITLE` → 文件名（去扩展名、去前导 `01.` / `01 -`）→ 相对路径。
- 无标签文件：入库但标 `needs_meta`（`meta` 表记 root 级计数，不阻塞 UI）。
- 删除：文件不存在 → `deleted_at` 打墓碑 + 清理封面引用；`library.removeRoot(deleteTracks=true)` 才物理删除。
- 符号链接默认不跟随（防环）；设置项可开。
- 长路径：Windows 超过 260 字符时自动加 `\\?\` 前缀。
- 取消：每个文件检查一次原子标志；取消后已完成部分保留，下次继续。

**性能目标**：1 万首 / 200 GB，SSD 首次 < 90s；二次启动仅 stat，< 3s。

### 6.2 元数据与封面

- TagLib 覆盖 ID3v1/v2、Vorbis Comment、MP4、APE、WAV INFO。
- **乱码修复**：标签字节按 UTF-8 解码失败 → 依次尝试 GB18030 / GBK；再检测「UTF-8 被当 Latin-1」的 mojibake 特征（`Ã¤` 之类连续模式）并回转。结果写库，启动时不重复猜。
- **封面优先级**：内嵌（front cover）→ 同目录 `cover.*` / `folder.*` / `album.*` → 同专辑其他曲目 → 占位图。
- 封面缓存：`covers/orig/<sha1前2>/<sha1>.jpg|png` + 缩略图 `covers/160/…`、`covers/320/…`；同一封面跨曲目按 `cover_id` 去重。
- 封面读取上限：超过 4000×4000 的图解码时缩到 1600 长边再存，避免内存暴涨。
- 显式不做：写回标签（P2）、在线补全元数据（非目标）。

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
- 音量：存储 0..1 线性值，应用到播放器前做 `v²` 感知映射；跨会话保留。
- 后台：`audio_service` 暴露 MediaSession（Android 通知栏、iOS 锁屏、Windows SMTC 为 P2）。
- 错误：解码失败 → SnackBar「无法播放 <标题>（格式不支持），可右键转换为 MP3」→ 自动下一首。
- 无缝播放 / 淡入淡出：P2，media_kit 的 gapless 能力需按平台验证后再承诺。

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
- 展示必须包含：标题、艺术家、时长、封面、**许可协议**、源站链接。
- 试听：直接流式给 media_kit（不落盘）；可选 30s 预览。
- 失败降级：网络错误显示「曲源暂不可用」并保留本地库功能；配额/429 显示「今日额度用尽」。

### 6.5 下载器（核心，libcurl）

- 队列持久化在 `downloads` 表；启动时恢复 `running` → `paused`。
- 每任务写 `<目标目录>/.yinxia-tmp/<id>.part`，完成校验后原子 `rename` 到最终路径。
- 续传：`Range: bytes=<done>-`，服务端不支持 206 时从头下并提示。
- 并发默认 3（设置可调 1–6）；移动端默认「仅 Wi-Fi」。
- 校验：`Content-Length` / 最终文件大小一致；可选 SHA-256（源提供时）。失败标 `failed` 并保留原因。
- 落盘路径：`Music/Yinxia/<Artist>/<Album>/<NN> - <Title>.<ext>`；非法字符替换，重名加 ` (2)`。
- 完成后：TagLib 写入完整标签 + 内嵌封面；写可选 sidecar `<文件名>.license.json`（许可、作者、源链接）；入库并 `added_at`。
- 存储配额：可设上限，超限按「最近最少播放」提示清理，不自动删（个人自用，避免误删）。

### 6.6 转码集成

- 核心的 `transcode` 模块监管子进程 `yinxia-convert --json`，解析 NDJSON 转成事件。
- 查找顺序：`config.transcodePath` → 与可执行文件同目录 → `PATH`。
- UI：歌曲/专辑/文件夹右键「转换格式…」→ 选格式（FLAC/MP3/AAC）、质量、输出目录 → 队列 → 进度 → 完成后「打开输出目录」。
- 与 `transcode.md` 的契约一一对应；退出码 1（部分失败）不算任务失败，汇总展示。
- 中文/空格/长路径由 CLI 负责，App 侧只传原始路径。

### 6.7 同步 L1（P1，v1 预留）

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

### 6.8 服务模式 `yinxiad`（P1）

- 单二进制：HTTP + 静态 Web 资源 + 核心逻辑；`--music <dir> --data <dir> --port 8720`。
- mDNS 广播 `_yinxia._tcp`，TXT 记录版本与库名。
- 资源：DS712+（Atom D2700）转码默认关闭；同步与浏览默认 `-j 1`。
- 兼容：基于较老 glibc 的构建容器（Debian 10）编译，或 musl 全静态；启动时自检 `GLIBC_*` 缺失并给出明确错误。
- 数据卷：`/music` 只读、`/data` 可写；升级换镜像 tag，数据不动。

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

- 底部 4 个 Tab：发现 / 音乐库 / 播放列表 / 我的。
- 播放页独立全屏（封面 + 歌词占位 + 控制），底部常驻 MiniPlayer。
- 列表用 `ListView.builder` + `itemExtent`，保证 60fps。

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

### 7.3 视觉规范

| Token | 值 |
|---|---|
| 背景 / 卡片 / 浮层 | `#121216` / `#1B1B22` / `#232330` |
| 主色 | `#31C27C` |
| 文字主 / 次 | `#EDEDF0` / `#8C8C99` |
| 危险色 | `#E5484D` |
| 圆角 | 卡片 10，按钮 8，封面 8 |
| 行高 | 桌面 40，移动 56（最小触控 48） |
| 字体 | 系统中文字体（Windows: Microsoft YaHei UI；Android: Noto Sans CJK） |
| 动效 | 视图切换 150ms 淡入；封面悬停 120ms；不做长动画 |

- 深色主题为 v1 唯一主题；色彩 token 集中定义，浅色主题 P2 直接换表。
- 当前播放行：歌名主色 + 右侧「声波」动画（3 根柱，低开销）。
- 图标统一用内置 SVG 资源，不依赖网络字体。
- 无障碍：对比度 ≥ 4.5:1；所有图标按钮带 `tooltip` / `semanticsLabel`。

### 7.4 状态与异常

- 首次启动：空状态插画 + 「添加音乐文件夹」，点击直接选目录（Android 走 SAF）。
- 扫描中：侧边栏底部进度条 + 可取消；不阻塞浏览已入库内容。
- 无网络：发现页显示离线态，本地库不受影响。
- 文件被移动/删除：行置灰 + 图标提示，提供「从库中移除」。
- 加密文件：扫描结束一次性提示数量，不逐条弹窗。
- 崩溃：全局 `FlutterError.onError` + 核心 `catch_unwind`，写日志并提示「导出日志」。

### 7.5 快捷键（桌面）

| 键 | 行为 |
|---|---|
| `Space` | 播放 / 暂停 |
| `← / →` | 后退 / 前进 5 秒 |
| `Ctrl + ← / →` | 上一首 / 下一首 |
| `↑ / ↓` | 音量 ±5% |
| `Ctrl + F` | 聚焦搜索 |
| `Ctrl + O` | 添加音乐文件夹 |
| `Ctrl + T` | 打开转码对话框 |
| `Ctrl + Q` | 退出 |
| `Esc` | 关闭弹层 / 清空搜索 |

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
│  └─ yinxia-YYYYMMDD.log   # 保留 5 个 × 2 MB
└─ crash\

Android:
  /data/data/com.yinxia.app/files/  (库、配置、缓存)
  可选导出：/storage/emulated/0/Music/Yinxia/
```

### 8.2 配置

```json
{
  "version": 1,
  "theme": "dark",
  "volume": 0.65,
  "playMode": "repeatAll",
  "scanOnStart": true,
  "roots": ["D:\\Music"],
  "download": {
    "qualityTier": "losslessFirst",
    "concurrency": 3,
    "wifiOnly": true,
    "dir": "%USERPROFILE%\\Music\\Yinxia",
    "quotaBytes": null
  },
  "transcode": {
    "path": "",
    "format": "mp3",
    "quality": "320k",
    "jobs": 4
  },
  "sources": { "jamendo": { "enabled": true, "clientId": "" } },
  "sync": { "enabled": false, "server": "", "cursor": 0 },
  "lastSession": { "trackId": "", "positionMs": 0 }
}
```

- 写入用「临时文件 + rename」，避免断电损坏。
- 未知字段保留（前向兼容）；缺失字段用默认值补齐后回写。
- 敏感项（同步 token）不写 JSON，放系统钥匙串（Windows Credential Manager / Android Keystore / iOS Keychain）。

---

## 9. 构建与分发

### 9.1 仓库结构

```
G:\EvolMusic\
├─ app\                      # Flutter
│  ├─ lib\
│  │  ├─ main.dart
│  │  ├─ core\ffi\           # ffigen 生成 + CoreClient
│  │  ├─ features\{library,player,discover,downloads,playlists,settings,sync}\
│  │  ├─ playback\           # media_kit 封装、队列、audio_service
│  │  ├─ online\             # MusicSource, JamendoSource
│  │  └─ ui\theme\
│  ├─ test\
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
└─ tools\                    # 构建脚本、图标、打包
```

### 9.2 构建

**核心（本地开发，Windows）**

```bash
cmake -S core -B build/core -G "Visual Studio 17 2022" -A x64 -DCMAKE_BUILD_TYPE=Release
cmake --build build/core --config Release -j
```

产物：`yinxia_core.dll`、`yinxia_core.lib`（静态）、`yinxia-convert.exe`。

**Flutter**

```bash
cd app
flutter pub get
dart run ffigen            # 由 ffi.h 重新生成绑定
flutter build windows --release
```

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

### 9.3 开发约定

- C++20；`clang-format`；核心内用返回码/`Result<T>`，异常只在最外层捕获。
- Dart：`flutter_lints` + `analysis_options.yaml`；模型用 `freezed`；禁止在 `build()` 里做 IO。
- 提交前：`cmake --build` 零警告（`-Wall -Wextra`）、`flutter analyze` 零 issue、相关测试通过。
- 仓库当前不是 git 仓库，开工前先 `git init`，加入 `.gitignore`（`build/`、`.dart_tool/`、`*.db`、`covers/`、`logs/`、`legacy/__pycache__/`）。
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

- **队列/播放模式**：四种模式的 next/previous、随机可回退、首曲 previous 环绕、3 秒规则。
- **Provider**：`LibraryRepository`、`PlayerService`、`JamendoSource`（用录制的 JSON 固定样本）。
- **Widget**：空状态、列表行、播放栏、下载队列；`golden` 仅用于关键页面，避免维护成本。
- **契约**：`CoreClient` 的 JSON 编解码与错误映射；FFI 层用 fake core 实现。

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
3. 桌面托盘 / 全局媒体键 / SMTC 是否 v1（建议托盘 v1，SMTC P2）。
4. 歌词：本地 `.lrc` 解析 + 滚动高亮，建议 M7。
5. 监视文件夹自动更新（`ReadDirectoryChangesW` / inotify / 定时增量），建议 v1.1。
6. 浅色主题（P2）。

---

## 13. 实现者速查（跨会话/换模型接手必读）

本节面向**第一次看到这个仓库、没有看过此前讨论的人或模型**：上面各章节仍是权威来源，这里只是把容易被遗漏的硬约束、默认决策和具体契约集中一遍，减少跨会话实现时的歧义。遇到与前文冲突时以前文为准，并回来改这一节。

### 13.1 待确认项的默认实现（无新指示时按此做，不必等用户回复）

| 来源 | 问题 | 默认做法 |
|---|---|---|
| requirements.md §11.6 | 曲源优先级 | v1 只接 Jamendo；Internet Archive / Musopen / Pixabay 放 v1.1，`MusicSource` 接口按 §6.4 预留 |
| requirements.md §11.8 / design.md §7.3 | NAS 是否独立下载 | v1 不做；下载只发生在客户端，NAS 只共享已下载的库 |
| requirements.md §11.9 | 扩展标签范围 | v1 只索引标题/艺术家/专辑/专辑艺术家/音轨号/碟号/年份/风格；其余标签原样读出随 `track` 对象透传，不建索引、不可搜索 |
| design.md §12 未决 3 | 托盘/媒体键/SMTC | 托盘进 v1（M7）；全局媒体键与 SMTC 推到 v1.1（P2） |
| design.md §12 未决 4 | 歌词 | M7 做本地 `.lrc` 解析 + 滚动高亮；不做在线歌词抓取 |
| design.md §12 未决 5 | 监视文件夹自动更新 | 不做 v1；v1 只在启动时和手动触发时增量扫描 |
| design.md §12 未决 6 | 浅色主题 | 不做 v1；`theme.qss`/色彩 token 已按双主题预留，v1.1 再补浅色值 |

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

**限速与合规**（对应 requirements.md FR-2.5）：客户端节流 ≤1 req/s、并发 ≤2；UA 固定为 `Yinxia/<app-version> (+<项目主页或联系方式>)`；搜索结果缓存 2 分钟、同关键词 24 小时内不重复请求；界面上每条结果必须展示 `license_ccurl` 对应的许可简称（如 "CC BY-NC-ND"）与指向 `shareurl` 的来源链接。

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
- `core/third_party/sqlite/`：SQLite 3.50.4 amalgamation 已 vendor
- `core/tests/test_ffi.cpp`：4 个用例，`ctest` 全绿
- `app/lib/core/ffi/core_client.dart` + `app/lib/features/library/data/library_repository.dart`：按 §15 的骨架，`ffigen` 绑定未生成，用 `UnimplementedError` + TODO 标出
- `core/src/{db,scan,meta,cover,download,transcode,sync}/README.md`：各自指回 §14 的职责说明

**M1 尚未完成的部分**（这是下一个接手者的起点）：

| 待办 | 说明 |
|---|---|
| vendor TagLib | `core/third_party/taglib/`，§16.5；在此之前 `YINXIA_NO_TAGLIB` 宏生效 |
| 安装 libcurl | 或 vendor；在此之前 `YINXIA_NO_CURL` 宏生效 |
| 跑 `ffigen` | 生成 `app/lib/core/ffi/bindings.g.dart`，然后把 §15 的 `CoreClient` 实现填进去 |
| 接 Android `externalNativeBuild` | `app/android/app/build.gradle` 指向 `core/CMakeLists.txt`，§18.5 |
| 升级 Flutter | 当前开发机是 3.10.6（2023 年版本），写 UI 前先 `flutter upgrade`，见 §13.4 的注记 |
| 清空 Flutter 默认模板 | `app/lib/main.dart` 还是计数器 demo，换成空状态页 + `app.info` 调用展示 |

M1 的验收标准不变：App 能启动、显示空状态、`app.info` 调用返回正确的 `{name,version,abi,dataDir,os}`。**核心侧的这条链路已经通了**（`ctest` 可证），缺的是 Dart 侧接上真实绑定。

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
| nlohmann/json | v3.12.0 | `core/CMakeLists.txt` 的 `YINXIA_JSON_TAG` |
| spdlog | v1.17.0 | `core/CMakeLists.txt` 的 `YINXIA_SPDLOG_TAG` |
| Catch2 | v3.16.1 | `core/tests/CMakeLists.txt` 的 `YINXIA_CATCH2_TAG` |
| CMake | 3.29.5（要求 ≥ 3.24） | 根 `CMakeLists.txt` 的 `cmake_minimum_required` |
| 编译器 | MinGW-w64 GCC 15.0.0 | 环境相关，不入仓库 |

仍未锁定（对应模块开工时回填）：Flutter SDK、media_kit、TagLib、libcurl。

> 注意：当前开发机上的 Flutter 是 3.10.6（2023 年的版本，已相当陈旧），`flutter create` 生成的 `app/` 骨架是按这个版本产出的。真正开始写 UI（M2）之前应当先 `flutter upgrade` 到当时的 stable 版本，并重新核对 `app/` 骨架与 `pubspec.yaml`——否则 media_kit / Riverpod 等依赖的较新版本可能装不上。

---

## 14. `core/src` 目录职责与关键函数（C++ 实现骨架）

本节把 §9.1 的目录结构落到每个文件，供直接按文件名建空壳、填函数体。签名为**建议起点**，实现时可以调整参数顺序，但职责边界（哪层碰数据库、哪层碰网络）不应该变。

### 14.1 `ffi/` — FFI 边界

| 文件 | 职责 | 关键函数/类 |
|---|---|---|
| `ffi_api.cpp` | 实现 `ffi.h` 四个导出符号；持有 `yx_ctx`（内部是 `CoreContext*` 的 opaque 包装） | `yx_init` `yx_call` `yx_shutdown` `yx_string_free` `yx_abi_version` |
| `dispatch.h/.cpp` | 方法名字符串 → handler 的查找表；统一 try/catch，把 C++ 异常/`Result` 错误转成错误 JSON | `Json dispatch(CoreContext&, std::string_view method, const Json& args);`　`using Handler = Json(*)(CoreContext&, const Json&);` |
| `context.h/.cpp` | `CoreContext`：持有 db 连接池、线程池、EventBus、路径配置；生命周期等于一个 `yx_ctx` | `struct CoreContext { Database db; ThreadPools pools; EventBus events; Paths paths; };` |
| `event_bus.h/.cpp` | 把内部事件（扫描进度等）序列化成 JSON 并调用 `yx_event_fn`；按 (type, taskId) 做 250ms 节流 | `void emit(std::string_view type, Json payload);` |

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

### 14.3 `scan/`

| 文件 | 职责 |
|---|---|
| `scanner.h/.cpp` | 编排 §6.1 四段流水线，对外暴露 start/cancel/status，内部用原子 flag 做取消 |
| `walker.h/.cpp` | 递归枚举；扩展名白名单与加密后缀名单常量都放这里 |
| `diff.h/.cpp` | 把某 root 下 (path,size,mtime) 读入内存 hash map，与文件系统枚举结果做差集，得出新增/变更/删除三个列表 |
| `parse_pool.h/.cpp` | 线程池包装，把 meta::parseFile 分发给 N 个 worker，结果汇总回单一队列交给 db 写线程 |

### 14.4 `meta/`

| 文件 | 职责 |
|---|---|
| `tag_reader.h/.cpp` | 包一层 TagLib，统一输出内部 RawTags 结构（不关心具体标签格式） |
| `encoding_fix.h/.cpp` | GBK/GB18030 回转 + mojibake 启发式检测 |
| `title_fallback.h/.cpp` | 标题缺失时的兜底规则（§6.1） |
| `track_builder.h/.cpp` | RawTags + stat 信息 → Track 的组装与校验（时长/码率合法性） |

### 14.5 `cover/`

| 文件 | 职责 |
|---|---|
| `cover_extractor.h/.cpp` | 从音频文件取内嵌图；找不到时按优先级找同目录图片 |
| `cover_cache.h/.cpp` | sha1 去重、落盘到分级缓存目录、生成缩略图（stb_image + stb_image_resize2，单头文件库，直接入库） |

### 14.6 `download/`

| 文件 | 职责 |
|---|---|
| `download_manager.h/.cpp` | 队列状态机、并发槽位调度，响应 download.* FFI 调用 |
| `http_client.h/.cpp` | libcurl easy handle 封装，Range 续传、限速 |
| `download_task.h/.cpp` | 单任务生命周期：写临时文件 → 校验 → 原子改名 → 回调 track_builder 入库 |
| `quota.h/.cpp` | 存储配额检查、最近最少播放排序，只产出建议清理列表，不自动删 |

### 14.7 `transcode/`（被 cli/ 与核心共用的实现放这里，cli/ 只做入口与参数解析）

| 文件 | 职责 |
|---|---|
| `encode_flac.h/.cpp` / `encode_mp3.h/.cpp` / `encode_aac.h/.cpp` | 调 ffmpeg（经 process_launcher 起子进程，而非直接链接 libavcodec，降低许可与构建复杂度） |
| `job_runner.h/.cpp` | §6.6 的任务编排：收集输入、判断源已是目标格式则复制、并行度控制、NDJSON 逐行输出 |
| `ndjson_writer.h/.cpp` | 按 transcode.md §3 的字段约定序列化每一行事件 |

### 14.8 `util/`

| 文件 | 职责 |
|---|---|
| `json.h` | nlohmann::json 的别名与常用转换辅助 |
| `log.h/.cpp` | spdlog 初始化、轮转策略（5×2MB，对应 §8.1） |
| `sha256.h/.cpp`、`sha1.h/.cpp` | content_id 与封面去重用 |
| `uuidv7.h/.cpp` | 实体主键生成 |
| `paths.h/.cpp` | 跨平台数据目录解析、Windows 扩展长路径前缀处理（路径超过 260 字符时按 Windows API 要求追加前缀） |
| `result.h` | 模板化的 Result 类型或等价错误传递类型，核心内部用它代替裸异常跨层传播，只在 ffi 边界转 JSON |

### 14.9 `sync/`（P1，v1 阶段只建空壳，不实现网络部分）

| 文件 | 职责 |
|---|---|
| `sync_client.h/.cpp` | §6.7 的 pull/push 逻辑 |
| `pairing.h/.cpp` | 配对码、token、证书指纹校验 |

---

## 15. `CoreClient`（Dart 侧）骨架

`dart run ffigen` 会生成 `lib/core/ffi/bindings.g.dart`（原始 dart:ffi 符号）。`CoreClient` 是手写的一层，业务代码只应该依赖 `CoreClient`，不直接碰生成的绑定。

```dart
// lib/core/ffi/core_client.dart
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'package:ffi/ffi.dart';

import 'bindings.g.dart' as native;

/// 核心返回的统一错误，对应 design.md §4.4 的错误码表。
class CoreException implements Exception {
  final String code;
  final String message;
  CoreException(this.code, this.message);
  @override
  String toString() => 'CoreException(' + code + '): ' + message;
}

/// 单条核心事件（见 design.md §4.3）。
class CoreEvent {
  final String type;
  final Map<String, dynamic> payload;
  CoreEvent(this.type, this.payload);
}

/// 所有业务代码访问核心的唯一入口：内部把对 native yx_call 的访问
/// 串行化，并把事件回调转成一个可被多处订阅的 broadcast Stream。
class CoreClient {
  CoreClient._(this._ctx, this._bindings, this._callable);

  final ffi.Pointer<native.yx_ctx> _ctx;
  final native.YinxiaCoreBindings _bindings;
  final ffi.NativeCallable<native.yx_event_fnFunction> _callable;
  final _eventsController = StreamController<CoreEvent>.broadcast();
  Stream<CoreEvent> get events => _eventsController.stream;

  static Future<CoreClient> init({required String dataDir}) async {
    final lib = _openLibrary();
    final bindings = native.YinxiaCoreBindings(lib);

    // 事件回调必须用 NativeCallable.listener：核心可能从任意线程调用，
    // listener 保证回调被安全 post 回当前 isolate 的事件循环，
    // 不能用普通的 fromFunction（那个要求在调用线程同步执行）。
    late final ffi.NativeCallable<native.yx_event_fnFunction> callable;
    void onEvent(ffi.Pointer<ffi.Char> jsonPtr, ffi.Pointer<ffi.Void> userData) {
      final raw = jsonPtr.cast<Utf8>().toDartString();
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final type = decoded['type'] as String;
      _eventsController.add(CoreEvent(type, decoded));
    }
    callable = ffi.NativeCallable<native.yx_event_fnFunction>.listener(onEvent);

    final pathsJson = jsonEncode({'dataDir': dataDir});
    final pathsPtr = pathsJson.toNativeUtf8();
    final errPtr = calloc<ffi.Pointer<ffi.Char>>();
    try {
      final ctx = bindings.yx_init(
        pathsPtr.cast(),
        callable.nativeFunction,
        ffi.nullptr,
        errPtr,
      );
      if (ctx == ffi.nullptr) {
        final err = errPtr.value == ffi.nullptr
            ? 'unknown init error'
            : errPtr.value.cast<Utf8>().toDartString();
        callable.close();
        throw CoreException('init_failed', err);
      }
      return CoreClient._(ctx, bindings, callable);
    } finally {
      calloc.free(pathsPtr);
      calloc.free(errPtr);
    }
  }

  /// 唯一调用入口；同一时刻只有一个 yx_call 在执行，
  /// 避免 Dart 侧并发调用（核心内部自己做多线程，不需要上层并发）。
  Future<Map<String, dynamic>> call(
    String method,
    Map<String, dynamic> args,
  ) {
    return _serialized(() {
      final methodPtr = method.toNativeUtf8();
      final argsPtr = jsonEncode(args).toNativeUtf8();
      try {
        final resultPtr = _bindings.yx_call(_ctx, methodPtr.cast(), argsPtr.cast());
        if (resultPtr == ffi.nullptr) {
          throw CoreException('oom', 'yx_call returned null');
        }
        try {
          final raw = resultPtr.cast<Utf8>().toDartString();
          final decoded = jsonDecode(raw) as Map<String, dynamic>;
          if (decoded['ok'] == true) {
            return (decoded['data'] as Map<String, dynamic>?) ?? {};
          }
          final error = decoded['error'] as Map<String, dynamic>;
          throw CoreException(error['code'] as String, error['message'] as String);
        } finally {
          _bindings.yx_string_free(resultPtr.cast());
        }
      } finally {
        calloc.free(methodPtr);
        calloc.free(argsPtr);
      }
    });
  }

  // 简单的串行队列：保证同一时间只有一个 call() 在执行 native 调用。
  Future<void> _lock = Future.value();
  Future<T> _serialized<T>(FutureOr<T> Function() body) {
    final previous = _lock;
    final completer = Completer<T>();
    _lock = previous.then((_) async {
      try {
        completer.complete(await body());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<void> dispose() async {
    _bindings.yx_shutdown(_ctx);
    _callable.close();
    await _eventsController.close();
  }

  static ffi.DynamicLibrary _openLibrary() {
    // TODO（M1）：按平台 dlopen 对应库。
    // Windows：加载 yinxia_core.dll
    // Android：加载 libyinxia_core.so（随 APK 自动打包，见 §9.2）
    throw UnimplementedError('implement per-platform library loading in M1');
  }
}
```

**按领域再包一层 Repository**，避免业务代码里散落裸字符串方法名：

```dart
// lib/features/library/data/library_repository.dart
class LibraryRepository {
  LibraryRepository(this._core);
  final CoreClient _core;

  Future<TrackPage> queryTracks({
    TrackFilter? filter,
    TrackSort? sort,
    int offset = 0,
    int limit = 200,
  }) async {
    final res = await _core.call('library.tracks.query', {
      if (filter != null) 'filter': filter.toJson(),
      if (sort != null) 'sort': sort.toJson(),
      'offset': offset,
      'limit': limit,
    });
    return TrackPage.fromJson(res); // freezed / json_serializable 生成的模型
  }

  Stream<ScanProgress> get scanProgress => _core.events
      .where((e) => e.type == 'scan.progress')
      .map((e) => ScanProgress.fromJson(e.payload));
}
```

这是每个 M2+ 功能都要补的套路：**一个 `*Repository` 包一组 FFI 方法 + 订阅相关事件**，`features/*/providers.dart` 里用 Riverpod 把它暴露给 UI。`PlaylistRepository`、`DownloadRepository`、`TranscodeRepository` 都照这个结构直接建。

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

对应 §10 的测试策略：`ctest` 一条命令跑完全部 C++ 单测，以后如果加 CI 可以直接复用这个目标。当前已有 `test_ffi.cpp`，覆盖 M1 验收标准（`yx_init` → `yx_call("app.info")` → `yx_shutdown` 全链路、未知方法的错误信封、非法 `paths_json` 的失败路径）。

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
| `taglib/` | TagLib 源码（非 GPL 传染分支） | 待 vendor | `git submodule add` 或直接 vendor 源码快照 |

两者都不用 FetchContent 在构建时联网拉取，理由一致：**构建环境可能没有网络**（尤其是未来做 CI 或离线打包时），核心的大依赖固定 vendor 进仓库比运行时下载更可靠。`nlohmann_json`、`spdlog`、`Catch2` 相对小且接口稳定，继续用 FetchContent 按 tag 固定版本即可。

> **版本记录文件不要叫 `VERSION`。** `core/third_party/sqlite/` 在 include path 上，而 Windows 文件系统大小写不敏感，一个叫 `VERSION` 的文本文件会被 `#include <version>`（C++20 标准头，`<nlohmann/json.hpp>` 间接包含）抢先命中，导致 `too many decimal points in number` 这种看不出所以然的编译错误。本仓库统一用 `SQLITE_VERSION.txt` 这类带后缀的名字。

### 16.6 可选依赖的降级策略

TagLib（§14.4 标签读写）与 libcurl（§14.6 下载）在对应模块开工前不是必需的。`core/CMakeLists.txt` 对两者都做了「有就链上、没有就定义宏并继续」的处理：

| 依赖 | 缺失时 | 宏 |
|---|---|---|
| TagLib | configure 阶段打印提示，跳过 | `YINXIA_NO_TAGLIB` |
| libcurl | 同上 | `YINXIA_NO_CURL` |

这样骨架在依赖齐备之前也能编译、能跑测试；`meta/`、`download/` 的实现落地时把依赖补齐即可自动生效。实现这两个模块的人需要用上述宏把代码包起来，或者在补齐依赖后把降级分支一并删掉。

### 16.7 已验证的构建命令

以下命令在 Windows + MinGW-w64 (GCC 15) + CMake 3.29 + Ninja 下实测通过：

```bash
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Debug
cmake --build build
ctest --test-dir build --output-on-failure
```

产物：`build/core/libyinxia_core.dll`（Flutter FFI 加载的目标）、`build/core/libyinxia_core_static.a`、`build/cli/yinxia-convert.exe`。

两个踩过的坑，换平台/换工具链时仍可能遇到：

1. **根 `project()` 必须声明 `LANGUAGES C CXX`**。核心自身全是 C++，但 vendored 的 `sqlite3.c` 是 C；只写 `CXX` 会在 generate 阶段报 `CMake can not determine linker language for target: sqlite3`。
2. **MinGW 下 `catch_discover_tests` 需要 `DL_PATHS`**。它在构建期要运行一次测试 exe 来枚举用例，而该 exe 依赖编译器目录下的 `libstdc++-6.dll` 等运行时库；拿不到会以 `0xc0000139` 失败。把 `${CMAKE_CXX_COMPILER}` 所在目录传给 `DL_PATHS` 即可，该参数同时作用于枚举期和 `ctest` 运行期。
3. **`enable_testing()` / `include(CTest)` 必须在根 `CMakeLists.txt` 调用**，只在 `core/tests/` 里调用会导致 `ctest` 在顶层构建目录报 `No tests were found!!!`。

---

## 17. `yinxiad` HTTP 路由骨架（P1，服务模式）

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
| `cover/cover_extractor.cpp` | 同理，通过 accessor 读字节流 |

### 18.4 Dart/Kotlin 平台通道骨架

Kotlin 侧（`app/android/app/src/main/kotlin/.../SafBridge.kt`）用一个 `MethodChannel` 处理三个方法：`pickDirectory`（发起 SAF 目录选择）、`listAudioFiles`（用 `DocumentsContract` 递归游标查询，产出 uri/displayName/size/mtime 的扁平列表）、`openFd`（按 uri 调 `openFileDescriptor` 并 `detachFd` 传回）。

Dart 侧 `lib/features/library/data/saf_import.dart` 调用 `listAudioFiles` 拿到清单后，直接调用新增的核心方法 `library.scanManifest`（而不是走桌面端的 `library.scan`），核心内部需要读取某个文件内容时再按需调 `openFd` 拿 fd，避免一次性打开几千个 fd；两条路径最终都汇入同一条 `scan/diff.cpp` 的 diff 逻辑。

### 18.5 Gradle 侧骨架要点

`app/android/app/build.gradle.kts` 中：`applicationId` 设为 `com.yinxia.app`；`externalNativeBuild.cmake.path` 指向 `../../../core/CMakeLists.txt`（与 §16.2 的核心 CMake 脚本共用，不为 Android 单独维护一份）；`ndk.abiFilters` 覆盖 `arm64-v8a` / `armeabi-v7a` / `x86_64`；`minSdk` 的具体数值待开发到这一步时按 media_kit 与 FFI 插件的最低要求查官方文档回填，本节不猜测。

### 18.6 权限清单

`AndroidManifest.xml` 需要 `READ_MEDIA_AUDIO`（现代 Android），以及一条 `maxSdkVersion` 封顶的 `READ_EXTERNAL_STORAGE` 作为旧系统的后备权限；`maxSdkVersion` 的具体数值随目标 SDK 核实。

### 18.7 待确认标注

本节是默认实现策略（标注同 §13.1 的风格）：SAF/MediaStore 在不同 Android 版本上的精确行为、`minSdkVersion` 的具体数值，都需要在真正开发到这一步时用目标设备实测核实；但 `IFileAccessor` 抽象 + `scanManifest` 这条架构主线不受这些细节变化影响，可以先按此建骨架。
