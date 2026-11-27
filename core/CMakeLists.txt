include(FetchContent)

# 版本号按 docs/design.md §13.4 的版本锁定原则回填，此处只给占位，
# 实际开发时替换成具体 tag/commit 并把它们记录进本文件（而不是另开 lockfile）。
FetchContent_Declare(nlohmann_json GIT_REPOSITORY https://github.com/nlohmann/json.git GIT_TAG <PIN_ME>)
FetchContent_Declare(spdlog        GIT_REPOSITORY https://github.com/gabime/spdlog.git  GIT_TAG <PIN_ME>)
FetchContent_MakeAvailable(nlohmann_json spdlog)

find_package(CURL REQUIRED)

# SQLite：amalgamation 源码直接随仓库 vendored，不走 FetchContent（避免构建时网络依赖）。
# TODO（下一步）：从 sqlite.org 下载 amalgamation，解压到 third_party/sqlite/ 下，
# 在此之前 configure 会在这一步报 "Cannot find source file"，这是预期的、未完成状态。
add_library(sqlite3 STATIC third_party/sqlite/sqlite3.c)
target_include_directories(sqlite3 PUBLIC third_party/sqlite)
target_compile_definitions(sqlite3 PUBLIC SQLITE_THREADSAFE=2 SQLITE_ENABLE_FTS5)

# TagLib：vendored 非 GPL 传染分支（见 design.md §9.3 依赖策略），作为子目录引入。
# TODO（下一步）：git submodule add 或者直接 vendor 源码快照到 third_party/taglib/。
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(WITH_ZLIB OFF CACHE BOOL "" FORCE)
add_subdirectory(third_party/taglib EXCLUDE_FROM_ALL)

file(GLOB_RECURSE YINXIA_CORE_SOURCES CONFIGURE_DEPENDS src/*.cpp)

# 先编成 OBJECT 库，静态/动态两个目标共享同一份编译产物，避免重复编译。
add_library(yinxia_core_obj OBJECT ${YINXIA_CORE_SOURCES})
target_include_directories(yinxia_core_obj PUBLIC include)
target_link_libraries(yinxia_core_obj PUBLIC
  nlohmann_json::nlohmann_json spdlog::spdlog sqlite3 tag CURL::libcurl)

# 静态库：供 cli/ 与 tests/ 链接（不需要走 FFI ABI）。
add_library(yinxia_core_static STATIC $<TARGET_OBJECTS:yinxia_core_obj>)
target_link_libraries(yinxia_core_static PUBLIC yinxia_core_obj)

# 动态库：Flutter dart:ffi 只能加载共享库，这是真正打进 App 的产物。
add_library(yinxia_core SHARED $<TARGET_OBJECTS:yinxia_core_obj>)
target_link_libraries(yinxia_core PUBLIC yinxia_core_obj)
set_target_properties(yinxia_core PROPERTIES OUTPUT_NAME "yinxia_core")

if(YINXIA_BUILD_TESTS)
  add_subdirectory(tests)
endif()
