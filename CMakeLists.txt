cmake_minimum_required(VERSION 3.24)
# C 是为 third_party 的 SQLite amalgamation（sqlite3.c）启用的，核心自身全是 C++。
project(yinxia LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

option(YINXIA_BUILD_TESTS  "构建 core 单元测试"       ON)
option(YINXIA_BUILD_CLI    "构建 yinxia-convert CLI"  ON)
option(YINXIA_BUILD_SERVER "构建 yinxiad 服务端二进制" OFF)

# 必须在根作用域 enable_testing，否则 ctest 在顶层构建目录里找不到任何用例。
if(YINXIA_BUILD_TESTS)
  include(CTest)
endif()

add_subdirectory(core)
if(YINXIA_BUILD_CLI)
  add_subdirectory(cli)
endif()
if(YINXIA_BUILD_SERVER)
  add_subdirectory(server)
endif()
