# 音匣（Yinxia）— 给接手的开发者 / 模型

本地音乐播放器 + 开放授权曲源管理器。Flutter 3.50.1 UI + C++20 核心（dart:ffi），播放用 media_kit（libmpv）。首发 Windows + Android，已发 `v0.3.0`（Windows 和 Android 一起发）。

**先读 `docs/handoff.md`**（当前进度快照、剩余工作、下一步建议），再按需查：

| 文档 | 管什么 |
|---|---|
| `docs/requirements.md` | 需求与优先级（FR-x.y / P0·P1·P2）、已确认决策表（D1 起，编号不复用） |
| `docs/design.md` | 权威设计 + 每个功能的「落地注」。§13 是接手速查，§14/§15 是核心/Dart 逐文件进度，§12.1 是代码评审记录，§18 是 Android，§20 是 iOS（2026-12-08 开工，开发机编不了，只在 CI 上编和验），§21 是跨设备播放接力，§22 是核心编进浏览器的 WASM 编译试验和网页端的路线，§23 是网页端（界面编成 WASM、网页服务放在电脑上；第 1–8 步做完，无头浏览器里走通了配对和播放，剩用户在真手机上验收和第 9 步 Linux 无界面版） |
| `docs/transcode.md` | `yinxia-convert` CLI 与 NDJSON 契约 |

文档与代码冲突时：先确认哪个是对的，然后**两边一起改**。每做完一个功能都要在 design.md 对应章节补「落地注」（做了什么、放哪个文件、刻意没做什么），写到换个模型照着就能接着写的程度；需要拍板但没人拍的，写一个默认值进 §13.1，不要留白。

## 目录

