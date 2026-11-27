include(FetchContent)

# 依赖版本在此集中锁定（docs/design.md §13.4）。升级时只改这里，
# 并同步更新 core/third_party/*/VERSION。
set(YINXIA_JSON_TAG   v3.12.0)
set(YINXIA_SPDLOG_TAG v1.17.0)

FetchContent_Declare(nlohmann_json
  GIT_REPOSITORY https://github.com/nlohmann/json.git
  GIT_TAG        ${YINXIA_JSON_TAG}
  GIT_SHALLOW    TRUE)
FetchContent_Declare(spdlog
  GIT_REPOSITORY https://github.com/gabime/spdlog.git
  GIT_TAG        ${YINXIA_SPDLOG_TAG}
  GIT_SHALLOW    TRUE)
FetchContent_MakeAvailable(nlohmann_json spdlog)

# SQLite：amalgamation 源码随仓库 vendored（third_party/sqlite/，版本见其 VERSION 文件），
# 不走 FetchContent，避免构建时的网络依赖（design.md §16.5）。
add_library(sqlite3 STATIC third_party/sqlite/sqlite3.c)
target_include_directories(sqlite3 PUBLIC third_party/sqlite)
target_compile_definitions(sqlite3 PUBLIC SQLITE_THREADSAFE=2 SQLITE_ENABLE_FTS5)

# ---- 尚未 vendor 的可选依赖 ----
# TagLib（标签读写，§14.4）与 libcurl（下载，§14.6）在对应模块开工前不是必需的。
# 这里做成"有就链上、没有就跳过并定义一个宏"，让骨架在依赖齐备之前也能编译通过；
# meta/ 与 download/ 的实现落地时，把对应依赖补齐即可自动生效。
set(YINXIA_OPTIONAL_LIBS "")

if(EXISTS ${CMAKE_CURRENT_SOURCE_DIR}/third_party/taglib/CMakeLists.txt)
  set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
  set(WITH_ZLIB OFF CACHE BOOL "" FORCE)
  add_subdirectory(third_party/taglib EXCLUDE_FROM_ALL)
  list(APPEND YINXIA_OPTIONAL_LIBS tag)
else()
  message(STATUS "[yinxia] TagLib 未 vendor，meta/ 的标签读写将不可用（见 core/third_party/README.md）")
  add_compile_definitions(YINXIA_NO_TAGLIB)
endif()

find_package(CURL QUIET)
if(CURL_FOUND)
  list(APPEND YINXIA_OPTIONAL_LIBS CURL::libcurl)
else()
  message(STATUS "[yinxia] 未找到 libcurl，download/ 与在线曲源将不可用")
  add_compile_definitions(YINXIA_NO_CURL)
endif()

file(GLOB_RECURSE YINXIA_CORE_SOURCES CONFIGURE_DEPENDS src/*.cpp)

# 先编成 OBJECT 库，静态/动态两个目标共享同一份编译产物，避免重复编译。
add_library(yinxia_core_obj OBJECT ${YINXIA_CORE_SOURCES})
target_include_directories(yinxia_core_obj PUBLIC include src)
target_link_libraries(yinxia_core_obj PUBLIC
  nlohmann_json::nlohmann_json spdlog::spdlog sqlite3 ${YINXIA_OPTIONAL_LIBS})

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
