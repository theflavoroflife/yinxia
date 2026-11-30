# 交接快照（2026-11-30）

写给下一个接手的模型 / 开发者。工作约定见仓库根目录的 `AGENTS.md`；这里只记**现在到哪了、接下来做什么**。细节以 `docs/design.md` 的各节「落地注」为准，这份是索引。

## 基线

- 提交：`main` 上本快照所在的提交（上一个功能提交 `1ec3f71`，FR-3.8 导出）。已发标签 `v0.1.0`（pubspec `0.1.0+1`，版本号唯一来源 `app/lib/app_version.dart`）。
- 测试：C++ `ctest` 532 条、Dart `flutter test` 368 条全绿；`flutter analyze` 零 issue。
- CI：`65b0cdc`（含 FR-3.8 导出）Windows + Android 两条 workflow 均已全绿（2026-11-30），Android MediaStore 导出代码编译通过。
- 工作区干净，没有未提交的半成品。

## 已完成

| 范围 | 状态 | 在哪看 |
|---|---|---|
| M0–M6（文档、骨架、音乐库、播放、收藏/歌单/最近播放、在线 + 下载、转码） | ✅ 端到端可用 | design.md §11 进度段 |
| M7 打磨：日志导出 / 崩溃落盘 / 启动崩溃提示、§7.5 快捷键、本地歌词、托盘 + 单实例、媒体键 + SMTC、下载页存储占用 + 按专辑删除 | ✅（剩真机验收，见下） | §7.2/§7.4–§7.7 落地注 |
| M8 Android：SAF 选目录、竖屏布局、后台播放 / 通知 / 耳机键 / 返回键退后台、日志分享、HTTPS 下载（Mbed TLS）、仅 Wi-Fi 下载、release 签名、CI 出 APK | ✅（剩真机验收） | §18.5–§18.11 |
| M9 打包：图标生成器、Inno Setup 安装包、CI 静默装卸冒烟、Release 发版 | ✅ | §9.2 落地注 |
| 全库代码评审（换模型前写的代码） | ✅ 已修完 | §12.1 |
| **P1 已做**：多曲源聚合 + Internet Archive（FR-2.4/2.7）、Walkman 导出预设（FR-3.13）、倍速 0.5×–2×（FR-5.3）、导出到系统可见目录（FR-3.8）、存储占用 + 按专辑删除（FR-3.6）、仅 Wi-Fi（FR-3.7）、耳机拔出 / 来电暂停（FR-5.6，Android 端 `MediaBridge.kt` 的 BECOMING_NOISY + 音频焦点） | ✅ | §6.4、§6.6、§6.3、§7.2/§18.12、§18.7 |

## 待人工验收（代码已完成，需要用户在真机上看/听）

1. **M7**：连续播放 100 首无中断；万首曲库滚动 60fps（冷启动 <2s 已测，约 0.6s）。
2. **Android**：design.md §18.11 的六条清单，以及 §18.12 导出到公共 Music 后在系统「文件」/别的播放器里能看到、重复导出不产生 `(1)` 副本。
3. **桌面导出**（FR-3.8）：下载页专辑组头「导出到…」→ 选目录 → 生成 `<目录>/<艺术家>/<专辑>/`，带 `.license.json`。
4. **倍速**：播放栏 / 播放页标题栏选 1.5×，变速不变调，重启后保持。

## 剩余工作（按建议顺序）

### 1. 同步 L1 + `yinxiad`（P1，最大的一块）

