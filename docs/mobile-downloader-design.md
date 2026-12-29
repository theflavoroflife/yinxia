# 跨端内置下载器与直传 Google Drive 设计方案

> **状态**：已落地实现（2026-12-29，PC / Android / iOS 全端原生 UI + 纯 Dart QQ 协议 + 直传 Google Drive + 离线缓存直转）  
> **适用平台**：Android / iOS / Windows（PC 桌面端）；网页端不内置下载器，但可通过云端同步自动看到新上传到 Google Drive 的歌曲  
> **更新日期**：2026-12-20

---

## 1. 背景与目标

### 1.1 现状痛点
1. **仅限 Windows 桌面端**：现有 QQ 音乐下载器（`tools/prepare-qqmusic-downloader.ps1`、`app/windows/qqmusic_downloader/run_downloader.py`）依赖私有 Python 3.13 + `node.exe`（约 90 MB），以独立黑框/子进程窗口运行，Android 与 iOS 无法使用。
2. **手机端下载后流转繁琐**：即使在手机端下载了歌曲，仍需手动上传到 Google Drive 的音乐目录，才能同步给电脑与网页端收听。
3. **手动复制 Cookie 门槛高**：手机端抓包/复制网页 Cookie 不方便。
4. **存放位置不够灵活**：需要能在下载时直接指定存放目录，既支持挑选已有目录（含 Google Drive 的「我的云端硬盘」与「电脑 / Computers」同步目录），也支持在目标位置**新建目录**。

### 1.2 设计目标
- **全端原生化与零增重**：用纯 Dart 重写搜索、取链、音质降级、下载音频与歌词流程，PC / Android / iOS 统一使用 Flutter 原生页面，彻底去掉 ~100 MB 的私有 Python + `node.exe` 依赖。
- **手机端免手动抠 Cookie**：在 Android / iOS 内置轻量系统 WebView 登录弹窗，登录 `y.qq.com` 后自动捕获并加密保存 Cookie（保留手动粘贴 Cookie 作为兜底）。
- **下载直达 Google Drive（支持选已有目录 / 新建目录）**：下载目标可选「本地目录」或「Google Drive 指定目录」，下完自动通过 Drive v3 `resumable` 续传上传，并自动触发增量入库、离线缓存复用与多端同步。

---

## 2. 前期技术验证结论（已实测）

2026-12-20 已对 QQ 音乐 `musics.fcg` 接口及现有 `vendor.js` 进行实测验证：

| 验证项 | 实测结果 | 结论 |
|---|---|---|
| `_getSecuritySign`（`zzc` 签名） | 使用纯 SHA-1 + 固定混淆表 + Base64（约 15 行代码），与现有 `node.exe` + `vendor.js` 输出**逐字节 100% 一致** | 无需打包 Node.js，复用仓库已有的 `package:crypto` 即可实现 |
| 搜歌接口 `DoSearchForQQMusicDesktop` | `https://u6.y.qq.com/cgi-bin/musics.fcg?sign=<zzc>` 明文 JSON POST + `comm.ct = 19, cv = 1859`，**无需 `ag-1` 加密、无需 Cookie** 即可返回完整歌名/歌手/专辑/`songmid`/`media_mid` 与各音质体积 | 搜索流程纯 Dart 直通 |
| 取链接口 `vkey.GetVkeyServer` / `CgiGetVkey` | 明文 JSON POST（`comm.ct = 24, cv = 0` + `sign=<zzc>`）与 `encoding=ag-1` 加密模式返回完全一致；无 Cookie 时服务端返回错误码 `1000`（未登录） | 无需 `ag-1` 加解密，但**服务端强制校验登录 Cookie** |
| 无登录（无 Token/Cookie）下载限制 | 主流版权歌曲与所有 320k MP3 / 无损 FLAC 均受服务端权限校验限制，无有效账号 Cookie 无法获取完整直链 | 需登录用户自有 QQ 音乐账号（绿钻账号可下高品/无损）；免登录需求由「发现」页开放曲源（Jamendo / Internet Archive）承接 |
| Google Drive 大文件上传与建目录 | `GDriveProvider` 已有 `_createFolder` 与 >4 MB 自动 `uploadType=resumable` 上传实现；但当前 OAuth Scope 为 `drive.readonly` + `drive.appdata` | 只需将 Scope 升级为 `drive` + `drive.appdata` 并开放目录创建/文件上传方法 |

---

