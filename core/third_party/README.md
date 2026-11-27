按 docs/design.md §16.5：

- sqlite/：从 sqlite.org 下载对应版本的 amalgamation 包（sqlite3.c / sqlite3.h），解压放这里，不建 submodule。
- taglib/：TagLib 源码，非 GPL 传染分支，用 `git submodule add` 或直接 vendor 源码快照。

两者都不用 CMake FetchContent 在构建时联网拉取（构建环境可能没有网络）。目前为空，是 core/CMakeLists.txt 还无法真正 configure 成功的已知原因之一，另一个是 nlohmann_json/spdlog/Catch2 的 GIT_TAG 还是占位符 <PIN_ME>（按 §13.4 版本锁定原则，需要实际开发时回填）。
