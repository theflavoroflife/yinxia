# 交接快照（2026-11-30）

写给下一个接手的模型 / 开发者。工作约定见仓库根目录的 `AGENTS.md`；这里只记**现在到哪了、接下来做什么**。细节以 `docs/design.md` 的各节「落地注」为准，这份是索引。

## 基线

- 提交：`main` 上本快照所在的提交（上一个功能提交 `1ec3f71`，FR-3.8 导出）。已发标签 `v0.1.0`（pubspec `0.1.0+1`，版本号唯一来源 `app/lib/app_version.dart`）。
- 测试：C++ `ctest` 532 条、Dart `flutter test` 368 条全绿；`flutter analyze` 零 issue。
- CI：`fa9d9e3`（倍速）的 Android 绿；`1ec3f71` 交接时还在跑，**接手后第一件事是查一下它的 Windows / Android 两条 workflow**（`StorageBridge.kt` 的 MediaStore 导出代码本地没编过，只靠 CI 验证）。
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