## 3. 总体架构与模块划分

### 3.1 分层设计

```
UI 层（app/lib/ui/downloads/，纯 Flutter，PC / Android / iOS 共用）
  ├── qq_music_download_page.dart      搜歌 / 音质 / 批量勾选 / 队列进度 / 登录态条 / 存储目标选择器
  ├── qq_music_login_dialog.dart       手机端唤起原生 WebView 登录；桌面端及兜底支持手动粘贴 Cookie
  └── target_folder_picker.dart        统一存储目标选择器：本地目录（选已有/新建子目录）| Google Drive（浏览/搜索/新建文件夹）

业务与协议层（app/lib/features/downloads/）
  ├── qq_music_sign.dart               纯 Dart zzc SHA-1 签名 + g_tk 计算（零 dart:io，纯单测覆盖）
  ├── qq_music_client.dart             纯 Dart HTTP 客户端：搜歌、校验 Cookie、取 vkey/purl、音质降级、取歌词
  ├── qq_music_credential_store.dart   本机凭证持久化（与 AppConfig 隔离、不参与多端云同步）
  ├── qq_music_download_queue.dart     下载 + 上传一体状态机（队列、并发控制、进度、取消、失败重试、同名跳过）
  └── drive_upload_pipeline.dart       上传到 Google Drive（查重 → resumable 上传音频 & .lrc → 复用离线缓存 → 增量扫描入库 → 发布同步清单）

云端与权限层（app/lib/features/sources/ + 原生桥接）
  ├── google_auth.dart                 OAuth Scope 升级（Windows / iOS）
  ├── GoogleAuthBridge.kt              Android Google Play Services Scope 升级
  ├── gdrive_provider.dart             暴露公开接口：createFolderIn(parentId, name)、uploadTrackFile(...)、findChildByName(...)
  └── QqWebLoginBridge.{kt,swift}      Android（android.webkit.WebView）与 iOS（WKWebView）轻量原生登录弹窗，自动回传 y.qq.com Cookie
```

### 3.2 网页端（WASM）兼容约束
遵守 `AGENTS.md` 与 `app/test/web_compat_test.dart` 棘轮守则：
- 所有涉及 `dart:io`、本地文件落盘或原生通道的文件均以 `_io.dart` 命名，并通过条件导出开关文件（`export '..._stub.dart' if (dart.library.io) '..._io.dart';`）暴露给公共界面；
- 网页端入口 `lib/web_main.dart` 不引入任何新依赖，保持 `0` 挡路文件；
- **不新增第三方 pubspec 依赖**（SHA-1 复用已有 `crypto`，手机 WebView 走现有原生 MethodChannel 桥接，避免引入 WebView 插件导致 Android/iOS 构建体积或 Pod 冲突）。

---

## 4. 核心功能详细设计

### 4.1 QQ 音乐协议与音质降级策略
- **签名算法**（`qq_music_sign.dart`）：
  - 输入请求体 JSON 串 → 计算大写 SHA-1 十六进制摘要 → 按固定下标拼接前缀 `p1` 与后缀 `p2`，20 字节与固定表异或后 Base64 去符号，拼出 `zzc...` 小写签名。
- **搜歌**：
  - `POST https://u6.y.qq.com/cgi-bin/musics.fcg?sign=<zzc>&_=<ts>`
  - `comm.ct = 19, cv = 1859`，`module = music.search.SearchCgiService`，`method = DoSearchForQQMusicDesktop`。
  - 返回列表中展示：歌名、歌手、专辑、时长、无损/320k/128k 文件大小标记（无对应文件时界面标灰）。
- **取下载直链与自动降级**：
  - `module = vkey.GetVkeyServer`，`method = CgiGetVkey`，`comm.ct = 24, cv = 0`，携带用户 Cookie 及由 `qqmusic_key`/`p_skey`/`skey` 计算出的 `g_tk`。
  - 音质档位映射：
    - 无损 FLAC：`F000{media_mid}.flac`
    - 高品 320k MP3：`M800{media_mid}.mp3`
    - 标准 128k M4A：`C400{media_mid}.m4a`
  - **自动降级（默认开启，可关闭）**：所选音质无文件或返回空 `purl` 时，按 `FLAC → 320k MP3 → 128k M4A` 依次降级，并在任务状态中明确标注实际下载音质（如「已自动降级为 320k MP3」）；网络超时/磁盘错误不触发降级。
