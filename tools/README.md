# tools/

开发期用的一次性小工具。**不参与构建**：根 `CMakeLists.txt` 不 `add_subdirectory` 这里，
产物（如果有）直接提交进仓库，正常开发和 CI 都不需要跑它们。

| 目录 | 产物 | 什么时候需要重跑 |
|---|---|---|
| `gen_gb18030_table/` | `core/src/meta/gb18030_table.inc` | 只有升级 GB18030 映射表时（基本不会发生）。生成器依赖 Windows 的 `MultiByteToWideChar(54936)` 当真值源，所以只能在 Windows 上跑；产物是平台无关的纯数据表，见 design.md §14.4 |

每个工具的编译/运行命令写在它自己的 `main.cpp` 顶部注释里。
