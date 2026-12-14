# tools/

开发期用的一次性小工具。**不参与构建**：根 `CMakeLists.txt` 不 `add_subdirectory` 这里，
产物（如果有）直接提交进仓库，正常开发和 CI 都不需要跑它们。

| 目录 | 产物 | 什么时候需要重跑 |
|---|---|---|
| `gen_gb18030_table/` | `core/src/meta/gb18030_table.inc` | 只有升级 GB18030 映射表时（基本不会发生）。生成器依赖 Windows 的 `MultiByteToWideChar(54936)` 当真值源，所以只能在 Windows 上跑；产物是平台无关的纯数据表，见 design.md §14.4 |

每个工具的编译/运行命令写在它自己的 `main.cpp` 顶部注释里。

## Windows 构建文件整理

关闭正在使用本仓库构建目录的任务后，在仓库根目录运行：

```powershell
pwsh -File tools/organize-build.ps1
```

本机的构建目录和缓存集中在 `G:\YinXia\EvolMusic-build`。在其他机器上，如果 `G:\YinXia` 不存在，脚本使用仓库的 `build`。尚未迁移时，可以用 `-Local` 显式选择仓库内存储。

CMake 的 Release 和降级构建、Flutter/Android 产物、Dart/Gradle/Windows 临时目录、Android 原生 `.cxx` 中间产物和本地工具缓存放到构建目录下的 `generated`。原路径保留为 Windows 目录联接，现有编译命令、IDE 配置、CI 和打包脚本可继续使用。脚本保留已有文件，遇到目录冲突会停下。源码、文档、签名配置、应用数据和全局 SDK 仍在各自的位置。

本机 Windows 便携版用 `pwsh -File tools/build-windows.ps1` 构建。编译中间产物放在 `G:\YinXia\PC\.flutter-build`，运行入口是 `G:\YinXia\PC\yinxia.exe`。脚本用独立的 Flutter 配置指定构建路径，构建成功后关闭该交付目录中正在运行的实例，再复制并核对完整的 Release 运行文件。受限会话已准备好 Flutter SDK 缓存与项目依赖时，可以传 `-FlutterSdk <SDK 目录> -NoPub`。

网页端的文件（design.md §23.5）也由这个脚本编：`flutter build web --wasm` 的产物复制到 `G:\YinXia\PC\web`（和 `yinxia.exe` 并排，App 里的「网页访问」从这里发）。不编网页端传 `-SkipWeb`。

Windows x64 首次配置时，CMake 获取并校验 Unlock Music CLI 和 QMPC MMKV CLI 的官方压缩包，随便携版和安装包分发。离线构建可将 `YINXIA_MFLAC_ARCHIVE_DIR` 指向存放两个原始 ZIP 的目录，仍使用 `app/windows/mflac_tools.cmake` 中固定的版本和 SHA-256。

Windows x64 打包需要构建机安装 `uv`。`prepare-qqmusic-downloader.ps1` 准备下载器的固定源码、私有 Python 和 Node.js，在构建目录缓存依赖并完成自检。便携版脚本和 Windows CI 都调用它。直接调试 Flutter Windows 工程时，可将脚本返回的路径设为 `YINXIA_QQMUSIC_BUNDLE_DIR`。运行打包后的下载器不需要系统安装 Python、Node.js 或 `uv`。

构建期间，脚本临时将 `app\build` 的目录入口指向 `.flutter-build`，让 Flutter 固定写入 `app\build` 的资源和 Dart 产物也进入便携版目录。脚本退出时还原入口。同一份检出中使用 `app\build` 的其他任务需等本次构建完成。

本机手机版使用 `pwsh -File tools/build-android.ps1`。脚本沿用 Android Gradle 的构建目录与现有签名配置，把 `arm64-v8a`、`armeabi-v7a` 和 `x86_64` 三个 Release APK 放到 `G:\YinXia\Android`。SDK、JDK 和 Gradle 环境变量见 `AGENTS.md`。

## iOS 核心的交叉编译

`build-ios-core.sh` 对应 design.md §20.3，只能在装了 Xcode 命令行工具的 macOS 上跑；开发机是 Windows，平时由 `.github/workflows/ios.yml` 在 GitHub 的 macOS 机器上跑它。`bash tools/build-ios-core.sh` 把 `core/` 编成真机和模拟器两份静态库（连同 curl、Mbed TLS、TagLib 等依赖合并成一个 `.a`），放在 `app/ios/Frameworks/YinxiaCore/`（不进仓库）；加 `--tests` 另外编出能在模拟器里运行的核心单测。整个 iOS 工程怎么编、怎么验见 design.md §20.3。

## Google Drive 桌面授权预验

`drive_probe.py` 对应 design.md §19.18。用仓库外的桌面客户端 JSON 和一个测试文件或文件夹的链接。如果用文件夹，顶层放一首 MP3。单文件可以独立验证授权、区间读取及续期，文件夹方式还会验证列目录。

```powershell
python tools/drive_probe.py "D:\Temp\client_secret_示例.json" "https://drive.google.com/file/d/示例ID/view"
```

在浏览器授权后，终端报告列目录、HTTP 206 区间读取和即时续期的结果。脚本只读取测试目录与一小段音频，令牌只保留在内存中。测试应用的令牌是否能在七天后继续使用，需要另行复测。