- **歌词同步下载**：
  - 音频下载成功后，复用现有 `QqLyricsSource` 拉取同步歌词并保存为同名 `.lrc`（如果选中 Google Drive 目标则一并上传 `.lrc`，或在音匣读取时直接兼容）。

### 4.2 账号登录与凭证管理
- **Android（`QqWebLoginBridge.kt`）**：
  - 打开内置原生全屏 Dialog，内嵌系统 `android.webkit.WebView` 加载 `https://y.qq.com/`（移动端登录页）。
  - 监听页面跳转及 `CookieManager.getInstance().getCookie("https://y.qq.com")`，检测到同时包含 `uin`（或 `wxuin`）及 `qqmusic_key` / `qm_keyst` 时自动关闭弹窗并把完整 Cookie 返回 Flutter；用户也可手动点右上角「我已登录，读取凭证」。
- **iOS（`QqWebLoginBridge.swift`）**：
  - 通过现有 `StorageBridge` 同级通道弹出原生 `WKWebView` Sheet，从 `websiteDataStore.httpCookieStore.getAllCookies` 提取 `.qq.com` / `y.qq.com` 域下 Cookie 回传 Flutter。
- **PC（Windows）与全端兜底**：
  - 提供「粘贴 Cookie」对话框（含简明三步获取说明）及「检查登录状态」按钮（调用一次轻量 `vkey`/用户信息校验接口提示有效或已过期）。
  - Windows 端首次打开时，如检测到旧版 `qqmusic-downloader` 曾保存过 Cookie，自动提示一键导入。
- **隐私与安全**：
  - Cookie 仅存在本机应用数据目录（独立文件或系统安全存储），**绝不写入 `config.json` 导出备份、绝不上传到同步投递箱、绝不打印到日志**。

### 4.3 存储目标选择：本地目录 & Google Drive（支持已有 / 新建）

在下载页顶部展示当前**存储目标栏**（例如：`保存到：Google Drive / music / 2026新歌  [更改]`），持久化记录到 `AppConfig`（按设备独立保存）：

```dart
enum DownloadDestinationType { local, googleDrive }

class DownloadDestination {
  final DownloadDestinationType type;
  // 本地模式：本地目录绝对路径（为空时回退现有默认下载目录）
  final String? localDir;
  // Google Drive 模式：关联的账号 ID、目标文件夹 Drive File ID、展示路径名
  final String? accountId;
  final String? driveFolderId;
  final String? driveFolderName;
  final String? driveDisplayPath; // 如 "music / 2026新歌"
}
```

#### 选择器交互（`target_folder_picker.dart`）
打开「选择存储位置」弹窗后分为两个 Tab：

1. **保存到 Google Drive**
   - **快捷区**：列出已添加到「音乐源」的 Google Drive 根目录（如你现有的 `music` 文件夹），点一下即可直接选为目标，或点进去继续浏览/建子目录。
   - **完整浏览与搜索**：复用现有 `sources_page.dart` 的 Google Drive 浏览能力，支持：
     - 浏览「我的云端硬盘（My Drive）」任意层级；
     - 浏览「电脑同步 / 共享文件夹（Computers / Shared）」；
     - 顶部搜索框按名称模糊查找已有文件夹（直接定位到 `Computers/.../music`）。
   - **新建文件夹**：在任意已进入的目录（包括「我的云端硬盘」根、已选 `music` 目录、或任何子目录）右上角提供 **「+ 新建文件夹」** 按钮：
     - 弹出输入框填写文件夹名（校验非法字符、避免同名冲突，若同名文件夹已存在提示「直接进入已有文件夹」）；
     - 调用 `GDriveProvider.createFolder(parentId, name)` 在云端即时创建，自动进入该新目录并允许点「选定此目录」。
   - **写权限自检**：点击选定 Google Drive 目标前，检查当前 Google 账号凭证的 `scopes` 是否包含写权限（`https://www.googleapis.com/auth/drive`）。若仍是旧的 `drive.readonly`，弹窗一键引导重新授权，授权完成后自动继续，无需重新找目录。

2. **保存到本地**
   - 展示当前选中的本地路径（默认沿用「设置 → 下载目录」）。
   - 支持「选择已有目录」（Windows/Android/iOS 复用现有目录选择能力，iOS 落在应用「文件」目录）以及 **「在当前目录下新建子文件夹」**（输入子目录名自动创建并选中）。

