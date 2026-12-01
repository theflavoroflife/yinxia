# sync/ — L1 元数据同步的核心逻辑（design.md §6.7）

不含网络：这里只管「把 change_log 里的一段导出」和「把一批远端变更按 LWW 合进本机库」。
HTTP 在 `server/`（yinxiad）和 Dart 侧（`app/lib/features/sync/`），两端都调这里。

| 文件 | 职责 |
|---|---|
| `change.h/.cpp` | 一条变更的线格式（Change ↔ JSON）、L1 实体清单、LWW 裁决 compareVersions |
| `pull.h/.cpp` | pullChanges：按 seq 增量导出 change_log（客户端当推送队列、服务器当拉取源，同一个函数） |
| `apply.h/.cpp` | applyChanges：LWW 合并 + 幂等去重 + 挂起队列（sync_pending 表，迁移 002）+ 游标（meta） |

跨设备身份在 `db/track_identity.h`（track_ref 三级格式 + resolveTrack 三级匹配）。
FFI 入口在 `ffi/handlers_sync.cpp`（sync.changes / apply / markPushed / status / retryPending / reset）。
