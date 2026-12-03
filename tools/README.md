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

如果 `G:\YinXia` 已存在，构建目录放在 `G:\YinXia\EvolMusic-build`。如果目录不存在，产物集中在仓库的 `build`。受限会话只能写仓库时，运行 `pwsh -File tools/organize-build.ps1 -Local`。

CMake 的 Release 和降级构建、Flutter/Android 产物、Dart/Gradle/Windows 临时目录和本地工具缓存放到构建目录下的 `generated`。原路径保留为 Windows 目录联接，现有编译命令、IDE 配置、CI 和打包脚本可继续使用。脚本保留已有文件，遇到目录冲突会停下。源码、文档、签名配置、应用数据和全局 SDK 仍在各自的位置。

Windows 便携版的交付目录固定为 `build\YinXia-PC`，入口为 `yinxia.exe`。每次构建成功后，将完整 Release 运行目录更新到这里。更新前确认该目录中的实例已退出。

## Google Drive 桌面授权预验

`drive_probe.py` 对应 design.md §19.18。用仓库外的桌面客户端 JSON 和一个测试文件或文件夹的链接。如果用文件夹，顶层放一首 MP3。单文件可以独立验证授权、区间读取及续期，文件夹方式还会验证列目录。

```powershell
python tools/drive_probe.py "D:\Temp\client_secret_示例.json" "https://drive.google.com/file/d/示例ID/view"
```

在浏览器授权后，终端报告列目录、HTTP 206 区间读取和即时续期的结果。脚本只读取测试目录与一小段音频，令牌只保留在内存中。测试应用的令牌是否能在七天后继续使用，需要另行复测。