### 4.4 Google Drive 写权限升级与「下载 → 上传 → 入库」闭环

#### OAuth 权限变更
- `app/lib/features/sources/google_auth.dart`（Windows / iOS）与 `app/android/app/src/main/kotlin/com/yinxia/yinxia/GoogleAuthBridge.kt`（Android）：
  - 从：
    - `https://www.googleapis.com/auth/drive.readonly`
    - `https://www.googleapis.com/auth/drive.appdata`
  - 升级为：
    - `https://www.googleapis.com/auth/drive`（覆盖原有全部只读能力 + 支持向用户现有任意目录写入歌曲/新建子目录）
    - `https://www.googleapis.com/auth/drive.appdata`（继续用于投递箱同步与省流副本）
- **向后兼容**：
  - 已授权的老用户不强制退出重登，日常播放、扫描、同步完全不受影响；
  - 仅当用户在下载器里选择「保存到 Google Drive」或点击「新建文件夹」时，才检查是否具备写权限并按需提示重新授权一次。

#### 单曲执行流水线（目标 = Google Drive 时）
每首勾选下载的歌曲经过清晰的状态机：

```
排队中 → 获取链接 → 下载中(0–100%) → 上传至 Google Drive(0–100%) → 入库同步中 → 已完成
                                          │
                                          └─(网络断开/非Wi-Fi/失败)→ 待上传（保留本地临时文件，可一键重试）
```

具体步骤：
1. **云端查重**：先查询目标 `driveFolderId` 下是否已存在同名音频文件（例如 `周杰伦 - 晴天.flac`）；若已存在且体积匹配，直接标记「云端已存在，已跳过」避免重复文件。
2. **下载到临时区**：流式下载到应用私有临时目录 `<dataDir>/qq_downloads_staging/<taskId>.part`，完成后重命名；同时拉取同名 `.lrc` 歌词（可选开关，默认开启）。
3. **Resumable 续传上传**：
   - 在 `GDriveProvider` 补充公开流式上传方法（复用已有的 `uploadType=resumable`，对 30–60 MB 的 FLAC 改为**分块流式读取文件上传**，避免把整首无损 FLAC 一次性读入手机内存导致 OOM）。
   - 音频上传成功后再上传同名 `.lrc`（如获取到）。
4. **本地副本处理（见第 5 节待拍板 #2）**：
   - **推荐默认**：把刚下完的音频文件直接移入音匣 `OfflineCache`（关联新入库的 `trackId`），清理 staging 临时文件——**手机上刚下完立刻离线秒播、不花二次流量、且受缓存上限自动淘汰**。
5. **自动入库与多端同步**：
   - 判断目标 `driveFolderId`（或其祖先目录）是否已经属于某个已添加的 Google Drive 音乐源：
     - **属于已有音乐源**（最常见，例如 `music` 或 `music/2026新歌`）：直接对该音乐源执行一次轻量增量扫描，新歌立刻出现在本地曲库，并触发一次投递箱清单发布 → PC / 网页端自动可见；若 PC 装了 Google Drive 同步客户端，本地硬盘也会同步拉回该文件。
     - **不在任何音乐源内**（例如在外面新建了一个全新目录）：按第 5 节待拍板 #1 处理（推荐自动将该目录加入音乐源再增量扫描）。
6. **省流副本联动**：
   - 新歌传上 Google Drive 后，如 PC 端开启了「扫描网盘后自动增量生成省流副本」，PC 端下次同步/扫描会自动为新歌补齐 192k AAC 省流副本；手机端若需也可手动在设置里点增量生成。

### 4.5 界面入口与旧版 Windows 下载器退场
- **统一入口**：
  - 左侧/底部「下载」页顶部保留突出入口按钮 **「搜索下载（QQ 音乐）」**（PC / Android / iOS 全端可见）；
  - 「设置」页内同步提供一个快捷跳转或说明，避免找不到入口。
- **手机竖屏布局**：
  - 顶部：登录状态胶囊（未登录显「登录 QQ 音乐」，已登录显账号/有效状态）+ 存储目标条（点开切换本地或 Google Drive / 新建目录）；
  - 搜索栏 + 音质选择芯片（无损 FLAC / 320k MP3 / 128k M4A）+「自动降级」开关；
  - 双 Tab：「搜索结果」（支持单曲点下或长按/顶部多选批量下）与「任务列表」（实时显示下载进度、上传进度、待上传重试、已跳过、已完成）。
