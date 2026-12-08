# 交接快照（2026-12-03，换模型前整理）

写给下一个接手的模型 / 开发者。工作约定见仓库根目录的 `AGENTS.md`；这里只记**现在到哪了、接下来做什么**。细节以 `docs/design.md` 的各节「落地注」为准，这份是索引。

## 基线

- 提交：原交接快照记录的是 `main` 上 2026-12-02 的工作。`518dd8a` 之后是当晚的五项重构和一个文档提交，见「换模型先读」。原快照发布基线为 `v0.1.0`（pubspec `0.1.0+1`）；后续发布和平台状态见「Android 接手清单」。
- 测试：C++ `ctest` 598 条（含 `server/tests` 12 条）、Dart `flutter test` 555 条全绿；`flutter analyze` 零 issue。
- 2026-12-07 发 `v0.3.0` 前重跑的数字：C++ `ctest` 640 条全过；Dart `flutter test` 693 条通过（另 1 条原生 mpv 回归缺省跳过）；`flutter analyze` 零 issue。
- 2026-12-07 已发布 [`v0.3.0`](https://github.com/theflavoroflife/yinxia/releases/tag/v0.3.0)（提交 `9f6b275`）：Windows 安装包、便携 ZIP 和三个 Android APK 都挂上了，三条 workflow 在这个提交上全绿。**三个 Android 包是 debug 签名**，见「剩余工作」顶部的说明。发布页的说明是发完以后手工补的，以后由标签附注自动带上（design.md §9.2）。
- 2026-12-08（`v0.3.0` 之后，`main` 上）：修了「导入时同一张专辑封面被几个扫描线程各存一遍」，常见布局的库首次导入 1000 首从 2.7–3.0 秒降到 0.72–0.84 秒，见「已完成」表最后一行和 design.md §14.5 落地注。重跑的数字：C++ `ctest` 646 条全过；Dart `flutter test` 693 条通过（另 1 条原生 mpv 回归缺省跳过）；`flutter analyze` 零 issue。`v0.3.0` 的安装包和 APK 里**没有**这个修复，下一个版本才带上。
- 2026-12-08（续）：对照 Android 和 Windows 的完整度之后补齐了三处（「待人工验收」第 18–20 条）——在线曲源下载的歌在手机上进得了曲库（`52fc12b`，核心 `download_manager.cpp` + 设置页那一行）、窄屏上的扫描进度（`549fce3`）、发现页「查看来源」在手机上打开系统浏览器（`28cabf9`，两端原生白名单补了 Jamendo / Internet Archive）。重跑的数字：C++ `ctest` 651 条全过；Dart `flutter test` 696 条通过（另 1 条原生 mpv 回归缺省跳过）；`flutter analyze` 零 issue；Kotlin `gradlew :app:compileDebugKotlin` 通过。同样不在 `v0.3.0` 的包里，真机 / 真窗口上都还没验。
- 2026-12-08（再续）：把设置页「移除音乐目录」对话框的文案改成和实际行为一致（以前写着「保留曲目：已入库的歌还在」，其实两个选项都会让本机的歌从曲库里消失），见 design.md §6.1 落地注和「待人工验收」第 21 条。只改 Dart，重跑的数字：`flutter test` 697 条通过（另 1 条原生 mpv 回归缺省跳过）；`flutter analyze` 零 issue。
- 2026-12-08（iOS 开工）：用户确认手上没有 Mac、用免费 Apple ID（requirements D14），iOS 从阶段 0「打通编译」做起，见下面「iOS 端」一节。重跑的数字：C++ `ctest` 652 条全过（多的一条验编译期嵌入的根证书包）；Dart `flutter test` 697 条通过（另 1 条原生 mpv 回归缺省跳过）；`flutter analyze` 零 issue。iOS 自己的编译和模拟器冒烟只在 GitHub 的 macOS 机器上跑（`ios.yml`），结果记在 design.md §20.7。
- CI：到 `518dd8a` 为止 Windows、Android、yinxiad 三条 workflow 全绿；之后那六个提交的结果接手后查一眼（命令在 `AGENTS.md`「提交与 CI」；连续推送时 CI 会取消同分支上还在跑的旧检查，显示 cancelled 是这个原因，不是失败）。
- 下列基线时间为 2026-12-02。之后的阶段 1–3 改动已提交到 `main`，见下面两节。

## Android 接手清单（2026-12-04）

从当前 `main` 继续。[Windows v0.2.0](https://github.com/theflavoroflife/yinxia/releases/tag/v0.2.0) 已发布，提交为 `6230f2e`，共用版本号是 `0.2.0+2`。`v0.2.0` 标签只触发 Windows 发布，Android 仍跑 `main` 与 PR 的构建。`6230f2e` 的 [Android 主分支构建](https://github.com/theflavoroflife/yinxia/actions/runs/47298082625) 已成功，可从该次运行的 `yinxia-android-apk` 工件取三个 ABI 的 APK。本轮未生成本机 APK，Android 真机验收待做。**2026-12-07 更新**：`v0.3.0`（版本号 `0.3.0+3`）起同一个标签 Windows 和 Android 一起发，Release 里有 Windows 安装包、便携 ZIP 和三个 ABI 的 APK；手机装这一版的 APK 做下面的验收。

### 建议实施顺序

| 优先级 | 状态 | 接手事项和验收条件 |
|---|---|---|
| P0 | 先建立设备基线 | 从当前 `main` 取 ARM64 包，先保留一套 `v0.1.0` 已有曲库、收藏和歌单做覆盖升级验证，再做一次干净安装。检查迁移 002–005、SAF 内部存储和 SD 卡、扫描、封面、中文路径。CI 要有 `arm64-v8a`、`armeabi-v7a`、`x86_64` 三个 APK，各自包含 `libyinxia_core.so`。CI 通过只能证明编译和包结构，通过覆盖升级需要同一签名。入口见 `.github/workflows/android.yml`、`tools/build-android.ps1` 和 design.md §18.5、§18.10–§18.11。 |
| P0 | 共用播放修复已合入，待真机 | 从一个至少两首歌的歌单开始播放并退出，重启后继续，用自然结束验证列表循环会切下一首、队尾回队首。核对 25%/50% 音量、同名 `.lrc` 文件、在线播放时锁屏 30 分钟、通知栏／耳机媒体键、拔耳机、来电和后台返回。淡入淡出在 Android 默认关闭，另开一轮验证。看 `playback/player_service.dart`、`config/app_config.dart`、Android `MediaBridge.kt`／`PlaybackService.kt`。旧版记录只有断点，先从列表点一次播放才能写入完整队列。 |
| P1 | WebDAV 已接通，待真机 | 「我的 → 设置 → 音乐源」挂一处 WebDAV，借一份含中文目录、MP3 / FLAC / M4A 的库验证凭证、安全证书、重扫、取消，播放时拖到前中后并切到后台再返回。重点检查 `media_proxy.dart` 的 `127.0.0.1` 区间响应能被 Android libmpv 读取，切网后有可理解的报错或回退，缓存完整后飞行模式可播，清理缓存不会删普通下载。验仅 Wi-Fi 对缓存和主动下载生效，同时可以独立播放。入口见 `features/sources/`、Android `CredentialBridge.kt`、design.md §19.7–§19.8、§19.16。 |
| P1 | Google Drive 授权已实现，待注册客户端 + 真机 | Android 上「设置 → 音乐源 → 连接 Google Drive」走 Google Play 服务的 `AuthorizationClient`（`GoogleAuthBridge.kt` + `GooglePlayAuth`，design.md §19.16「阶段 3 Android 授权」）：不选 JSON、代码里不带 client ID，令牌不落盘、过期后静默续取；没有 Google Play 服务的机型不显示入口；移除账号会撤销授权；文件夹选择、扫描、媒体代理和缓存与 Windows 共用。**用户先做**：在放桌面客户端的那个 Google Cloud 项目里新建一个「Android」类型的 OAuth 客户端，包名 `com.yinxia.app`，证书指纹填签名证书的 SHA-1（debug / release 两种包各对应一把钥匙，取法见 §19.16）。**待真机验**（有 GMS 的设备）：首次授权弹账号选择与同意页；挂文件夹、扫描、播放；一小时后再播不弹窗；「移除账号」后重连要再同意一次；重新授权时选另一个账号被拒；在系统账号设置里撤销本应用访问后播歌报待授权、「重新授权」能恢复；没有 GMS 的机型 / 模拟器不显示入口。Kotlin 已在开发机编译通过，整包仍靠 CI（android.yml）。 |
| P1 | 手机下载缺口已补，待真机 | 唱盘页远程曲目的「下载」（`features/downloads/library_track_download.dart`）写入应用私有下载目录，文件记在 Dart 侧账本 `saved-downloads.json`。下载页顶部有「已保存的曲目」一节（整节 / 逐首导出、连文件删除），Android 上下载成功的提示带「导出」动作，走的仍是 §18.12 的 MediaStore 链路；离线缓存继续放应用私有目录。**待真机验**：下载后提示里的「导出」可用、系统「文件」里看得到 `Music/Yinxia/` 下的文件；重复导出不堆副本；仅 Wi-Fi 开着时移动网络被拦；失败后重试只留一个文件；下载页删除后文件和记录都没了。实现和取舍见 design.md §7.2 下载页落地注（2026-12-04）。**2026-12-08 补**：在线曲源下载的歌以前在手机上进不了曲库（下载目录不属于任何音乐文件夹），现在核心自己把下载目录登记成音乐目录，见「待人工验收」第 18 条。 |
| P1 | 手机布局回归已补，待真机 | 共用曲目行在窗口宽 <720 时换紧凑布局（44px 小封面 + 标题 / 一行小字「来源 · 艺术家 · 时长」+ 行尾按钮），桌面表头不画；歌单 / 我喜欢的 / 最近播放 / 专辑 / 艺术家详情都走这一行，歌曲页自己的两行式行删了。歌单详情的拖拽手柄撑满行尾那一格，桌面端框架默认叠在 ✕ 上的拖拽图标去掉了。360 宽走真实导航的用例（歌单详情移除 + 按住手柄拖拽、我喜欢的 / 最近播放、专辑详情）和 320 宽最近播放头部换行都在 `app_shell_mobile_test.dart`；规则和取舍见 design.md §7.2 落地注（2026-12-04）。**待真机验**：320–390 宽上歌名不被截得看不清，拖拽手柄和 ✕ 点得中；系统大字体（标题 + 小字两行可能超出 56 的行高，症状定了再决定按比例放大行高还是小字省略）；深浅主题；唱盘与歌词切换；系统导航手势区不挡 MiniPlayer 和底部 Tab。 |
| P1 | 发现页「查看来源」已修，待真机 | 结果行行尾和专辑页右上角的「查看来源」现在走原生 `DesktopHost.openUrl`（和授权页同一条通道），Android 的白名单补了 Jamendo、Internet Archive 两个曲源页面；修复前手机上点了没有任何反应。打不开时提示「没能打开浏览器，请手动打开：…」。细节见 design.md §6.4 落地注（2026-12-08）。**待真机验**：见「待人工验收」第 20 条。 |

### 接线和发布边界

- Windows 侧栏内嵌详情、自绘标题栏、托盘、悬浮桌面歌词、选普通下载目录和缓存目录的设置均有桌面入口。手机继续使用 SAF 选音乐源、应用私有的缓存／下载目录、MediaStore 导出和系统媒体通知。共用的音量、缓存、歌词、队列与扫描修复从 `main` 直接验证即可。
- 阶段 4（加密、仅本机歌单、投递箱分段 / 快照 / 合并、`roots` 实体与 `root:` 身份、Dart 引擎、同步向导 / 设置卡 / 歌单「仅本机」界面）代码已全部落地，**真机验收还没做**——步骤见「待人工验收」第 10 条，状态见「多源音乐库阶段 4」那一节；阶段 5 的百度网盘代码也落地了（见下面「阶段 5」一节，要用户先注册应用）；阶段 6 收尾按 design.md §19.16 推进。当前 `yinxiad` 配对、资料同步及歌单「随身携带」是现有可选路径，按 §6.7 和 §17.5 验证。
- 开发机环境看 `AGENTS.md`，Android 配套 SDK、Gradle、JDK 和 Pub 缓存在 D 盘。`pwsh -File tools/build-android.ps1` 成功后将三种 APK 放到 `G:\YinXia\Android`；调试只装当前设备架构，发布前再用正式签名覆盖升级。签名材料沿用 §18.10，避免在仓库、日志或交接文档写入密钥。
- 自动化起点：`app/test/ui/app_shell_mobile_test.dart`、`player_bar_test.dart`、`downloads_page_test.dart`，以及 `test/features/sources/`、`test/features/downloads/`、`test/platform/android_storage_test.dart` 和 `test/playback/player_service_test.dart`。模拟器优先做权限/导航验收，GMS 授权、锁屏／外设、切网、SD 卡与通知优先用真机。手机版从 `v0.3.0` 起随标签一起发（`v0.2.0` 只发了 Windows，别拿它的标签装手机）；以后发新版照旧递增构建号。

## 多源音乐库阶段 1

- 入口是「设置 → 音乐源」。可连接 WebDAV，选远程文件夹入库，手动重扫和取消。旧本地目录仍由原卡片管理。阶段 1 的实现、缺省与限制在 design.md §19.16 落地注。
- **待人工验收**。Windows 与 Android 各挂一个 DSM WebDAV 文件夹，至少 500 首，覆盖中文路径、MP3、FLAC、M4A、自签 HTTPS。看标签、目录和内嵌封面，播放时拖到前中后并切换曲目。Android 另验 libmpv 的回环地址和切后台续播。
- **待人工验收**。断开 WebDAV 后播放列表内的远程歌曲，确认提示并跳下一首。恢复连接后只改动少量文件，重扫核对增量计数。取消扫描和目录读取途中断开连接时，已入库曲目应保留。
- 本机已编译 Windows runner 的凭证通道源文件，以及 Android 的 Kotlin 源文件。整包构建和设备验收还待完成。Dart 分析无问题，Flutter 测试 560 项通过。C++ 回归 600 项通过，另有本机 mDNS 组播应答用例失败。
- 后续依 §19.16 推进缓存、选源与去重。Google Drive 及百度网盘的账号、作用域、端点和机型实测见 §19.18。
- 用户目前可以配合 Windows 侧网盘测试，Android 暂不可验，NAS 当前不在局域网。WebDAV 真机验收保留待办。Windows 可先验证网盘接入前的 API 授权、列目录、分段读取和刷新令牌；这些结果记入 §19.18。
- 用户明确要求 Windows 与 Android 都支持直接播放 Google Drive。两端共用选目录、远程扫描和区间播放，按各自平台授权。Windows 真实账号预验已由用户于 2026-12-03 完成：OAuth 授权、指定文件元数据读取、1024 字节分段读取（HTTP 206）和即时 refresh token 续期均成功；refresh token 的 7 天有效性仍待后续复测。
- 项目 `yinxia` 的 OAuth Audience 为 External / Testing，已获授权的测试用户 已添加。用户控制台截图显示 1 名测试用户；本机 Desktop OAuth JSON 的 `project_id` 也核对为 `yinxia`。预验脚本与用法在 `tools/drive_probe.py`、`tools/README.md`。
- 测试用的是用户提供的文件。脚本没有落盘 token。当前受限会话可解析 `google.com` 且 ping 成功，但公网 TCP 443 被 Windows 执行环境以 WinError 10013 拒绝；成功的 HTTPS / OAuth 结果来自用户在其正常 Windows PowerShell 中运行脚本。
- 阶段 2 正在实现：group_key 规范化 / 回填、去重查询、同组候选选源、专辑 / 艺术家去重、分组收藏，以及 `cache.*` FFI（LRU、钉住、清理、限额）和 Dart 离线下载 / 播放优先 / 缓存 UI 已落代码。核心缓存、分组及聚合用例通过；`[repo_favorites]` 分组收藏用例通过（48 assertions / 8 cases）；离线缓存用例已新增，相关生产 / 测试 Dart 文件静态分析通过。最近一次全量核心测试为 604 项，CTest 记录 5 个本机环境失败（4 个 Windows 深路径 / 临时目录用例、1 个 mDNS 组播用例）；定向核心测试通过。在受限会话中，使用 `app/.dart_tool/refactor-flutter` 作为 FLUTTER_ROOT，APPDATA 和 LOCALAPPDATA 指向仓库 build 下的临时位置，PUB_CACHE 指向 `build/sources-pub-cache`。在 app 目录直接用 Dart 执行该 Flutter 副本的 `bin/cache/flutter_tools.snapshot --no-version-check test --no-pub`。先构建 `yinxia_core` 共享库目标并设置 YINXIA_CORE_LIB 和 MinGW PATH。全量 Flutter 测试 562 项通过，含音乐源 7 项。完整播放、断网及缓存淘汰仍需端到端 / 人工验收。

## Google Drive 阶段 3

- 阶段 3 已接 Windows Google Drive。测试版从「设置 → 音乐源 → 连接 Google Drive」导入原桌面 OAuth JSON，在系统浏览器授权后，点账号右侧「添加远程文件夹」，选择含音频的目录。Windows 实机已确认真实账号授权和通过链接挂载 Computers 下的 music 后扫描成功；直接播放、拖到中段和重开后续播仍待验收。Android 授权、代理设置、CI 内置客户端和 Testing 模式长效续期仍待验证或实现，见 design.md §19.16、§19.18。

- 实机曲库中可查到通过链接挂载的 `music`，已入库 5 首。全量 Flutter 565 项通过，包含当时新增的 3 项 Drive 用例。核心远程扫描与缓存定向测试共 117 项断言通过。
- 2026-12-03 提交前在正常开发机环境按 `AGENTS.md` 的命令复验：`ctest` 605 条全过（此前记的 5 个本机环境失败没有复现），`flutter analyze` 无 issue，`flutter test` 567 条全过。这一轮拆成四个提交：`chore(build)` 构建目录整理脚本、`feat(core)` 核心、`feat(sources)` App 接入、`style(test)` 一个测试文件的格式化。这次只跑了上面三项，Windows / Android 整包构建和各项人工验收照旧待办。

- Windows 窗口恢复：最小化后自动刷新自绘边框。自绘和系统标题栏的窗口脚本均通过，用户确认新版最小化再恢复可以正常操作（design.md §7.1）。
- 普通下载与离线缓存分开。Windows 设置页可选择普通下载目录，重启生效；缓存仍在应用数据 `cache/audio`，默认播放时后台缓存，再次播放优先读本机。下载路径通过 UTF-8 在 Dart 和核心之间传递。
- 2026-12-04 提交前复验：`ctest` 605 条全过，`flutter analyze` 无 issue，`flutter test` 579 条全过（另有 1 条原生 mpv 回归 `audio_backend_test` 缺省跳过，设 `YINXIA_MPV_TEST_LIB` 指向随包 `libmpv-2.dll` 后单独跑过，通过）。这一轮拆成五个提交：`fix(playback)` 关闭 libmpv 的字幕自动探测、`fix(core)` 下载路径按 UTF-8 传、`feat(sources)` 下载 / 缓存目录与曲库曲目下载、`feat(ui)` 唱盘播放页、`chore(app)` Windows 图标。这次只跑了上面三项，Windows / Android 整包构建和各项人工验收照旧待办。
- 2026-12-04（午后）提交前复验：`ctest` 605 条全过，`flutter analyze` 无 issue，`flutter test` 582 条全过（另有 1 条原生 mpv 回归缺省跳过）。这一轮两个提交：`feat(core)` 扫描白名单补 MP1 / MP2 / DSF、`feat(playback)` 淡入淡出改为开播和继续前先静音再渐强，暂停 / 切歌 / 退出前先渐弱，Windows 缺省开（design.md §6.3）。淡入淡出的实际听感和 DSF 能否出声没有人工验过，整包构建照旧待办。
- 2026-12-04（傍晚）Android Google Drive 授权落地（design.md §19.16「阶段 3 Android 授权」）：`flutter analyze` 无 issue，`flutter test` 623 条全过（新增 `google_play_auth_test.dart` 7 条、`account_repository_google_play_test.dart` 7 条，另有 1 条原生 mpv 回归缺省跳过）；Kotlin 用 `gradlew.bat :app:compileDebugKotlin` 在开发机编过。**没验证的**：Android OAuth 客户端还没在 Google Cloud 注册（要用户做），授权、过期续取、撤销、换账号、无 GMS 机型都还没上真机；APK 整包靠 CI。只验 Kotlin 能不能编：在 `app/android` 下跑 `./gradlew.bat :app:compileDebugKotlin`，首次要下依赖，之后约 10 秒。

## 多源音乐库阶段 4：投递箱同步（2026-12-04，代码全部落地，待真机验收）

- **现在到哪了**：阶段 4 的六步全部提交——加密与逻辑时钟（`170fddc`）、迁移 006 + 仅本机歌单（`729979e`）、投递箱核心（分段 / 快照 / 合并、元信息文件、发布进度、对端台账、换设备 id，16 个 FFI 方法）、`roots` 实体与 `root:` 身份（迁移 007）、Dart 常量 / 模型 / 配置 / 布局（`bf82f59`）、Dart 引擎 + 触发 + 创建 / 加入（`1b5dfaa`）、界面（同步向导 + 设置卡改版 + 歌单「仅本机」，最新提交）。每一步的规则和取舍在 design.md §19.10.3 / §19.10.5 / §19.10.6 / §19.10.8 / §19.10.10 / §19.11 / §19.14 的落地注，总览在 §19.16「阶段 4 代码完成」。
- **远程根现在会跟着同步**：别的设备能看到这台设备挂了哪些远程文件夹（WebDAV / Google Drive 的路径 + 是哪个账号，**不带密码和令牌**），本机有同一个账号就直接可用（`ready`），没有就标 `needs_auth`。接收方没挂那个根时，收藏先按 `root:<rootId>:<path>` 找，找不到退回原来的三级身份。同一个文件夹在两台设备上各挂了一次（两个 id）时，id 小的那个赢，另一边会改过来。
- **Dart 引擎能做什么**（`features/sync/mailbox_engine.dart`，细节见 design.md §19.10.10 落地注）：勾了「用于同步」的 WebDAV 账号各算一个同步位置，每个位置独立记发布进度，一个连不上不影响别的；库被还原过（位置上的分段比本机新）自动换设备 id 重发；自己目录里分段超过 64 个或 2 MB 自动合快照、删被覆盖且对端都读过的旧分段；本机改了收藏 / 歌单 / 播放记录 10 秒后自动同步，App 回前台也同步；全部位置连不上连续 3 轮 → `engine.unreachable`（设置卡变黄）。密钥存在系统凭证存储（id `sync-mailbox-key`，连同 `library.json`），启动时取出来交给核心。
- **界面怎么用**（design.md §19.14 落地注）：设置 → 「同步」卡顶上三选一「关闭 / 网盘同步 / 自建服务器」；选「网盘同步」→「启用同步」开向导：勾同步位置（能写的缺省勾上）→ 位置上没有同步库就「创建」（口令 ≥ 8 位输两遍），有一套就「加入」（输那个口令）→ 完成后 5 秒跑第一轮。之后卡上显示本机名称、上次同步、每个位置 ✓ / ✕、设备列表（可隐藏）、「本机播放记录不上传」、自动同步、「同步位置…」（改勾选）、「重新创建同步库」（忘了口令）、「退出同步」。音乐源页账号行的 ⋯ 也能直接勾「用作同步位置」。歌单新建对话框有「仅本机（不同步到其他设备）」，歌单菜单有「设为仅本机 / 开始同步」，仅本机的歌单在侧栏和详情头部带小锁。老用户已配对 yinxiad 的升级后模式按「自建服务器」算，配对 UI 在卡里「高级」那一栏，行为不变。
- **Google Drive 能当同步位置了**（2026-12-04 夜，design.md §19.5.2 落地注）：`gdrive_provider.dart` 会读写应用数据目录（同步库在 `appDataFolder/yinxia-sync`，按名字一层层找 / 建；新建走 multipart，同名再写覆盖，同名多份只留最新）；桌面授权和 Android 的 `GoogleAuthBridge.kt` 都多申请 `drive.appdata`。**升级前连的 Google 账号要重新授权一次**：老的 refresh token 只带 `drive.readonly`，凭证里没有 `scopes` 标记的账号在向导里灰着、写明「需要重新授权」，到「音乐源」点「重新授权」即可（Android 没有这个问题，Google Play 服务自己补新 scope）。音乐文件夹那一侧照旧只读。**没验证的**：没对真的 Google Drive 写过一个字节（用例是回环假服务 `test/features/sources/fake_drive_server.dart`）；Google Play 服务的增量授权没上真机；Kotlin 用 `gradlew.bat :app:compileDebugKotlin` 在开发机编过，整包仍靠 CI。
- **刻意没做**（design.md §19.14 落地注末尾）：「清理旧同步数据」按钮；「<设备> 只用了 <位置>」的提示；「加入歌单…」里就地新建的入口没有「仅本机」复选框。
- 2026-12-04（夜）提交前复验：`ctest` 638 条全过，`flutter analyze` 无 issue，`flutter test` 642 条全过（新增 `mailbox_engine_test.dart` 5 条、`sync_trigger_test.dart` 3 条、`sync_providers_test.dart` 1 条、`sync_scheduler_test.dart` 多 1 条；另 1 条原生 mpv 回归缺省跳过）。
- 2026-12-04（界面提交前）复验：`flutter analyze` 无 issue，`flutter test` 654 条全过（新增 `sync_wizard_test.dart` 8 条、设置卡 2 条、歌单「仅本机」2 条；另 1 条原生 mpv 回归缺省跳过）；核心没改，`ctest` 没重跑。顺手修了两处用例抓出来的问题：`ExpansionTile` 的页存储和设置页 ListView 的 key 链撞上（展开「高级」后卡里的输入框会崩）、`SyncScheduler` 启动时那 5 秒的一次性定时器 `stop()` 不取消。**没验证的**：界面只在 widget 用例里跑过，没有在真窗口里看过；引擎只对着内存网盘和真核心跑过，没有对真实 WebDAV 跑过；整理（合快照删旧文件）的分支没有用例（要凑 64 段或拨 30 天时钟）；Windows / Android 整包没编。验收步骤见下面「待人工验收」第 10 条。
- 2026-12-04（夜，Google Drive 当同步位置）复验：`flutter analyze` 无 issue，`flutter test` 659 条全过（新增 `gdrive_provider_test.dart` 3 条、`account_repository_google_play_test.dart` 1 条、`mailbox_engine_test.dart` 1 条；另 1 条原生 mpv 回归缺省跳过）；Kotlin 用 `gradlew.bat :app:compileDebugKotlin` 编过；核心没改，`ctest` 没重跑。

## 多源音乐库阶段 5：百度网盘（2026-12-04，代码完成；没有应用凭证，一行都没对真接口验过）

- **现在到哪了**：百度网盘当音乐源 + 同步位置的代码全部落地（design.md §19.5.3 落地注、§19.16「阶段 5」）：核心认百度账号和根（`bdde557`）；Dart `baidu_provider.dart` / `baidu_auth.dart` / `build_secrets.dart`、`AccountRepository.connectBaidu`、令牌续期（refresh_token 一次性，换到新的先落盘）、音乐源页「连接百度网盘」+ 用户码对话框、原生 `openUrl`（Windows + Android）、构建期配置（`app/dart_defines.local.json`，CI 走 secrets）。
- **和设计初稿不一样的地方**：上传走 `locateupload` + 单步 `pcs/file?method=upload`（不是 precreate 三步）；`listall` 用不透明 `cursor` 翻页；二维码没渲染（用户看用户码手输）；移除账号不调开放平台的撤销接口。
- **用户要做（不然入口是灰的）**：到 pan.baidu.com/union 建一个应用（要实名认证；要当同步位置的话确认应用有上传权限），把 AppKey / SecretKey / 应用名填进 `app/dart_defines.local.json`（照 `dart_defines.example.json` 的键名；这个文件不进仓库），再用 `tools/build-windows.ps1` / `tools/build-android.ps1` 重新打包。没带这个文件的构建里「连接百度网盘」禁用并写「此构建未配置」。CI 要在仓库 secrets 里配 `YINXIA_BAIDU_APP_KEY / YINXIA_BAIDU_SECRET_KEY / YINXIA_BAIDU_APP_NAME`。
- 2026-12-04 提交前复验：`ctest` 640 条全过（新增百度账号 / 根校验 2 条），`flutter analyze` 无 issue，`flutter test` 686 条全过（新增 `baidu_provider_test.dart` 11 条、`baidu_auth_test.dart` 4 条、`account_repository_baidu_test.dart` 10 条、音乐源页 2 条；另 1 条原生 mpv 回归缺省跳过）；Kotlin 用 `gradlew.bat :app:compileDebugKotlin` 编过。**没验证的**：全部——设备码授权在真浏览器里能不能走通、`listall` / dlink / 上传的真实行为、频控数值、应用目录要不要显式建、非会员到底多慢，都要有应用凭证 + 真账号才能试；Windows / Android 整包没编（`desktop_host.cpp` 只改了 `openUrl` 那一段，CI 的 windows.yml 会编）。

## iOS 端（2026-12-08 开工，阶段 0「打通编译」已完成，下一步是阶段 1）

规划、已定的做法、构建方法和每一步的落地注都在 design.md §20（iOS 这条线的唯一入口）；需求依据是 requirements D14。这里只记「现在到哪了、接下来谁做什么」。

- **约束**：开发者手上没有 Mac、没有 iPhone。iOS 的代码在这台开发机上编不了，只能推上去让 `.github/workflows/ios.yml` 在 GitHub 的 macOS 机器上编（一轮约十七分钟），所以改动要攒着推；**真机上的每一步都由用户来做**。
- **安装方式**：CI 只出**未签名**的 IPA，用户在 Windows 上用 Sideloadly 或 AltStore 拿免费 Apple ID 重签后安装，每 7 天重装一次（步骤在 design.md §20.3）。Apple ID 和密码只输进那个工具，不进仓库、不进聊天。
- **现在到哪了**：阶段 0 **做完了**（2026-12-08 第十轮 CI 三档全绿，`a7d486c`）：`ipa` 出未签名的 IPA（`yinxia-<版本>-ios-unsigned-ipa`，约 14 MB）；`core-tests` 在 iPhone 模拟器里跑完核心的全部单测（627 条，含一次真的 HTTPS 握手）；`simulator` 把 App 装进模拟器启动 30 秒后进程还在，截图是手机布局的音乐库页。这一版还**没有任何 iOS 的原生桥接**：不能从「文件」导入音乐、没有锁屏 / 耳机控制、存不住密码，能看的只是界面起得来。已经顺手改好的：离线缓存上限在手机上的缺省值 2 GiB 现在对 iOS 也生效（`app_config.dart` 的 `cacheMaxBytes`，以前只认 Android）；`yx_init` 在非 Windows 平台上忽略 SIGPIPE。
- **用户要做（现在就可以）**：「待人工验收」第 22 条——装到 iPhone 上看能不能起来、7 天后重装一次看数据还在不在。
- **下一步（design.md §20.1 的阶段 1）**：Swift 写系统播放控制（`AVAudioSession` + `MPNowPlayingInfoCenter` + `MPRemoteCommandCenter`，对照表在 design.md §20.4 第一行）、「添加音乐文件夹」改成从「文件」App 选文件夹并复制进沙盒、Dart 侧的 Android 分支按 design.md §20.5 放行 iOS。iPad 不单独开发（design.md §20.1）。

这一轮从「界面像网易云」开始，一共六个提交，都在 `main` 上：

| 提交 | 做了什么 | 缺省 |
|---|---|---|
| `d5090aa` | 界面按网易云音乐桌面端重排：配色 / 字号 / 组件主题，左侧分组导航 + 顶栏搜索，三段式播放栏，所有歌曲列表共用一套行和表头 | — |
| `8af1dad` | **修掉一个 v0.1.0 就有的闪退**：有读屏 / 自动化类程序查询窗口的机器上，启动后第一次改窗口大小进程就没。原因是两个滑块落进同一个语义节点（§15.8） | — |
| `3fd2c13` | 自绘标题栏（Windows）：窗口没有系统标题栏，搜索 / 主题 / 设置 / 窗口按钮在同一条上 | 开 |
| `f346d8d` | 桌面悬浮歌词（Windows）：置顶透明小窗显示正在唱的一句，逐字变色，可拖动、可锁定（§7.8） | 关 |
| `03d0fe4` | 修标题栏拖不动：Flutter 的子窗口要在顶栏空白处和窗口四边让路给最外层窗口 | — |
| `70f4920` | 修上面那条带来的副作用（播放页等整页上的返回按钮点不动）；播放栏「词」改成开关桌面悬浮歌词 | — |

当天晚上另有一批重构（换模型之后做的，检查后代为提交；五个提交一起验证：C++ 598 条、Dart 555 条全绿，Windows 程序能编译，真窗口检查脚本通过）。各自的落地注在 design.md 对应章节：

| 提交 | 做了什么 | 落地注 |
|---|---|---|
| `0d506a3` | 下载收尾：最后一块数据到达时碰到取消 / 暂停 / 整组删除不再误入库，暂停后继续复用已下载的文件 | §6.5 |
| `88d3d31` | 同步：拉取改为整页事务（失败整页回滚），合并重叠的同步请求，解除配对后旧请求写不进库 | §6.7 |
| `74654f1` | 播放状态机：快速连点切歌时旧后端的事件不串进新曲，断点按提交顺序落盘，歌单里重复的歌切模式后不跳位 | §6.3 |
| `ffda9a1` | 批量查曲目（`library.tracks.getMany`）：收藏 / 最近播放 / 歌单详情不再逐首查询；设置页拆成三张独立的卡 | §12.1 |
| `12f1201` | 桌面悬浮歌词拖动修正：透明像素会被鼠标穿透的问题，以及拖动中换行把窗口拉回原处的问题 | §7.8 |

**多源音乐库 + 无服务器同步的设计见 design.md §19**。需求编号和决议见 requirements.md D9–D12、4.7、4.8 与第 8 章。后续实现按 §19.16 分阶段推进，缺省决策查 §19.2，适配器动手前核 §19.18。

**这几样都是用户在真机上试出来的问题，代码已改，但用户还没来得及确认修好了。** 接手后如果用户继续报问题，先看下面对应的落地注：

1. 标题栏：拖动、四边缩放、双击最大化、右键系统菜单、贴边分屏——这些要真的动鼠标，自动化检查覆盖不到「鼠标按下之后」那一段，只能由用户确认（design.md §7.1 落地注里「Flutter 视图要让路」一条）。
2. 盖在首页上面的整页（播放页、专辑 / 歌单详情）：返回按钮和右上角的按钮要能点（同一条落地注里「上面盖着别的页面时，整条顶栏让出来」）。已知限制：在这些页面上拖不动窗口。
3. 桌面悬浮歌词：点播放栏的「词」开关；画面本身只用临时的演示代码看过，真的跟着歌走、拖动、右键菜单、锁定后鼠标穿透都没在真机上验过（§7.8）。

真窗口上的自动检查是 `app/tool/window_frame_check.ps1`（改了 `windows/runner/window_frame.*`、`floating_lyrics.*` 或升级 Flutter 之后跑一遍；**用户开着音匣的时候不要跑**，新实例会把位给它、把它的窗口弹到前面）。

**建议的下一步**（等用户确认上面三样没问题之后再挑）：

1. **多源音乐库与无服务器同步（design.md §19）**：按 §19.16 分 6 个阶段落地（阶段 1：存储源层 + WebDAV + 远程扫描 + 本机媒体代理；阶段 2：多源去重 + 离线缓存；阶段 3：Google Drive；阶段 4：加密投递箱同步 + 仅本机；阶段 5：百度网盘；阶段 6：收尾）。
2. 界面还差几项才像网易云：缺省主题改浅色（一行，等用户点头）、歌单真实封面、单击选中 / 双击播放 / 右键菜单、手机布局按网易云手机端重排——见下面「3c」。
3. 发新版本：这轮有一个闪退修复和两个新功能，攒够之后升 `app/lib/app_version.dart`、打 `v*` 标签。
4. 其余待办（均衡器要换 libmpv、可选的 `yinxiad` / NAS Web 前端等）在下面「剩余工作」里。

## 已完成

| 范围 | 状态 | 在哪看 |
|---|---|---|
| M0–M6（文档、骨架、音乐库、播放、收藏/歌单/最近播放、在线 + 下载、转码） | ✅ 端到端可用 | design.md §11 进度段 |
| M7 打磨：日志导出 / 崩溃落盘 / 启动崩溃提示、§7.5 快捷键、本地歌词、托盘 + 单实例、媒体键 + SMTC、下载页存储占用 + 按专辑删除 | ✅（剩真机验收，见下） | §7.2/§7.4–§7.7 落地注 |
| M8 Android：SAF 选目录、竖屏布局、后台播放 / 通知 / 耳机键 / 返回键退后台、日志分享、HTTPS 下载（Mbed TLS）、仅 Wi-Fi 下载、release 签名、CI 出 APK | ✅（剩真机验收） | §18.5–§18.11 |
| M9 打包：图标生成器、Inno Setup 安装包、CI 静默装卸冒烟、Release 发版 | ✅ | §9.2 落地注 |
| 全库代码评审（换模型前写的代码） | ✅ 已修完 | §12.1 |
| **P1 已做**：多曲源聚合 + Internet Archive（FR-2.4/2.7）、Walkman 导出预设（FR-3.13）、倍速 0.5×–2×（FR-5.3）、导出到系统可见目录（FR-3.8）、存储占用 + 按专辑删除（FR-3.6）、仅 Wi-Fi（FR-3.7）、耳机拔出 / 来电暂停（FR-5.6） | ✅ | §6.4、§6.6、§6.3、§7.2/§18.12、§18.7 |
| **L1 同步第一版（2026-12-01）**：核心合并逻辑（`core/src/sync/`，LWW + 挂起队列 + 三级身份）、`yinxiad` 纯 HTTP 中枢（`server/`）、Dart 客户端 + 设置页「同步」卡 | ✅ 代码 + 单测；**没在两台真机上跑过** | §6.7 落地注、§14.9、§15.6、§17.5 |
| **歌词增强 + 在线歌词（2026-12-01 晚）**：本地没有带时间轴的歌词时按顺序问 QQ 音乐 → LRCLIB（磁盘缓存、「重新搜索」、桌面端「保存到歌曲旁边」，设置页「歌词」卡）；译文 / 音译行小一号跟着原文一起点亮；带逐字时间的行按字上色 | ✅ 代码 + 单测；对真接口跑通过（`app/tool/lyrics_probe.dart`）；**界面没在真机上看过** | §6.2「歌词」「在线歌词」、§7.1 落地注、§13.6 |
| **界面按网易云音乐重排（2026-12-02）**：配色 / 字号 / 组件主题整套换成网易云的令牌（主色 `#FF3A3A`、蓝灰白底、紧凑字号）；桌面壳改成「左侧分组文字导航（歌单直接列在里面）+ 顶栏搜索 / 主题 / 设置」；播放栏三段式 80 高；「专辑 / 艺术家 / 文件夹」收进「本地音乐」的页内标签；所有曲目列表共用一张表（带小封面、悬停浮起），我喜欢的 / 最近播放 / 歌单详情有了歌单式的大头部 + 「播放全部」 | ✅ 代码 + 单测；**各页渲染成图逐张看过，没在真机上点过** | §7.1、§7.2、§7.3 三条落地注 |
| **自绘标题栏（2026-12-02，Windows，缺省开）**：窗口没有系统标题栏，标志、搜索框、主题 / 设置、最小化 / 最大化 / 关闭在同一条上；拖动 / 双击最大化 / 右键菜单 / 贴边分屏仍由 Windows 做，设置页「桌面」卡可关。**顺带修了一个 v0.1.0 就有的闪退**：有读屏 / 自动化类程序查询窗口的机器上，启动后改窗口大小进程直接没（两个滑块落进同一个语义节点 → 引擎的无障碍树建坏） | ✅（交互项待验收，见第 8 条） | design.md §7.1 落地注、§15.8 |
| **桌面悬浮歌词（2026-12-02，Windows，缺省关）**：照网易云的桌面歌词——置顶透明的小窗显示正在唱的一句，逐字变色，可拖动、可锁定（锁定后鼠标穿透）、右键菜单切单 / 双行和字号；不占任务栏、不抢焦点、播放器缩到托盘后还在。设置页「歌词」卡和播放页标题栏都有开关 | ✅（交互项待验收，见第 9 条） | design.md §7.8 |
| **导入性能：同一张封面只让一个 worker 写（2026-12-08）**：起因是「导入 1000 首歌会不会卡」。实测按专辑存的库（封面同专辑共用）首次导入 1000 首要 2.7–3.0 秒，其中六成是几个扫描线程各自把同一张封面解码、落盘了一遍；改成 `CoverCache::put` 按 cover_id 排队 + 一批文件按目录交错派给 worker 之后是 0.72–0.84 秒。导入在后台线程上跑，界面线程最长被挡的一下（等一批 200 条的写库事务）从 8–14 ms 降到 2 ms 以内 | ✅ 代码 + 单测 + 基准；**没测**：机械盘冷缓存、Android 真机、正式版（AOT）的帧时间 | design.md §6.1「实测」、§14.5 落地注「同一张封面只让一个 worker 写」、§13.1 |

## 待人工验收（代码已完成，需要用户在真机上看/听）

1. **M7**：连续播放 100 首无中断；万首曲库滚动 60fps（冷启动 <2s 已测，约 0.6s）。
2. **Android**：design.md §18.11 的六条清单，以及 §18.12 导出到公共 Music 后在系统「文件」/别的播放器里能看到、重复导出不产生 `(1)` 副本。
3. **桌面导出**（FR-3.8）：下载页专辑组头「导出到…」→ 选目录 → 生成 `<目录>/<艺术家>/<专辑>/`，带 `.license.json`。
4. **倍速**：播放栏 / 播放页标题栏选 1.5×，变速不变调，重启后保持。
5. **同步（2026-12-01 新）**：一台机器跑 `yinxiad --data <dir> --port 8720 --pair`（或 `--music <dir>` 让它自己也有库），两台设备设置页「同步」填地址 + 配对码 → 配对 → 立即同步；验：A 收藏 / 建歌单 → B 同步后出现；B 取消收藏 → A 同步后消失；断网重连不丢不重。
6. **在线歌词（2026-12-01 晚）**：放一首本地没有 `.lrc` 的歌、打开播放页 → 1–4 秒后出歌词，底部写「歌词来自 QQ 音乐」（英文歌多半来自 LRCLIB）；英文歌看译文行是不是小一号跟在原文下面；找一份带 `<mm:ss.xx>` 逐字标记的 `.lrc`（或 LRCLIB 上有的歌）看逐字上色是否顺滑、暂停时不乱跑；点「重新搜索」「保存到歌曲旁边」各试一次（保存后再进播放页应该不再有出处栏）；Android 上同样走一遍（手机上没有「保存到歌曲旁边」）。设置页「歌词」卡关掉在线后，没歌词的歌不再联网。
7. **新界面（2026-12-02）**：开着看一遍——深浅两套（顶栏右边第一个按钮切）下各页有没有对比度不够、挤爆、错位的地方；顶栏搜索框打字会自动跳到「本地音乐 > 歌曲」、Ctrl+F 聚焦它；侧栏「歌单」组的「+」能新建、点歌单名进详情；歌曲行悬停浮起、点行播放、正在播的那行序号是小音柱；歌单详情里拖拽手柄还能拖；播放栏 1280 宽以下中段不挤（最窄 900 宽时左右两段各只有约 160）。Android 那套布局没改结构，只换了色，顺手看一眼。
8. **自绘标题栏（2026-12-02）**：拖顶栏空白处能挪窗口、双击最大化 / 还原、右键出系统菜单、拖到屏幕边缘能贴边分屏、`Alt+Space` 照常；右上角三个按钮的悬停效果、「关闭」是红底白叉；最大化后铺满屏幕（不盖任务栏），中间的按钮变成「还原」；窗口四角和四边能拉伸。设置页「桌面」卡把「自绘标题栏」关掉，回到系统标题栏，再打开。缩放过窗口之后 App **没有闪退**（这是修掉的那个老毛病）。用过高分屏的话顺手看一眼清不清楚。
   再进到播放页、专辑详情这类整页上：返回按钮和右上角的按钮都要点得动（这些页面上拖不动窗口是已知的）。播放栏中间的「词」按钮要能直接开关桌面悬浮歌词（不再跳到播放页；播放页改为点封面 / 歌名进入）。
9. **桌面悬浮歌词（2026-12-02）**：点播放栏中间的「词」（也可以用设置页「歌词」卡的「桌面悬浮歌词」开关，或播放页右上角的「桌面歌词」按钮），放一首带歌词的歌——屏幕下方居中处出现正在唱的一句，唱过的字变红；拖得动；双击它锁定，之后在别的程序上点得穿过去，用播放页的锁按钮或设置页的「锁定桌面歌词」解开；右键菜单能弹出、选了之后能收起（点菜单外面也要能收起）；双行显示、字号三档、关闭都管用；换歌、暂停、间奏时的表现（间奏时什么都不显示）。没在播的时候点「词」，底部会提示要有带歌词的歌才显示。
10. **投递箱同步（2026-12-04，design.md §19.16 阶段 4 的完成标准）**：先在两台设备（Windows 电脑各一也行，Windows + Android 更好）的「设置 → 音乐源」里连同一个 WebDAV（DSM 自带的 WebDAV Server 就行），最好再连第二个位置（另一台 NAS / 另一个账号）。然后：
    - A：设置 → 「同步」→ 选「网盘同步」→「启用同步」→ 勾位置 →「创建」：口令两遍 → 5 秒后「上次同步」有时间、位置一行 ✓。B：同样选「网盘同步」→「启用同步」→ 勾同一个位置 → 应该直接进「加入」→ 输同一个口令。
    - A 收藏一首 / 新建歌单 / 拖歌单顺序 → B 点「立即同步」→ 一轮内出现；B 取消收藏 → A 同步后消失。**口令故意输错**：B 停在「加入」并提示「口令不对」，位置上不留下任何东西。
    - 关掉一个位置（NAS 关机或账号离线）：另一边仍能同步，卡上那一行显示「连不上：…」；两个都关、点三次「立即同步」→ 整张卡变黄并有一行提示；恢复后下一次同步黄色退掉。
    - A 把一个歌单「设为仅本机」→ 确认框 → B 上的副本还在，之后 A 再往里加歌 B 不变；A 的侧栏 / 歌单详情头部有小锁。A 再「开始同步」→ B 出现一个**新的**同名歌单（A 上打开着的详情页还停在这个歌单、小锁消失）。
    - 设备列表：B 的名字 / 平台 / 「上次出现」在 A 的卡上；点「不再显示这台设备」它收进「显示已隐藏的设备（N）」，「取消隐藏」能放回来。A 改「本机名称」→ B 上下一轮显示新名字。
    - 「退出同步」→ 确认 → 模式回「关闭」，B 不受影响；A 再「启用同步」勾同一位置 → 走「加入」。
    - 顺手看一眼：向导对话框在 1280×720 和手机竖屏下不挤；「高级」那一栏展开 / 收起后，卡里其他输入框还能正常打字（这是这次修掉的一个崩）；开着自动同步时两台机器放半小时，各改一点，看有没有重复 / 丢改动。
    - **没验过的**：Google Drive 当同步位置（代码已落地，但没对真的 Google Drive 写过；验的时候桌面升级前连的账号先在「音乐源」里「重新授权」，再看向导里能不能勾上）；对真实 WebDAV 的整理（合快照删旧文件，要 64 段以上或放 30 天）。

11. **百度网盘（2026-12-04，design.md §19.16 阶段 5；先按上面「阶段 5」那一节配好应用、重新打包）**：「设置 → 音乐源 → 连接百度网盘」→ 对话框里出用户码、浏览器自动打开 `https://openapi.baidu.com/device`（没自动开就手动打开）→ 登录网盘、输入用户码、确认 → 对话框自己关掉，账号列表里出现网盘名 + `/apps/<应用名>`；「添加文件夹」从应用根往下点（网盘里得先有 `/apps/<应用名>` 这个目录，里面放几首歌），扫描完成后的提示多一句限速说明；播放一首看能不能出声、有多慢；右键「缓存到本机」再播。Android 上同样走一遍。再试：账号菜单「重新授权」时换另一个百度账号 → 被拒；「用作同步位置」→ 同步向导里能勾上它（**应用要有上传权限**，不然会报不支持）；把网盘里的 `yinxia-sync` 目录删掉再同步一轮 → 自己重建。**没验证的**：以上全部。
12. **内置 QQ 音乐下载器的粘贴（2026-12-07 修，design.md §6.5 落地注）**：在 Edge 的开发者工具里复制请求头里的 Cookie 值 → 音匣「下载」页点「打开下载器」→ 窗口一出来就按 `Ctrl+V`（不用先点输入框）→ Cookie 出现在认证输入框里 → 按回车，下面出现登录成功的提示；再按 `Tab` 把焦点移到别的输入框按 `Ctrl+V`，应该贴进那个框；剪贴板里没有文字时按 `Ctrl+V` 出提示。这个窗口里**鼠标点不了**按钮（传统控制台），按钮用 `Tab` + 回车；用鼠标拖选过文字的话按 `Esc` 恢复。**没验证的**：用户亲手按键（我是往自己的测试窗口的控制台里写入按键记录验证的），以及真实的 Cookie 内容。
13. **内置 QQ 音乐下载器的登录和搜索（2026-12-07 修，design.md §6.5 落地注「随包的上游源码带两处补丁」）**：先关掉修复前打开的下载器窗口（它跑的还是旧代码），在音匣里重新点「打开下载器」→ 粘贴 Cookie、回车 → 应该提示登录成功（修复前这里报 `UnicodeDecodeError: 'gbk' codec`，原因是随包的 Node 管道按 GBK 读写而 Node 说 UTF-8）→ 搜一首中文歌名的歌 → 结果里歌名、歌手显示正常（修复前要么报同样的错，要么搜不到）→ 下载一首，默认音质是 FLAC；再选「MP3 (320kbps)」下一首，文件应该是 320k（修复前实际是 128k）。**没验证的**：以上真实账号的登录、搜索、下载（我只用随包的 Node 验了加解密管道两个方向都能过中文，没碰真实接口，也没有用户的 Cookie）。
14. **内置 QQ 音乐下载器里选下载目录（2026-12-07 加，design.md §6.5 落地注「下载目录可以用键盘浏览选择」）**：先关掉之前打开的下载器窗口，在音匣里重新点「打开下载器」→「下载目录」一行右边多了「选择目录」按钮（鼠标点不了，按 `Tab` 把焦点移过去再按回车）→ 出现文件夹列表：↑↓ 移动，回车进入文件夹，`Backspace` 回上一级，空格选中上方显示的当前目录；一直按 `Backspace` 到头是各个盘符 → 选中一个目录后，输入框和下面一行提示都变成新目录，新目录里多出 `Music`、`Lyrics` 两个子文件夹 → 下一首歌应该下到这里。`Esc` 关掉选择窗口时目录不变。**没验证的**：真实窗口里的按键和观感（我只在无窗口的测试会话里验过流程）。另外提醒：在下载器里改目录只对这一次运行有效；下载到别的目录后要入库，得在音匣里用「加入音乐库」加那个文件夹（对话框里的「扫描入库」扫的还是打开下载器时的目录）。
15. **内置 QQ 音乐下载器的批量下载（2026-12-07 修，design.md §6.5 落地注「批量下载：说清失败原因、一首失败不停整批、没有所选音质时降级」）**：先关掉之前打开的下载器窗口（它跑的还是旧代码），在音匣里重新点「打开下载器」→ 粘贴 Cookie、回车 → 搜「The Cranberries」，按 `Ctrl+A` 全选 20 首（见第 16 条），音质保持 FLAC，点「开始下载」→ 下载应该一路走完，不再停在《Dreams》上；结束时自动弹出「本次下载结果」，里面应该有若干首写的是「QQ音乐上没有这首歌的 FLAC 文件，已改下 320k MP3」（按公开搜索接口的结果，The Cranberries 前 20 条里约有 4 首在 QQ 音乐的服务器上没有 FLAC；《Dreams》连 320k 都没有，应该是「…FLAC、320k MP3 文件，已改下 128k M4A」），其余是「✅ … FLAC」；关掉结果窗口后按 `F9` 能再看一遍。再到操作那一行把「没有时自动降级」的勾去掉（`Tab` 移过去按空格）重下一遍：这几首应该记为失败并写明「QQ音乐上没有这首歌的 FLAC 文件」，已经下过的显示「之前已下载，跳过」。**没验证的**：真实账号对真实接口的下载（我没有用户的 Cookie，流程是用假接口在无窗口的测试会话里验的）；特别是「账号是会员、但服务器上没有这个文件」时接口的原话，目前靠搜索结果里的文件大小来判断。如果结果窗口里出现「❌ …」并且原因不是上面两种，把那几行（连同缩进的原始报错）发给接手的人。
16. **内置 QQ 音乐下载器的全选（2026-12-07 加，design.md §6.5 落地注「搜索结果可以一键全选」）**：先关掉之前打开的下载器窗口（它跑的还是旧代码），在音匣里重新点「打开下载器」→ 粘贴 Cookie、回车 → 搜一首歌 → 不用移动焦点，直接按 `Ctrl+A`：列表里的歌全部打勾，列表下面写「已选 20 首」，状态行写「已全选 20 首」→ 按 `Ctrl+D` 全部取消，状态行写「已取消全部选择」。「搜索结果」那一行的右边还有「全选 Ctrl+A」「全不选 Ctrl+D」两个按钮（鼠标点不了，按 `Tab` 把焦点移过去再按回车）。**没验证的**：真实窗口里的按键和观感（我只在无窗口的测试会话里验过流程和排版）。如果在这个窗口里按 `Ctrl+A` 没有任何反应，告诉接手的人换一个键，暂时用那两个按钮。
17. **导入一个上千首的库（2026-12-08 修了导入时的重复劳动，design.md §14.5 落地注「同一张封面只让一个 worker 写」）**：用新的构建（`v0.3.0` 的包里没有这个修复）→「添加音乐文件夹」选一个几百到上千首歌的目录 → 侧边栏底部出现「扫描中 n/m」和进度条，期间窗口能拖、能点 → 扫描结束后歌曲列表出现，专辑 / 艺术家 / 文件夹里都有内容，封面正常显示 → 趁扫描还没结束时滚动歌曲列表，应该滚得动。预期：按专辑存的库 1000 首在 1 秒内扫完（机械盘会慢一些），每首歌各带一张不同封面的库大约 3 秒。**没验证的**：真实窗口里的观感（我只在无窗口的测试里量了耗时和帧时间）、机械盘、Android 真机。
18. **Android：在线曲源下载的歌进曲库（2026-12-08 修，design.md §6.5 落地注「下载目录不在任何音乐目录之下时」、§18.8）**：用新的构建（`v0.3.0` 的包里没有这个修复）→「发现」里给一首在线歌点下载 → 下完后不用再做别的，「音乐库 → 歌曲」里就有这首歌 →「我的 → 设置 → 音乐目录」里多出一行，图标是下载样式、写着「下载目录 · N 首」，这一行**没有删除按钮**。升级前就在手机上下载过的歌，装上新版后启动一次也应该出现在歌曲里（「启动时扫描」开着的话）。Windows 上顺手看一眼：下载目录（缺省是「音乐\Yinxia」）不在任何音乐文件夹之下时，下载完同样自己入库，设置页那一行也标「下载目录」；下载目录本来就在某个音乐文件夹之下的（比如把整个「音乐」加进了库），不会多出一行。**没验证的**：以上全部（我只验了核心和设置页的用例）。
19. **手机上的扫描进度（2026-12-08 补，design.md §7.1 落地注「扫描进度在窄屏上的位置」）**：用新的构建 →「添加音乐文件夹」选一个歌比较多的目录 →「音乐库」标题上面出现一条「扫描中 n/m」+ 进度条 + 取消按钮，切到「发现」「播放列表」「我的」它还在 → 扫完自动消失；扫描途中点右侧的 × 能取消。以前手机上扫描时界面上没有任何进度（那一条只挂在桌面版的侧边栏底部）。**没验证的**：真机上的样子（我只在无窗口的测试里渲染过 360 宽的一张图，并验了位置和出现 / 消失）。
20. **发现页的「查看来源」（2026-12-08 修，design.md §6.4 落地注「查看来源」）**：手机上「发现」里点一条结果行尾的「方框加箭头」图标（电脑上鼠标停上去的提示是「查看来源」）→ 系统浏览器打开这首歌的 Jamendo 页面；Internet Archive 的结果点开是 archive.org 的条目页；专辑行点进去之后右上角那个同样的图标也一样。修复前手机上点了没有任何反应。手机上没装浏览器时应该看到「没能打开浏览器，请手动打开：…」。Windows 上顺手看一眼：同样的位置点下去浏览器照常打开（这一版把打开方式从 `cmd /c start` 换成了系统调用）。**没验证的**：以上全部（开发机不能模拟点击；我只验了 Dart 侧把地址交给了原生通道，并读了两端原生白名单的代码，Kotlin 只验了能编译）。
21. **「移除音乐目录」的对话框（2026-12-08 改措辞，design.md §6.1 落地注）**：「我的 → 设置 → 音乐目录」里点某个目录右侧的删除图标 → 对话框写着「这个目录下的 N 首歌会从这台设备的曲库里移除，硬盘上的文件不会被删除」，按钮是「取消 / 仅本机移除 / 所有设备移除」。以前两个按钮叫「保留曲目 / 删除曲目」，而「保留曲目」其实同样会让本机的歌从曲库里消失，文案是错的（行为没变，这次只改文案和按钮名）。点「仅本机移除」后这个目录从列表里消失、歌曲列表里不再有它下面的歌，硬盘上的文件还在；配了同步的话，别的设备上这些歌不受影响。**没验证的**：真窗口里的样子，以及在真目录上点一次的实际效果（我只在无窗口的测试里验了对话框的文字，和两个按钮分别传了哪个 `deleteTracks`）。
22. **iPhone 上装得上、起得来（2026-12-08 iOS 阶段 0；`ios.yml` 已全绿，Actions 里已有 `yinxia-<版本>-ios-unsigned-ipa` 这个产物，现在就可以做）**：按 design.md §20.3 的步骤用 Sideloadly / AltStore 重签安装 → 手机「设置 → 隐私与安全性 → 开发者模式」打开 → 点开「音匣」，应该停在界面上不闪退（这一版还没有 iOS 的原生桥接：不能从「文件」导入音乐、没有锁屏控制，能看的只是界面起得来、设置页打得开、切主题和滚动正常）→ 7 天后 App 打不开时重签安装一次，再点开：设置还在（曲库这一版还没有内容可验）。把现象和截图告诉接手的人。

## 剩余工作（按建议顺序）

> **已知问题，等用户决定（2026-12-07）**：放大内置下载器的窗口时，Windows 的控制台窗口程序 `conhost.exe` 崩溃过两次（下载器进程还活着，只是没了窗口），原因没查到，用自己的实例复现了约 40 次都没复现。绕开的办法是改用 Windows Terminal 打开下载器（要改 `desktop_host.cpp` 并重新生成 `yinxia.exe`），用户同意后再做。细节见 design.md §6.5 落地注「已知问题：放大窗口时控制台窗口程序崩溃」。

> **`v0.3.0` 的 Android 安装包是 debug 签名，等用户补正式签名（2026-12-07）**：仓库没有配签名 secrets，`android.yml` 按设计退回了 debug 签名（构建日志里有「没配签名 secrets：退回 debug 签名」）。用 `apksigner verify --print-certs` 核过：证书都是 `CN=Android Debug`，而且三个构建三个指纹——`v0.3.0` 的发布包 SHA-1 是 `57b560d5…`，同一天 `9f6b275` 主分支构建出来的包是 `6bc811d9…`，本机 12-04 的三个 `app-*-release.apk` 是 `aebe2237…`。都能装，但互相不能覆盖安装：换一个构建就得先卸载（手机上没同步的数据会跟着没了）；手机上 Google Drive 授权要登记的签名指纹也因此定不下来。包本身是 release 构建（没有 debuggable 标记，`versionName=0.3.0`）。补法：
>
> 1. 用户生成并**备份**正式 keystore（design.md §18.10；丢了就再也发不了能覆盖安装的更新）。
> 2. 把 keystore 的 Base64 和密码 / 别名加进仓库 secrets：`YINXIA_KEYSTORE_BASE64`、`YINXIA_KEYSTORE_PASSWORD`、`YINXIA_KEY_ALIAS`、`YINXIA_KEY_PASSWORD`（密钥不进仓库、不进聊天记录）。
> 3. 重跑 `v0.3.0` 那次标签触发的 Android 发布（Actions 页面 Re-run all jobs，或 `POST /repos/theflavoroflife/yinxia/actions/runs/<id>/rerun`），同名文件会被覆盖；跑完再用 `apksigner` 核一次签名，并更新发布页的说明。
>
> `G:\YinXia\Android\yinxia-0.3.0-android-*.apk` 是从 Release 下载回来的这三个包（大小和发布页一致），签名替换后要重新下载。

### 1. 多源音乐库与无服务器同步（design.md §19，主线）

> **2026-12-02 方向调整（D9–D12）**：用户不想长期维护 NAS，多端同步不再依赖自建 `yinxiad`，改为在已配置的网盘 / NAS 上用加密「投递箱」交换资料，同时把 NAS（WebDAV）、Google Drive、百度网盘和本地文件夹统一成平等的「音乐源」。完整设计在 **design.md §19**，按 **§19.16** 的 6 个阶段推进，动手前核 **§19.18**。

> **进度（2026-12-04）**：阶段 1–3 的 Windows 部分和阶段 4 的代码（含 Google Drive 当同步位置）都已落地；阶段 5 百度网盘的代码也落地了（要用户先注册应用、填 `dart_defines.local.json`）；Android 真机验收、阶段 4 / 5 的真机验收（「待人工验收」第 10、11 条）还没做。接下来能写的代码按这个顺序：① 应用内代理设置（FR-7.7，用户说过先放一放）；② 「清理旧同步数据」「<设备> 只用了 <位置>」两个小项（design.md §19.14 落地注末尾）；③ 阶段 6 收尾（设置页把 yinxiad 收进「高级」、老配置升级路径，§19.16）。

旧版 `yinxiad`（2026-12-01 第一版，§6.7 / §17.5）保留为可选的高级模式（`sync.mode=yinxiad`），代码不删；原收尾清单存档如下：

1. ~~**TLS + 证书指纹固定**~~ **已做（2026-12-01）**：`yinxiad --tls`（OpenSSL，自签证书，指纹打终端）、客户端配对时 TOFU 固定 `sync.fingerprint`、之后每次握手比对。**开发机编不了 OpenSSL 那支**（MinGW 没带），TLS 握手用例只在 CI（`windows.yml` 装了 ucrt64 openssl，`server.yml` 在 Ubuntu 上）跑——改 `server/src/tls.*` 或 `main.cpp` 的 `#ifdef YINXIA_HAVE_OPENSSL` 段之后一定看 CI。
2. ~~**自动同步**~~ **已做（2026-12-01）**：`SyncScheduler` 启动立刻一轮 + 每 N 分钟（设置页「自动同步」开关 / 间隔，config `sync.autoSync` / `autoSyncMinutes`）；`scan.done` → `retryPending` 在 `main.dart`。
3. **DS712+ 实机（已降为可选）**：若仍要跑 `yinxiad`，在老 glibc 容器（Debian 10）里 `-DYINXIA_BUILD_SERVER=ON -DYINXIA_SERVER_STATIC=ON` 编一份，或 musl 全静态；装成 DSM 的任务计划 / 套件。新方案下 DS712+ 只需开 DSM 自带的 WebDAV Server 套件。
4. ~~**mDNS 发现**（§6.8）~~ **已做（2026-12-01）**：`server/src/mdns.*` 自写应答器（单播回给发问者，客户端不用加入组 / 不用 MulticastLock），Dart `features/sync/mdns_discovery.dart`，设置页没配对时自动找 + 点一条填地址。规则和 Windows 坑见 design.md §17.5。本机用 `app/tool/mdns_probe.dart` 对着真 yinxiad 验过。
5. ~~播放历史 / 播放进度同步~~ **已做（2026-12-01 晚）**：handler 在 `history.record` / `playstate.set` 时顺手写一条同步日志行（进度 30s 节流），apply 端 history 去重追加、playstate LWW；详见 design.md §6.7 落地注「补」段。
6. 已知简化：`content_id` 还没真的算（`cid:` 只是预留，匹配实际靠 `src:` 和指纹；新方案里远程源曲目靠第零级 `root:<rootId>:<path>` 精确匹配，见 §19.10.7）；`change_log` 不裁剪、墓碑不清理（新方案里投递箱快照只留 180 天内墓碑和最近 5000 条历史，见 §19.10.8）。

### 2. 其他 P1

- **NAS 服务模式**（可选，Flutter Web 前端访问 `http://nas:port`）：`yinxiad` 已有 `--web <dir>` 挂静态目录和 `GET /api/v1/tracks`，缺 Web 前端本身和 `/api/v1/library/...` 浏览路由。
- ~~**L2 音频文件同步**（requirements §8.4）~~ **已做（2026-12-01）**：歌单详情页「随身携带」开关 → `features/sync/l2_sync.dart`（`yinxiad` 模式用）。新方案下由「远程音乐源 + 离线缓存 + 随身携带钉住」取代（design.md §19.8.3）。
- ~~**共享模式**~~ → **并入「多源音乐库」（design.md §19 阶段 1–3、5）**：NAS 走 WebDAV（Windows 上 SMB 仍作为 UNC 本地根），连同 Google Drive / 百度网盘统一接入。
- **iOS**：~~签名决策要用户先拍板~~ **已开工（2026-12-08，D14）**：没有 Mac，编译全在 CI 上；免费 Apple ID 重签安装。阶段 0（打通编译）已完成，剩下阶段 1–3（能播本地音乐 → 补齐联网功能 → 真机验收），见上面「iOS 端」一节和 design.md §20.1。
- **更多曲源**（Musopen / Pixabay）：没有公开 API，接之前先找到可用接口（§13.1）。

### 3. PC 端 P2 清单（2026-12-01 和用户定下的顺序：标签编辑 → 浅色主题 → 无缝 + 均衡器 → 备份恢复）

1. ~~**标签编辑写回文件**（FR-1.9）~~ **已做（2026-12-01）**：`library.tracks.updateTags` + `ui/library/tag_edit_dialog.dart`（歌曲行 ⋯「编辑标签…」、专辑详情页「编辑专辑信息…」）。规则见 design.md §6.2 落地注：先拷副本改再替换、写失败整批不落库、手机上只改库、只发改过的字段。
2. ~~**浅色主题**~~ **已做（2026-12-01）**：`YxPalette` ThemeExtension + `YxColors.of(context)`，设置页「外观」深 / 浅 / 跟随系统（config `theme`，缺省深色）。页面里别再写 `YxColors.xxx` 静态色。
3. ~~**无缝播放 / 淡入淡出**（FR-5.7）~~ **都做了（2026-12-01）**：无缝 `gapless-audio=yes`（config `playback.gapless`，缺省开）；淡入淡出是 `PlayerService` 的音量斜坡（开头 600ms / 结尾 1.5s，config `playback.fade`，缺省关；随包 libmpv 没有 lavfi 的 afade，所以不能走滤镜）。真·交叉淡化（两首叠着放）没做。
4. ~~**均衡器**（FR-5.8）~~ **代码已做（2026-12-01），但当前构建里不出声**：`af=lavfi=[equalizer…]`、7 段、预设、设置卡都齐了；随包的 `media_kit_libs_*_audio` 版 libmpv **没有 libavfilter**（`app/tool/mpv_probe.dart` 实测），设置卡会显示「没带均衡器滤镜」。**换 `_video` flavor 也试过，一样没有**（libmpv 14.8 → 28.4 MB，还是 aresample 缺席；已回退）。要真能用只能自己带一份完整 ffmpeg 的 libmpv（Windows 可拿社区构建替换插件下载的那份，Android 得 NDK 自编）——独立的工程决定，没拍板前别动。
5. ~~**备份 / 恢复**（FR-6.5）~~ **已做（2026-12-01）**：核心 `core/src/backup/`（导出 / 合并，和同步共用身份与 LWW，导入的东西会继续同步出去）、FFI `backup.export / import`、Dart `features/backup/`、设置页「备份与恢复」卡。规则见 design.md §6.9。
6. ~~监视文件夹自动更新；Windows 端「耳机拔出暂停」~~ **都做了（2026-12-01）**：`features/library/folder_watcher.dart`（`Directory.watch` 递归 + 2s 防抖 → 增量扫那个根；config `watchFolders` 桌面缺省开 / 移动端缺省关，设置页「音乐目录」卡开关）；拔耳机暂停走 `windows/runner/audio_devices.cpp`（MMDevice `IMMNotificationClient` → WM_APP+4 → 通道 `audioDeviceChanged` → `MediaControlsController` 调 `player.pause()`，config `playback.pauseOnUnplug` 缺省开）。规则见 design.md §6.1 / §7.7 落地注。**PC 清单到此清空。**

### 3b. 歌词的后续（2026-12-01 晚做完在线歌词之后）

已经有的：本地 `.lrc` + 内嵌、在线（QQ 音乐 → LRCLIB）、译文 / 音译行、逐字上色、磁盘缓存 + 重新搜索 + 保存到歌曲旁边。按价值排还可以做的：

1. ~~**桌面浮动歌词窗**~~ **已做（2026-12-02，缺省关）**：没有引多窗口插件、也没有第二个 Flutter 引擎——runner 里自己建了一个置顶透明的原生窗口（`windows/runner/floating_lyrics.cpp`，DirectWrite / Direct2D 画字），Dart 只负责算「唱到哪一句、哪个字」并推过去（`lib/playback/floating_lyrics.dart`）。见 design.md §7.8，待验收第 9 条。下面是动手之前的评估，留作对照——
2. **网易云源**：试过它的搜索接口，不带 cookie 时返回不相干的结果，没接。要接得先找到能用的搜歌方式（`music.163.com/api/search/get/web` 对中文关键词不可靠）。
3. **在线歌词的音译**：两家接口都不给罗马音 / 拼音，音译行目前只认得出本地 `.lrc` 里自带的。
4. **LRCLIB 的逐字歌词**：条目说 `hasWordSync`，但 `syncedLyrics` 里不带内联的逐字标记；要是有办法拿到带标记的那份，逐字上色就已经能直接用。
5. 手动指定 / 修改在线匹配（搜错了想换一条）：现在只有「重新搜索」，没有候选列表。

### 3c. 界面的后续（2026-12-02 按网易云重排之后）

已经有的见 §7.1 / §7.2 / §7.3 三条落地注（`ui/theme/theme.dart`、`ui/shell/`、`ui/common/track_table.dart`）。还可以做的，按和网易云的「像」排：

1. ~~**自绘标题栏**~~ **已做（2026-12-02，缺省开）**：原生 `windows/runner/window_frame.{h,cpp}`、Dart `ui/shell/window_frame.dart`，设置页「桌面」卡可关；真窗口验收脚本 `app/tool/window_frame_check.ps1`，交互项在待验收第 8 条，细节见 design.md §7.1 落地注。做它的时候查出并修掉了一个老的闪退（§15.8）。下面是动手之前的评估，留作对照——网易云是自绘的——标志在左上，搜索框、主题 / 设置 / 消息图标和最小化 / 最大化 / 关闭在同一条上，窗口没有系统标题栏。我们现在是「系统标题栏 + 客户区里的顶栏」。要做得上无边框窗口：runner 里去掉 `WS_CAPTION`、处理 `WM_NCCALCSIZE` / `WM_NCHITTEST`（拖拽区和四边缩放）、贴边分屏和最大化要单独对，Flutter 侧用 `DragToMoveArea` 之类的拖拽区 + 自绘的窗口按钮（关窗要走 §7.6 的托盘逻辑）。上 `window_manager` 包省事，但多一个插件依赖。**这块没法自动验收**（拖拽 / 缩放得真人上手），做之前先说清楚。
2. **缺省主题改浅色**：网易云缺省是白色那套，我们缺省还是深色（用户的 config 没设过 `theme`）。改 `AppConfig.theme` 的回退值一行即可，等用户说。
3. **歌单封面**：`TrackListHeader` 现在画的是渐变块 + 图标；网易云的歌单头是真实封面（歌单里头几张的拼图）。要有得先定规则（取歌单前几首的封面拼一张，缓存到数据目录）。
4. **右键菜单 / 双击播放**：网易云是单击选中、双击播放、右键出菜单；我们是单击播放、行尾 ⋯。没动——现有用例都按单击播放写的，改的话是行为变更。
5. 手机那套布局（底部四 Tab + 两行式列表）没按网易云的手机端重排，只换了色。

### 4. 工程债（不面向用户）

- `CoreClient` 挪到辅助 isolate（架构级，§12.1「推迟」）。
- 收藏 / 最近播放 / 歌单详情已批量解析曲目，见 design.md §12.1 落地注。

## 容易踩的坑（索引）

- MinGW `std::filesystem` 的长路径 / UNC 问题 → design.md §14.8。
- vendored curl 的 CMP0126 把 zlib 等开关吃掉、dll 多导入 `libz-1.dll` → §9.2 落地注、`core/CMakeLists.txt` 注释；CI 有导入白名单守卫。
- Dart 测试里 FakeAsync 的四个陷阱 → §15.7。
- **设置页里放 `ExpansionTile` 要隔开页存储**：ListView 的 `PageStorageKey` 让 Expansible 的「展没展开」和输入框的滚动位置撞在同一个 key 链上，展开一次后卡里的输入框就崩（2026-12-04 同步卡抓到的）→ 折叠块自己的 `PageStorageKey` + 内容包一层 `PageStorage`，样板在 `sync_settings_card.dart` 的 `_advancedSection`，原因在 design.md §19.14 落地注。
- **Slider 外面要套 `IsolatedSemantics`**：两个滑块落进同一个语义节点会造出孤儿节点，Windows 引擎据此把无障碍树建坏，之后改窗口大小就闪退（v0.1.0 就有）→ §15.8。真窗口上的回归检查：`app/tool/window_frame_check.ps1`。
- `CallbackShortcuts` 只从焦点节点往上冒：壳层快捷键要包整个 Scaffold，push 出来的页面要垫 `Focus(autofocus: true)` → §7.5 落地注。
- `ReorderableListView` 在 material_ui 3.50 用 `onReorderItem`，newIndex 已调好，别再减 1。
- media_kit：`open(play:false)` 后立刻 seek 会被丢，`MediaKitAudioBackend.seek` 已经改成等时长出来再 seek（§12.1 Dart 段）。
- Android CI 撞过 Maven Central 429 → `setup-java` 已开 `cache: gradle`；JDK 必须 21（17 上 release lint 崩）。
- `ffi::dispatch()` 自己会拿 `ctx.dbMutex()`（§4.5），**外面再套一层就死锁**（非递归锁，yinxiad 首跑卡了 10 分钟）；只有直接调 `sync::pullChanges` / `applyChanges` 的地方才要自己加锁。
- 这台机器的 bash 里 `sed`/`perl` 一行式如果参数里带 `'../` 或 `"…/…"` 这种像路径的片段，会被 MSYS 路径转换吃掉，**静默不匹配**；`rtk` 钩子也会吃反斜杠。改文件优先用编辑器工具（Read/Edit），shell 只用行号定位的 `sed -i 'Nr file'`。
- `git add -A` 之后想「只还原无关文件」时，注意 `git status --short` 里的路径是相对**当前目录**的（在 `app/` 下跑就是 `../core/...`），grep 模式写 `^core/` 会匹配不到、把核心改动一起 `git checkout` 掉（2026-12-01 踩过，重做了一遍）。
- `dart format lib`（整个目录）会把一堆没碰过的文件也重排：只格式化改过的文件；真跑全目录了就先 `git status` 挑出无关的逐个 `git checkout --`。
- 在 `tester.runAsync` 里点起来的异步流程（要碰真文件的按钮），它的续体排在**真事件循环**上：之后对话框上的按钮也得在 `runAsync` 里点，普通的 `tap` + `pumpAndSettle` 冲不走——按钮看着恢复了、其实还灰着（design.md §7.1 落地注）。
- **「顶栏那一条」的鼠标归属**（2026-12-02 踩了两回）：窗口里铺着 Flutter 的子窗口，鼠标点下去系统先问它；要让顶栏空白处能拖窗口，子窗口必须在那些位置答 `HTTRANSPARENT`（`WindowFrame::AttachView`）。反过来，凡是在那一条里放可点的东西都要登记成「留给自己点」：壳里的控件包 `ExcludeFromCaption`；整页盖上去的路由（播放页、详情页、对话框）由 `CaptionStripGuard` 自动兜住，不用每个页面自己处理。新加整页路由时如果顶栏上有按钮点不动，先查 `routeDepthProvider` 有没有变。
- **自动检查必须走真实输入的路径**：直接给内部组件发消息得到的通过只能说明那个组件自己的逻辑对。Windows 上 `WindowFromPoint` / `RealChildWindowFromPoint` 都不做命中测试，验证不了鼠标路由；要问的是鼠标底下那个子窗口的 `WM_NCHITTEST`。
- Provider 里别 `ref.watch(playerServiceProvider)`（ChangeNotifierProvider，播放时每秒通知好几次）去建长命的控制器——会被反复重建（悬浮歌词第一版就是这样每秒把窗口关了再开）；用 `ref.read`，状态变化让控制器自己监听。
- runner 里带 `\uXXXX` 的字符串别用 sed 写（钩子会吃掉反斜杠，`L"你"` 变成 `L"4F60"`），用码点数组或者编辑器工具；菜单文字这类用户可见的字符串一律从 Dart 传过去。
- 当前 Windows SDK 的 `IDWriteTextLayout::HitTestTextPosition` 第二个参数是按值传的 `BOOL`（老 SDK 是 `BOOL*`），换 SDK 编不过先看这里。
- 用 PowerShell 起自己的实例做检查时，别用 `Process.MainWindowHandle` 找主窗口（进程里还有别的无主窗口时它会拿错），按窗口类名找。
- **macOS 上的 bash：变量名后面紧挨着中文或全角标点时要写成 `${name}`**（`"$slice（"` 会把「（」的首字节吸进变量名，`set -u` 下报 `unbound variable`，iOS 的 CI 第一轮就是这么挂的）。本机的 Git Bash 不一定复现，所以 shell 脚本里的中文提示统一用 `${name}`。
- **Catch2 的断言里别写 `a == b || f(x) != 0`**：它按优先级把 `!=` 当成对整个 `||` 结果的比较，编不过（chained comparisons）；先算成 `bool` 再 `REQUIRE`。
- **macOS 的 sed 是 BSD 版**：`-E` 的正则里不认 `\s`（要写 `[[:space:]]`），第三轮的产物名里版本号因此是空的。本机 Git Bash 里是 GNU sed，验不出来。
- **Apple 的 libc++ 里 `std::filesystem::file_time_type` 不能直接放进 Catch2 的断言**（计数类型是 `__int128`，打印不了，编不过）：用 `tests/ffi_test_util.h` 的 `yxtest::sameFileTime`。
- **iOS 上没有公开接口能枚举系统信任的根证书**（`SecTrustCopyAnchorCertificates` 只有 macOS 有，iOS 的 CI 第二轮编不过才发现）：iOS 的 HTTPS 根证书是编译期嵌入的 Mozilla 根证书包，见 design.md §20.3。
- **Apple 的 clang 把列表初始化里的窄化当错误**（`{0, size - span}` 里无符号数进了带符号的成员，`-Wc++11-narrowing`），GCC 只给警告。本机预检的办法：从 Ninja 里取出单测的编译命令（`ninja -C build -t commands yinxia_core_tests`），把 `-o … -c` 换成 `-fsyntax-only -Werror=narrowing` 逐个跑一遍，一轮就能把同类问题找全。
- **CMake 在 iOS 上缺省把可执行文件包成 `.app`**：单测程序在 `core/tests/yinxia_core_tests.app/yinxia_core_tests`；假的 ffmpeg / ffprobe 关掉了 `MACOSX_BUNDLE`（否则 `ffprobeFor()` 找不到同目录的兄弟）。`xcrun simctl spawn` 只认绝对路径；要给模拟器里的进程传环境变量得用 `SIMCTL_CHILD_` 前缀。
- **POSIX 上往已断开的连接里写是 SIGPIPE，会直接结束进程**（Windows 上只是 `send` 返回错误，所以本机从没见过）：`yx_init` 在非 Windows 平台上忽略它；单测里自己起服务器的文件（`test_http_client.cpp`）也要自己忽略，否则客户端 abort 的用例会看运气把整个测试程序带走。

## 架构速览（接手先建立的心智模型）

```
Flutter UI (app/lib/ui) ──riverpod──> features/*/providers ──> features/*/data/*_repository
        │                                                          │
        │ playback/（media_kit 播放，纯 Dart）                      │ CoreClient（core/ffi/core_client.dart）
        │ platform/（托盘、SMTC/通知、Android 存储通道）            ▼  yx_call(method, json) → json；事件走原生端口
        ▼                                                     C++ 核心 libyinxia_core（core/src）
  原生：windows/runner（托盘 / SMTC / 自绘标题栏 / 桌面悬浮歌词，纯 ASCII）                  ffi/dispatch → handlers_* → db/scan/meta/cover/download/transcode
        android/.../{MediaBridge,PlaybackService,StorageBridge}.kt   SQLite（WAL，单写线程）
        ios/Runner（Swift 桥接，阶段 1 起写；核心经 -force_load 静态链进可执行文件）
```

- **播放在 Dart**（`playback/player_service.dart` 状态机 + `audio_backend.dart` 封 media_kit），核心只存历史/断点（`playstate.*`、`history.*`）。
- **在线曲源在 Dart**（`features/discover/data/`：`jamendo_source`、`archive_source`、`aggregate_source` 合并、`throttled_http` 限速）；**下载在核心**（libcurl，Windows Schannel / Android 和 iOS Mbed TLS；iOS 的根证书是编译期嵌入的 Mozilla 根证书包），落盘后写标签、嵌封面、写 `.license.json` sidecar、直接入库。
- **配置**：`config/app_config.dart` 读写 config.json（§8.2，未知键透传，同步写 tmp+rename）。
- **数据库**：schema 见 design.md §5.2，同步预留字段 rev/updated_at/device_id/deleted_at + change_log（`db/repo_changelog.cpp`）+ 分数索引（`db/fractional_index.cpp`）。

### FFI 方法全表（`core/src/ffi/handlers_*.cpp`，Dart 常量在 `core/ffi/core_methods.dart`）

- app：`app.info`
- library：`library.addRoot / removeRoot / roots / stats / scan.start / scan.cancel / scan.status / tracks.query / tracks.get / tracks.getMany / albums.query / artists.query / folders.query`
- 封面/歌词：`cover.get`、`lyrics.get`、`lyrics.parse`（在线歌词取回的文本交给核心解析，§6.2「在线歌词」）
- 收藏/歌单/历史/断点：`favorite.set / list`、`playlist.create / rename / delete / list / items / addItems / removeItems / moveItem / setLocalOnly`（最后一个是「仅本机歌单」，design.md §19.11）、`history.record / list / clear`、`playstate.get / set`
- 下载：`download.configure / enqueue / list / pause / resume / cancel / remove / removeAlbum`
- 转码：`transcode.start / cancel / list`
- 同步（yinxiad 模式）：`sync.changes / apply / markPushed / status / retryPending / reset`（§6.7 落地注；`apply` 的 `echo` 只给当 hub 的桌面端 / yinxiad 用）
- 同步（投递箱，design.md §19.12）：`sync.library.create / unlock`、`sync.key.set / clear`、`sync.mailbox.build / snapshot / ingest / sealMeta / openMeta`、`sync.pubCursor / pubCursor.set / pubCursor.clear`、`sync.peers.list / touch / hide`、`sync.rotateDeviceId`。Dart 常量在 `core_methods.dart`，封装在 `features/sync/data/mailbox_repository.dart`（`MailboxRepository`），编排和取舍见 design.md §19.10.10
- 事件（原生端口推送）：`library.changed`、扫描进度、`download.progress / done / error`、转码进度。**加新方法**：handlers_*.cpp 注册 → core_methods.dart 加常量 → repository 封装 → 用例两边各一条 → design.md §4 / §14 / §15 补落地注。

### 改某类功能去哪

| 想改 | 文件 |
|---|---|
| 页面 / 导航 | `ui/app_shell.dart`（宽屏：`ui/shell/sidebar.dart` 侧栏 + `ui/shell/top_bar.dart` 顶栏；窄屏四 Tab）、`ui/<区>/*_page.dart`；曲目列表的行和表头在 `ui/common/track_table.dart` |
| 配色 / 字号 / 组件样式 | 只改 `ui/theme/theme.dart`（令牌 `YxPalette`，design.md §7.3）；页面里用 `YxColors.of(context).xxx`，别写死色值 |
| 播放行为、倍速、音量 | `playback/player_service.dart`、`playback/audio_backend.dart`、`ui/playback/player_bar.dart` |
| 系统媒体控制 | `platform/media_controls.dart` + `windows/runner/media_session.cpp` / `MediaBridge.kt` |
| 曲源 | `features/discover/data/*_source.dart`、契约 design.md §13.2/§13.5 |
| 歌词 | 解析核心 `meta/lyrics.cpp`（§6.2「歌词」）；在线 `features/lyrics/*`、契约 design.md §13.6；显示 `ui/playback/lyrics_view.dart`（§7.1 落地注） |
| 下载 | 核心 `download/*`；页面 `ui/downloads/downloads_page.dart`、`features/downloads/*` |
| 扫描 / 标签 | 核心 `scan/*`、`meta/*`（GBK 修复 `meta/encoding_fix.cpp`） |
| 转码 | 核心 `transcode/*`、CLI `cli/main.cpp`、对话框 `ui/transcode/transcode_dialog.dart` |
| 设置项 | `config/app_config.dart` + `ui/settings/settings_page.dart` + design.md §8.2 |
| 窗口本身：自绘标题栏、拖动 / 缩放、桌面悬浮歌词 | 原生 `windows/runner/window_frame.{h,cpp}`、`floating_lyrics.{h,cpp}`、`desktop_host.cpp`（通道 `yinxia/desktop`）；Dart `ui/shell/window_frame.dart`、`playback/floating_lyrics.dart`、`platform/desktop_host.dart`；design.md §7.1 / §7.8 |
| 真窗口上的自动检查 | `app/tool/window_frame_check.ps1`（只用窗口消息，不模拟鼠标键盘；用户开着音匣时不要跑） |
| Android 原生 | `app/android/app/src/main/kotlin/com/yinxia/yinxia/`、清单 `AndroidManifest.xml`、design.md §18 |
| iOS 原生 / 打包 | `app/ios/Runner/`、`app/ios/Runner.xcodeproj/project.pbxproj`（核心的链接选项）、`tools/build-ios-core.sh`、`.github/workflows/ios.yml`；design.md §20（开发机编不了，只能靠 CI） |
| 安装包 / 发版 | `app/installer/yinxia.iss`、`.github/workflows/*.yml`、`app/pubspec.yaml` 版本 |

### 用户偏好（与开发方式相关）

- 用户希望**少问、直接往下做**，用一两句中文汇报进度；不要长时间等构建/CI，环境问题先放一放。
- 用户主要用 Go / C++，不喜欢 Python（新工具脚本别用 Python）。
- 提交、推送 origin main 已获授权；提交信息中文。
- **项目文档不设版权 / 破解方面的约束，也不写「不做解密」之类的说明**——用户 2026-12-01 要求把约束全部去掉，2026-12-02 又要求把「不做解密」的说明也删干净。这是用户的决定，不是遗漏，别补回去。
- **界面风格参照网易云音乐桌面端**——用户 2026-12-02 明确要求的（给了安装位置 `D:\Program Files\NetEase\CloudMusic` 让照着做）。设计语言在 design.md §7.3 的落地注里（主色 `#FF3A3A`、蓝灰白、紧凑字号、左侧分组文字导航 + 顶栏搜索、三段式播放栏）。**只取它的色值和尺寸，不搬它的图标 / 图片 / 字体。** 以后新页面照 `ui/common/track_table.dart` 和 `ui/shell/` 的样子长，别又回到 Material 默认样式上去。
- **排查卡住时要主动交底**（用户 2026-12-02 提的）：一个 bug 挖了十几分钟还没头绪，就先用一两句白话说清「这是什么类型的 bug、在哪一层、打算怎么办」，修不动就写交接把问题抛出来，别一声不响地一直试。用户主要写 Go / C++，直接说是哪一层出的问题他马上能懂。
- **汇报时把「脚本验证了的」和「没验证、需要你亲手试的」分开写**，后者放显眼的位置，不要和「全部通过」写在同一句里。起因：标题栏的自动检查直接去问最外层窗口，没走真实的鼠标路径，全绿但用户一试就发现拖不动。
- **用户经常同时开着音匣**：跑 `app/tool/window_frame_check.ps1` 之前先 `Get-Process yinxia` 看一眼（顺便能看到它跑的是哪一份、什么时候启动的，判断是不是旧版本）；用户开着的时候别跑。也别替用户关它。
- 提交信息一直是中文、一个功能一个提交；此前的提交末尾带 `Generated with Claude Code / via Happy` 和两条 `Co-Authored-By`，那是当时所用工具的固定格式，换工具后按新工具的约定即可，不用特意照抄。
- **看界面的办法（不碰用户的桌面）**：临时 `testWidgets` + `FontLoader` 挂上 `C:\Windows\Fonts\msyh.ttc`（字体名挂成 `Roboto` / `Microsoft YaHei UI`，否则测试字体全是方块）+ 根 `RepaintBoundary.toImage` 存 PNG，再用 Read 工具看图。用完把临时用例删掉。两个坑：推成路由的页面这么截出来是黑的（没查清），要看的页面直接当 `home` 画；同一个 `PlayerService` 不能跨两次 `ProviderScope` 复用（上一个 scope 销毁时把它 dispose 了），再画一遍要换一个新的 `FakePlayer`，`ProviderScope` 的 override 数量也不能变（给个 `UniqueKey`）。
