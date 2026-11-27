cmake_minimum_required(VERSION 3.24)
project(yinxia LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

option(YINXIA_BUILD_TESTS  "构建 core 单元测试"       ON)
option(YINXIA_BUILD_CLI    "构建 yinxia-convert CLI"  ON)
option(YINXIA_BUILD_SERVER "构建 yinxiad 服务端二进制" OFF)

add_subdirectory(core)
if(YINXIA_BUILD_CLI)
  add_subdirectory(cli)
endif()
if(YINXIA_BUILD_SERVER)
  add_subdirectory(server)
endif()