- 需求：requirements.md §8（星型拓扑，NAS 为中心；§8.3 L1 机制、§8.4 L2、§8.5 身份与配对、§8.6 网络与安全）；设计：design.md §5（schema 里已预留 `rev / updated_at / device_id / deleted_at` + `change_log` + §5.3 分数索引）、§17 路由表与 cpp-httplib 骨架。
- 现状：`server/` 只有空目录，`core/src/sync/` 只有 README，`cpp-httplib` 还没 vendor。
- 建议拆法：
  1. 核心 `sync/`：从 `change_log` 导出增量（since rev）、应用远端变更（按 `updated_at` + `device_id` 的 LWW）、`content_id` 三级匹配同曲不同副本；先只做收藏、歌单、播放历史、播放进度。纯 C++ + 单测，不碰网络。
  2. 先补 §12.1「刻意没改的」第一条：`removeRoot` 时 `favorites` / `playlist_items` 级联删除不写 `change_log`——做 sync 时一起设计。
  3. `server/`：vendor `httplib.h` 到 `server/third_party/`，按 §17.2 路由表实现 health / pair / sync pull·push，直接链 `yinxia_core_static` 调 `ffi::dispatch()`；目标机 Synology DS712+（x86_64、DSM 6.2、老 glibc）→ 静态链接（musl 或老 glibc 容器），见 §12 风险表。
  4. 客户端：FFI `sync.*` + Dart 设置页「同步」卡（配对码输入、手动 / 定时同步、上次同步时间）。
- 先只做局域网，不做公网穿透。

### 2. 其他 P1

- **NAS 服务模式**（Flutter Web 前端访问 `http://nas:port`）：依赖第 1 项的 `yinxiad`。
- **共享模式**（音乐放 NAS，客户端走 SMB/WebDAV 读）：Windows 上 SMB 直接是 UNC 路径，核心已支持（§14.8 的 UNC 修复）；缺的是 Android 端（SAF 还原不了网络路径，§18.8）和 WebDAV。
- **iOS**：requirements.md §9.1 的签名决策（免费证书每周重签 vs 付费）要用户先拍板，开工前问。
- **更多曲源**（Musopen / Pixabay）：没有合规的官方 API，接之前先确认接口（§13.1）。

### 3. 推迟项 / P2（有空再做，不阻塞）

- `CoreClient` 挪到辅助 isolate（架构级，§12.1「推迟」）。
- 收藏 / 最近播放的 N+1 查询：核心先出批量 `tracks.get`。
- 浅色主题（P2，色彩 token 已预留）；监视文件夹自动更新（v1.1）；FR-1.9 标签编辑写回、FR-5.7 无缝 / 淡入淡出、FR-5.8 均衡器、FR-6.5 备份恢复（均 P2）。
- Windows 端的「耳机拔出暂停」没做（FR-5.6 主要面向移动端；mpv 在 WASAPI 上会跟随默认设备切换）。

## 容易踩的坑（索引）

- MinGW `std::filesystem` 的长路径 / UNC 问题 → design.md §14.8。
- vendored curl 的 CMP0126 把 zlib 等开关吃掉、dll 多导入 `libz-1.dll` → §9.2 落地注、`core/CMakeLists.txt` 注释；CI 有导入白名单守卫。
- Dart 测试里 FakeAsync 的四个陷阱 → §15.7。
- `CallbackShortcuts` 只从焦点节点往上冒：壳层快捷键要包整个 Scaffold，push 出来的页面要垫 `Focus(autofocus: true)` → §7.5 落地注。
- `ReorderableListView` 在 material_ui 3.50 用 `onReorderItem`，newIndex 已调好，别再减 1。
- media_kit：`open(play:false)` 后立刻 seek 会被丢，`MediaKitAudioBackend.seek` 已经改成等时长出来再 seek（§12.1 Dart 段）。
- Android CI 撞过 Maven Central 429 → `setup-java` 已开 `cache: gradle`；JDK 必须 21（17 上 release lint 崩）。

## 架构速览（接手先建立的心智模型）

```
Flutter UI (app/lib/ui) ──riverpod──> features/*/providers ──> features/*/data/*_repository
        │                                                          │
        │ playback/（media_kit 播放，纯 Dart）                      │ CoreClient（core/ffi/core_client.dart）
        │ platform/（托盘、SMTC/通知、Android 存储通道）            ▼  yx_call(method, json) → json；事件走原生端口
        ▼                                                     C++ 核心 libyinxia_core（core/src）
  原生：windows/runner（托盘/SMTC，纯 ASCII）                  ffi/dispatch → handlers_* → db/scan/meta/cover/download/transcode
        android/.../{MediaBridge,PlaybackService,StorageBridge}.kt   SQLite（WAL，单写线程）
```