```
core/      C++ 核心（src/{db,scan,meta,cover,download,transcode,ffi,util,sync}，tests/，third_party/ 全部 vendor）
cli/       yinxia-convert（转码 CLI，链核心静态库）
app/       Flutter 应用（lib/{core,features,platform,playback,ui,config}，test/，windows/runner，android/，ios/，installer/，tool/ 真窗口验收脚本）
server/    yinxiad（NAS / 局域网同步中枢：health / 配对 / sync pull·push / tracks，design.md §17.5）
docs/      三份文档
legacy/    convert_to_mp3.py：yinxia-convert 的参考实现（只作对照，不再维护）
tools/     build-windows.ps1 / build-android.ps1（本机打包）、build-ios-core.sh（把核心交叉编成 iOS 静态库，只能在 macOS 上跑，平时由 CI 跑）等开发期工具
.github/workflows/  windows.yml（ctest + flutter test + 安装包冒烟）、android.yml（三 ABI APK）、server.yml（Ubuntu 编 yinxiad + 跑它的用例，含 TLS 握手——开发机 MinGW 没带 OpenSSL，编的是无 TLS 的降级版）、ios.yml（macOS 机器上交叉编译核心、跑核心单测、出未签名 IPA、模拟器冒烟；design.md §20.3）、wasm.yml（Emscripten 把核心编成 WASM、在 node 里跑 `core/wasm/smoke.cpp`；只在 `core/**` 变了时跑，design.md §22）
```

**iOS 在这台机器上编不了**（没有 Mac、没有 Xcode）：改了 `app/ios/`、`tools/build-ios-core.sh` 或核心里和平台有关的代码之后，只能推上去让 `ios.yml` 验，一轮十几到二十分钟。做法和进度在 design.md §20。

## 构建与测试（Windows 开发机）

工具链：MinGW-w64 GCC 15（`C:\mingw64`）+ CMake + Ninja；Flutter 3.50.1。

本机的构建目录和缓存集中在 `G:\YinXia\EvolMusic-build`。`pwsh -File tools/organize-build.ps1` 负责整理目录，仓库里的 `build` 等路径是目录联接，原有构建和测试命令继续使用下方的项目相对路径。本机目录布局见 [tools/README.md](tools/README.md)。

本机的交付目录按平台分开。Windows 用 `pwsh -File tools/build-windows.ps1`，编译中间产物放在 `G:\YinXia\PC\.flutter-build`，运行入口是 `G:\YinXia\PC\yinxia.exe`，网页端的文件在它旁边的 `web\`（设置里打开「网页访问」后发给浏览器用的；design.md §23）。更新时可关闭该交付目录中正在运行的音匣实例，再替换文件。Android 用 `pwsh -File tools/build-android.ps1`，按架构生成的 APK 放到 `G:\YinXia\Android`。

```bash
# C++ 核心 + yinxiad：Debug + 单测（666 条，含 server/tests 的 12 条）
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Debug -DYINXIA_BUILD_SERVER=ON && cmake --build build
PATH="/c/mingw64/bin:$PATH" ctest --test-dir build
# 跑一下 yinxiad 本体（配对码打在终端上）：
./build/server/yinxiad.exe --data /d/yx-data --port 8720 --pair

# 打进安装包的 Release dll
cmake -S . -B build-release -G Ninja -DCMAKE_BUILD_TYPE=Release -DYINXIA_BUILD_TESTS=OFF -DYINXIA_BUILD_CLI=OFF

# Dart（在 app/ 下；1113 条，另 4 条缺省跳过——2 条原生 mpv 回归、2 条网页端的无头浏览器冒烟；其中 test/features/webservice/ 和 test/core/web/ 里对着真服务跑的用例要有核心库，没有的机器上整组跳过）
export PUB_CACHE='D:\Android\pub-cache' YINXIA_CORE_LIB='G:\EvolMusic\build\core\libyinxia_core.dll' PATH="/c/mingw64/bin:$PATH"
dart format <改过的文件> && flutter analyze && flutter test

# 网页端的界面（入口 lib/web_main.dart，design.md §23）：能不能编成 WASM 的真检查，CI windows.yml 也跑这一步。
# 不需要 Emscripten。产物在 app/build/web（main.dart.wasm 给 Chrome / Edge，main.dart.js 给 Safari / 火狐）；
# 打进安装包的那一份由 CI 复制到 Release 包的 web\。棘轮用例（test/web_compat_test.dart）是它的静态版，快得多。
flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn
# 棘轮用例红的时候看整份名单（每个入口一行「走得到多少个、挡路多少个」+ 每个挡路文件的来路）：
#   YINXIA_WEB_COMPAT_ALL=1 flutter test test/web_compat_test.dart
# 现在的数字：桌面入口 160 个走得到 / 22 个挡路（都在 main.dart 自己的启动代码里）；网页入口 120 个 / 0 个。

# 网页端在真的浏览器里走一遍（design.md §23.8 第 8 步）：先编好上面那一步，再指一个浏览器，单跑这个文件。
# 用自己的无头 Chrome / Edge（不出声、桌面上没有窗口）对着真的网页服务 + 真核心走配对 → 曲库 → 播放，
# 桌面宽度和手机宽度两个场景，各十几秒。不设环境变量时这两条缺省跳过；CI 的 Windows 作业每次都跑。
YINXIA_WEB_SMOKE_CHROME='C:/Program Files/Google/Chrome/Application/chrome.exe' \
  flutter test test/features/webservice/web_browser_smoke_test.dart
#   YINXIA_WEB_SMOKE_SHOTS=<目录>          每一步存一张截图（给人看的）
#   YINXIA_WEB_SMOKE_BLOCK_FONTS=1         让浏览器取不到 Google 的中文字体，看没有外网时的样子（中文是方框，用例照样要过）
```

- 不设 `YINXIA_CORE_LIB` 会有约 6 条转码/壳用例红——环境问题，不是回归。**`PATH` 里没有 `/c/mingw64/bin` 也会让转码用例红**（假 ffmpeg 是 MinGW 编的，缺 libstdc++ 跑不起来，表现为 `succeeded == 0`）。
- 2 条原生 mpv 用例（`test/playback/audio_backend_test.dart`、`equalizer_test.dart`）缺省跳过；改了 `lib/playback/audio_backend.dart` 里碰 mpv 属性的代码之后，设 `YINXIA_MPV_TEST_LIB='G:/YinXia/PC/libmpv-2.dll'` 单独跑这两个文件。它们都不出声、不开窗口（量增益的那条用 `ao=pcm` 把要送到声卡的声音写成文件，design.md §6.3 落地注「均衡器」）。**随包的 libmpv 里 FFmpeg 只有 `overlay` 和 `equalizer` 两个滤镜，滤镜配不起来时 mpv 不报错、只在日志里记一条 `Disabling filter lavfi` 就照常不加滤镜地出声。**
- 2 条网页端的无头浏览器用例（`test/features/webservice/web_browser_smoke_test.dart`）缺省跳过；改了 `lib/web_main.dart`、`core/web/`、`playback/html_audio_backend.dart`、`ui/web/`、`features/webservice/` 或 `app/web/` 之后，先 `flutter build web --wasm`，再设 `YINXIA_WEB_SMOKE_CHROME` 单独跑这个文件（上面代码块末尾有命令）。它自己起一个无头 Chrome / Edge（独立的临时配置目录，不碰用户的浏览器），不出声、桌面上没有窗口。CI 的 Windows 作业每次都跑。
- 重编核心 dll 前先 `taskkill //F //IM flutter_tester.exe`，否则 dll 被占用。
- Android 构建环境变量（工具全在 D 盘）：`MSYS_NO_PATHCONV=1 PUB_CACHE='D:\Android\pub-cache' GRADLE_USER_HOME='D:\Android\gradle-home' ANDROID_USER_HOME='D:\Android\.android' ANDROID_HOME='D:\Android\Sdk' JAVA_HOME='D:\Program Files\Android\Android Studio\jbr'`。Kotlin 改动本地编一次 APK 要几分钟，可以交给 CI（android.yml）验证。只验 Kotlin 能不能编：在 `app/android` 下用 pwsh 跑 `./gradlew.bat :app:compileDebugKotlin`（首次要下依赖，之后约 10 秒；Git Bash 里 `sh gradlew` 会找不到 wrapper 主类，要走 `gradlew.bat`）。

## 硬约束（不许破）

1. `app/windows/runner/` 下的 C++ 源文件**必须纯 ASCII**（zh-CN 系统的 MSVC 按 936 代码页读源码，C4819 被 /WX 升成错误）。中文字符串用码点数组写。
2. 核心里**不要直接用** `std::filesystem` 的 `directory_iterator` / `create_directories` / `remove_all` 碰用户路径——MinGW 上对长路径、UNC 有静默错误，用 `util/paths` 的 `listDirectory` / `createDirs` / `win32Extended`（design.md §14.8）。
3. 开发机上**不要模拟鼠标点击、不要注入键盘媒体键**做 GUI 验收：用户同时在这台机器上干活。截图、读日志可以；交互式验收列进待验收清单交给用户。自己启动的 `yinxia.exe` 用完要结束掉。
4. 密钥（keystore、密码、百度网盘 AppKey / SecretKey）不进仓库。签名走 `app/android/key.properties`（已 gitignore）或 `YINXIA_KEYSTORE*` 环境变量（design.md §18.10）；百度网盘的应用配置走 `app/dart_defines.local.json`（已 gitignore，键名照 `dart_defines.example.json`；design.md §19.2 #25）。
5. 这台开发机 C 盘空间紧张：新装的工具、缓存一律放 D 盘。

## 代码习惯

- 注释、文档、提交信息用中文。文件头写清这个文件管什么、对应 design.md 哪一节、关键取舍；注释密度向周围代码看齐。
- 新功能要带用例：C++ 进 `core/tests`（Catch2 风格，用例名是一句话，能直接 grep），Dart 进 `app/test` 镜像 `lib/` 的目录。
- Dart 测试的几个坑（详见 design.md §15.7）：
  - `testWidgets` 是 FakeAsync：**真异步文件 IO 永远等不到**，核心的原生端口事件也收不到（要 `tester.runAsync`）。纯逻辑用普通 `test()` 测。
  - 壳级 widget 用例要拼 `fakePlayerOverrides()`（`test/fake_player.dart`），不然会去构造真 media_kit Player。
  - ListView 折叠线以下的项不 build，全页交互的用例把视口拉高。
  - 在 `tester.runAsync` 里点起来的异步流程（要碰真文件的按钮），续体排在**真事件循环**上：之后对话框上的按钮也得在 `runAsync` 里点，普通的 `tap` + `pumpAndSettle` 冲不走（design.md §7.1 落地注）。
  - 同一个 `testWidgets` 里第二次 `pumpWidget` 换 `overrideWith` 的闭包**不生效**（provider 第一遍就建好了，Riverpod 不重建）：一个场景一个用例。第二次 `pumpWidget` 也别给 `ProviderScope` 换 `UniqueKey`（整棵树连同共享的 `FakePlayer` / 控制器会被销毁重建，design.md §21.4）。会出错的 Future 别先起好再交给 `FutureBuilder`，给函数、让它在 `initState` 里起（design.md §15.7 陷阱 6、7）。
  - 鼠标的单击 / 双击用例：**每点一下新建一个手势**（新的 pointer 编号），复用同一个 `TestGesture` 点第二下会撞 `arena.dart` 的断言；右键是 `createGesture(kind: mouse, buttons: kSecondaryButton)` 再 `down` / `up`（design.md §15.7 陷阱 8）。
  - widget 用例里等扫描结束用 `test/core_test_util.dart` 的 `pumpUntilScanFinishes(tester, core)`（上限按真实时间算），别自己写「最多 N 次 pump」的循环；收尾删临时目录用同一个文件里的 `deleteTempDir`，直接 `deleteSync` 会被偶尔占着文件的杀毒 / 索引弄得偶发红。
  - **在 `tester.runAsync` 里调过核心（`core.call`）之后**，FakeAsync 这边再调 `core.call` 会一直挂着——包括收尾的 `fixture.finishInBody()`（症状是「did not complete」的超时）。要读核心来断言就放在同一个 `runAsync` 里，收尾写成 `await tester.runAsync(fixture.finishInBody)`（design.md §15.7 陷阱 9）。
  - autoDispose 的 provider 没人盯着时，`ref.read(x).valueOrNull` 读到的是「还没有」，不是它的值；要值就先挂一个监听把它按住、再 `await container.read(x.future)`（`WidgetRef` 没有 `container`，用 `ProviderScope.containerOf(context, listen: false)`；design.md §15.7 陷阱 16）。
  - 等真异步的收尾（写完文件之后还要关页面、重读）别写成「文件出现了 + 干等一小会儿」：等它最后在界面上露出来的那个东西（提示、重读后的内容），不然整个 suite 一起跑、机器忙的时候会偶发红（design.md §15.7 陷阱 15）。
  - `MediaQuery.removePadding` / `removeViewInsets` 的 `context` 要从 `SafeArea` **里面**取（套一层 `Builder`）：拿外层的 context 取到的是让留白之前的那份，等于把留白又加了回去，页面下移一条、AppBar 高 80——**只在有状态栏留白时看得出来**，用例里要专门给 `tester.view.padding = const FakeViewPadding(top: 24)`（design.md §15.7 陷阱 10）。
  - 手写 `showMenu(position:)`：它开在**离 context 最近的 Navigator** 上（`useRootNavigator` 缺省 false），位置要按那一层 overlay 算（`Overlay.of(context)`）。手机上二级页在内容区自己的 Navigator 里，按整窗算会偏。`showModalBottomSheet` 同样缺省开在最近的那层（`showDialog` 相反，缺省开在根上）（design.md §15.7 陷阱 11）。
  - **鼠标悬停过的那一行会被列表一直留着**（InkWell 带着悬停高亮时 `AutomaticKeepAlive` 生效），滚远了它还挂在列表上、却没有位置——算出来是 NaN。拿行的位置前先看 `mounted` / `attached` / `hasSize`、坐标是不是有限的（样板在 `track_selection.dart` 的 `_laidOut`；design.md §15.7 陷阱 13）。
  - `ref.read(...)` 的结果别写成懒求值的 `late final x = ref.read(...)`：第一次用到它要是在 `dispose` 里，会报「Cannot use "ref" after the widget was disposed」——在 `initState` 里赋值（design.md §15.7 陷阱 14）。
- `dart format` 只跑改过的文件：跑整个 `lib/` 会把一堆没碰过的文件也重排。
- **网页端在动手中（design.md §23），别让界面离「能在浏览器里编」更远**：`app/test/web_compat_test.dart` 从两个入口出发数出「无条件 import 了网页上没有的库（`dart:io`、`dart:ffi`、`package:ffi`、`media_kit`）」的文件——桌面入口 `lib/main.dart` 的基线只许变短，网页入口 `lib/web_main.dart` 的基线是空的、一个都不许有；新写的代码要是让它变长，用例会红。做法：碰文件 / 系统 / 子进程的代码放进名字带 `_io` 的文件，共用的文件经「开关文件」拿它（`export 'x_stub.dart' if (dart.library.io) 'x_io.dart';`）；判断「是不是网页」用 `dart.library.js_interop`（**不要**用 `dart.library.html` / `dart.library.js`，编成 WASM 时它们是假的）；`Platform.` 只写在 `platform/yx_platform_io.dart`，别处写 `YxPlatform.`；新加第三方依赖先确认它在网页上编得了，并归进那份用例里的两张表。**写网页替身（`_stub.dart`）时注意 `flutter analyze` 不看条件里的 `dart.library.*`**：它检查 import 开关文件的代码时永远按写在最前面的那一支算类型，所以替身的名字 / 签名要和调用处对得上、只为占位的 provider 写 `Provider<Object?>` 而不是 `Provider<void>`、替身里的常量别和原生那一支的 getter 不一致、替身不要为了拿一个类型去 import 其实走到 `dart:io` 的文件（五条细则和样板在 design.md §23.4 末尾）。
- `favorite.*` / `playlist.*` / `history.*` / `download.pause|resume|cancel|remove` / `nowplaying.*` 这些 FFI **不发事件**，UI 改完要自己 `ref.invalidate(...)`。
- `Track.path` 是相对所属 root 的路径，碰文件系统要用 `absoluteTrackPath` 拼回绝对路径。
- **网页兼容的棘轮**（design.md §23.4 末尾的四条守则、§23.9）：`app/test/web_compat_test.dart` 盯着从两个入口走得到的文件，其中无条件 import `dart:io` / `dart:ffi` / `media_kit` 的只许变少、不许变多，**不要往基线里加**。新写碰文件 / 系统 / 子进程的代码放进名字带 `_io` 的文件，共用的代码经开关文件拿它（`export 'x_stub.dart' if (dart.library.io) 'x_io.dart';`，样板 `platform/yx_platform.dart`）；`Platform.` 只写在 `platform/yx_platform_io.dart`，别处写 `YxPlatform.`；配置用 `loadAppConfig(dataDir)`（`config/app_config_store.dart`），`AppConfig.load` 已经没有了。
- 小文件落盘用「临时文件 + rename」时，改名那一步走 `core/atomic_file.dart` 的 `renameOverSync` / `renameOver`：Windows 上刚写出来的文件常被杀毒 / 索引占着，直接 `renameSync` 会偶发「拒绝访问」（design.md §8.2 落地注「改名被占用时重试」）。
- **界面风格参照网易云音乐桌面端**（用户 2026-12-02 定的，设计语言在 design.md §7.3 的落地注）。改样式只动 `app/lib/ui/theme/theme.dart`（令牌 `YxPalette`），页面里用 `YxColors.of(context).xxx`，别写死色值；「一列歌」一律用 `ui/common/track_table.dart` 的行和表头；壳在 `ui/shell/`。只取网易云的色值和尺寸，不搬它的图标 / 图片 / 字体。
- **用共用曲目行（`TrackRow`）的页面要把列表包在 `SelectableTrackList` 里**（`ui/common/track_selection.dart`）：多选（Ctrl / Shift 点选）、↑ / ↓ / Enter / Esc、右键菜单对整份选中生效都靠它。选中状态全局只有一份（`trackSelectionProvider`），**按曲目 id 记、归做出它的那张表**——同一首歌在列表里出现两次时两行都会亮（已知限制）；别的页面不要自己另存一份「选中的行」。点列表的空白处取消选中是 `SelectableTrackList` 做的，换页清掉是壳做的（`app_shell.dart` 的 `_select` 一类）。
- 要看界面长什么样又不能动用户的桌面：临时 `testWidgets` 里挂系统字体、把根 `RepaintBoundary` 存成 PNG 再看图，办法和坑在 handoff.md「用户偏好」末尾。
- **手机窄屏的二级页推在内容区自己的 Navigator 上**（`app_shell.dart`：内容区是一层嵌套的 `Navigator`（`_mobileNavKey`），二级页只盖住内容区，迷你播放栏留在底下）。窄屏的页面里 `Navigator.of(context).push` 拿到的是这一层；壳自己推「我的」的入口走 `_pushSection`。要盖住整窗的（播放页）得从播放栏的 context 打开或显式要根 Navigator。推 / 退时 `_MobileNavObserver` 增减 `routeDepthProvider`（自绘标题栏那一条据此让路）和底栏让不让位的计数。
- material 已拆包：`import 'package:material_ui/material_ui.dart'`。
- **网页端的两条线别接串**（design.md §23.4、§23.9）：`features/webservice/`（电脑上的网页服务，import 了 `dart:io`）只能经开关文件 `features/webservice/web_access.dart` 和 `ui/settings/web_access_card.dart`（按 `dart.library.io` 分）被 App 用到；`main.dart`、`web_main.dart` 和界面上的代码不要直接 import `features/webservice/` 里的东西，否则「只减不增」那条用例（`test/web_compat_test.dart`）会红。网页脚手架在 `app/web/`：启动脚本是自己写的 `flutter_bootstrap.js`（不注册 service worker），图标由 `dart run tool/gen_icon.dart` 一并生成；改了这两样之后本机编一次网页端看产物。
- **网页端（design.md §23）的两条**：`package:web` 在 Dart VM 上编不过，而 `flutter test` 跑在 VM 上——要在用例里验的逻辑放进不碰浏览器的纯文件，import `package:web` 的只有四个只在网页上才编的文件（`lib/web_main.dart`、`core/web/browser_transport.dart`、`config/app_config_web.dart`、`playback/html_audio_backend.dart`）。`lib/` 里新写的代码要用 `dart:io` 这类网页上没有的库时，放进名字带 `_io` 的文件、共用的代码经开关文件拿它（`export 'x_web.dart' if (dart.library.io) 'x_io.dart';`），不然 `test/web_compat_test.dart`（只减不增的棘轮）会红。
- **`Slider` 外面必须套 `IsolatedSemantics`**（`ui/common/isolated_semantics.dart`）：两个滑块落进同一个语义节点会让 Windows 引擎把无障碍树建坏，之后改窗口大小就闪退。原因和排查办法见 design.md §15.8。
- **设置页里放 `ExpansionTile` 要隔开页存储**：设置页的 `ListView` 带 `PageStorageKey('settings-overview')`，`Expansible` 会把「展没展开」按 key 链写进页存储，不隔开的话展开一次之后卡里每个输入框都把这个 bool 当滚动位置读、直接崩（`type 'bool' is not a subtype of type 'double?'`）。做法：折叠块自己的 `PageStorageKey` + 内容包一层独立的 `PageStorage`（`sync_settings_card.dart` 的 `_advancedSection` 是样板，原因见 design.md §19.14 落地注）。
- **「顶栏那一条」里放可点的东西要登记**（Windows 自绘标题栏，design.md §7.1 落地注）：那一条默认是「拖动窗口」的区域。壳里新加的控件包一层 `ExcludeFromCaption`（`ui/shell/window_frame.dart`）；整页盖上去的路由（播放页、详情页、对话框）由 `main.dart` 里的 `CaptionStripGuard` 自动把整条让出来，不用每个页面自己处理。症状是「按钮点不动、一按就变成拖窗口」。
- Windows 窗口的行为（自绘标题栏、拖动区、缩放边、桌面悬浮歌词窗口）用 `app/tool/window_frame_check.ps1` 在真窗口上验：只用窗口消息，不模拟鼠标键盘；改了 `windows/runner/window_frame.*`、`floating_lyrics.*` 或升级 Flutter 之后跑一遍。**用户开着音匣的时候不要跑**（先用 `Get-Process yinxia` 看一眼），新实例会把位给用户的那一个、把它的窗口弹到前面。脚本验证不了真的拖动，汇报时把「脚本验过的」和「要用户亲手试的」分开说。
- 内置 QQ 音乐下载器开在哪个窗口里（`windows/runner/downloader_console.*`）：改了之后用 `app/tool/downloader_console_check.cpp` 验——用 MinGW 把启动代码单独编成一个小程序，走的是音匣里同一段代码，会**弹一次下载器窗口**（只开个位数次，验完关掉）。编译命令和用法见 design.md §6.5 落地注「窗口开在哪」。
- 不要 `ref.watch(playerServiceProvider)` 去建长命的对象（ChangeNotifierProvider，播放时每秒通知好几次，会反复重建）；用 `ref.read`，状态变化让它自己监听。**`ChangeNotifierProvider` 自己会 dispose 那个 notifier**，创建函数里别再写 `ref.onDispose(x.dispose)`（会 dispose 两遍、撞断言）。

## 提交与 CI

- 一个功能一个提交，信息格式 `feat(模块): 一句话（FR-x.y）——要点`，正文列改动点。推送 `git push origin HEAD:main`（本地是游离 HEAD）。**一次推上去几个提交时 CI 只在最后一个上跑**：前面几个没有自己的一轮（代码包含在后面那一轮里），汇报和 handoff 里别写成「每个提交都有一轮」。
- CI 在 GitHub Actions（`theflavoroflife/yinxia`）。本机没有 `gh`，查状态：
  ```bash
  TOKEN=$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill | sed -n 's/^password=//p')
  curl -s -H "Authorization: token $TOKEN" "https://api.github.com/repos/theflavoroflife/yinxia/actions/runs?per_page=6"
  ```
- CI runner 是 en-US（代码页 1252），本机是 zh-CN（936）：中文路径相关的代码在本机能过不代表 CI 能过。解包里头有非 ASCII 文件名的压缩包时不要用 `tar.exe`（bsdtar 按系统代码页转文件名，runner 上报 `Archive entry has empty or unreadable filename` 并返回 1，本机却能过），用 `Expand-Archive`。
- 推 `v*` 标签会发 GitHub Release（Windows 安装包 + 三个 APK），标签必须等于 `v<pubspec 版本>`。标签用 `git tag -a` 打：**附注正文就是发布页上的说明**（按 Markdown 写，要点每条一行、以 `- ` 开头），workflow 用 `body_path` 把它带上（design.md §9.2）。
- APK 的正式签名靠仓库 secrets（`YINXIA_KEYSTORE_BASE64` 加密码 / 别名三个，design.md §18.10）；没配的时候 CI 出的是 debug 签名的包，能装，但每次构建的签名都不一样，互相不能覆盖安装，Google Drive 授权要登记的签名指纹也定不下来。`v0.3.0` 发出去的三个 APK 就是 debug 签名。