- **旧版 Windows 终端下载器退场**：
  - 第一阶段可先与旧版并存，等你在 PC + 手机端实测新版完全顺手后，再彻底移除 `tools/prepare-qqmusic-downloader.ps1`、`app/windows/qqmusic_downloader/` 与 `downloader_console.*`，给 Windows 安装包直接瘦身 ~100 MB。

---

## 5. 已确认决策清单

| # | 决策项 | 确认方案 |
|---|---|---|
| 1 | 新建/选定的 Google Drive 目录不在现有「音乐源」里 | **自动加入音乐源**（默认开启，弹窗中允许按需取消勾选），上传后立即增量扫描入库，曲库可立刻搜索和播放 |
| 2 | 上传到 Google Drive 成功后手机本地临时文件处理 | **直接转入音匣离线缓存**（`OfflineCache.adoptFile`），刚下完立刻离线秒播、不消耗二次流量，并受离线缓存上限自动 LRU 管理、不占双份空间 |
| 3 | 移动网络（4G/5G）下上传大文件保护 | 默认开启「仅 Wi-Fi 自动上传至 Google Drive」，非 Wi-Fi 时暂存待传并支持手动「仍使用流量上传」（待开工前如需调整可改） |
| 4 | 歌曲命名规则与歌词 | 默认 `{歌手} - {歌名}.{ext}` 并同步下载/上传同名 `.lrc` 歌词（可开关） |

---

## 6. 分阶段实施与验证计划（确认后按此顺序开发）

| 阶段 | 内容 | 验证方式 |
|---|---|---|
| **阶段 1：纯 Dart 协议核心** | `qq_music_sign.dart`、`qq_music_client.dart`、`qq_music_credential_store.dart` | 纯 Dart 单元测试（签名向量校验、`g_tk`、搜索解析、音质降级状态机、错误码处理） |
| **阶段 2：Google Drive 写权限与目录/流式上传** | 升级 PC/Android/iOS Google OAuth Scope；`GDriveProvider` 补齐 `createFolder`、同名查重、分块流式 `resumable` 上传 | `gdrive_provider_test.dart` 补充假 HTTP 服务单测（建目录、4 MB+ 分块上传、重名跳过、旧只读 Scope 检测） |
| **阶段 3：下载+上传队列与入库闭环** | `qq_music_download_queue.dart`、`drive_upload_pipeline.dart`、AppConfig 持久化上次存储目标 | 队列状态机单测（取消、重试、离线暂存待传、上传后增量入库与缓存复用） |
| **阶段 4：手机原生登录桥接** | Android `QqWebLoginBridge.kt`（`WebView`）、iOS `QqWebLoginBridge.swift`（`WKWebView`） | Android 本地 `./gradlew.bat :app:compileDebugKotlin`；iOS 推 CI 由 `ios.yml` 编验 |
| **阶段 5：跨端 UI 与全量回归** | 下载页原生搜歌/队列 UI、本地 & Google Drive 目标目录选择器（含新建文件夹）、14 语言词条补齐、`design.md` 落地注 | `flutter analyze` + `web_compat_test.dart` + `l10n_test.dart` + Widget 测试 + 本机 Windows & Android 真机验收 |

---

## 7. 风险与注意事项

1. **非官方接口稳定性**：QQ 音乐 `musics.fcg` 与 `zzc` 签名算法属于非官方接口，若未来腾讯调整签名方式或强推加密，需更新 `qq_music_sign.dart` / `qq_music_client.dart`（由于协议已高度解耦为独立小文件，后续修复成本远低于维护整套 Python + Node.js）。
2. **账号 Cookie 有效期**：QQ 音乐网页 Cookie 通常有效期数天至数周，过期后接口会返回登录失效提示，手机端重新点一次「登录 QQ 音乐」刷新即可。
3. **Google 授权提示**：首次升级 `drive` 写权限重新授权时，由于使用的是你自己的测试态 OAuth 客户端，Google 授权页会提示一次“应用未经过 Google 验证 → 继续”并要求勾选“查看、修改、创建和删除您的所有 Google 云端硬盘文件”，勾选同意一次即可长期使用。
4. **手机内存控制**：无损 FLAC 单首可达 40–80 MB，阶段 2 务必实现真正的**文件流式上传**（按 chunk 写入 HTTP 请求体），不要把整首文件 `readAsBytes()` 读进内存，避免低内存手机闪退。