- **播放在 Dart**（`playback/player_service.dart` 状态机 + `audio_backend.dart` 封 media_kit），核心只存历史/断点（`playstate.*`、`history.*`）。
- **在线曲源在 Dart**（`features/discover/data/`：`jamendo_source`、`archive_source`、`aggregate_source` 合并、`throttled_http` 限速）；**下载在核心**（libcurl，Windows Schannel / Android Mbed TLS），落盘后写标签、嵌封面、写 `.license.json` sidecar、直接入库。
- **配置**：`config/app_config.dart` 读写 config.json（§8.2，未知键透传，同步写 tmp+rename）。
- **数据库**：schema 见 design.md §5.2，同步预留字段 rev/updated_at/device_id/deleted_at + change_log（`db/repo_changelog.cpp`）+ 分数索引（`db/fractional_index.cpp`）。

### FFI 方法全表（`core/src/ffi/handlers_*.cpp`，Dart 常量在 `core/ffi/core_methods.dart`）

- app：`app.info`
- library：`library.addRoot / removeRoot / roots / stats / scan.start / scan.cancel / scan.status / tracks.query / tracks.get / albums.query / artists.query / folders.query`
- 封面/歌词：`cover.get`、`lyrics.get`
- 收藏/歌单/历史/断点：`favorite.set / list`、`playlist.create / rename / delete / list / items / addItems / removeItems / moveItem`、`history.record / list / clear`、`playstate.get / set`
- 下载：`download.configure / enqueue / list / pause / resume / cancel / remove / removeAlbum`
- 转码：`transcode.start / cancel / list`
- 事件（原生端口推送）：`library.changed`、扫描进度、`download.progress / done / error`、转码进度。**加新方法**：handlers_*.cpp 注册 → core_methods.dart 加常量 → repository 封装 → 用例两边各一条 → design.md §4 / §14 / §15 补落地注。

### 改某类功能去哪

| 想改 | 文件 |
|---|---|
| 页面 / 导航 | `ui/app_shell.dart`（宽屏 rail / 窄屏四 Tab）、`ui/<区>/*_page.dart` |
| 播放行为、倍速、音量 | `playback/player_service.dart`、`playback/audio_backend.dart`、`ui/playback/player_bar.dart` |
| 系统媒体控制 | `platform/media_controls.dart` + `windows/runner/media_session.cpp` / `MediaBridge.kt` |
| 曲源 | `features/discover/data/*_source.dart`、契约 design.md §13.2/§13.5 |
| 下载 | 核心 `download/*`；页面 `ui/downloads/downloads_page.dart`、`features/downloads/*` |
| 扫描 / 标签 | 核心 `scan/*`、`meta/*`（GBK 修复 `meta/encoding_fix.cpp`） |
| 转码 | 核心 `transcode/*`、CLI `cli/main.cpp`、对话框 `ui/transcode/transcode_dialog.dart` |
| 设置项 | `config/app_config.dart` + `ui/settings/settings_page.dart` + design.md §8.2 |
| Android 原生 | `app/android/app/src/main/kotlin/com/yinxia/yinxia/`、清单 `AndroidManifest.xml`、design.md §18 |
| 安装包 / 发版 | `app/installer/yinxia.iss`、`.github/workflows/*.yml`、`app/pubspec.yaml` 版本 |

### 用户偏好（与开发方式相关）

- 用户希望**少问、直接往下做**，用一两句中文汇报进度；不要长时间等构建/CI，环境问题先放一放。
- 用户主要用 Go / C++，不喜欢 Python（新工具脚本别用 Python）。
- 提交、推送 origin main 已获授权；提交信息中文。
